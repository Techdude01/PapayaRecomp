#include "product_settings.h"
#include "settings_launch_overrides.h"
#include <rex/setting.h>
#include <rex/settings_registry.h>

#include <algorithm>
#include <fstream>
#include <iostream>
#include <map>
#include <stdexcept>
#include <fcntl.h>
#include <sys/file.h>
#include <unistd.h>

using namespace cosmic::settings;
namespace fs = std::filesystem;
// Test-only settings exercise the real SDK registry without loading NativeX/GPU.
namespace {
class SettingsTestOwner final : public rex::SettingOwner {
 public:
  SettingsTestOwner() : rex::SettingOwner("nxr") {}

  REX_SETTING(double, resolution_scale, 1.0, "test render scale");
  REX_SETTING(std::string, present_mode, "vsync", "test present mode");
  REX_SETTING(double, saved_launch_default_test, 60.0, "saved preference test");
  REX_SETTING(double, saved_launch_cli_test, 60.0, "explicit launch test");
};
}  // namespace
static void Check(bool ok, const char* message) {
  if (!ok) throw std::runtime_error(message);
}
static bool Has(const std::vector<Field>& fields, Field field) {
  return std::find(fields.begin(), fields.end(), field) != fields.end();
}
static void Write(const fs::path& p, const std::string& text) {
  std::ofstream out(p); out << text; Check(bool(out), "fixture write failed");
}
static std::string Read(const fs::path& p) {
  std::ifstream in(p); return {std::istreambuf_iterator<char>(in), {}};
}
struct Temporary {
  fs::path path;
  Temporary() {
    char name[] = "/tmp/cosmic-settings-XXXXXX";
    auto* result = mkdtemp(name); Check(result != nullptr, "temporary directory failed"); path = result;
  }
  ~Temporary() { std::error_code ignored; fs::remove_all(path, ignored); }
};

int main() {
  try {
    SettingsTestOwner test_owner;
    Check(REX_SETTINGS().Register(test_owner).has_value(), "failed to register test settings");
    REX_SETTINGS().AddAlias("native_x_renderer_resolution_scale", "nxr.resolution_scale");
    REX_SETTINGS().AddAlias("native_x_renderer_present_mode", "nxr.present_mode");

    Check(ApplySavedLaunchFlag("nxr.saved_launch_default_test", "120"), "saved preference rejected");
    Check(test_owner.saved_launch_default_test.Get() == 120, "saved preference must apply to default");
    Check(REX_SETTINGS().SetText(rex::SettingLayer::kCommandLine, "nxr.saved_launch_cli_test", "180").has_value(),
          "CLI setup failed");
    Check(ApplySavedLaunchFlag("nxr.saved_launch_cli_test", "120"), "locked preference should be harmless");
    Check(test_owner.saved_launch_cli_test.Get() == 180, "saved preferences must not overwrite CLI cap");
    Check(test_owner.saved_launch_cli_test.GetLayer() == rex::SettingLayer::kCommandLine,
          "CLI ownership must survive saved preference loading");
    Temporary temp;
    Values baseline;
    baseline.vsync = true;
    baseline.output_width = 2560; baseline.output_height = 1440;
    baseline.frame_rate_mode = FrameRateMode::Fps120;
    baseline.game_data_root = temp.path / "game with spaces and \"quotes\"";
    const auto config = temp.path / "preferences/config.toml";
    Store fresh(config, baseline);
    Check(fresh.Load().missing, "missing preferences must preserve baseline");
    Check(fresh.Read().desired == baseline && !fresh.Read().effective, "prelaunch intent presented as active");
    Check(!fresh.Read().dirty && fresh.Save().ok(), "initial atomic save failed");

    Values runtime = baseline;
    int live_calls = 0;
    Store running(config, baseline, {runtime, {}}, [&](bool, std::string&) { ++live_calls; return true; });
    Check(running.Load().ok(), "round-trip load failed");
    Check(running.Read().desired == baseline, "typed values/path did not round-trip");
    auto edit = baseline;
    edit.render_resolution = RenderResolution::Native1080;
    edit.antialiasing = Antialiasing::Off;
    edit.vsync = false;
    auto invalid = edit; invalid.output_width = 0;
    Check(!running.Apply(invalid).ok(), "invalid edit accepted");
    Check(live_calls == 0 && running.Read().desired == baseline, "validation was not atomic");
    Check(running.Apply(edit).ok() && live_calls == 1, "verified live adapter not used");
    auto snapshot = running.Read();
    Check(snapshot.dirty && snapshot.effective->vsync == false, "live outcome not reflected");
    Check(snapshot.effective->render_resolution == baseline.render_resolution, "restart setting applied live");
    Check(Has(snapshot.pending_restart, Field::RenderResolution) && Has(snapshot.pending_restart, Field::Antialiasing) &&
          !Has(snapshot.pending_restart, Field::Vsync), "pending/effective state confused");
    const auto old_text = Read(config);
    Check(running.Save().ok() && !running.Read().dirty, "save did not commit saved intent");
    Check(Read(config.string() + ".bak") == old_text, "last known good preferences not preserved");
    Store next_start(config, baseline);
    Check(next_start.Load().ok() && next_start.Read().desired == edit, "settings did not survive next start");

    Store default_restart(temp.path / "no-live.toml", baseline, {baseline, {}});
    auto vsync_edit = baseline; vsync_edit.vsync = false;
    Check(default_restart.Apply(vsync_edit).ok(), "next-start edit failed");
    Check(default_restart.Read().effective->vsync && Has(default_restart.Read().pending_restart, Field::Vsync),
          "VSync changed live without a verified adapter");

    Store rejects(temp.path / "reject.toml", baseline, {baseline, {}}, [](bool, std::string& error) {
      error = "simulated owning-thread rejection"; return false;
    });
    Check(!rejects.Apply(edit).ok() && rejects.Read().desired == baseline && *rejects.Read().effective == baseline,
          "failed live operation committed part of the edit");
    Store throws(temp.path / "throws.toml", baseline, {baseline, {}}, [](bool, std::string&) -> bool {
      throw std::runtime_error("simulated runtime exception");
    });
    Check(!throws.Apply(edit).ok() && !throws.Read().dirty, "runtime exception escaped or committed preferences");

    auto overridden = baseline;
    overridden.render_resolution = RenderResolution::Native1440;
    overridden.frame_rate_mode = FrameRateMode::Fps30;
    Store managed(config, baseline, {overridden, {Field::RenderResolution, Field::FrameRateMode, Field::MetalHud}});
    Check(managed.Load().ok(), "managed load failed");
    auto locked_edit = managed.Read().desired; locked_edit.frame_rate_mode = FrameRateMode::Fps60;
    Check(!managed.Apply(locked_edit).ok(), "managed override was editable");
    Check(!Has(managed.Read().pending_restart, Field::FrameRateMode), "locked runtime override marked pending");
    Check(managed.Save().ok(), "saving underlying preferences under override failed");
    Store saved_again(config, baseline); Check(saved_again.Load().ok(), "reload failed");
    Check(saved_again.Read().desired.frame_rate_mode == edit.frame_rate_mode &&
          saved_again.Read().desired.render_resolution == edit.render_resolution, "managed values leaked into preferences");
    const auto plan = managed.BuildLaunchPlan();
    for (const auto& item : plan.cvars)
      Check(item.name != "video_mode_refresh_rate" && item.name != "native_x_renderer_resolution_scale",
            "launch plan overwrote a locked field");
    Check(!plan.metal_hud, "locked environment preference leaked into launch plan");

    const auto safe_plan = next_start.BuildLaunchPlan();
    std::map<std::string, std::string> mapped;
    for (const auto& item : safe_plan.cvars) mapped[item.name] = item.value;
    Check(mapped.at("nxr.resolution_scale") == "1.5" && mapped.at("ui.window_width") == "2560" &&
          mapped.at("ui.video_mode_refresh_rate") == "120" && mapped.at("nxr.present_mode") == "mailbox",
          "product-to-cvar mappings confused render/output/cadence/presentation");
    Check(!mapped.contains("vsync") && !mapped.contains("resolution"), "ambiguous legacy mappings used");

    const auto bad_config = temp.path / "bad.toml";
    Write(bad_config, "schema_version=1\n[video]\nvsync=false\noutput_width='wrong'\n");
    Store bad(bad_config, baseline);
    Check(!bad.Load().ok() && bad.Read().desired == baseline, "wrong-type load partially committed");
    const auto bad_text = Read(bad_config);
    Check(!bad.Save().ok() && Read(bad_config) == bad_text, "invalid config was overwritten");
    Write(bad_config, "schema_version=2\n");
    Check(!bad.Load().ok() && !bad.Save().ok() && Read(bad_config) == "schema_version=2\n", "future schema was overwritten");
    Write(bad_config, "schema_version=1\n[video\n");
    Check(!bad.Load().ok() && bad.Read().desired == baseline, "malformed TOML escaped or mutated state");
    Write(bad_config, "schema_version=1\n[video]\nframe_rate_mode=144\n");
    Check(!bad.Load().ok(), "144 Hz silently treated as unlimited");
    Write(bad_config, "schema_version=1\n[video]\nframe_rate_mode=180\n");
    Check(bad.Load().ok() && bad.Read().desired.frame_rate_mode == FrameRateMode::Fps180, "180 Hz not loaded as Fps180");

    const auto unknown_config = temp.path / "unknown.toml";
    Write(unknown_config, "schema_version=1\nnative_x_renderer_attribution_dir='bad'\n[video]\ncapture=true\nvsync=false\n");
    Store unknown(unknown_config, baseline);
    const auto loaded_unknown = unknown.Load();
    Check(loaded_unknown.ok() && loaded_unknown.warnings.size() == 2, "unknown flags were not reported/ignored");
    Check(unknown.Save().ok() && Read(unknown_config).find("attribution") == std::string::npos &&
          Read(unknown_config).find("capture") == std::string::npos, "diagnostics were persisted as product settings");

    // Two stores must not silently overwrite each other's saved preferences.
    Store stale(config, baseline); Check(stale.Load().ok(), "stale fixture load failed");
    auto changed = managed.Read().desired; changed.fullscreen = !changed.fullscreen;
    Check(managed.Apply(changed).ok() && managed.Save().ok(), "concurrent fixture save failed");
    const auto newer = Read(config);
    Check(!stale.Save().ok() && Read(config) == newer, "external preference update lost");
    const auto lock_path = config.string() + ".lock";
    const int lock = open(lock_path.c_str(), O_RDWR);
    Check(lock >= 0 && flock(lock, LOCK_EX | LOCK_NB) == 0, "writer-lock fixture failed");
    Check(!managed.Save().ok() && Read(config) == newer, "simultaneous settings writer was not rejected");
    flock(lock, LOCK_UN); close(lock);

    const auto removed_path = temp.path / "removed.toml";
    Store removed(removed_path, baseline);
    Check(removed.Save().ok(), "removed-file fixture failed");
    fs::remove(removed_path);
    Check(!removed.Save().ok(), "external deletion silently overwritten");
    Check(removed.Load().missing && removed.Save().ok(), "explicit missing-file reload did not release stale revision");

    const auto victim = temp.path / "save.dat"; Write(victim, "guest-save-unchanged");
    const auto link = temp.path / "linked.toml"; fs::create_symlink(victim, link);
    Store symlink(link, baseline);
    Check(!symlink.Load().ok() && !symlink.Save().ok() && Read(victim) == "guest-save-unchanged",
          "configuration symlink modified another file");
    const auto blocked = temp.path / "blocked"; Write(blocked, "not-a-directory");
    Store io_failure(blocked / "config.toml", baseline);
    Check(!io_failure.Save().ok() && Read(blocked) == "not-a-directory", "I/O error was not contained");
    for (const auto& entry : fs::recursive_directory_iterator(temp.path))
      Check(entry.path().filename().string().find(".tmp-") == std::string::npos, "temporary file leaked");

    auto wrong_enum = baseline; wrong_enum.antialiasing = Antialiasing(99);
    Check(!Validate(wrong_enum).ok(), "invalid typed enum accepted");
    auto bad_aniso = baseline; bad_aniso.metal_anisotropy = 17;
    Check(!Validate(bad_aniso).ok(), "out-of-range anisotropy accepted");
    auto bad_aniso_neg = baseline; bad_aniso_neg.metal_anisotropy = -1;
    Check(!Validate(bad_aniso_neg).ok(), "negative anisotropy accepted");
    auto bad_cas = baseline; bad_cas.metal_cas_sharpness = 101;
    Check(!Validate(bad_cas).ok(), "out-of-range CAS sharpness accepted");
    auto bad_cas_neg = baseline; bad_cas_neg.metal_cas_sharpness = -1;
    Check(!Validate(bad_cas_neg).ok(), "negative CAS sharpness accepted");
    auto bad_msaa = baseline; bad_msaa.metal_msaa = MetalMsaa(3);
    Check(!Validate(bad_msaa).ok(), "invalid Metal MSAA accepted");
    auto bad_sens_low = baseline; bad_sens_low.mouse_sensitivity = 9;
    Check(!Validate(bad_sens_low).ok(), "too-low mouse sensitivity accepted");
    auto bad_sens_high = baseline; bad_sens_high.mouse_sensitivity = 301;
    Check(!Validate(bad_sens_high).ok(), "too-high mouse sensitivity accepted");
    auto relative = baseline; relative.game_data_root = "relative/game";
    Check(!Validate(relative).ok(), "cwd-dependent game root accepted");
    Check(Definitions().size() == 26, "product allowlist changed unexpectedly");
    Check(baseline.metal_half_res_lights == true, "lighting quality should default to balanced (half_res_lights=true)");
    Check(baseline.hd_extra_textures == true, "extra HD textures should default to enabled");
    Check(baseline.keyboard_mouse == false && baseline.mouse_camera == true && baseline.mouse_sensitivity == 100,
          "KBM defaults mismatch");
    auto metal_mode = baseline; metal_mode.graphics_backend = GraphicsBackend::Metal;
    metal_mode.render_resolution = RenderResolution::Native4K;
    metal_mode.metal_fx = true;
    metal_mode.metal_anisotropy = 8;
    metal_mode.metal_cas_sharpness = 35;
    metal_mode.metal_msaa = MetalMsaa::Msaa4x;
    metal_mode.metal_fxaa = true;
    metal_mode.metal_half_res_lights = false;
    metal_mode.hd_textures = true;
    metal_mode.hd_extra_textures = false;
    metal_mode.keyboard_mouse = true;
    metal_mode.mouse_camera = true;
    metal_mode.mouse_sensitivity = 150;
    Store metal_store(temp.path / "metal.toml", baseline);
    Check(metal_store.Apply(metal_mode).ok() && metal_store.Save().ok(), "metal backend was not supported");
    Store metal_reload(temp.path / "metal.toml", baseline);
    Check(metal_reload.Load().ok() && metal_reload.Read().desired.graphics_backend == GraphicsBackend::Metal &&
          metal_reload.Read().desired.render_resolution == RenderResolution::Native4K &&
          metal_reload.Read().desired.metal_fx == true &&
          metal_reload.Read().desired.metal_anisotropy == 8 &&
          metal_reload.Read().desired.metal_cas_sharpness == 35 &&
          metal_reload.Read().desired.metal_msaa == MetalMsaa::Msaa4x &&
          metal_reload.Read().desired.metal_fxaa == true &&
          metal_reload.Read().desired.metal_half_res_lights == false &&
          metal_reload.Read().desired.metal_standalone == true &&
          metal_reload.Read().desired.hd_textures == true &&
          metal_reload.Read().desired.hd_extra_textures == false &&
          metal_reload.Read().desired.keyboard_mouse == true &&
          metal_reload.Read().desired.mouse_camera == true &&
          metal_reload.Read().desired.mouse_sensitivity == 150,
          "metal backend / 4K / MetalFX / anisotropy / CAS / AA / lighting quality / KBM was lost on reload");
    const auto metal_plan = metal_reload.BuildLaunchPlan();
    std::map<std::string, std::string> metal_map;
    for (const auto& item : metal_plan.cvars) metal_map[item.name] = item.value;
    Check(metal_map.at("cosmic.backend") == "metal" && metal_map.at("cosmic.metal_guest") == "true" &&
          metal_map.at("nxr.resolution_scale") == "3" && metal_map.at("native_metal.metalfx") == "true" &&
          metal_map.at("native_metal.anisotropy") == "8" &&
          metal_map.at("native_metal.cas_sharpness") == "35" &&
          metal_map.at("native_metal.msaa") == "4" &&
          metal_map.at("native_metal.fxaa") == "true" &&
          metal_map.at("native_metal.half_res_lights") == "false" &&
          metal_map.at("native_metal.standalone") == "true" &&
          metal_map.at("native_metal.texture_extra_pack_dir").empty() &&
          metal_map.at("hid.mnk_mode") == "true" &&
          metal_map.at("hid.mnk_mouse") == "true" &&
          metal_map.at("hid.mnk_sensitivity") == "1.50",
          "metal launch plan did not configure native Metal + KBM cvars");

    // Verify separated extra HD texture directory resolves when enabled and exists.
    {
      const fs::path fake_home = temp.path / "home";
      const fs::path base_dir = fake_home / "Library/Application Support/cosmicR/textures";
      const fs::path extra_dir = fake_home / "Library/Application Support/cosmicR/textures-extra";
      fs::create_directories(base_dir);
      fs::create_directories(extra_dir);
      const char* old_home = std::getenv("HOME");
      const std::optional<std::string> saved_home = old_home ? std::optional<std::string>(old_home) : std::nullopt;
      setenv("HOME", fake_home.c_str(), 1);
      auto extra_on = metal_mode;
      extra_on.hd_textures = true;
      extra_on.hd_extra_textures = true;
      Store extra_store(temp.path / "extra-on.toml", baseline);
      Check(extra_store.Apply(extra_on).ok(), "extra HD apply failed");
      const auto extra_plan = extra_store.BuildLaunchPlan();
      std::map<std::string, std::string> extra_map;
      for (const auto& item : extra_plan.cvars) extra_map[item.name] = item.value;
      Check(extra_map.at("native_metal.texture_pack_dir") == base_dir.string(), "base HD dir mismatch");
      Check(extra_map.at("native_metal.texture_extra_pack_dir") == extra_dir.string(), "separated extra HD dir mismatch");
      if (saved_home) setenv("HOME", saved_home->c_str(), 1); else unsetenv("HOME");
    }
    auto automatic = baseline; automatic.render_resolution = RenderResolution::Automatic;
    Store automatic_store(temp.path / "automatic.toml", baseline);
    Check(automatic_store.Apply(automatic).ok() && automatic_store.Save().ok(), "automatic scale was not supported");
    Store automatic_reload(temp.path / "automatic.toml", baseline);
    Check(automatic_reload.Load().ok() && automatic_reload.Read().desired.render_resolution == RenderResolution::Automatic,
          "automatic scale was lost on reload");
    Check(automatic_reload.BuildLaunchPlan().cvars.front().value == "0", "automatic scale was coerced to 720p");
    Check(!Has(ExplicitLaunchLocks(), Field::RenderResolution), "SDK defaults treated as explicit overrides");
    const char* original_hud = std::getenv("MTL_HUD_ENABLED");
    const std::optional<std::string> saved_hud = original_hud ? std::optional<std::string>(original_hud) : std::nullopt;
    const char* original_owner = std::getenv("COSMICR_HUD_CONTROL");
    const std::optional<std::string> saved_owner = original_owner ? std::optional<std::string>(original_owner) : std::nullopt;
    setenv("MTL_HUD_ENABLED","1",1); unsetenv("COSMICR_HUD_CONTROL");
    Check(Has(ExplicitLaunchLocks(),Field::MetalHud), "explicit HUD override was editable");
    setenv("COSMICR_HUD_CONTROL","launcher",1);
    Check(!Has(ExplicitLaunchLocks(),Field::MetalHud), "launcher HUD capability locked visibility preference");
    if (saved_hud) setenv("MTL_HUD_ENABLED",saved_hud->c_str(),1); else unsetenv("MTL_HUD_ENABLED");
    if (saved_owner) setenv("COSMICR_HUD_CONTROL",saved_owner->c_str(),1); else unsetenv("COSMICR_HUD_CONTROL");
    Check(REX_SETTINGS().SetText(rex::SettingLayer::kCommandLine, "native_x_renderer_resolution_scale", "2").has_value(),
          "real CLI source fixture rejected");
    Check(REX_SETTINGS().SetText(rex::SettingLayer::kCommandLine, "native_x_renderer_present_mode", "mailbox").has_value(),
          "real present source fixture rejected");
    const auto locks = ExplicitLaunchLocks();
    Check(Has(locks, Field::RenderResolution) && Has(locks, Field::Vsync), "SDK source priority not reflected in product locks");
    Store sdk_managed(temp.path / "sdk-managed.toml", baseline, {{}, locks});
    auto sdk_edit = baseline; sdk_edit.vsync = false;
    Check(!sdk_managed.Apply(sdk_edit).ok(), "real SDK override was editable");
    std::cout << "Settings contracts passed: persistence, atomic rejection, pending/live state, override locks,\n"
                 "cvar mappings, backups, malformed/future files, external edits and save isolation.\n";
  } catch (const std::exception& error) {
    std::cerr << error.what() << '\n';
    return 1;
  }
}
