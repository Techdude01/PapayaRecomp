// Papaya - Multi-game Ben 10 / Papaya Studio Launcher for Apple Silicon
// Reuses cosmicR's full WebViewWindow, Model, Store, and HD Texture Generator
// with per-game saved profiles and a clean game switcher.

#import <AppKit/AppKit.h>
#include <mach-o/dyld.h>

#include "game_data_paths.h"
#include "launcher_webview.h"
#include "native_metal_version.h"
#include "papaya_catalog.h"
#include "product_settings.h"

#include <cstdlib>
#include <filesystem>
#include <fstream>
#include <map>
#include <memory>
#include <string>

namespace {

std::filesystem::path ExecutableDir() {
  uint32_t size = 0;
  _NSGetExecutablePath(nullptr, &size);
  std::string buf(size, '\0');
  if (_NSGetExecutablePath(buf.data(), &size) != 0) return std::filesystem::current_path();
  std::error_code ec;
  auto canonical = std::filesystem::weakly_canonical(std::filesystem::path(buf.c_str()), ec);
  return ec ? std::filesystem::path(buf.c_str()).parent_path() : canonical.parent_path();
}

std::filesystem::path HomeDir() {
  const char* h = std::getenv("HOME");
  return (h && *h) ? std::filesystem::path(h) : std::filesystem::path{};
}

std::filesystem::path FindRepoRoot(const std::filesystem::path& exe_dir) {
  auto cur = exe_dir;
  for (int i = 0; i < 6; ++i) {
    if (std::filesystem::is_regular_file(cur / "CMakeLists.txt")) return cur;
    if (!cur.has_parent_path() || cur.parent_path() == cur) break;
    cur = cur.parent_path();
  }
  return exe_dir;
}

bool IsPapayaDev() {
  return [NSBundle.mainBundle.bundleIdentifier isEqualToString:@"com.papaya.launcher.dev"];
}

// The SDK otherwise writes next to the game binary, invalidating the app seal.
NSString* GameLogRootArgument() {
  NSString* directory = IsPapayaDev() ? @"Library/Logs/Papaya Dev" : @"Library/Logs/Papaya";
  return [@"--app.log_root=" stringByAppendingString:
      [NSHomeDirectory() stringByAppendingPathComponent:directory]];
}

std::filesystem::path PapayaAppSupportDir(const std::filesystem::path& exe_dir) {
  const auto home = HomeDir();
  if (home.empty()) return exe_dir / "papaya-data";
  return home / "Library/Application Support/Papaya";
}

std::filesystem::path GameHdPackDir(const std::filesystem::path& exe_dir, const std::string& game_id) {
  if (game_id == "cosmic_destruct") {
    return cosmic::settings::DefaultHdTexturePackDir();
  }
  return PapayaAppSupportDir(exe_dir) / "hd-textures" / game_id;
}

std::filesystem::path GameHdDumpDir(const std::filesystem::path& exe_dir, const std::string& game_id) {
  if (game_id == "cosmic_destruct") {
    return cosmic::settings::DefaultHdTextureDumpDir();
  }
  return PapayaAppSupportDir(exe_dir) / "hd-textures" / (game_id + "-dump");
}

std::filesystem::path ActivePsoArchivePath() {
  const auto home = HomeDir();
  if (home.empty()) return {};
  return home / "Library/Caches/Papaya" /
         ("pso_cache_msl_v" + std::to_string(cosmic::metal::kMslTranslatorVersion) + ".metallib");
}

std::filesystem::path ActivePsoStampPath() {
  const auto home = HomeDir();
  if (home.empty()) return {};
  return home / "Library/Caches/Papaya" /
         ("pso_cache_msl_v" + std::to_string(cosmic::metal::kMslTranslatorVersion) + ".stamp");
}

std::string ComputeSeedSignature(const std::filesystem::path& exe_dir,
                                 const std::filesystem::path& game_root) {
  std::error_code ec;
  uint64_t hash = 14695981039346656037ull;
  uint64_t seed_size = 0;
  for (const auto& candidate : {
           exe_dir / "../Resources/cosmic_destruct_pso_seed.bin",
           exe_dir / "../../../app-resources/cosmic_destruct_pso_seed.bin",
       }) {
    if (std::filesystem::is_regular_file(candidate, ec)) {
      std::ifstream in(candidate, std::ios::binary);
      char buf[4096];
      while (in.read(buf, sizeof(buf)) || in.gcount() > 0) {
        const auto n = static_cast<size_t>(in.gcount());
        seed_size += n;
        for (size_t i = 0; i < n; ++i) {
          hash ^= static_cast<uint8_t>(buf[i]);
          hash *= 1099511628211ull;
        }
      }
      break;
    }
  }
  return "v" + std::to_string(cosmic::metal::kMslTranslatorVersion) + "|" +
         std::to_string(seed_size) + "|" + std::to_string(hash) + "|" + game_root.string();
}

bool IsPrecacheComplete(const std::filesystem::path& exe_dir,
                        const std::filesystem::path& game_root) {
  std::error_code ec;
  const auto pso_path = ActivePsoArchivePath();
  const auto stamp_path = ActivePsoStampPath();
  if (pso_path.empty() || stamp_path.empty()) return true;
  if (!std::filesystem::is_regular_file(pso_path, ec) ||
      std::filesystem::file_size(pso_path, ec) == 0) {
    return false;
  }
  std::ifstream in(stamp_path);
  std::string recorded;
  if (!std::getline(in, recorded)) return false;
  return recorded == ComputeSeedSignature(exe_dir, game_root);
}

void RunPrecacheIfNeeded(const std::filesystem::path& bin,
                         const std::filesystem::path& exe_dir,
                         const std::filesystem::path& game_root) {
  if (game_root.empty() || !std::filesystem::is_regular_file(bin)) return;
  if (IsPrecacheComplete(exe_dir, game_root)) return;

  @autoreleasepool {
    NSMutableDictionary* env =
        [NSMutableDictionary dictionaryWithDictionary:NSProcessInfo.processInfo.environment];
    std::string dyld = exe_dir.string();
    if (NSString* existing = env[@"DYLD_LIBRARY_PATH"]; existing.length > 0) {
      dyld += ":" + std::string(existing.UTF8String);
    }
    env[@"DYLD_LIBRARY_PATH"] = [NSString stringWithUTF8String:dyld.c_str()];

    NSTask* precache = [[NSTask alloc] init];
    precache.executableURL = [NSURL fileURLWithPath:[NSString stringWithUTF8String:bin.c_str()]];
    precache.arguments = @[
      @"--cosmic.launcher=false",
      GameLogRootArgument(),
      @"--cosmic.precache_shaders=true",
      [NSString stringWithFormat:@"--title.game_root=%s", game_root.c_str()],
    ];
    precache.environment = env;
    NSError* pre_err = nil;
    if ([precache launchAndReturnError:&pre_err]) {
      [precache waitUntilExit];
      std::error_code ec;
      const auto pso_path = ActivePsoArchivePath();
      if (precache.terminationStatus == 0 &&
          std::filesystem::is_regular_file(pso_path, ec) &&
          std::filesystem::file_size(pso_path, ec) > 0) {
        const auto stamp_path = ActivePsoStampPath();
        std::filesystem::create_directories(stamp_path.parent_path(), ec);
        const auto tmp = stamp_path.string() + ".tmp";
        {
          std::ofstream out(tmp, std::ios::trunc);
          out << ComputeSeedSignature(exe_dir, game_root) << '\n';
        }
        std::filesystem::rename(tmp, stamp_path, ec);
      }
    }
  }
}

}  // namespace

@interface PapayaAppDelegate : NSObject <NSApplicationDelegate>
@end

@implementation PapayaAppDelegate {
  std::filesystem::path exe_dir_;
  std::filesystem::path repo_root_;
  dispatch_queue_t precache_queue_;
  std::map<std::string, std::shared_ptr<cosmic::settings::Store>> stores_;
  std::map<std::string, std::shared_ptr<cosmic::launcher::Model>> models_;
  std::unique_ptr<cosmic::launcher::WebViewWindow> window_;
}

- (void)applicationDidFinishLaunching:(NSNotification*)note {
  (void)note;
  exe_dir_ = ExecutableDir();
  repo_root_ = FindRepoRoot(exe_dir_);
  precache_queue_ = dispatch_queue_create(
      "com.papaya.launcher.precache",
      dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INITIATED, 0));
  const auto home = HomeDir();
  const auto support_dir = PapayaAppSupportDir(exe_dir_);
  const auto profiles_dir = support_dir / "profiles";
  const auto last_game_file = support_dir / "last_game.txt";
  std::error_code ec;
  std::filesystem::create_directories(profiles_dir, ec);

  cosmic::launcher::MultiGameConfig mg;
  mg.brand_name = "PAPAYA";
  mg.brand_sub = "";
  mg.window_title = IsPapayaDev() ? "Papaya Dev" : "Papaya";
  mg.selected_id = std::string(papaya::kCatalog[0].id);
  {
    std::ifstream in(last_game_file);
    std::string saved_id;
    if (std::getline(in, saved_id) && !saved_id.empty()) {
      for (const auto& entry : papaya::kCatalog) {
        if (entry.id == saved_id) {
          mg.selected_id = saved_id;
          break;
        }
      }
    }
  }

  for (const auto& entry : papaya::kCatalog) {
    const std::string id(entry.id);
    const auto bin = exe_dir_ / entry.executable_name;
    const bool built = std::filesystem::is_regular_file(bin);

    cosmic::settings::Values baseline;
    baseline.hd_texture_pack_dir = GameHdPackDir(exe_dir_, id).string();
    auto store = std::make_shared<cosmic::settings::Store>(
        profiles_dir / (id + ".toml"), baseline);
    (void)store->Load();

    auto validator = [self, entry, id, bin](const std::filesystem::path& root) -> cosmic::launcher::Validation {
      auto v = papaya::VerifyCatalogGameDir(entry, root);
      if (v.ok && id == "cosmic_destruct" && self->precache_queue_ &&
          !IsPrecacheComplete(self->exe_dir_, root)) {
        auto it = self->models_.find(id);
        std::shared_ptr<cosmic::launcher::Model> m = (it != self->models_.end()) ? it->second : nullptr;
        if (m) m->SetWarmingCache(true);
        const auto bin_copy = bin;
        const auto exe_copy = self->exe_dir_;
        const auto root_copy = root;
        dispatch_sync(self->precache_queue_, ^{
          RunPrecacheIfNeeded(bin_copy, exe_copy, root_copy);
        });
        if (m) m->SetWarmingCache(false);
      }
      return {v.ok, root, v.message};
    };

    auto prepare = [self, entry, id, bin, store](
                       const cosmic::settings::LaunchPlan& plan,
                       const std::filesystem::path& root,
                       std::string& error) -> bool {
      if (!std::filesystem::is_regular_file(bin)) {
        error = "Target binary not built yet (" + std::string(entry.executable_name) + ").";
        return false;
      }

      // Ensure automatic background PSO pre-caching has completed before launching
      // so menus and gameplay start warm with zero cold-compile stutter.
      if (id == "cosmic_destruct" && self->precache_queue_) {
        const auto bin_copy = bin;
        const auto exe_copy = self->exe_dir_;
        const auto root_copy = root;
        dispatch_sync(self->precache_queue_, ^{
          RunPrecacheIfNeeded(bin_copy, exe_copy, root_copy);
        });
      }

      NSMutableDictionary* env =
          [NSMutableDictionary dictionaryWithDictionary:NSProcessInfo.processInfo.environment];
      std::string dyld = self->exe_dir_.string();
      if (NSString* existing = env[@"DYLD_LIBRARY_PATH"]; existing.length > 0) {
        dyld += ":" + std::string(existing.UTF8String);
      }
      env[@"DYLD_LIBRARY_PATH"] = [NSString stringWithUTF8String:dyld.c_str()];

      NSTask* task = [[NSTask alloc] init];
      task.executableURL = [NSURL fileURLWithPath:[NSString stringWithUTF8String:bin.c_str()]];

      NSMutableArray<NSString*>* args = [NSMutableArray arrayWithArray:@[
        @"--cosmic.launcher=false",
        GameLogRootArgument(),
        [NSString stringWithFormat:@"--title.game_root=%s", root.c_str()],
      ]];
      for (const auto& cvar : plan.cvars) {
        if (cvar.name == "title.game_root") continue;
        [args addObject:[NSString stringWithFormat:@"--%s=%s", cvar.name.c_str(), cvar.value.c_str()]];
      }
      if (id == "cosmic_destruct") {
        [args addObjectsFromArray:@[
          @"--cosmic.direct_d3d9=true",
          @"--native_metal.direct_state_cache=true",
          @"--native_metal.direct_shader_upload=true",
          @"--native_metal.separate_present_queue=true",
        ]];
      }
      task.arguments = args;
      if (plan.metal_hud.has_value()) {
        env[@"MTL_HUD_ENABLED"] = *plan.metal_hud ? @"1" : @"0";
      }
      task.environment = env;

      auto model_weak = std::weak_ptr<cosmic::launcher::Model>(models_[id]);
      task.terminationHandler = ^(NSTask*) {
        dispatch_async(dispatch_get_main_queue(), ^{
          if (auto m = model_weak.lock()) {
            m->ResetStarted();
          }
        });
      };

      NSError* err = nil;
      if (![task launchAndReturnError:&err]) {
        error = std::string("Launch failed: ") + (err ? err.localizedDescription.UTF8String : "unknown");
        return false;
      }
      return true;
    };

    auto model = std::make_shared<cosmic::launcher::Model>(store, validator, prepare);
    if (model->GameRoot().empty()) {
      auto resolved = cosmic::ResolveGameDataRoot({}, exe_dir_, home, entry.default_game_dir);
      if (!resolved.empty()) {
        model->SelectGameFolder(resolved);
      }
    }

    stores_[id] = std::move(store);
    models_[id] = model;
    model->Verify();
    mg.games.push_back({
        .id = id,
        .title = std::string(entry.subtitle),
        .subtitle = "",
        .title_id = std::string(entry.title_id),
        .accent_hex = std::string(entry.accent_hex),
        .available = built,
    });
  }

  mg.on_switch_game = [self, last_game_file](const std::string& gid) -> std::shared_ptr<cosmic::launcher::Model> {
    auto it = self->models_.find(gid);
    if (it == self->models_.end()) return nullptr;
    std::ofstream out(last_game_file, std::ios::trunc);
    if (out) out << gid;
    return it->second;
  };
  mg.default_hd_pack_dir = [self](const std::string& gid) {
    return GameHdPackDir(self->exe_dir_, gid);
  };
  mg.default_hd_dump_dir = [self](const std::string& gid) {
    return GameHdDumpDir(self->exe_dir_, gid);
  };

  auto initial_model = models_[mg.selected_id];
  window_ = std::make_unique<cosmic::launcher::WebViewWindow>(
      nullptr, initial_model,
      []() {
        [NSApp terminate:nil];
      },
      std::move(mg));
  window_->Show();
}

- (BOOL)applicationShouldTerminateAfterLastWindowClosed:(NSApplication*)sender {
  (void)sender;
  return YES;
}

@end

int main(int argc, const char* argv[]) {
  (void)argc;
  (void)argv;
  @autoreleasepool {
    NSApplication* app = [NSApplication sharedApplication];
    [app setActivationPolicy:NSApplicationActivationPolicyRegular];
    PapayaAppDelegate* delegate = [[PapayaAppDelegate alloc] init];
    app.delegate = delegate;
    [app run];
  }
  return 0;
}
