#include "launcher_platform.h"
#import <AppKit/AppKit.h>
#import <QuartzCore/CAMetalLayer.h>
#include <fstream>
#include <mutex>
#include <sstream>
#include <vector>
#include <mach-o/dyld.h>

namespace cosmic::launcher {
static bool g_initial_process_hud = [] {
  const char* env = std::getenv("MTL_HUD_ENABLED");
  return env && (env[0] == '1' || env[0] == 't' || env[0] == 'T');
}();

bool InitialProcessMetalHud() {
  return g_initial_process_hud;
}

bool ConfigureMetalHudLayer(void* opaque_layer, bool enabled, bool primary) {
  if (![NSThread isMainThread]) return false;
  CAMetalLayer* layer = (__bridge CAMetalLayer*)opaque_layer;
  if (![layer isKindOfClass:[CAMetalLayer class]]) return false;
  if (@available(macOS 13.0, *)) {
    if (enabled) {
      layer.developerHUDProperties = @{
        @"mode": @"default",
        @"logging": @"default"
      };
    } else {
      layer.developerHUDProperties = @{
        @"mode": @"disabled"
      };
    }
    return true;
  }
  return false;
}
namespace {
void CollectLayers(CALayer* layer, NSMutableArray<CAMetalLayer*>* layers) {
  if ([layer isKindOfClass:[CAMetalLayer class]] && ![layers containsObject:layer]) [layers addObject:(CAMetalLayer*)layer];
  for (CALayer* child in layer.sublayers) CollectLayers(child, layers);
}
void CollectViews(NSView* view, NSMutableArray<CAMetalLayer*>* layers) {
  CollectLayers(view.layer, layers);
  for (NSView* child in view.subviews) CollectViews(child, layers);
}
}
bool SetMetalHudVisible(void* native_view, bool enabled) {
  if (!native_view || ![NSThread isMainThread]) return false;
  @autoreleasepool {
    NSView* view = (__bridge NSView*)native_view;
    NSMutableArray<CAMetalLayer*>* layers = [NSMutableArray array];
    CollectViews(view, layers);
    if (!layers.count) return false;
    // Native Metal attaches a child NSView with its own CAMetalLayer on top of
    // the SDK content view; NativeX replaces view.layer directly. Prefer a
    // child subview's CAMetalLayer (Native Metal) over view.layer (NativeX),
    // and fall back to layers.firstObject (SDK pre-handoff).
    CAMetalLayer* child_subview_layer = nil;
    for (NSView* subview in view.subviews) {
      if ([subview.layer isKindOfClass:[CAMetalLayer class]]) {
        child_subview_layer = (CAMetalLayer*)subview.layer;
      }
    }
    CAMetalLayer* primary = child_subview_layer
        ? child_subview_layer
        : ([view.layer isKindOfClass:[CAMetalLayer class]] ? (CAMetalLayer*)view.layer : layers.firstObject);
    for (CAMetalLayer* layer in layers)
      if (!ConfigureMetalHudLayer((__bridge void*)layer, enabled && layer == primary, layer == primary)) return false;
    return true;
  }
}
std::optional<std::filesystem::path> ChooseGameFolder() {
  @autoreleasepool {
    NSOpenPanel* panel = [NSOpenPanel openPanel];
    [panel setTitle:@"Choose your Cosmic Destruction game folder"];
    [panel setCanChooseDirectories:YES];
    [panel setCanChooseFiles:NO];
    [panel setAllowsMultipleSelection:NO];
    [panel setCanCreateDirectories:NO];
    if ([panel runModal] != NSModalResponseOK) return {};
    const char* path = [[[panel URLs] firstObject] fileSystemRepresentation];
    return path ? std::optional<std::filesystem::path>(path) : std::nullopt;
  }
}

bool OpenFolderInFinder(const std::filesystem::path& dir) {
  if (dir.empty()) return false;
  @autoreleasepool {
    std::error_code ec;
    std::filesystem::create_directories(dir, ec);
    NSURL* url = [NSURL fileURLWithPath:[NSString stringWithUTF8String:dir.c_str()] isDirectory:YES];
    if (!url) return false;
    return [[NSWorkspace sharedWorkspace] openURL:url] ? true : false;
  }
}

namespace {

std::filesystem::path FindHdGeneratorScript() {
  @autoreleasepool {
    std::vector<std::filesystem::path> candidates;
    if (NSString* resPath = [[NSBundle mainBundle] resourcePath]) {
      candidates.push_back(std::filesystem::path([resPath fileSystemRepresentation]) /
                           "hd-tools/generate-hd-pack.py");
    }
    char exe_buf[1024];
    uint32_t exe_size = sizeof(exe_buf);
    if (_NSGetExecutablePath(exe_buf, &exe_size) == 0) {
      std::error_code ec;
      auto exe_dir = std::filesystem::weakly_canonical(exe_buf, ec).parent_path();
      if (!exe_dir.empty()) {
        candidates.push_back(exe_dir.parent_path() / "Resources/hd-tools/generate-hd-pack.py");
        auto cur = exe_dir;
        for (int depth = 0; depth < 6 && !cur.empty(); ++depth) {
          candidates.push_back(cur / "tools/hd-textures/generate-hd-pack.py");
          candidates.push_back(cur / "tools/hd-textures/upscale_pack.py");
          if (cur == cur.parent_path()) break;
          cur = cur.parent_path();
        }
      }
    }
    std::error_code ec;
    auto cwd = std::filesystem::current_path(ec);
    for (int depth = 0; depth < 4 && !cwd.empty(); ++depth) {
      candidates.push_back(cwd / "tools/hd-textures/generate-hd-pack.py");
      candidates.push_back(cwd / "tools/hd-textures/upscale_pack.py");
      if (cwd == cwd.parent_path()) break;
      cwd = cwd.parent_path();
    }
    for (const auto& path : candidates) {
      if (std::filesystem::is_regular_file(path, ec)) return path;
    }
    return {};
  }
}

std::string FindPython3() {
  std::error_code ec;
  for (const char* p : {"/usr/bin/python3", "/opt/homebrew/bin/python3", "/usr/local/bin/python3"}) {
    if (std::filesystem::is_regular_file(p, ec)) return p;
  }
  return "/usr/bin/python3";
}

struct HdGenSharedState {
  std::mutex mutex;
  HdGenProgress progress;
  std::string line_buf;
  std::string last_line;
  bool cancelled = false;

  void ConsumeChunkLocked(const char* data, size_t len) {
    line_buf.append(data, len);
    size_t nl = std::string::npos;
    while ((nl = line_buf.find('\n')) != std::string::npos) {
      std::string line = line_buf.substr(0, nl);
      if (!line.empty() && line.back() == '\r') line.pop_back();
      line_buf.erase(0, nl + 1);
      if (line.empty()) continue;
      if (line.rfind("PROGRESS ", 0) == 0) {
        std::istringstream iss(line.substr(9));
        int done = 0, total = 0;
        if (iss >> done >> total) {
          progress.done = done;
          progress.total = total;
          std::string rest;
          std::getline(iss, rest);
          size_t first = rest.find_first_not_of(" \t");
          if (first != std::string::npos) {
            progress.message = rest.substr(first);
          }
        }
      } else {
        last_line = line;
      }
    }
  }
};

}  // namespace

struct HdPackGenerator::Impl {
  std::shared_ptr<HdGenSharedState> state = std::make_shared<HdGenSharedState>();
  NSTask* task = nil;
  NSPipe* pipe = nil;
};

HdPackGenerator::HdPackGenerator() : impl_(std::make_unique<Impl>()) {}

HdPackGenerator::~HdPackGenerator() {
  Cancel();
}

bool HdPackGenerator::Start(const std::filesystem::path& input_dir,
                            const std::filesystem::path& output_dir,
                            const std::filesystem::path& game_root,
                            std::string& error) {
  @autoreleasepool {
    {
      std::lock_guard<std::mutex> lock(impl_->state->mutex);
      if (impl_->state->progress.running) {
        error = "HD texture generation is already running.";
        return false;
      }
    }
    const auto script = FindHdGeneratorScript();
    if (script.empty()) {
      error = "HD texture generator script (generate-hd-pack.py) not found.";
      return false;
    }
    std::error_code ec;
    std::filesystem::create_directories(output_dir, ec);

    auto state = std::make_shared<HdGenSharedState>();
    state->progress.running = true;
    state->progress.finished = false;
    state->progress.ok = false;
    state->progress.done = 0;
    state->progress.total = 0;
    state->progress.message = "Starting HD texture upscaler...";
    impl_->state = state;

    NSPipe* pipe = [NSPipe pipe];
    NSTask* task = [[NSTask alloc] init];
    task.executableURL = [NSURL fileURLWithPath:[NSString stringWithUTF8String:FindPython3().c_str()]];
    NSMutableArray<NSString*>* args = [NSMutableArray arrayWithArray:@[
      @"-u",
      [NSString stringWithUTF8String:script.c_str()],
      @"--input",
      [NSString stringWithUTF8String:input_dir.c_str()],
      @"--output",
      [NSString stringWithUTF8String:output_dir.c_str()],
    ]];
    if (!game_root.empty()) {
      [args addObject:@"--game-root"];
      [args addObject:[NSString stringWithUTF8String:game_root.c_str()]];
    }
    task.arguments = args;
    task.standardOutput = pipe;
    task.standardError = pipe;

    NSFileHandle* reader = [pipe fileHandleForReading];
    reader.readabilityHandler = ^(NSFileHandle* handle) {
      NSData* data = [handle availableData];
      if (!data || data.length == 0) {
        handle.readabilityHandler = nil;
        return;
      }
      std::lock_guard<std::mutex> lock(state->mutex);
      state->ConsumeChunkLocked(static_cast<const char*>(data.bytes), data.length);
    };

    task.terminationHandler = ^(NSTask* finished_task) {
      reader.readabilityHandler = nil;
      NSData* remaining = [reader readDataToEndOfFile];
      std::lock_guard<std::mutex> lock(state->mutex);
      if (remaining && remaining.length > 0) {
        state->ConsumeChunkLocked(static_cast<const char*>(remaining.bytes), remaining.length);
      }
      state->progress.running = false;
      state->progress.finished = true;
      const bool ok = !state->cancelled && finished_task.terminationStatus == 0;
      state->progress.ok = ok;
      if (state->cancelled) {
        state->progress.message = "HD texture generation cancelled.";
      } else if (!ok) {
        state->progress.message = state->last_line.empty()
                                      ? "HD texture generation failed."
                                      : ("Failed: " + state->last_line);
      } else if (state->progress.message.empty()) {
        state->progress.message = "HD texture pack ready.";
      }
    };

    NSError* launch_err = nil;
    if (![task launchAndReturnError:&launch_err]) {
      reader.readabilityHandler = nil;
      std::lock_guard<std::mutex> lock(state->mutex);
      state->progress.running = false;
      state->progress.finished = true;
      state->progress.ok = false;
      error = launch_err ? std::string([[launch_err localizedDescription] UTF8String])
                         : "Failed to launch HD texture generator.";
      state->progress.message = error;
      return false;
    }

    impl_->task = task;
    impl_->pipe = pipe;
    return true;
  }
}

void HdPackGenerator::Cancel() {
  @autoreleasepool {
    if (!impl_) return;
    {
      std::lock_guard<std::mutex> lock(impl_->state->mutex);
      impl_->state->cancelled = true;
    }
    if (impl_->task && [impl_->task isRunning]) {
      [impl_->task terminate];
    }
    if (impl_->pipe) {
      [impl_->pipe fileHandleForReading].readabilityHandler = nil;
    }
    impl_->task = nil;
    impl_->pipe = nil;
  }
}

HdGenProgress HdPackGenerator::Poll() {
  std::lock_guard<std::mutex> lock(impl_->state->mutex);
  return impl_->state->progress;
}

void SaveMetalHudPreference(bool enable) {
  const char* home = std::getenv("HOME");
  if (!home) return;
  auto config_path = std::filesystem::path(home) / "Library/Application Support/cosmicR/config.toml";
  try {
    std::string content;
    if (std::filesystem::exists(config_path)) {
      std::ifstream in(config_path);
      std::stringstream ss;
      ss << in.rdbuf();
      content = ss.str();
    }
    size_t pos = content.find("metal_hud");
    if (pos != std::string::npos) {
      size_t end = content.find('\n', pos);
      content.replace(pos, end - pos, std::string("metal_hud = ") + (enable ? "true" : "false"));
    } else {
      size_t vid = content.find("[video]");
      if (vid != std::string::npos) {
        content.insert(vid + 7, std::string("\nmetal_hud = ") + (enable ? "true" : "false"));
      } else {
        content += std::string("\n[video]\nmetal_hud = ") + (enable ? "true" : "false") + "\n";
      }
    }
    std::ofstream out(config_path);
    out << content;
  } catch (...) {}
}

void RestartApplication() {
  RelaunchWithMetalHud(false, false);
}

void RelaunchWithMetalHud(bool enable_metal_hud, bool skip_launcher) {
  @autoreleasepool {
    NSString* exePath = [[NSBundle mainBundle] executablePath];
    if (!exePath) {
      char path[1024];
      uint32_t size = sizeof(path);
      if (_NSGetExecutablePath(path, &size) == 0) {
        exePath = [NSString stringWithUTF8String:path];
      }
    }
    if (!exePath) return;

    if (enable_metal_hud) {
      setenv("MTL_HUD_ENABLED", "1", 1);
    } else {
      setenv("MTL_HUD_ENABLED", "0", 1);
    }
    setenv("COSMICR_HUD_CONTROL", "active", 1);

    NSMutableArray* args = [NSMutableArray arrayWithObject:exePath];
    NSArray* currentArgs = [[NSProcessInfo processInfo] arguments];
    for (NSUInteger i = 1; i < [currentArgs count]; ++i) {
      NSString* arg = [currentArgs objectAtIndex:i];
      if (![arg hasPrefix:@"--cosmic_launcher="] &&
          ![arg hasPrefix:@"--cosmic.launcher="] &&
          ![arg hasPrefix:@"--native_x_renderer="] &&
          ![arg hasPrefix:@"--nxr.enabled="]) {
        [args addObject:arg];
      }
    }
    if (skip_launcher) {
      [args addObject:@"--cosmic.launcher=false"];
    }

    std::vector<char*> c_argv;
    for (NSString* str in args) {
      c_argv.push_back(const_cast<char*>([str UTF8String]));
    }
    c_argv.push_back(nullptr);

    execv([exePath fileSystemRepresentation], c_argv.data());

    // Fallback if execv fails:
    NSTask* task = [[NSTask alloc] init];
    task.executableURL = [NSURL fileURLWithPath:exePath];
    task.arguments = [args subarrayWithRange:NSMakeRange(1, [args count] - 1)];
    [task launch];
    exit(0);
  }
}

void* ContentViewFromNativeWindow(void* ns_window) {
  if (!ns_window) return nullptr;
  @autoreleasepool {
    NSWindow* win = (__bridge NSWindow*)ns_window;
    NSView* view = [win contentView];
    return (__bridge void*)view;
  }
}

void GetWindowSizes(void* ns_window, uint32_t& phys_w, uint32_t& phys_h,
                    uint32_t& log_w, uint32_t& log_h) {
  phys_w = phys_h = log_w = log_h = 0;
  if (!ns_window) return;
  @autoreleasepool {
    NSWindow* win = (__bridge NSWindow*)ns_window;
    NSView* view = [win contentView];
    if (!view) return;
    const NSRect bounds = [view bounds];
    const NSRect backing = [view convertRectToBacking:bounds];
    log_w = bounds.size.width > 0 ? static_cast<uint32_t>(bounds.size.width + 0.5) : 0;
    log_h = bounds.size.height > 0 ? static_cast<uint32_t>(bounds.size.height + 0.5) : 0;
    phys_w = backing.size.width > 0 ? static_cast<uint32_t>(backing.size.width + 0.5) : 0;
    phys_h = backing.size.height > 0 ? static_cast<uint32_t>(backing.size.height + 0.5) : 0;
  }
}

bool SetWindowLogicalSize(void* ns_window, uint32_t w, uint32_t h) {
  if (!ns_window || w == 0 || h == 0) return false;
  @autoreleasepool {
    NSWindow* win = (__bridge NSWindow*)ns_window;
    if (([win styleMask] & NSWindowStyleMaskFullScreen) != 0) {
      return true;
    }
    const NSPoint origin = [win frame].origin;
    [win setContentSize:NSMakeSize(static_cast<CGFloat>(w), static_cast<CGFloat>(h))];
    [win setFrameOrigin:origin];
    return true;
  }
}

void SetWindowTitle(void* ns_window, const char* title) {
  if (!ns_window || !title) return;
  @autoreleasepool {
    NSWindow* win = (__bridge NSWindow*)ns_window;
    [win setTitle:[NSString stringWithUTF8String:title]];
  }
}

void ShowHostWindow(void* ns_window, bool fullscreen) {
  if (!ns_window) return;
  @autoreleasepool {
    NSWindow* win = (__bridge NSWindow*)ns_window;
    [win makeKeyAndOrderFront:nil];
    [NSApp activateIgnoringOtherApps:YES];
    if (fullscreen && (([win styleMask] & NSWindowStyleMaskFullScreen) == 0)) {
      [win toggleFullScreen:nil];
    }
  }
}

}  // namespace cosmic::launcher
