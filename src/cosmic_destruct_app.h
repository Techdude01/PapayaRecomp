// cosmic_destruct - ReXGlue Recompiled Project
//
// Customize your app by overriding virtual hooks from rex::app::TitleApp.

#pragma once

#include <rex/app/title_app.h>
#include <rex/gpu/graphics_system.h>
#include <rex/guest.h>
#include <rex/kernel/title_paths.h>
#include <rex/kernel/title_runtime.h>
#include <rex/logging/log_category.h>
#include <rex/path_settings.h>
#include <rex/platform/file.h>
#include <rex/setting.h>
#include <rex/settings_registry.h>
#include <rex/ui/ui_event.h>
#include <rex/ui/ui_system.h>

#include <algorithm>
#include <array>
#include <atomic>
#include <chrono>
#include <condition_variable>
#include <cstdlib>
#include <cstring>
#include <filesystem>
#include <fstream>
#include <memory>
#include <mutex>
#include <optional>
#include <string>
#include <string_view>
#include <thread>
#include <vector>

#include <nlohmann/json.hpp>

#include "external_executor.h"
#include "game_data_paths.h"
#include "launcher_host.h"
#include "launcher_platform.h"
#include "native_metal_backend.h"
#include "native_metal_census.h"
#include "native_metal_color_ops.h"
#include "native_metal_guest.h"
#include "native_metal_present.h"
#include "native_metal_scale.h"
#include "native_metal_settings.h"
#include "native_metal_fence.h"
#include "native_metal_timing.h"
#include "papaya_game.h"
#include "save_history.h"
#include "settings_launch_overrides.h"

namespace cosmic::metal {
void RunMetalShaderWarmup(void* device, const std::filesystem::path& game_root,
                          const std::vector<uint32_t>& scales);
bool RunMetalShaderPrecache(const std::filesystem::path& game_root,
                            const std::vector<uint32_t>& scales);
void FlushMetalWarmupWrites();
void WarmupPsoBinaryArchive(void* device_ptr);
}  // namespace cosmic::metal

namespace cosmic {

class CosmicSettings final : public rex::SettingOwner {
 public:
  CosmicSettings() : rex::SettingOwner("cosmic") {}

  // --- [Game Behavior] (modifies guest simulation / CPU logic) ---
  REX_SETTING(bool, high_fps_fixes, true,
              "[Game] Enable high-FPS (>60 Hz) Havok physics and camera timing fixes");
  REX_SETTING(double, draw_distance_scale, 1.0,
              "[Game] CPU frustum far-plane draw distance multiplier (1.0=stock Xbox 360, up to 10.0)");

  // --- [App-Override: Visual] (changes app/renderer output on top of the game) ---
  REX_SETTING(rex::u32, metal_metalfx_base_scale, 0,
              "[App-Override] Internal render scale (1=720p, 15=1080p, 2=1440p) when MetalFX is enabled at 4K; "
              "0 = auto (1080p at 4K, 720p otherwise)");

  // --- [App / Host] (launcher, backend selection, lifecycle) ---
  REX_SETTING(bool, launcher, true,
              "[App] Open the pre-launch settings screen before starting the game");
  REX_SETTING(std::string, initial_game_data_root, "",
              "[App] Developer launcher folder hint; does not lock the user's Game Files selector");
  REX_SETTING(std::string, backend, "vulkan",
              "[App] Native renderer backend: metal or vulkan",
              rex::Allowed("vulkan", "metal"));
  REX_SETTING(bool, d3d9_oracle, false,
              "[Diagnostic] Compare Cosmic Destruction direct draw predictions with captured XDK state");
  REX_SETTING(bool, direct_d3d9, false,
              "[App] Direct D3D9 draw and setter bypass for Cosmic Destruction standalone Native Metal");
  REX_SETTING(bool, metal_guest, false,
              "[App] Native guest Metal executor; fails on unsupported contracts");
  REX_SETTING(bool, save_auto_history, true,
              "[App] Automatically archive checkpoint saves to <user_root>/save-history");

  // --- [App / Perf Plumbing] (Metal submission/resolve optimizations; visually neutral) ---
  REX_SETTING(std::string, metal_perf_profile, "full",
              "[Perf] Native Metal optimization preset block: full (all accepted wins), safe (core fast "
              "path only), or off (reference)");
  REX_SETTING(bool, metal_fast_path, true,
              "[Perf] Fast real-time playback: bypass CPU readbacks, per-draw target blits, and routine "
              "file writes");
  REX_SETTING(bool, metal_defer_color_resolve, true,
              "[Perf] Defer fast-mode GPU color resolve completion wait until submission boundaries");
  REX_SETTING(bool, metal_defer_full_clears, true,
              "[Perf] Defer proven full-attachment clears into subsequent draw render passes");
  REX_SETTING(bool, metal_direct_single_color_resolve, true,
              "[Perf] Copy single-sample RGBA8 directly into retained resolve textures");
  REX_SETTING(bool, metal_dedup_residency, true,
              "[Perf] Deduplicate useResource declarations within encoder lifetime");

  // --- [Diagnostic / Probe / Test] (telemetry, evidence dumps, startup fault injection) ---
  REX_SETTING(bool, metal_gpu_census, false,
              "[Diag] Enable fine-grained Metal GPU census and submission telemetry");
  REX_SETTING(std::string, metal_guest_dir, "",
              "[Diag] Run-owned authentic Metal evidence directory");
  REX_SETTING(bool, metal_guest_retain_all, false,
              "[Diag] Keep every bulky per-command Metal dump (multi-GB); default keeps first 4 per kind, "
              "captured Presents and the failure");
  REX_SETTING(bool, metal_lifecycle_probe, false,
              "[Diag] Synthetic native Metal lifecycle only; no guest execution");
  REX_SETTING(std::string, metal_probe_dir, "",
              "[Diag] Metal probe artifact directory");
  REX_SETTING(rex::u32, metal_probe_frames, 24,
              "[Diag] Hidden probe frames; zero means unlimited visible operation");
  REX_SETTING(bool, metal_probe_device_failure, false,
              "[Diag] Inject Metal device initialization failure");
  REX_SETTING(bool, test_draw_observer, false,
              "[Diag] Test draw observer seam on startup");
  REX_SETTING(bool, test_native_handoff_failure, false,
              "[Diag] Test native presenter handoff and Xenos restoration on startup");
  REX_SETTING(bool, test_ben10_d3d_hooks, false,
              "[Diag] Enable Ben 10 D3D entry point hooks and telemetry validation");
  REX_SETTING(std::string, capture_frame_path, "",
              "[Diag] Write lossless PPM of the presented Metal frame at capture_frame_index");
  REX_SETTING(rex::u32, capture_frame_index, 0,
              "[Diag] 1-based Metal present index to capture (0 = disabled)");
  REX_SETTING(bool, capture_frame_exit, false,
              "[Diag] Request clean shutdown after capture_frame_path is written");
  REX_SETTING(bool, precache_shaders, false,
              "[App] Pre-compile Metal shaders & PSO binary archive from game shaders and exit");
};

}  // namespace cosmic

class CosmicDestructApp : public rex::app::TitleApp {
 public:
  CosmicDestructApp(const papaya::GameDescriptor& game, const rex::ppc::PPCImage& image_config)
      : rex::app::TitleApp(game.id, image_config), game_(game) {}
  ~CosmicDestructApp() override {
    auto& gate = GetExternalExecutorGate();
    gate.shutting_down.store(true, std::memory_order_release);
    {
      std::lock_guard<std::mutex> lock(gate.mutex);
      gate.executor = nullptr;
    }
    save_history_watcher_.Stop();
    StopStandaloneMetalVsync();
    StopMetalProducer();
    FinishShaderWarmup();
    REX_SETTINGS().Unregister(cosmic_settings_);
  }

  rex::AppSysRequirements GetRequirements() const override {
    auto needs = rex::app::TitleApp::GetRequirements();
    // Settings have settled here, before the SDK chooses input plugins.
    // The trace drives user 0, then the built-in idle pad supplies neutral
    // input during the measurement tail. Recording and manual play stay live.
    auto& settings = REX_SETTINGS();
    if (auto replay = settings.Find("hid.input_replay_path");
        replay && *replay && !(*replay)->GetText().empty()) {
      needs.input = false;  // Keep rexhid, but require no physical driver.
      for (const auto* key : {"hid.drivers", "hid.mnk_mode", "hid.mnk_mouse", "hid.mnk_passthrough"}) {
        const std::string_view value = std::string_view(key) == "hid.drivers" ? "" : "false";
        if (!settings.SetText(rex::SettingLayer::kRuntime, key, value)) {
          REXLOG_ERROR("Cannot disable {} for input replay", key);
          std::abort();
        }
      }
      REXLOG_INFO("[REPLAY] Physical controllers and keyboard/mouse disabled");
    }
    if (cosmic::metal::GetNativeMetalSettings().standalone.Get()) {
      needs.graphics_family = rex::GraphicsFamily::kNone;
    }
    return needs;
  }

  bool IsWaitingForLauncher() const { return waiting_for_launcher_; }
  bool IsMetalLifecycleProbe() const { return metal_selected_; }

  void ReleaseTitleHandles() {
    GetExternalExecutorGate().shutting_down.store(true, std::memory_order_release);
    // Stop and release the standalone Metal VSync host-thread ScopeGuard before
    // TitleContext::~TitleContext() waits for live_handles_ == 0.
    StopStandaloneMetalVsync();
    if (game_.hooks.print_high_fps_fixes_summary) {
      game_.hooks.print_high_fps_fixes_summary();
    }
    if (cosmic_settings_.direct_d3d9.Get() && game_.hooks.print_nativex_hook_telemetry) {
      game_.hooks.print_nativex_hook_telemetry();
    }
    FinishShaderWarmup();
    metal_memory_watch_.Reset();
    metal_write_listener_.reset();
    metal_guest_.SetCpuWriteWatch({});
  }

  std::filesystem::path GuestEvidenceDir() const {
    const auto dir_str = cosmic_settings_.metal_guest_dir.Get();
    if (!dir_str.empty()) return std::filesystem::path(dir_str);
    static const std::filesystem::path kDefaultDir = [] {
      auto p = std::filesystem::temp_directory_path() / "cosmicR-metal";
      std::error_code ec;
      std::filesystem::create_directories(p, ec);
      return p;
    }();
    return kDefaultDir;
  }

 protected:
  [[nodiscard]] rex::Result<void> OnConfigure(rex::SettingsRegistry& settings) override {
    REX_TRY_VOID(settings.Register(cosmic_settings_));
    cosmic::metal::RegisterNativeMetalSettings(settings);
    native_x_renderer::RegisterSettings(settings);

    // Legacy v0.10.0 flat CLI/config aliases so existing profiles and scripts keep working.
    static constexpr std::pair<const char*, const char*> kLegacyAliases[] = {
        {"cosmic_launcher", "cosmic.launcher"},
        {"cosmic_initial_game_data_root", "cosmic.initial_game_data_root"},
        {"test_draw_observer", "cosmic.test_draw_observer"},
        {"test_native_handoff_failure", "cosmic.test_native_handoff_failure"},
        {"test_ben10_d3d_hooks", "cosmic.test_ben10_d3d_hooks"},
        {"native_x_renderer_backend", "cosmic.backend"},
        {"native_metal_lifecycle_probe", "cosmic.metal_lifecycle_probe"},
        {"native_metal_probe_dir", "cosmic.metal_probe_dir"},
        {"native_metal_probe_frames", "cosmic.metal_probe_frames"},
        {"native_metal_probe_device_failure", "cosmic.metal_probe_device_failure"},
        {"native_metal_guest", "cosmic.metal_guest"},
        {"native_metal_guest_dir", "cosmic.metal_guest_dir"},
        {"native_metal_guest_retain_all", "cosmic.metal_guest_retain_all"},
        {"native_metal_fast_path", "cosmic.metal_fast_path"},
        {"native_metal_defer_color_resolve", "cosmic.metal_defer_color_resolve"},
        {"native_metal_gpu_census", "cosmic.metal_gpu_census"},
        {"native_metal_defer_full_clears", "cosmic.metal_defer_full_clears"},
        {"native_metal_direct_single_color_resolve", "cosmic.metal_direct_single_color_resolve"},
        {"native_metal_dedup_residency", "cosmic.metal_dedup_residency"},
        {"native_metal_perf_profile", "cosmic.metal_perf_profile"},
        {"native_metal_metalfx_base_scale", "cosmic.metal_metalfx_base_scale"},
        {"cosmic_high_fps_fixes", "cosmic.high_fps_fixes"},
        {"hidden_window", "ui.sdl.hidden_window"},
        {"input_record_path", "hid.input_record_path"},
        {"input_replay_path", "hid.input_replay_path"},
        {"input_replay_clock", "hid.input_replay_clock"},
        // Legacy v0.10.0 no-op swallow aliases (still passed by tools/run-game, launch-app, package-app).
        {"gpu_plugin", ""},
        {"show_fps", ""},
        {"vulkan_driver", ""},
        {"vulkan_kosmickrisp_icd", ""},
        {"vulkan_elide_intermediate_depth_transfers", ""},
        {"gpu_lazy_register_debug", ""},
    };
    for (const auto& [old_name, new_name] : kLegacyAliases) {
      settings.AddAlias(old_name, new_name);
    }

    // Default user_root to ~/.local/share/<save_dir_name> (cosmic_destruct matches v0.10.0 save location)
    // and log_root beside the executable unless overridden by config/env/CLI.
    const auto exe_dir = rex::platform::GetExecutableFolder();
    const char* home_dir = std::getenv("HOME");
    const auto userdata = (home_dir && *home_dir)
                              ? (std::filesystem::path(home_dir) / ".local/share" / game_.save_dir_name)
                              : (exe_dir / "userdata");
    (void)settings.SetText(rex::SettingLayer::kTitle, "app.user_root", userdata.string());
    (void)settings.SetText(rex::SettingLayer::kTitle, "app.log_root", (exe_dir / "logs").string());
    // Keep guest Xbox 360 VdQueryVideoMode at 1280x720 even when --window_width/--window_height are set.
    (void)settings.SetText(rex::SettingLayer::kTitle, "ui.video_mode_width", "1280");
    (void)settings.SetText(rex::SettingLayer::kTitle, "ui.video_mode_height", "720");
    // Keep the SDL host window hidden at creation so opening cosmicR.app with the launcher
    // never flashes a black/fullscreen game window before the launcher panel appears.
    (void)settings.SetText(rex::SettingLayer::kTitle, "ui.sdl.start_hidden", "true");

    // Seed action-game-friendly Keyboard & Mouse defaults at title layer so user config/CLI win.
    static constexpr std::pair<const char*, const char*> kDefaultKbmBinds[] = {
        {"hid.keybind_a", "Space"},
        {"hid.keybind_b", "F,Backspace"},
        {"hid.keybind_x", "LMB"},
        {"hid.keybind_y", "RMB"},
        {"hid.keybind_left_shoulder", "Q"},
        {"hid.keybind_right_shoulder", "E"},
        {"hid.keybind_left_trigger", "R"},
        {"hid.keybind_right_trigger", "C,Mouse4"},
        {"hid.keybind_lstick_press", "G"},
        {"hid.keybind_rstick_press", "MMB,T"},
        {"hid.keybind_back", "Tab"},
        {"hid.keybind_start", "Escape,Return"},
        {"hid.keybind_dpad_up", "1"},
        {"hid.keybind_dpad_down", "2"},
        {"hid.keybind_dpad_left", "3"},
        {"hid.keybind_dpad_right", "4"},
    };
    for (const auto& [key, val] : kDefaultKbmBinds) {
      (void)settings.SetText(rex::SettingLayer::kTitle, key, val);
    }

    // Pre-seed kRestart settings (refresh rate, standalone gpu.driver, vsync) from saved user
    // preferences at kTitle layer so CLI/env overrides still win, and saved values take effect on first launch.
    bool saved_vulkan = false;
    bool saved_metal_standalone = true;
    if (const char* home = std::getenv("HOME")) {
      const auto config_path =
          std::filesystem::path(home) / "Library/Application Support/cosmicR/config.toml";
      if (std::filesystem::exists(config_path)) {
        try {
          std::ifstream in(config_path);
          std::string line;
          while (std::getline(in, line)) {
            if (line.find("frame_rate_mode") != std::string::npos) {
              if (line.find("240") != std::string::npos) {
                (void)settings.SetText(rex::SettingLayer::kTitle, "ui.video_mode_refresh_rate", "240.0");
              } else if (line.find("180") != std::string::npos) {
                (void)settings.SetText(rex::SettingLayer::kTitle, "ui.video_mode_refresh_rate", "180.0");
              } else if (line.find("120") != std::string::npos) {
                (void)settings.SetText(rex::SettingLayer::kTitle, "ui.video_mode_refresh_rate", "120.0");
              } else if (line.find("60") != std::string::npos) {
                (void)settings.SetText(rex::SettingLayer::kTitle, "ui.video_mode_refresh_rate", "60.0");
              } else if (line.find("30") != std::string::npos) {
                (void)settings.SetText(rex::SettingLayer::kTitle, "ui.video_mode_refresh_rate", "30.0");
              } else if (line.find("= 0") != std::string::npos || line.find("=0") != std::string::npos) {
                (void)settings.SetText(rex::SettingLayer::kTitle, "ui.video_mode_refresh_rate", "240.0");
                (void)settings.SetText(rex::SettingLayer::kTitle, "gpu.vsync", "false");
              }
            } else if (line.find("graphics_backend") != std::string::npos) {
              if (line.find("diligent") != std::string::npos || line.find("vulkan") != std::string::npos) {
                saved_vulkan = true;
              }
            } else if (line.find("metal_standalone") != std::string::npos) {
              saved_metal_standalone = (line.find("false") == std::string::npos);
            } else if (line.find("vsync") != std::string::npos &&
                       line.find("gpu") == std::string::npos) {
              if (line.find("false") != std::string::npos) {
                (void)settings.SetText(rex::SettingLayer::kTitle, "gpu.vsync", "false");
              } else if (line.find("true") != std::string::npos) {
                (void)settings.SetText(rex::SettingLayer::kTitle, "gpu.vsync", "true");
              }
            }
          }
        } catch (...) {
        }
      }
    }
    if (saved_metal_standalone && !saved_vulkan) {
      bool opted_out_by_caller = false;
      if (auto drv = settings.Find("gpu.driver");
          drv && (*drv)->GetLayer() >= rex::SettingLayer::kEnvironment &&
          (*drv)->GetText() != "none") {
        opted_out_by_caller = true;
      }
      if (auto sa = settings.Find("native_metal.standalone");
          sa && (*sa)->GetLayer() >= rex::SettingLayer::kEnvironment &&
          ((*sa)->GetText() == "false" || (*sa)->GetText() == "0")) {
        opted_out_by_caller = true;
      }
      if (auto bk = settings.Find("cosmic.backend");
          bk && (*bk)->GetLayer() >= rex::SettingLayer::kEnvironment &&
          (*bk)->GetText() == "vulkan") {
        opted_out_by_caller = true;
      }
      if (!opted_out_by_caller) {
        (void)settings.SetText(rex::SettingLayer::kTitle, "gpu.driver", "none");
        (void)settings.SetText(rex::SettingLayer::kTitle, "native_metal.standalone", "true");
      }
    }
    return rex::Ok();
  }

  [[nodiscard]] rex::Result<void> OnInit() override {
    ui_event_guard_ = GetUI().AddEventListener(ui_listener_);

    const auto backend = cosmic_settings_.backend.Get();
    const bool probe = cosmic_settings_.metal_lifecycle_probe.Get();
    metal_guest_selected_ = cosmic_settings_.metal_guest.Get();
    metal_selected_ = (backend == "metal" && probe);
    const bool launcher_enabled = game_.supports_launcher && cosmic_settings_.launcher.Get();
    const bool nxr_enabled = ReadBoolSetting("nxr.enabled", false);

    if (backend != "vulkan" && backend != "metal") {
      return MetalFailureResult("Unknown native renderer backend: " + backend);
    }
    if (!launcher_enabled) {
      if (backend == "metal" && !probe && !metal_guest_selected_) {
        return MetalFailureResult("Metal requires explicit lifecycle OR authentic guest opt-in");
      }
      if (metal_guest_selected_ && (backend != "metal" || probe || !nxr_enabled)) {
        return MetalFailureResult(
            "Authentic Metal requires backend=metal, native_x_renderer=true, no synthetic probe");
      }
    }
    if (probe && (!metal_selected_ || launcher_enabled)) {
      return MetalFailureResult(
          "Metal lifecycle probe requires backend=metal and cosmic_launcher=false");
    }

    if (metal_selected_) {
      metal_directory_ = cosmic_settings_.metal_probe_dir.Get();
      metal_frame_limit_ = cosmic_settings_.metal_probe_frames.Get();
      if (metal_directory_.empty()) {
        return MetalFailureResult("Metal lifecycle probe requires an artifact directory");
      }
      const bool hidden = HiddenWindowEnabled();
      if (hidden && (metal_frame_limit_ < 24 || metal_frame_limit_ > 240)) {
        return MetalFailureResult("Hidden Metal probe requires 24..240 frames");
      }
      if (!hidden && metal_frame_limit_) {
        return MetalFailureResult(
            "Visible Metal probe must be unlimited (native_metal_probe_frames=0)");
      }
      return StartMetalLifecycleProbe();
    }

    if (launcher_enabled) {
      launcher_ = std::make_unique<cosmic::launcher::Host>();
      std::string error;
      if (!launcher_->Configure(rex::platform::GetExecutableFolder(), error)) {
        REXLOG_ERROR("[cosmic_launcher] {}", error);
        return rex::Err(rex::ErrorCategory::kRuntime, error);
      }
      std::filesystem::path default_root = GetTitleRuntime().GetTitlePaths().game_root.Get();
      if (default_root.empty()) {
        const auto hint = cosmic_settings_.initial_game_data_root.Get();
        const char* home = std::getenv("HOME");
        default_root = cosmic::ResolveGameDataRoot(
            hint.empty() ? std::filesystem::path{} : std::filesystem::path(hint),
            rex::platform::GetExecutableFolder(), home ? home : "", game_.game_dir_name);
      }
      waiting_for_launcher_ = true;
      if (!launcher_->Start(
              GetUI(), default_root,
              [this](std::filesystem::path chosen_root) {
                (void)GetTitleRuntime().GetTitlePaths().game_root.Set(chosen_root);
                waiting_for_launcher_ = false;
              },
              [this]() {
                waiting_for_launcher_ = false;
                RequestShutdown();
              })) {
        waiting_for_launcher_ = false;
        return rex::Err(rex::ErrorCategory::kRuntime, "Launcher failed to start");
      }
      return rex::Ok();
    }

    // Direct launch (no launcher): apply saved user preferences for any setting not
    // overridden by environment or CLI.
    ApplySavedConfigDirect();
    if (GetTitleRuntime().GetTitlePaths().game_root.Get().empty()) {
      const char* home = std::getenv("HOME");
      const auto resolved = cosmic::ResolveGameDataRoot(
          {}, rex::platform::GetExecutableFolder(), home ? home : "", game_.game_dir_name);
      if (!resolved.empty()) {
        (void)GetTitleRuntime().GetTitlePaths().game_root.Set(resolved);
      }
    }
    if (cosmic_settings_.precache_shaders.Get()) {
      const auto game_root =
          std::filesystem::path(GetTitleRuntime().GetTitlePaths().game_root.Get());
      const bool ok = cosmic::metal::RunMetalShaderPrecache(game_root, {1, 2, 3, 15});
      std::_Exit(ok ? 0 : 1);
    }
    if (!HiddenWindowEnabled()) {
      if (auto nw = GetUI().GetNativeWindow(); nw && nw->window) {
        cosmic::launcher::ShowHostWindow(nw->window, ReadBoolSetting("ui.fullscreen", false));
      }
    }
    if ((metal_guest_selected_ || ReadBoolSetting("nxr.enabled", false)) &&
        GetGraphics().HasDriver()) {
      GetGraphics().SetHostRendering(false);
    }
    return rex::Ok();
  }

  [[nodiscard]] rex::Result<void> OnTitleLaunch(rex::kernel::TitleRuntime& title) override {
    if (game_.hooks.set_high_fps_fixes_enabled) {
      game_.hooks.set_high_fps_fixes_enabled(cosmic_settings_.high_fps_fixes.Get());
    }
    if (game_.hooks.set_draw_distance_scale) {
      game_.hooks.set_draw_distance_scale(
          static_cast<float>(cosmic_settings_.draw_distance_scale.Get()));
    }
    metal_guest_selected_ =
        cosmic_settings_.metal_guest.Get() && (cosmic_settings_.backend.Get() == "metal");

    auto native_res = GetUI().GetNativeWindow();
    void* ns_window = native_res ? native_res->window : nullptr;
    void* ns_view = cosmic::launcher::ContentViewFromNativeWindow(ns_window);

    if (metal_guest_selected_) {
      const std::string perf_profile = cosmic_settings_.metal_perf_profile.Get();
      if (perf_profile == "off" || perf_profile == "safe") {
        const bool safe_only = (perf_profile == "safe");
        for (const char* name : {
                 "native_metal.compact_resolves",
                 "native_metal.discard_before_full_clear",
                 "native_metal.native_small_targets",
                 "native_metal.half_res_lights",
                 "native_metal.private_guest_textures",
                 "native_metal.compressed_resolves",
                 "native_metal.defer_tiled_ram_scatter",
                 "native_metal.swizzle_rb_resolves",
                 "native_metal.blit_depth_resolves",
                 "native_metal.trust_dxt_write_watch"}) {
          (void)REX_SETTINGS().SetText(name, "false");
        }
        if (!safe_only) {
          for (const char* name : {
                   "cosmic.metal_fast_path",
                   "cosmic.metal_defer_color_resolve",
                   "cosmic.metal_direct_single_color_resolve",
                   "cosmic.metal_defer_full_clears",
                   "cosmic.metal_dedup_residency"}) {
            (void)REX_SETTINGS().SetText(name, "false");
          }
        }
      }

      std::string error;
      if (GetGraphics().HasDriver()) {
        GetGraphics().SetHostRendering(false);
      }
      uint32_t cur_w = 0, cur_h = 0, cur_log_w = 0, cur_log_h = 0;
      cosmic::launcher::GetWindowSizes(ns_window, cur_w, cur_h, cur_log_w, cur_log_h);
      metal_expected_width_ = 0;
      metal_expected_height_ = 0;
      const bool lock_capture_drawable =
          !cosmic_settings_.capture_frame_path.Get().empty() ||
          cosmic_settings_.capture_frame_index.Get() > 0 || HiddenWindowEnabled();

      const double requested_scale = ReadDoubleSetting("nxr.resolution_scale", 0.0);
      double effective_scale = requested_scale;
      if (requested_scale == 0.0) {
        if (cur_h >= 2160u) effective_scale = 3.0;
        else if (cur_h >= 1440u) effective_scale = 2.0;
        else if (cur_h >= 1080u) effective_scale = 1.5;
        else effective_scale = 1.0;
      }

      const bool use_metalfx = ReadBoolSetting("native_metal.metalfx", false);
      uint32_t metal_scale = 1u;
      if (!use_metalfx) {
        if (effective_scale >= 2.5) metal_scale = 3u;
        else if (effective_scale >= 1.75) metal_scale = 2u;
        else if (effective_scale >= 1.25) metal_scale = cosmic::metal::RenderScale::k1_5x;
      } else {
        const uint32_t base = cosmic_settings_.metal_metalfx_base_scale.Get();
        if (effective_scale >= 2.5) {
          // 4K MetalFX defaults to native 1080p (1.5x -> 3x = clean 2x upscale).
          if (base == 1u) metal_scale = 1u;
          else if (base == 2u) metal_scale = 2u;
          else metal_scale = cosmic::metal::RenderScale::k1_5x;
        } else {
          metal_scale = 1u;
        }
      }
      if (requested_scale != 0.0 && requested_scale != 1.0 && requested_scale != 1.5 &&
          requested_scale != 2.0 && requested_scale != 3.0) {
        REXLOG_WARN(
            "[METAL_GUEST] render scale {} is not directly supported on Native Metal; clamping to {}",
            requested_scale, metal_scale);
      }

      uint32_t target_w = 0, target_h = 0;
      if (requested_scale >= 2.5) {
        target_w = 3840;
        target_h = 2160;
      } else if (requested_scale >= 1.75) {
        target_w = 2560;
        target_h = 1440;
      } else if (requested_scale >= 1.25) {
        target_w = 1920;
        target_h = 1080;
      }

      if (target_w && target_h) {
        if (lock_capture_drawable) {
          metal_expected_width_ = target_w;
          metal_expected_height_ = target_h;
        }
        if (cur_w && cur_h && cur_log_w && cur_log_h) {
          cosmic::launcher::SetWindowLogicalSize(
              ns_window,
              uint32_t(uint64_t(target_w) * cur_log_w / cur_w),
              uint32_t(uint64_t(target_h) * cur_log_h / cur_h));
        } else {
          cosmic::launcher::SetWindowLogicalSize(ns_window, 1280, 720);
        }
        cosmic::launcher::GetWindowSizes(ns_window, cur_w, cur_h, cur_log_w, cur_log_h);
      }

      const uint32_t init_w = metal_expected_width_
                                  ? metal_expected_width_
                                  : (cur_w ? cur_w : (target_w ? target_w : 1280u));
      const uint32_t init_h = metal_expected_height_
                                  ? metal_expected_height_
                                  : (cur_h ? cur_h : (target_h ? target_h : 720u));
      const auto scale_label = [](uint32_t s) -> const char* {
        if (s == 3u) return "3x (4K)";
        if (s == 2u) return "2x (1440p)";
        if (s == cosmic::metal::RenderScale::k1_5x) return "1.5x (1080p)";
        return "1x (720p)";
      };
      if (use_metalfx) {
        REXLOG_INFO(
            "[METAL_GUEST] MetalFX Spatial enabled: rendering internally at {} and spatially "
            "upscaling to {}x{} (requested_scale={}, base_scale_override={})",
            scale_label(metal_scale), init_w, init_h, requested_scale,
            cosmic_settings_.metal_metalfx_base_scale.Get());
      } else if (requested_scale == 0.0) {
        REXLOG_INFO("[METAL_GUEST] Auto resolution selected {} from physical window {}x{}",
                    scale_label(metal_scale), cur_w, cur_h);
      }
      const auto guest_dir = GuestEvidenceDir();
      auto& gate = GetExternalExecutorGate();
      {
        std::lock_guard<std::mutex> lock(gate.mutex);
        gate.shutting_down.store(false, std::memory_order_release);
        gate.executor = &metal_guest_;
      }
      if (!metal_backend_.Initialize(ns_view, init_w, init_h, error) ||
          !metal_guest_.Initialize(metal_backend_.borrowed_device(), metal_backend_.borrowed_queue(),
                                   guest_dir, error) ||
          !native_x_renderer::renderer::InstallExternalExecutor(
              {&gate,
               [](void* user, const native_x_renderer::Command& c, std::string& e) {
                 auto* g = static_cast<ExternalExecutorGate*>(user);
                 if (g->shutting_down.load(std::memory_order_acquire)) return true;
                 std::lock_guard<std::mutex> lock(g->mutex);
                 if (!g->executor || g->shutting_down.load(std::memory_order_acquire)) return true;
                 return g->executor->Execute(c, e);
               },
               [](void* user) {
                 auto* g = static_cast<ExternalExecutorGate*>(user);
                 if (g->shutting_down.load(std::memory_order_acquire)) return;
                 std::lock_guard<std::mutex> lock(g->mutex);
                 if (!g->executor || g->shutting_down.load(std::memory_order_acquire)) return;
                 g->executor->FlushPendingRetirementsIfIdle();
               }})) {
        REXLOG_ERROR("[METAL_GUEST] initialization failed: {}", error);
        std::abort();
      }
      metal_guest_.SetRetainAllEvidence(cosmic_settings_.metal_guest_retain_all.Get());
      metal_guest_.SetFastPath(cosmic_settings_.metal_fast_path.Get());
      if (!metal_guest_.SetRenderScale(metal_scale, error)) {
        REXLOG_ERROR("[METAL_GUEST] unsupported fixed render scale {}: {}", metal_scale, error);
        std::abort();
      }
      metal_guest_.SetDeferColorResolve(cosmic_settings_.metal_defer_color_resolve.Get());
      metal_guest_.SetGpuCensusEnabled(cosmic_settings_.metal_gpu_census.Get());
      metal_guest_.SetDeferFullClears(cosmic_settings_.metal_defer_full_clears.Get());
      metal_guest_.SetResidencyDedupEnabled(cosmic_settings_.metal_dedup_residency.Get());
      metal_guest_.SetDirectSingleColorResolve(
          cosmic_settings_.metal_direct_single_color_resolve.Get());

      uint8_t* phys_base = title.GetPhysicalMembase();
      metal_guest_.SetGuestMemory(phys_base);
      if (auto* watch = title.GetPhysicalWriteWatch()) {
        metal_write_listener_ = std::make_unique<MetalWriteListener>(metal_guest_);
        metal_memory_watch_ = watch->AddWriteListener(*metal_write_listener_);
        metal_guest_.SetCpuWriteWatch([watch](uint32_t address, uint32_t size) {
          watch->WatchPhysicalWrites({address, size});
        });
      }
      metal_guest_.SetGuestDirectWriter([phys_base](uint32_t address, uint32_t word) {
        if (!phys_base || address % alignof(uint32_t) || address > 0x20000000u - 4) return false;
        std::atomic_ref(*reinterpret_cast<uint32_t*>(phys_base + address))
            .store(word, std::memory_order_release);
        return true;
      });

      if (cosmic::metal::GetNativeMetalSettings().standalone.Get()) {
        if (GetGraphics().HasDriver()) {
          REXLOG_ERROR(
              "[METAL_STANDALONE] Standalone mode requested, but a graphics driver is loaded "
              "(HasDriver=true); refusing fallback");
          std::abort();
        }
        auto* interrupts = dynamic_cast<rex::IGuestInterrupts*>(title.GetPhysicalMemory());
        if (!interrupts) {
          REXLOG_ERROR("[METAL_STANDALONE] Guest interrupt interface unavailable");
          std::abort();
        }
        metal_guest_.SetVblankCounterSource(&metal_vblank_counter_);
        metal_guest_.SetGpuInterruptDispatcher(
            [this, phys_base](std::vector<cosmic::metal::GuestExecutor::SyncAction> actions) {
              if (actions.empty()) return;
              using Kind = cosmic::metal::GuestExecutor::SyncAction::Kind;
              size_t first_non_write = 0;
              while (first_non_write < actions.size() &&
                     actions[first_non_write].kind == Kind::kWrite32) {
                ++first_non_write;
              }
              {
                std::lock_guard<std::mutex> lock(metal_irq_mutex_);
                if (first_non_write > 0 && metal_pending_sync_actions_.empty() &&
                    !metal_sync_worker_busy_.load(std::memory_order_acquire)) {
                  if (phys_base) {
                    for (size_t i = 0; i < first_non_write; ++i) {
                      const auto& act = actions[i];
                      if ((act.a & 3u) == 0 && act.a <= 0x20000000u - 4) {
                        cosmic::metal::guest_fence_writeback.Store(
                            *reinterpret_cast<uint32_t*>(phys_base + act.a), act.b);
                      }
                    }
                  }
                  if (first_non_write == actions.size()) return;
                  for (size_t i = first_non_write; i < actions.size(); ++i) {
                    metal_pending_sync_actions_.push_back(actions[i]);
                  }
                } else {
                  for (const auto& a : actions) metal_pending_sync_actions_.push_back(a);
                }
              }
              metal_irq_cv_.notify_one();
            });
        metal_vsync_running_.store(true, std::memory_order_release);
        const double refresh_hz =
            std::max(1.0, ReadDoubleSetting("ui.video_mode_refresh_rate", 60.0));
        const bool vsync_enabled = ReadBoolSetting("gpu.vsync", true);
        const auto vsync_period = vsync_enabled
            ? std::chrono::nanoseconds(static_cast<int64_t>(1e9 / refresh_hz))
            : std::chrono::nanoseconds(static_cast<int64_t>(1e9 / std::max(refresh_hz, 240.0)));
        auto thread = interrupts->StartHostThread(
            "Metal VSync", [this, interrupts, phys_base, vsync_period](std::stop_token stop) {
              auto next_vblank = std::chrono::steady_clock::now() + vsync_period;
              std::vector<cosmic::metal::GuestExecutor::SyncAction> actions;
              actions.reserve(64);
              while (metal_vsync_running_.load(std::memory_order_acquire) &&
                     !stop.stop_requested()) {
                actions.clear();
                {
                  std::unique_lock<std::mutex> lock(metal_irq_mutex_);
                  if (metal_pending_sync_actions_.empty()) {
                    metal_irq_cv_.wait_until(lock, next_vblank, [this, &stop] {
                      return !metal_pending_sync_actions_.empty() ||
                             !metal_vsync_running_.load(std::memory_order_acquire) ||
                             stop.stop_requested();
                    });
                  }
                  actions.swap(metal_pending_sync_actions_);
                  if (!actions.empty()) {
                    metal_sync_worker_busy_.store(true, std::memory_order_release);
                  }
                }
                struct BusyReset {
                  std::atomic<bool>& flag;
                  bool active;
                  ~BusyReset() {
                    if (active) flag.store(false, std::memory_order_release);
                  }
                } busy_reset{metal_sync_worker_busy_, !actions.empty()};
                auto maybe_tick_vblank = [&]() {
                  const auto now = std::chrono::steady_clock::now();
                  if (now >= next_vblank) {
                    metal_vblank_counter_.fetch_add(1, std::memory_order_release);
                    (void)interrupts->RaiseGraphicsInterrupt(0, 2);
                    next_vblank += vsync_period;
                    if (next_vblank < now) {
                      next_vblank = now + vsync_period;
                    }
                  }
                };
                for (const auto& act : actions) {
                  using Kind = cosmic::metal::GuestExecutor::SyncAction::Kind;
                  if (act.kind == Kind::kWrite32) {
                    if (phys_base && (act.a & 3u) == 0 && act.a <= 0x20000000u - 4) {
                      cosmic::metal::guest_fence_writeback.Store(
                          *reinterpret_cast<uint32_t*>(phys_base + act.a), act.b);
                    }
                  } else if (act.kind == Kind::kInterrupt) {
                    for (uint32_t cpu = 0; cpu < 6; ++cpu) {
                      if (act.a & (1u << cpu)) {
                        (void)interrupts->RaiseGraphicsInterrupt(1, cpu);
                      }
                    }
                  } else if (act.kind == Kind::kWaitMem) {
                    const uint32_t poll_addr = act.a & ~3u;
                    const uint32_t endian = act.a & 3u;
                    const uint32_t ref = act.b;
                    const uint32_t mask = act.c;
                    const uint32_t func = act.d & 7u;
                    if (phys_base && poll_addr <= 0x20000000u - 4) {
                      uint32_t attempts = 0;
                      while (metal_vsync_running_.load(std::memory_order_acquire) &&
                             !stop.stop_requested()) {
                        uint32_t val =
                            std::atomic_ref(*reinterpret_cast<uint32_t*>(phys_base + poll_addr))
                                .load(std::memory_order_acquire);
                        if (endian == 2u) {
                          val = __builtin_bswap32(val);
                        } else if (endian == 1u) {
                          val = ((val & 0x00FF00FFu) << 8) | ((val & 0xFF00FF00u) >> 8);
                        }
                        const uint32_t lhs = val & mask;
                        bool matched = false;
                        switch (func) {
                          case 0u: matched = false; break;
                          case 1u: matched = lhs < ref; break;
                          case 2u: matched = lhs <= ref; break;
                          case 3u: matched = lhs == ref; break;
                          case 4u: matched = lhs != ref; break;
                          case 5u: matched = lhs >= ref; break;
                          case 6u: matched = lhs > ref; break;
                          case 7u: matched = true; break;
                        }
                        if (matched) break;
                        if (attempts == 50000u) {
                          REXLOG_WARN(
                              "[METAL_STANDALONE] kWaitMem long wait: poll={:08X} endian={} func={} "
                              "val={:08X} mask={:08X} ref={:08X}",
                              poll_addr, endian, func, val, mask, ref);
                        }
                        maybe_tick_vblank();
                        if (attempts < 64u) {
                          std::this_thread::yield();
                        } else {
                          const auto now = std::chrono::steady_clock::now();
                          const auto wake =
                              std::min(now + std::chrono::microseconds(50), next_vblank);
                          if (wake > now) {
                            std::this_thread::sleep_until(wake);
                          }
                        }
                        ++attempts;
                      }
                    }
                  }
                }
                maybe_tick_vblank();
              }
            });
        if (!thread) {
          REXLOG_ERROR("[METAL_STANDALONE] Failed to start Metal VSync thread: {}",
                       thread.error().message);
          std::abort();
        }
        metal_vsync_thread_ = std::move(*thread);
        REXLOG_INFO(
            "[METAL_STANDALONE] Standalone Native Metal active: HasDriver=false HasXenos=false "
            "refresh_hz={:.1f}",
            refresh_hz);
      }

      metal_guest_.SetPresenter(
          [&title](uint32_t address) { return title.GetPhysicalAddress(address); },
          [this, phys_base](const cosmic::metal::FrontBuffer& front, std::span<const uint8_t> rgba,
                            void* front_texture, const std::filesystem::path& dir, bool& displayed,
                            std::string& error) {
            displayed = false;
            using PresentClock = std::chrono::steady_clock;
            const uint64_t guest_frame = cosmic::metal::MetalGpuCensus::encoding_frame_id;
            const auto present_start = PresentClock::now();
            auto elapsed = [](auto start) {
              return std::chrono::duration<double, std::milli>(PresentClock::now() - start).count();
            };
            double dispatch_ms = 0, poll_ms = 0, compose_ms = 0, submit_ms = 0, capture_wait_ms = 0;
            bool nonblack = false;
            uint32_t nonblack_count = 0;
            std::vector<uint8_t> oracle_rgba;
            const bool fast_present = cosmic_settings_.metal_fast_path.Get() &&
                                      !cosmic_settings_.metal_guest_retain_all.Get();
            std::filesystem::path capture_root;
            static bool s_oracle_warmup_done = false;
            bool decode_oracle = !s_oracle_warmup_done;
            if (decode_oracle) {
              if (metal_backend_.statistics().submitted > 2) {
                s_oracle_warmup_done = true;
                decode_oracle = false;
              }
            }
            if (!decode_oracle && !fast_present) {
              capture_root = GuestEvidenceDir();
              decode_oracle =
                  !std::filesystem::exists(capture_root / "metal-video-window-capture.json") ||
                  (metal_backend_.statistics().presentation_callbacks > 500 &&
                   !std::filesystem::exists(capture_root / "metal-title-window-capture.json"));
            }
            if (fast_present && !decode_oracle) {
              uint32_t w = metal_backend_.width();
              uint32_t h = metal_backend_.height();
              if (w == 0 || h == 0) return true;
              static const std::array<uint32_t, 256> kLinearGamma = [] {
                std::array<uint32_t, 256> t{};
                for (uint32_t v = 0; v < 256; ++v) {
                  const uint32_t ten = (v * 1023u + 127u) / 255u;
                  t[v] = (ten << 20) | (ten << 10) | ten;
                }
                return t;
              }();
              rex::gpu::GammaRamp ramp{};
              std::array<uint32_t, 256> custom_gamma{};
              const std::array<uint32_t, 256>* gamma_ptr = &kLinearGamma;
              if (GetGraphics().GetGammaRamp(ramp)) {
                std::copy(std::begin(ramp.table), std::end(ramp.table), custom_gamma.begin());
                gamma_ptr = &custom_gamma;
              }
              const std::array<uint32_t, 256>& gamma = *gamma_ptr;
              float scale = std::min(float(w) / front.width, float(h) / front.height);
              uint32_t rect_w = uint32_t(float(front.width) * scale);
              uint32_t rect_h = uint32_t(float(front.height) * scale);
              float letterbox[4] = {float((w - rect_w) / 2), float((h - rect_h) / 2),
                                    float(rect_w), float(rect_h)};
              std::vector<uint8_t> fallback_rgba;
              if (!front_texture && phys_base) {
                cosmic::metal::ReadFrontBufferPixels(
                    front, {reinterpret_cast<const uint8_t*>(phys_base), 0x20000000u},
                    fallback_rgba, error);
              }
              std::vector<uint8_t> bgra;
              cosmic::metal::TemporalInputs temporal_inputs{};
              const bool has_temporal = metal_guest_.GetTemporalInputs(temporal_inputs);
              const uint32_t capture_idx = cosmic_settings_.capture_frame_index.Get();
              std::string capture_path_str;
              std::filesystem::path capture_file;
              if (capture_idx > 0) {
                capture_path_str = cosmic_settings_.capture_frame_path.Get();
                if (!capture_path_str.empty() &&
                    metal_backend_.statistics().submitted + 1 == capture_idx &&
                    !capture_armed_.load(std::memory_order_acquire)) {
                  capture_file = std::filesystem::path(capture_path_str);
                  if (!capture_file.parent_path().empty()) {
                    std::error_code ec;
                    std::filesystem::create_directories(capture_file.parent_path(), ec);
                  }
                }
              }
              const double fmv_min_duration =
                  (metal_guest_.LastFrameWasFmv() && capture_file.empty()) ? 0.0315 : 0.0;
              // Frame-index captures count actual submissions. Keep them ordered
              // with the synchronous readback and temporal-history paths.
              const bool use_async_present =
                  front_texture != nullptr && capture_idx == 0 && !has_temporal;
              auto result = use_async_present
                  ? metal_backend_.PresentQuadAsync(
                        front.width, front.height, front.swizzle, gamma, letterbox,
                        front_texture, guest_frame, fmv_min_duration, error)
                  : metal_backend_.PresentQuad(
                        fallback_rgba, front.width, front.height, front.swizzle, gamma, letterbox,
                        bgra, capture_file, error, &front, front_texture, guest_frame,
                        has_temporal ? &temporal_inputs : nullptr, fmv_min_duration);
              if (result == cosmic::metal::SubmitResult::error) return false;
              if (result == cosmic::metal::SubmitResult::busy)
                cosmic::metal::timing::CountPresenterBusyDrop();
              if (result == cosmic::metal::SubmitResult::submitted) {
                displayed = true;
                GetGraphics().ReportFrame();
                if (!capture_file.empty()) {
                  capture_armed_.store(true, std::memory_order_release);
                  if (cosmic_settings_.capture_frame_exit.Get()) {
                    std::error_code ec;
                    for (int wait_i = 0; wait_i < 500; ++wait_i) {
                      (void)metal_backend_.Poll();
                      if (std::filesystem::exists(capture_file, ec)) break;
                      std::this_thread::sleep_for(std::chrono::milliseconds(2));
                    }
                    if (std::filesystem::exists(capture_file, ec)) {
                      capture_logged_.store(true, std::memory_order_release);
                      REXLOG_INFO("[COSMIC_CAPTURE] Saved frame {} -> {}", capture_idx,
                                  capture_file.string());
                    } else {
                      REXLOG_WARN("[COSMIC_CAPTURE] Timed out waiting for frame {} -> {}",
                                  capture_idx, capture_file.string());
                    }
                    RequestShutdown();
                  }
                }
              }
              if (capture_idx > 0 && capture_armed_.load(std::memory_order_acquire) &&
                  !capture_logged_.load(std::memory_order_acquire) && !capture_path_str.empty()) {
                (void)metal_backend_.Poll();
                std::error_code ec;
                if (std::filesystem::exists(capture_path_str, ec)) {
                  capture_logged_.store(true, std::memory_order_release);
                  REXLOG_INFO("[COSMIC_CAPTURE] Saved frame {} -> {}", capture_idx,
                              capture_path_str);
                }
              }
              const auto display = metal_backend_.displayMetrics(1.0, false);
              metal_guest_.SetDisplayStats(display.fps, display.frame_time_ms, display.presented,
                                           display.coalesced, display.last_interval_ms);
              static std::atomic<uint64_t> presents_seen{0};
              if (++presents_seen % 1024 == 0) {
                const auto stats = metal_backend_.statistics();
                REXLOG_INFO(
                    "[METAL_PRESENT] submits={} completed={} presented={} coalesced={} "
                    "busy_slots={} no_drawable={} pacing_timeouts={} displayed_fps={:.1f} "
                    "displayed_ms={:.2f} on_glass_ms={:.2f} separate_queue_submits={} "
                    "queued_replacements={} pacing_skips={} zero_time_callbacks={}",
                    stats.submitted, stats.completed, stats.presented, stats.coalesced_presents,
                    stats.dropped_busy_slots, stats.dropped_no_drawable, stats.pacing_timeouts,
                    display.fps, display.frame_time_ms, display.last_interval_ms,
                    stats.separate_queue_submits, stats.queued_replacements, stats.pacing_skips,
                    stats.presentation_callbacks - stats.presented);
              }
              error.clear();
              return true;
            }
            if (capture_root.empty()) capture_root = GuestEvidenceDir();
            auto oracle_front = front;
            if (front_texture && decode_oracle && metal_guest_.GetRenderScale() > 1) {
              const cosmic::metal::RenderScale rs{metal_guest_.GetRenderScale()};
              oracle_front.width = rs.HostCoord(oracle_front.width);
              oracle_front.height = rs.HostCoord(oracle_front.height);
              std::vector<uint32_t> words;
              if (!cosmic::metal::ReadColor(metal_backend_.borrowed_device(),
                                            metal_backend_.borrowed_queue(), front_texture,
                                            {0, 0, oracle_front.width, oracle_front.height}, -1,
                                            false, words, error)) {
                return false;
              }
              oracle_rgba.resize(words.size() * sizeof(uint32_t));
              std::memcpy(oracle_rgba.data(), words.data(), oracle_rgba.size());
              rgba = oracle_rgba;
            } else if (rgba.empty() && decode_oracle) {
              if (!cosmic::metal::ReadFrontBufferPixels(
                      front, {reinterpret_cast<const uint8_t*>(phys_base), 0x20000000u},
                      oracle_rgba, error)) {
                return false;
              }
              rgba = oracle_rgba;
            }
            rex::gpu::GammaRamp ramp{};
            std::array<uint32_t, 256> gamma{};
            if (GetGraphics().GetGammaRamp(ramp)) {
              std::copy(std::begin(ramp.table), std::end(ramp.table), gamma.begin());
            } else {
              for (uint32_t v = 0; v < 256; ++v) {
                const uint32_t ten = (v * 1023u + 127u) / 255u;
                gamma[v] = (ten << 20) | (ten << 10) | ten;
              }
            }
            const bool retain_gamma = !fast_present;
            if (retain_gamma) {
              std::filesystem::create_directories(dir);
              std::ofstream gamma_file(dir / "gamma-table.bin", std::ios::binary);
              gamma_file.write(reinterpret_cast<const char*>(gamma.data()), sizeof(gamma));
              gamma_file.close();
              if (!gamma_file) {
                error = "Present gamma evidence write failed";
                return false;
              }
            }
            bool submitted = false, complete = false;
            uint64_t before = 0, before_callbacks = 0;
            uint32_t number = 0;
            bool present_skipped = false;
            const auto deadline = std::chrono::steady_clock::now() + std::chrono::seconds(10);
            while (std::chrono::steady_clock::now() < deadline) {
              if (GetExternalExecutorGate().shutting_down.load(std::memory_order_acquire)) {
                displayed = true;
                return true;
              }
              const auto dispatch_start = PresentClock::now();
              bool ui_ok = GetUI().RunSynchronous([&] {
                const auto poll_start = PresentClock::now();
                auto completions = metal_backend_.Poll();
                poll_ms += elapsed(poll_start);
                for (const auto& c : completions) {
                  if (!c.error.empty() || !c.pixels_match) {
                    error = c.error.empty() ? "guest drawable readback mismatch" : c.error;
                  } else {
                    complete = true;
                    if (retain_gamma) {
                      std::ofstream(dir / "surface.txt") << metal_backend_.surface_description();
                    }
                    if (metal_backend_.statistics().submitted == 1) {
                      const auto root = GuestEvidenceDir();
                      std::ofstream ready(root / "metal-present-ready.json");
                      ready << nlohmann::json(
                                   {{"window_number", metal_backend_.window_number()},
                                    {"directory", dir.string()}})
                                   .dump();
                    }
                  }
                }
                if (!error.empty() || submitted) return;
                uint32_t win_w = 0, win_h = 0, win_lw = 0, win_lh = 0;
                if (auto nw = GetUI().GetNativeWindow(); nw && nw->window) {
                  cosmic::launcher::GetWindowSizes(nw->window, win_w, win_h, win_lw, win_lh);
                }
                uint32_t w = metal_expected_width_ ? metal_expected_width_ : win_w;
                uint32_t h = metal_expected_height_ ? metal_expected_height_ : win_h;
                if (!metal_backend_.Resize(w, h, error)) return;

                before = metal_backend_.statistics().presented;
                before_callbacks = metal_backend_.statistics().presentation_callbacks;
                const auto submit_start = PresentClock::now();
                auto current_stats = metal_backend_.statistics();
                const bool title_capture =
                    (nonblack_count > 100000) && (before_callbacks > 500) &&
                    !std::filesystem::exists(capture_root / "metal-title-window-capture.json");
                const bool video_capture =
                    (nonblack_count > 100000) &&
                    !std::filesystem::exists(capture_root / "metal-video-window-capture.json");
                const bool content_capture =
                    nonblack &&
                    !std::filesystem::exists(capture_root / "metal-content-window-capture.json");
                const std::filesystem::path capture_path =
                    (decode_oracle && (current_stats.submitted <= 2 || content_capture ||
                                       video_capture || title_capture))
                        ? (dir / "drawable.ppm")
                        : std::filesystem::path{};
                if (!capture_path.empty()) std::filesystem::create_directories(dir);

                cosmic::metal::SubmitResult result = cosmic::metal::SubmitResult::error;
                {
                  float scale = std::min(float(w) / front.width, float(h) / front.height);
                  uint32_t rect_w = uint32_t(float(front.width) * scale);
                  uint32_t rect_h = uint32_t(float(front.height) * scale);
                  float letterbox[4] = {float((w - rect_w) / 2), float((h - rect_h) / 2),
                                        float(rect_w), float(rect_h)};
                  std::vector<uint8_t> bgra;
                  if (!capture_path.empty()) {
                    const auto compose_start = PresentClock::now();
                    const bool composed = cosmic::metal::ComposeFrontBuffer(
                        oracle_front, rgba, gamma, w, h, bgra, error);
                    compose_ms += elapsed(compose_start);
                    if (!composed) return;
                  }
                  if (front_texture) {
                    result = metal_backend_.PresentQuad(
                        {}, front.width, front.height, front.swizzle, gamma, letterbox, bgra,
                        capture_path, error, &front, front_texture, guest_frame);
                  } else {
                    std::vector<uint32_t> addresses;
                    if (!cosmic::metal::FrontBufferAddresses(front, 0x20000000u, addresses, error))
                      return;
                    const auto last = *std::max_element(addresses.begin(), addresses.end());
                    const auto* raw =
                        reinterpret_cast<const uint8_t*>(phys_base) + front.physical_address;
                    result = metal_backend_.PresentQuad(
                        {raw, size_t(last - front.physical_address) + 4}, front.width,
                        front.height, front.swizzle, gamma, letterbox, bgra, capture_path, error,
                        &front, nullptr, guest_frame);
                  }
                }
                submit_ms += elapsed(submit_start);
                if (result == cosmic::metal::SubmitResult::busy) {
                  if (fast_present && !decode_oracle) present_skipped = true;
                  error.clear();
                  return;
                }
                if (result != cosmic::metal::SubmitResult::submitted) {
                  if (error.empty()) error = "guest drawable suspended";
                  return;
                }
                submitted = true;
                GetGraphics().ReportFrame();
                number = metal_backend_.window_number();
              });
              dispatch_ms += elapsed(dispatch_start);
              if (!ui_ok) {
                error = "Present UI dispatch failed";
                return false;
              }
              if (!error.empty()) return false;
              if (present_skipped) return true;
              if (submitted && fast_present && !decode_oracle) return true;
              if (decode_oracle) {
                metal_backend_.WaitForPresentation(before_callbacks, std::chrono::milliseconds(200));
              }
              auto stats = metal_backend_.statistics();
              if (complete && (stats.presentation_callbacks > before_callbacks ||
                               stats.completed >= stats.submitted)) {
                const bool hidden = HiddenWindowEnabled();
                displayed = stats.presented > before ||
                            (hidden && stats.completed >= stats.submitted);
                if (retain_gamma) {
                  std::ofstream evidence(dir / "presentation.json");
                  evidence << nlohmann::json(
                                  {{"gpu_completed", true},
                                   {"readback_matches_upload", true},
                                   {"positive_presented_time", displayed},
                                   {"presentation_outcome", displayed ? "displayed" : "not_displayed"},
                                   {"presentation_callbacks", stats.presentation_callbacks},
                                   {"last_presented_time", stats.last_presented_time},
                                   {"submitted", stats.submitted},
                                   {"completed", stats.completed},
                                   {"presented", stats.presented},
                                   {"window_number", number},
                                   {"gamma_version", ramp.version},
                                   {"alpha_oracle_verified", false}})
                                  .dump(2);
                  evidence.close();
                  if (!evidence) {
                    error = "Present completion evidence write failed";
                    return false;
                  }
                }
                if (!displayed) {
                  REXLOG_WARN(
                      "[METAL_GUEST_PRESENT] GPU completed but drawable was not displayed "
                      "(presentedTime=0)");
                }
                const bool title_capture =
                    displayed && (nonblack_count > 100000) && (before_callbacks > 500) &&
                    !std::filesystem::exists(capture_root / "metal-title-window-capture.json");
                const bool video_capture =
                    displayed && (nonblack_count > 100000) &&
                    !std::filesystem::exists(capture_root / "metal-video-window-capture.json");
                const bool content_capture =
                    displayed && nonblack &&
                    !std::filesystem::exists(capture_root / "metal-content-window-capture.json");
                if (hidden && (stats.submitted == 1 || (displayed && before == 0) ||
                               content_capture || video_capture || title_capture)) {
                  const auto capture_start = PresentClock::now();
                  const auto root = capture_root;
                  const std::string stem =
                      title_capture     ? "metal-title-"
                      : video_capture   ? "metal-video-"
                      : content_capture ? "metal-content-"
                      : (displayed && before == 0) ? "metal-positive-"
                                                   : "metal-";
                  const auto ready_path = root / (stem + "present-ready.json");
                  const auto receipt_path = root / (stem + "window-capture.json");
                  auto temp = ready_path;
                  temp += ".tmp";
                  std::ofstream ready(temp);
                  ready << nlohmann::json(
                               {{"window_number", number},
                                {"directory", dir.string()},
                                {"positive_presented_time", displayed}})
                               .dump();
                  ready.close();
                  if (!ready) {
                    error = "managed window capture request write failed";
                    return false;
                  }
                  std::filesystem::rename(temp, ready_path);
                  const auto capture_deadline =
                      std::chrono::steady_clock::now() + std::chrono::seconds(10);
                  nlohmann::json receipt;
                  bool parsed = false;
                  std::string parse_error;
                  while (std::chrono::steady_clock::now() < capture_deadline) {
                    if (std::filesystem::exists(receipt_path)) {
                      try {
                        std::ifstream rf(receipt_path);
                        if (rf && rf.peek() != std::ifstream::traits_type::eof()) {
                          receipt = nlohmann::json::parse(rf);
                          parsed = true;
                          break;
                        }
                      } catch (const std::exception& e) {
                        parse_error = e.what();
                      }
                    }
                    std::this_thread::sleep_for(std::chrono::milliseconds(10));
                  }
                  if (!parsed) {
                    if (!std::filesystem::exists(receipt_path)) {
                      error = "managed window capture acknowledgement missing";
                      return false;
                    }
                    error = "invalid managed window capture receipt: " + parse_error;
                    return false;
                  }
                  if (receipt.at("returncode") != 0 || receipt.at("exists") != true) {
                    error = "managed window capture failed; inspect " +
                            receipt_path.filename().string();
                    return false;
                  }
                  capture_wait_ms += elapsed(capture_start);
                }
                if (retain_gamma) {
                  std::ofstream timing_file(dir / "present-timing.json");
                  timing_file << nlohmann::json(
                                     {{"total_ms", elapsed(present_start)},
                                      {"ui_dispatch_inclusive_ms", dispatch_ms},
                                      {"poll_readback_validation_and_dump_ms", poll_ms},
                                      {"compose_ms", compose_ms},
                                      {"acquire_upload_encode_submit_ms", submit_ms},
                                      {"window_capture_wait_ms", capture_wait_ms},
                                      {"positive_presentation", displayed},
                                      {"note",
                                       "UI dispatch includes poll/compose/submit; do not add "
                                       "parent and children. CPU wall times, not GPU execution."}})
                                     .dump(2);
                  timing_file.close();
                  if (!timing_file) {
                    error = "Present timing evidence write failed";
                    return false;
                  }
                }
                return true;
              }
              if (submitted && !complete) {
                metal_backend_.WaitForPresentation(before_callbacks, std::chrono::milliseconds(2));
              } else {
                std::this_thread::sleep_for(std::chrono::microseconds(200));
              }
            }
            auto stats = metal_backend_.statistics();
            std::ofstream evidence(dir / "presentation.json");
            evidence << nlohmann::json({{"gpu_completed", complete},
                                        {"readback_matches_upload", complete},
                                        {"positive_presented_time", stats.presented > before},
                                        {"submitted", stats.submitted},
                                        {"completed", stats.completed},
                                        {"presented", stats.presented},
                                        {"presentation_callbacks", stats.presentation_callbacks},
                                        {"last_presented_time", stats.last_presented_time},
                                        {"window_number", number}})
                            .dump(2);
            error = submitted ? "Present GPU completion/positive drawable presentation timed out"
                              : "Present drawable acquisition timed out";
            return false;
          });
      const std::string window_title =
          std::string(game_.window_prefix) + " — experimental authentic Metal (fail-closed)";
      cosmic::launcher::SetWindowTitle(ns_window, window_title.c_str());
      REXLOG_INFO("[METAL_GUEST] synthetic=false device={}", metal_backend_.device_name());
      cosmic::metal::WarmupPsoBinaryArchive(metal_backend_.borrowed_device());
      metal_warmup_ = std::thread(cosmic::metal::RunMetalShaderWarmup,
                                 metal_backend_.borrowed_device(),
                                 GetTitleRuntime().GetTitlePaths().game_root.Get(),
                                 metal_guest_.GetShaderReplayScales());
    }

    if (ReadBoolSetting("nxr.enabled", false)) {
      if (!game_.hooks.get_nativex_profile) {
        REXLOG_WARN("[{}] NativeXRenderer profile not configured for this title", game_.id);
      } else {
        REXLOG_INFO("[{}] Opt-in NativeXRenderer backend requested, initializing...", game_.id);
        const auto* profile = game_.hooks.get_nativex_profile();
        if (cosmic_settings_.d3d9_oracle.Get() && cosmic_settings_.direct_d3d9.Get()) {
          REXLOG_ERROR("cosmic.d3d9_oracle and cosmic.direct_d3d9 cannot both be enabled");
          std::abort();
        }
        if (cosmic_settings_.d3d9_oracle.Get()) {
          if (!metal_guest_selected_ || !cosmic::metal::GetNativeMetalSettings().standalone.Get() ||
              !game_.hooks.start_d3d9_oracle) {
            REXLOG_ERROR("D3D9 oracle requires Cosmic Destruction standalone Native Metal");
            std::abort();
          }
          game_.hooks.start_d3d9_oracle(GuestEvidenceDir());
        }
        if (cosmic_settings_.direct_d3d9.Get()) {
          if (!metal_guest_selected_ || !cosmic::metal::GetNativeMetalSettings().standalone.Get() ||
              !game_.hooks.set_direct_d3d9) {
            REXLOG_ERROR("Direct D3D9 requires Cosmic Destruction standalone Native Metal");
            std::abort();
          }
          game_.hooks.set_direct_d3d9(true);
        }
        native_x_renderer::Initialize(*profile, &GetGraphics(), &GetUI(), REX_PATHS().cache_root.Get());
        if (native_x_renderer::Renders()) {
          REXLOG_INFO(
              "[{}] NativeXRenderer initialized and rendering on native swapchain", game_.id);
        } else {
          REXLOG_WARN(
              "[{}] NativeXRenderer failed to start, falling back to Xenos renderer", game_.id);
          GetGraphics().SetHostRendering(true);
        }
      }
    }

    if (cosmic_settings_.test_native_handoff_failure.Get()) {
      REXLOG_INFO("[NATIVE_HANDOFF_TEST] Starting transactional native handoff test");
      GetGraphics().SetHostRendering(false);
      REXLOG_WARN(
          "[NATIVE_HANDOFF_TEST] Injected native backend initialization failure (simulated error)");
      GetGraphics().SetHostRendering(true);
      REXLOG_INFO("[NATIVE_HANDOFF_TEST] Xenos host rendering restored successfully");
    }

    if (cosmic_settings_.test_draw_observer.Get()) {
      struct ObserverState {
        std::atomic<uint32_t> count{0};
        rex::gpu::IGraphicsSystem* gs = nullptr;
      };
      static ObserverState state;
      state.gs = &GetGraphics();
      state.gs->SetDrawObserver(
          [](void* user, const rex::gpu::GpuDrawInfo& info) {
            auto* s = static_cast<ObserverState*>(user);
            uint32_t c = ++s->count;
            if (c <= 10) {
              REXLOG_INFO(
                  "[DRAW_OBSERVER_PROBE] draw #{} packet_addr={:08X} opcode={:02X} issued={} "
                  "vs_hash={:016X} ps_hash={:016X}",
                  c, info.packet_address, info.opcode, info.issued, info.vertex_shader_hash,
                  info.pixel_shader_hash);
            }
            if (c == 25) {
              REXLOG_INFO("[DRAW_OBSERVER_PROBE] reached 25 draws, unregistering observer");
              s->gs->SetDrawObserver(nullptr, nullptr);
              REXLOG_INFO("[DRAW_OBSERVER_PROBE] observer unregistered cleanly");
            }
          },
          &state);
      REXLOG_INFO("[DRAW_OBSERVER_PROBE] registered draw observer on startup");
    }

    if (cosmic_settings_.test_ben10_d3d_hooks.Get() && game_.hooks.set_nativex_hooks_active) {
      REXLOG_INFO("[BEN10_D3D_HOOKS] Activating Ben 10 D3D entry points observer validation");
      game_.hooks.set_nativex_hooks_active(true);
      struct ObserverCorrState {
        std::atomic<uint32_t> draw_packet_count{0};
      };
      static ObserverCorrState corr_state;
      GetGraphics().SetDrawObserver(
          [](void* user, const rex::gpu::GpuDrawInfo& info) {
            auto* s = static_cast<ObserverCorrState*>(user);
            uint32_t c = ++s->draw_packet_count;
            if (c <= 10 || (c % 500 == 0)) {
              REXLOG_INFO(
                  "[GPU_DRAW_CORRELATION] packet #{} addr={:08X} opcode={:02X} vs_hash={:016X} "
                  "ps_hash={:016X}",
                  c, info.packet_address, info.opcode, info.vertex_shader_hash,
                  info.pixel_shader_hash);
            }
          },
          &corr_state);
    }

    if (cosmic_settings_.save_auto_history.Get()) {
      save_history_watcher_.Start(REX_PATHS().user_root.Get());
    }

    return rex::Ok();
  }

  void OnShutdown() override {
    GetExternalExecutorGate().shutting_down.store(true, std::memory_order_release);
    FinishShaderWarmup();
    save_history_watcher_.Stop();
    StopStandaloneMetalVsync();
    metal_memory_watch_.Reset();
    metal_write_listener_.reset();
    metal_guest_.SetCpuWriteWatch({});
    ui_event_guard_.Reset();
    if (metal_selected_) {
      StopMetalProducer();
      std::string error;
      metal_cleanup_ = metal_backend_.Shutdown(error);
      if (!metal_cleanup_) MetalFailure(error);
      const auto stats = metal_backend_.statistics();
      const bool success = metal_error_.empty() && metal_cleanup_ && metal_suspension_ &&
                           metal_sizes_.size() == 3 && stats.submitted >= 24 &&
                           stats.submitted == stats.completed && stats.in_flight == 0;
      if (!metal_directory_.empty()) {
        nlohmann::json result = {{"schema", 1},
                                 {"backend", "metal"},
                                 {"synthetic", true},
                                 {"guest_started", false},
                                 {"success", success},
                                 {"cleanup_complete", metal_cleanup_},
                                 {"submitted", stats.submitted},
                                 {"completed", stats.completed},
                                 {"presented", stats.presented},
                                 {"in_flight", stats.in_flight},
                                 {"sizes", metal_sizes_},
                                 {"suspension_verified", metal_suspension_},
                                 {"error", metal_error_}};
        std::ofstream output(metal_directory_ / "metal-lifecycle.json");
        output << result.dump(2) << '\n';
        if (!output) REXLOG_ERROR("[METAL_LIFECYCLE] Failed to write lifecycle result");
      }
      REXLOG_INFO(
          "[METAL_LIFECYCLE] success={} submitted={} completed={} presented={} cleanup={}",
          success, stats.submitted, stats.completed, stats.presented, metal_cleanup_);
      return;
    }
    if (launcher_) {
      launcher_->Cancel();
      launcher_.reset();
    }
    if (game_.hooks.print_nativex_hook_telemetry &&
        (cosmic_settings_.test_ben10_d3d_hooks.Get() ||
         (game_.hooks.are_nativex_hooks_active && game_.hooks.are_nativex_hooks_active()))) {
      game_.hooks.print_nativex_hook_telemetry();
    }
  }

 private:
  class MetalWriteListener final : public rex::IPhysicalWriteListener {
   public:
    explicit MetalWriteListener(cosmic::metal::GuestExecutor& guest) : guest_(guest) {}
    rex::PhysicalRange OnPhysicalWrite(rex::PhysicalRange range, bool) override {
      guest_.NotifyCpuWrite(range.address, range.length);
      return range;
    }

   private:
    cosmic::metal::GuestExecutor& guest_;
  };

  class UIListener final : public rex::ui::IUIEventListener {
   public:
    explicit UIListener(CosmicDestructApp& app) : app_(app) {}
    void OnUIEvent(const rex::ui::UIEvent& event) override {
      switch (event.GetType()) {
        case rex::ui::UIEvent::Type::kResize:
        case rex::ui::UIEvent::Type::kDPIChanged:
        case rex::ui::UIEvent::Type::kRestored:
          app_.HandleWindowResize();
          break;
        case rex::ui::UIEvent::Type::kMinimized:
          app_.HandleWindowMinimized();
          break;
        case rex::ui::UIEvent::Type::kClose:
          app_.HandleWindowClose();
          break;
        default:
          break;
      }
    }
    void OnInputEvent(rex::InputEvent&) override {}

   private:
    CosmicDestructApp& app_;
  };

  static bool ReadBoolSetting(std::string_view name, bool fallback) {
    auto found = REX_SETTINGS().Find(name);
    if (!found) return fallback;
    const auto text = (*found)->GetText();
    return text == "true" || text == "1";
  }

  static double ReadDoubleSetting(std::string_view name, double fallback) {
    auto found = REX_SETTINGS().Find(name);
    if (!found) return fallback;
    try {
      return std::stod((*found)->GetText());
    } catch (...) {
      return fallback;
    }
  }

  static bool HiddenWindowEnabled() {
    return ReadBoolSetting("ui.sdl.hidden_window", false);
  }

  void ApplySavedConfigDirect() {
    const char* home = std::getenv("HOME");
    if (!home) return;
    auto config_path =
        std::filesystem::path(home) / "Library/Application Support/cosmicR/config.toml";
    if (!std::filesystem::exists(config_path)) return;
    try {
      std::ifstream in(config_path);
      std::string line;
      bool hd_textures_enabled = false;
      bool hd_extra_textures_enabled = true;
      bool hd_texture_dump_enabled = false;
      bool saw_metal_backend = false;
      bool saw_metal_standalone = false;
      bool kbm_enabled = false;
      bool mouse_camera_enabled = true;
      std::string hd_texture_pack_dir;
      auto extract_quoted = [](const std::string& ln) -> std::string {
        const size_t eq = ln.find('=');
        if (eq == std::string::npos) return {};
        size_t q1 = ln.find_first_of("'\"", eq + 1);
        if (q1 == std::string::npos) return {};
        const char quote = ln[q1];
        size_t q2 = ln.find(quote, q1 + 1);
        if (q2 == std::string::npos || q2 <= q1 + 1) return {};
        return ln.substr(q1 + 1, q2 - q1 - 1);
      };
      while (std::getline(in, line)) {
        if (line.find("graphics_backend") != std::string::npos) {
          if (line.find("metal") != std::string::npos) {
            saw_metal_backend = true;
            cosmic::settings::ApplySavedLaunchFlag("nxr.enabled", "true");
            cosmic::settings::ApplySavedLaunchFlag("cosmic.backend", "metal");
            cosmic::settings::ApplySavedLaunchFlag("cosmic.metal_guest", "true");
            cosmic::settings::ApplySavedLaunchFlag("cosmic.metal_fast_path", "true");
            cosmic::settings::ApplySavedLaunchFlag("cosmic.metal_defer_color_resolve", "true");
            cosmic::settings::ApplySavedLaunchFlag("cosmic.metal_direct_single_color_resolve", "true");
            cosmic::settings::ApplySavedLaunchFlag("cosmic.metal_defer_full_clears", "true");
            cosmic::settings::ApplySavedLaunchFlag("cosmic.metal_dedup_residency", "true");
            cosmic::settings::ApplySavedLaunchFlag("native_metal.compact_resolves", "true");
            cosmic::settings::ApplySavedLaunchFlag("native_metal.discard_before_full_clear", "true");
            cosmic::settings::ApplySavedLaunchFlag("native_metal.private_guest_textures", "true");
            cosmic::settings::ApplySavedLaunchFlag("native_metal.compressed_resolves", "true");
            cosmic::settings::ApplySavedLaunchFlag("nxr.specialize_texture_constants", "false");
          } else if (line.find("diligent") != std::string::npos ||
                     line.find("vulkan") != std::string::npos) {
            cosmic::settings::ApplySavedLaunchFlag("nxr.enabled", "true");
            cosmic::settings::ApplySavedLaunchFlag("cosmic.backend", "vulkan");
            cosmic::settings::ApplySavedLaunchFlag("cosmic.metal_guest", "false");
          }
        } else if (line.find("metal_hud") != std::string::npos) {
          if (line.find("true") != std::string::npos || line.find("1") != std::string::npos) {
            setenv("MTL_HUD_ENABLED", "1", 1);
          } else if (line.find("false") != std::string::npos ||
                     line.find("0") != std::string::npos) {
            setenv("MTL_HUD_ENABLED", "0", 1);
          }
        } else if (line.find("metal_msaa") != std::string::npos) {
          if (line.find("4") != std::string::npos)
            cosmic::settings::ApplySavedLaunchFlag("native_metal.msaa", "4");
          else if (line.find("2") != std::string::npos)
            cosmic::settings::ApplySavedLaunchFlag("native_metal.msaa", "2");
          else if (line.find("1") != std::string::npos)
            cosmic::settings::ApplySavedLaunchFlag("native_metal.msaa", "1");
          else
            cosmic::settings::ApplySavedLaunchFlag("native_metal.msaa", "0");
        } else if (line.find("metal_shadow_scale") != std::string::npos) {
          if (line.find("3") != std::string::npos)
            cosmic::settings::ApplySavedLaunchFlag("native_metal.shadow_scale", "3");
          else if (line.find("2") != std::string::npos)
            cosmic::settings::ApplySavedLaunchFlag("native_metal.shadow_scale", "2");
          else if (line.find("1") != std::string::npos)
            cosmic::settings::ApplySavedLaunchFlag("native_metal.shadow_scale", "1");
          else
            cosmic::settings::ApplySavedLaunchFlag("native_metal.shadow_scale", "0");
        } else if (line.find("metal_fxaa") != std::string::npos) {
          if (line.find("true") != std::string::npos)
            cosmic::settings::ApplySavedLaunchFlag("native_metal.fxaa", "true");
          else if (line.find("false") != std::string::npos)
            cosmic::settings::ApplySavedLaunchFlag("native_metal.fxaa", "false");
        } else if (line.find("metal_half_res_lights") != std::string::npos) {
          if (line.find("true") != std::string::npos)
            cosmic::settings::ApplySavedLaunchFlag("native_metal.half_res_lights", "true");
          else if (line.find("false") != std::string::npos)
            cosmic::settings::ApplySavedLaunchFlag("native_metal.half_res_lights", "false");
        } else if (line.find("metal_fx_temporal") != std::string::npos) {
          if (line.find("true") != std::string::npos)
            cosmic::settings::ApplySavedLaunchFlag("native_metal.metalfx_temporal", "true");
          else if (line.find("false") != std::string::npos)
            cosmic::settings::ApplySavedLaunchFlag("native_metal.metalfx_temporal", "false");
        } else if (line.find("metal_fx") != std::string::npos) {
          if (line.find("true") != std::string::npos)
            cosmic::settings::ApplySavedLaunchFlag("native_metal.metalfx", "true");
          else if (line.find("false") != std::string::npos)
            cosmic::settings::ApplySavedLaunchFlag("native_metal.metalfx", "false");
        } else if (line.find("metal_standalone") != std::string::npos) {
          saw_metal_standalone = true;
          if (line.find("true") != std::string::npos) {
            cosmic::settings::ApplySavedLaunchFlag("native_metal.standalone", "true");
          } else if (line.find("false") != std::string::npos) {
            cosmic::settings::ApplySavedLaunchFlag("native_metal.standalone", "false");
          }
        } else if (line.find("metal_anisotropy") != std::string::npos) {
          const size_t eq = line.find('=');
          if (eq != std::string::npos) {
            try {
              const int val = std::clamp(std::stoi(line.substr(eq + 1)), 0, 16);
              cosmic::settings::ApplySavedLaunchFlag("native_metal.anisotropy", std::to_string(val));
            } catch (...) {
            }
          }
        } else if (line.find("metal_cas_sharpness") != std::string::npos) {
          const size_t eq = line.find('=');
          if (eq != std::string::npos) {
            try {
              const int val = std::clamp(std::stoi(line.substr(eq + 1)), 0, 100);
              cosmic::settings::ApplySavedLaunchFlag("native_metal.cas_sharpness", std::to_string(val));
            } catch (...) {
            }
          }
        } else if (line.find("fullscreen") != std::string::npos) {
          if (line.find("true") != std::string::npos)
            cosmic::settings::ApplySavedLaunchFlag("ui.fullscreen", "true");
          else if (line.find("false") != std::string::npos)
            cosmic::settings::ApplySavedLaunchFlag("ui.fullscreen", "false");
        } else if (line.find("vsync") != std::string::npos) {
          if (line.find("true") != std::string::npos) {
            cosmic::settings::ApplySavedLaunchFlag("gpu.vsync", "true");
            cosmic::settings::ApplySavedLaunchFlag("nxr.present_mode", "vsync");
          } else if (line.find("false") != std::string::npos) {
            cosmic::settings::ApplySavedLaunchFlag("gpu.vsync", "false");
            cosmic::settings::ApplySavedLaunchFlag("nxr.present_mode", "mailbox");
          }
        } else if (line.find("output_width") != std::string::npos ||
                   line.find("output_height") != std::string::npos) {
          const size_t eq = line.find('=');
          if (eq != std::string::npos) {
            try {
              const int val = std::stoi(line.substr(eq + 1));
              if (val > 0) {
                const char* key = line.find("output_width") != std::string::npos
                                      ? "ui.window_width"
                                      : "ui.window_height";
                cosmic::settings::ApplySavedLaunchFlag(key, std::to_string(val));
              }
            } catch (...) {
            }
          }
        } else if (line.find("audio_mute") != std::string::npos) {
          if (line.find("true") != std::string::npos)
            cosmic::settings::ApplySavedLaunchFlag("apu.mute", "true");
          else if (line.find("false") != std::string::npos)
            cosmic::settings::ApplySavedLaunchFlag("apu.mute", "false");
        } else if (line.find("hd_texture_pack_dir") != std::string::npos) {
          hd_texture_pack_dir = extract_quoted(line);
        } else if (line.find("hd_extra_textures") != std::string::npos) {
          if (line.find("true") != std::string::npos) hd_extra_textures_enabled = true;
          else if (line.find("false") != std::string::npos) hd_extra_textures_enabled = false;
        } else if (line.find("hd_texture_dump") != std::string::npos) {
          if (line.find("true") != std::string::npos) hd_texture_dump_enabled = true;
          else if (line.find("false") != std::string::npos) hd_texture_dump_enabled = false;
        } else if (line.find("hd_textures") != std::string::npos) {
          if (line.find("true") != std::string::npos) hd_textures_enabled = true;
          else if (line.find("false") != std::string::npos) hd_textures_enabled = false;
        } else if (line.find("keyboard_mouse") != std::string::npos) {
          if (line.find("true") != std::string::npos) kbm_enabled = true;
          else if (line.find("false") != std::string::npos) kbm_enabled = false;
        } else if (line.find("mouse_camera") != std::string::npos) {
          if (line.find("true") != std::string::npos) mouse_camera_enabled = true;
          else if (line.find("false") != std::string::npos) mouse_camera_enabled = false;
        } else if (line.find("mouse_sensitivity") != std::string::npos) {
          const size_t eq = line.find('=');
          if (eq != std::string::npos) {
            try {
              const int pct = std::clamp(std::stoi(line.substr(eq + 1)), 10, 300);
              char buf[16];
              std::snprintf(buf, sizeof(buf), "%.2f", pct / 100.0);
              cosmic::settings::ApplySavedLaunchFlag("hid.mnk_sensitivity", buf);
            } catch (...) {
            }
          }
        } else if (line.find("render_resolution") != std::string::npos) {
          if (line.find("4k") != std::string::npos || line.find("4K") != std::string::npos) {
            cosmic::settings::ApplySavedLaunchFlag("nxr.resolution_scale", "3");
          } else if (line.find("1440p") != std::string::npos) {
            cosmic::settings::ApplySavedLaunchFlag("nxr.resolution_scale", "2");
          } else if (line.find("1080p") != std::string::npos) {
            cosmic::settings::ApplySavedLaunchFlag("nxr.resolution_scale", "1.5");
          } else if (line.find("720p") != std::string::npos) {
            cosmic::settings::ApplySavedLaunchFlag("nxr.resolution_scale", "1");
          } else if (line.find("auto") != std::string::npos) {
            cosmic::settings::ApplySavedLaunchFlag("nxr.resolution_scale", "0");
          }
        }
      }
      if (saw_metal_backend && !saw_metal_standalone) {
        cosmic::settings::ApplySavedLaunchFlag("native_metal.standalone", "true");
      }
      cosmic::settings::ApplySavedLaunchFlag("hid.mnk_mode", kbm_enabled ? "true" : "false");
      cosmic::settings::ApplySavedLaunchFlag(
          "hid.mnk_mouse", (kbm_enabled && mouse_camera_enabled) ? "true" : "false");
      if (hd_textures_enabled) {
        const std::filesystem::path dir = hd_texture_pack_dir.empty()
                                              ? cosmic::settings::DefaultHdTexturePackDir()
                                              : std::filesystem::path(hd_texture_pack_dir);
        if (!dir.empty() && std::filesystem::exists(dir)) {
          cosmic::settings::ApplySavedLaunchFlag("native_metal.texture_pack_dir", dir.string());
        }
        if (hd_extra_textures_enabled) {
          const auto extra_dir = cosmic::settings::DefaultHdExtraTexturePackDir();
          if (!extra_dir.empty() && std::filesystem::exists(extra_dir)) {
            cosmic::settings::ApplySavedLaunchFlag("native_metal.texture_extra_pack_dir",
                                                   extra_dir.string());
          }
        }
      }
      if (hd_texture_dump_enabled) {
        const auto dump_dir = cosmic::settings::DefaultHdTextureDumpDir();
        if (!dump_dir.empty()) {
          cosmic::settings::ApplySavedLaunchFlag("native_metal.texture_dump_dir", dump_dir.string());
        }
      }
    } catch (...) {
    }
  }

  rex::Result<void> StartMetalLifecycleProbe() {
    try {
      std::filesystem::create_directories(metal_directory_);
      metal_frames_.open(metal_directory_ / "frames.jsonl");
      if (!metal_frames_) return MetalFailureResult("Cannot open Metal frame evidence");
    } catch (const std::filesystem::filesystem_error& error) {
      return MetalFailureResult(error.what());
    }
    auto native = GetUI().GetNativeWindow();
    if (!native || !native->window) {
      return MetalFailureResult("No native window for Metal lifecycle probe");
    }
    cosmic::launcher::SetWindowTitle(
        native->window, "cosmicR — synthetic native Metal lifecycle (no guest)");
    void* ns_view = cosmic::launcher::ContentViewFromNativeWindow(native->window);
    uint32_t phys_w = 0, phys_h = 0, log_w = 0, log_h = 0;
    cosmic::launcher::GetWindowSizes(native->window, phys_w, phys_h, log_w, log_h);
    if (!metal_backend_.Initialize(ns_view, phys_w, phys_h, metal_error_,
                                   cosmic_settings_.metal_probe_device_failure.Get())) {
      return MetalFailureResult(metal_error_);
    }
    REXLOG_INFO("[METAL_LIFECYCLE] device={} synthetic=true guest_started=false",
                metal_backend_.device_name());
    if (!metal_backend_.Resize(0, 0, metal_error_)) return MetalFailureResult(metal_error_);
    metal_suspension_ = metal_backend_.ClearPresent(0x00FF00FF, {}, metal_error_) ==
                        cosmic::metal::SubmitResult::suspended;
    if (!metal_suspension_) {
      return MetalFailureResult("Zero-area drawable acquisition was not suspended");
    }
    if (!SetMetalWindowSize(0)) return MetalFailureResult(metal_error_);

    metal_schedule_ = std::make_shared<MetalSchedule>();
    auto state = metal_schedule_;
    metal_producer_ = std::thread([this, state] {
      std::unique_lock lock(state->mutex);
      while (!state->condition.wait_for(lock, std::chrono::milliseconds(16),
                                        [&] { return state->stop; })) {
        if (state->pending.exchange(true)) continue;
        std::weak_ptr<MetalSchedule> weak = state;
        lock.unlock();
        GetUI().PostTask([this, weak] {
          auto token = weak.lock();
          if (!token) return;
          {
            std::lock_guard guard(token->mutex);
            if (token->stop) return;
          }
          token->pending.store(false);
          TickMetal();
        });
        lock.lock();
      }
    });
    return rex::Ok();
  }

  void HandleWindowResize() {
    if ((metal_selected_ || metal_guest_selected_) && !metal_finished_ &&
        !metal_backend_.device_name().empty()) {
      uint32_t w = 0, h = 0, lw = 0, lh = 0;
      if (auto nw = GetUI().GetNativeWindow(); nw && nw->window) {
        cosmic::launcher::GetWindowSizes(nw->window, w, h, lw, lh);
      }
      std::string error;
      const uint32_t target_w = metal_expected_width_ ? metal_expected_width_ : w;
      const uint32_t target_h = metal_expected_height_ ? metal_expected_height_ : h;
      if (!metal_backend_.Resize(target_w, target_h, error)) MetalFailure(error);
    }
  }

  void HandleWindowMinimized() {
    if ((metal_selected_ || metal_guest_selected_) && !metal_finished_) {
      std::string error;
      if (!metal_backend_.Resize(0, 0, error)) MetalFailure(error);
    }
  }

  void HandleWindowClose() {
    if (metal_selected_) {
      FinishMetal();
      return;
    }
    if (launcher_) {
      launcher_->Cancel();
      launcher_.reset();
    }
    if (game_.hooks.print_nativex_hook_telemetry &&
        (cosmic_settings_.test_ben10_d3d_hooks.Get() ||
         (game_.hooks.are_nativex_hooks_active && game_.hooks.are_nativex_hooks_active()))) {
      game_.hooks.print_nativex_hook_telemetry();
    }
    RequestShutdown();
  }

  struct MetalSchedule {
    std::mutex mutex;
    std::condition_variable condition;
    bool stop = false;
    std::atomic<bool> pending{false};
  };

  bool MetalFailure(const std::string& error) {
    if (metal_error_.empty()) metal_error_ = error;
    REXLOG_ERROR("[METAL_LIFECYCLE] {}", error);
    return false;
  }

  rex::Result<void> MetalFailureResult(const std::string& error) {
    MetalFailure(error);
    return rex::Err(rex::ErrorCategory::kRuntime, error);
  }

  void StopMetalProducer() {
    if (metal_schedule_) {
      {
        std::lock_guard guard(metal_schedule_->mutex);
        metal_schedule_->stop = true;
      }
      metal_schedule_->condition.notify_all();
    }
    if (metal_producer_.joinable()) metal_producer_.join();
    metal_schedule_.reset();
  }

  bool SetMetalWindowSize(uint32_t stage) {
    const uint32_t width = stage == 1 ? 960 : 1280;
    const uint32_t height = stage == 1 ? 540 : 720;
    auto native = GetUI().GetNativeWindow();
    if (!native || !native->window) return MetalFailure("No native window for Metal probe");
    uint32_t pixels_w = 0, pixels_h = 0, log_w = 0, log_h = 0;
    cosmic::launcher::GetWindowSizes(native->window, pixels_w, pixels_h, log_w, log_h);
    if (!pixels_w || !pixels_h) return MetalFailure("Initial Metal window has no physical area");
    metal_stage_ = stage;
    metal_expected_width_ = width;
    metal_expected_height_ = height;
    if (!cosmic::launcher::SetWindowLogicalSize(
            native->window, uint32_t(uint64_t(width) * log_w / pixels_w),
            uint32_t(uint64_t(height) * log_h / pixels_h))) {
      return MetalFailure("Cannot resize Metal lifecycle window");
    }
    cosmic::launcher::GetWindowSizes(native->window, pixels_w, pixels_h, log_w, log_h);
    return metal_backend_.Resize(pixels_w, pixels_h, metal_error_);
  }

  void FinishMetal() {
    if (metal_finished_) return;
    metal_finished_ = true;
    StopMetalProducer();
    std::string error;
    metal_cleanup_ = metal_backend_.Shutdown(error);
    if (!metal_cleanup_) MetalFailure(error);
    RequestShutdown();
  }

  void TickMetal() {
    if (metal_finished_) return;
    for (const auto& completion : metal_backend_.Poll()) {
      nlohmann::json frame = {{"frame", completion.frame},
                              {"width", completion.width},
                              {"height", completion.height},
                              {"pixels_match", completion.pixels_match},
                              {"error", completion.error}};
      metal_frames_ << frame.dump() << '\n';
      metal_frames_.flush();
      if (!completion.error.empty() || !completion.pixels_match) {
        MetalFailure(completion.error.empty() ? "Metal clear readback mismatch"
                                              : completion.error);
      }
      if (!metal_frames_) MetalFailure("Cannot write Metal frame evidence");
    }
    if (!metal_error_.empty()) {
      FinishMetal();
      return;
    }
    const auto stats = metal_backend_.statistics();
    const uint32_t per_stage = (metal_frame_limit_ ? metal_frame_limit_ : 24) / 3;
    const uint32_t stage = std::min<uint64_t>(2, stats.submitted / per_stage);
    if (stage != metal_stage_) {
      if (stats.in_flight) return;
      if (!SetMetalWindowSize(stage)) MetalFailure(metal_error_);
      return;
    }
    if (metal_frame_limit_ && stats.submitted >= metal_frame_limit_) {
      if (!stats.in_flight) {
        if (!metal_completed_at_) metal_completed_at_ = std::chrono::steady_clock::now();
        if (std::chrono::steady_clock::now() - *metal_completed_at_ >=
            std::chrono::milliseconds(250)) {
          FinishMetal();
        }
      }
      return;
    }
    uint32_t cur_w = 0, cur_h = 0, cur_lw = 0, cur_lh = 0;
    if (auto nw = GetUI().GetNativeWindow(); nw && nw->window) {
      cosmic::launcher::GetWindowSizes(nw->window, cur_w, cur_h, cur_lw, cur_lh);
    }
    if ((metal_frame_limit_ || stats.submitted < 24) &&
        (cur_w != metal_expected_width_ || cur_h != metal_expected_height_)) {
      return;
    }
    if (metal_sizes_.size() <= stage) {
      metal_sizes_.push_back({metal_expected_width_, metal_expected_height_});
    }
    const auto capture = stats.submitted == uint64_t(stage) * per_stage
                             ? metal_directory_ / ("capture-" + std::to_string(stage) + ".ppm")
                             : std::filesystem::path{};
    const uint32_t color = stage == 1 ? 0x0000FFFF : 0x00FF00FF;
    std::string error;
    if (metal_backend_.ClearPresent(color, capture, error) == cosmic::metal::SubmitResult::error) {
      MetalFailure(error);
    }
  }

  void StopStandaloneMetalVsync() {
    if (metal_vsync_running_.load(std::memory_order_acquire)) {
      // Callers have closed admission. Drain completion callbacks while the
      // title's physical mapping, vblank source and IRQ dispatcher still exist.
      std::lock_guard lock(GetExternalExecutorGate().mutex);
      std::string error;
      if (!metal_guest_.Synchronize(error)) {
        REXLOG_ERROR("[METAL_STANDALONE] Retirement drain failed: {}", error);
      }
    }
    metal_vsync_running_.store(false, std::memory_order_release);
    metal_irq_cv_.notify_all();
    metal_vsync_thread_.Reset();
    metal_guest_.SetVblankCounterSource(nullptr);
  }

  papaya::GameDescriptor game_;
  cosmic::CosmicSettings cosmic_settings_;
  std::atomic<bool> metal_vsync_running_{false};
  std::atomic<uint32_t> metal_vblank_counter_{0};
  std::mutex metal_irq_mutex_;
  std::condition_variable metal_irq_cv_;
  std::atomic<bool> metal_sync_worker_busy_{false};
  std::vector<cosmic::metal::GuestExecutor::SyncAction> metal_pending_sync_actions_;
  rex::ScopeGuard metal_vsync_thread_;
  UIListener ui_listener_{*this};
  rex::ScopeGuard ui_event_guard_;
  bool waiting_for_launcher_ = false;
  bool metal_guest_selected_ = false;
  // Declared before metal_guest_ so ~CosmicDestructApp() destroys metal_guest_
  // (draining Metal work) while metal_backend_'s device/queue are still alive.
  void FinishShaderWarmup() {
    if (!metal_warmup_.joinable()) return;
    metal_warmup_.join();
    cosmic::metal::FlushMetalWarmupWrites();
  }
  std::thread metal_warmup_;
  cosmic::metal::Backend metal_backend_;
  cosmic::metal::GuestExecutor metal_guest_;
  std::unique_ptr<MetalWriteListener> metal_write_listener_;
  rex::ScopeGuard metal_memory_watch_;
  struct ExternalExecutorGate {
    std::atomic<bool> shutting_down{false};
    std::mutex mutex;
    cosmic::metal::GuestExecutor* executor = nullptr;
  };
  static ExternalExecutorGate& GetExternalExecutorGate() {
    static auto* gate = new ExternalExecutorGate();  // outlives atexit(g_queue.Stop)
    return *gate;
  }
  bool metal_selected_ = false, metal_finished_ = false, metal_cleanup_ = false;
  bool metal_suspension_ = false;
  uint32_t metal_frame_limit_ = 0, metal_stage_ = 0;
  uint32_t metal_expected_width_ = 1280, metal_expected_height_ = 720;
  std::string metal_error_;
  std::filesystem::path metal_directory_;
  std::ofstream metal_frames_;
  std::vector<std::vector<uint32_t>> metal_sizes_;
  std::thread metal_producer_;
  std::shared_ptr<MetalSchedule> metal_schedule_;
  std::optional<std::chrono::steady_clock::time_point> metal_completed_at_;
  std::unique_ptr<cosmic::launcher::Host> launcher_;
  cosmic::saves::SaveHistoryWatcher save_history_watcher_;
  std::atomic<bool> capture_armed_{false};
  std::atomic<bool> capture_logged_{false};
};
