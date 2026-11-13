// cosmic_destruct - ReXGlue Recompiled Project
//
// Customize your app by overriding virtual hooks from rex::ReXApp.

#pragma once

#include <rex/cvar.h>
#include <rex/filesystem.h>
#include <rex/logging.h>
#include <rex/rex_app.h>
#include <rex/runtime.h>
#include <rex/system/interfaces/graphics.h>
#include <atomic>
#include <cstdlib>
#include <filesystem>
#include <fstream>
#include <vector>

#include "native_x_renderer_ben10.h"
#include "launcher_host.h"
#include "game_data_paths.h"
#include "settings_launch_overrides.h"

REXCVAR_DEFINE_BOOL(test_draw_observer, false, "Diagnostic",
                    "Test draw observer seam on startup");
REXCVAR_DEFINE_BOOL(test_native_handoff_failure, false, "Diagnostic",
                    "Test native presenter handoff and Xenos restoration on startup");
REXCVAR_DEFINE_BOOL(test_ben10_d3d_hooks, false, "Diagnostic",
                    "Enable Ben 10 D3D entry point hooks and telemetry validation");
REXCVAR_DECLARE(bool, native_x_renderer);
REXCVAR_DECLARE(bool, cosmic_launcher);
REXCVAR_DEFINE_STRING(cosmic_initial_game_data_root, "", "cosmicR",
                     "Developer launcher folder hint; does not lock the user's Game Files selector");

class CosmicDestructApp : public rex::ReXApp {
 public:
  using rex::ReXApp::ReXApp;

  static std::unique_ptr<rex::ui::WindowedApp> Create(
      rex::ui::WindowedAppContext& ctx) {
    return std::unique_ptr<CosmicDestructApp>(new CosmicDestructApp(ctx, "cosmic_destruct",
        PPCImageConfig));
  }

  bool SetupEnvironment() override {
    if (!rex::ReXApp::SetupEnvironment()) return false;
    if (REXCVAR_GET(cosmic_launcher)) {
      setenv("COSMICR_HUD_CONTROL", "launcher", 1);
      launcher_ = std::make_unique<cosmic::launcher::Host>();
      std::string error;
      if (!launcher_->Configure(rex::filesystem::GetExecutableFolder(), error)) {
        REXLOG_ERROR("[cosmic_launcher] {}", error);
        return false;
      }
    } else {
      const char* home = std::getenv("HOME");
      if (home) {
        auto config_path = std::filesystem::path(home) / "Library/Application Support/cosmicR/config.toml";
        if (std::filesystem::exists(config_path)) {
          try {
            std::ifstream in(config_path);
            std::string line;
            while (std::getline(in, line)) {
              if (line.find("metal_hud") != std::string::npos) {
                if (line.find("true") != std::string::npos || line.find("1") != std::string::npos) {
                  setenv("MTL_HUD_ENABLED", "1", 1);
                } else if (line.find("false") != std::string::npos || line.find("0") != std::string::npos) {
                  setenv("MTL_HUD_ENABLED", "0", 1);
                }
              } else if (line.find("frame_rate_mode") != std::string::npos) {
                if (line.find("240") != std::string::npos) {
                  cosmic::settings::ApplySavedLaunchFlag("video_mode_refresh_rate", "240.0");
                } else if (line.find("120") != std::string::npos) {
                  cosmic::settings::ApplySavedLaunchFlag("video_mode_refresh_rate", "120.0");
                } else if (line.find("60") != std::string::npos) {
                  cosmic::settings::ApplySavedLaunchFlag("video_mode_refresh_rate", "60.0");
                } else if (line.find("30") != std::string::npos) {
                  cosmic::settings::ApplySavedLaunchFlag("video_mode_refresh_rate", "30.0");
                }
              } else if (line.find("render_resolution") != std::string::npos) {
                if (line.find("1440p") != std::string::npos) {
                  cosmic::settings::ApplySavedLaunchFlag("native_x_renderer_resolution_scale", "2");
                } else if (line.find("1080p") != std::string::npos) {
                  cosmic::settings::ApplySavedLaunchFlag("native_x_renderer_resolution_scale", "1.5");
                } else if (line.find("720p") != std::string::npos) {
                  cosmic::settings::ApplySavedLaunchFlag("native_x_renderer_resolution_scale", "1");
                }
              }
            }
          } catch (...) {}
        }
      }
    }
    return true;
  }

  void OnConfigureFonts(ImFontAtlas* atlas) override {
    if (launcher_) launcher_->ConfigureFonts(atlas);
  }

  void OnCreateDialogs(rex::ui::ImGuiDrawer* drawer) override {
    if (launcher_) launcher_->CreateDialog(drawer, [this] { window()->RequestClose(); });
  }

  std::optional<rex::PathConfig> OnFinalizePaths(const rex::PathConfig& defaults,
      std::function<void(rex::PathConfig)> resume) override {
    if (!launcher_) return defaults;
    return launcher_->Finalize(defaults, std::move(resume), window(), [this](std::function<void()> action) {
      app_context().CallInUIThreadDeferred(std::move(action));
    });
  }

  void OnPostSetup() override {
    if (REXCVAR_GET(native_x_renderer)) {
      REXLOG_INFO("[cosmic_destruct] Opt-in NativeXRenderer backend requested, initializing...");
      const auto& profile = cosmic_destruct::GetBen10Profile();
      auto* gs = runtime() ? runtime()->graphics_system() : nullptr;
      auto* win = window();
      std::filesystem::path cache_root = runtime() ? runtime()->cache_root() : std::filesystem::path{};
      native_x_renderer::Initialize(profile, gs, win, cache_root);
      if (native_x_renderer::Renders()) {
        REXLOG_INFO("[cosmic_destruct] NativeXRenderer initialized and rendering on native swapchain");
      } else {
        REXLOG_WARN("[cosmic_destruct] NativeXRenderer failed to start, falling back to Xenos renderer");
      }
    }
    if (REXCVAR_GET(test_native_handoff_failure)) {
      REXLOG_INFO("[NATIVE_HANDOFF_TEST] Starting transactional native handoff test");
      auto* win = window();
      auto* gs = runtime() ? runtime()->graphics_system() : nullptr;
      if (win && gs && gs->presenter()) {
        void* native_handle = win->GetNativeWindowHandle();
        REXLOG_INFO("[NATIVE_HANDOFF_TEST] Window native handle (NSView): {:p}", native_handle);

        // Step 1: Detach Xenos presenter for native takeover
        REXLOG_INFO("[NATIVE_HANDOFF_TEST] Detaching Xenos presenter for native takeover...");
        win->SetPresenter(nullptr);

        // Step 2: Inject simulated native initialization failure
        REXLOG_WARN("[NATIVE_HANDOFF_TEST] Injected native backend initialization failure (simulated error)");

        // Step 3: Transactional recovery: restore Xenos presenter
        REXLOG_INFO("[NATIVE_HANDOFF_TEST] Restoring Xenos presenter fallback...");
        win->SetPresenter(gs->presenter());
        REXLOG_INFO("[NATIVE_HANDOFF_TEST] Xenos presenter restored successfully");
      }
    }

    if (REXCVAR_GET(test_draw_observer)) {
      struct ObserverState {
        std::atomic<uint32_t> count{0};
        rex::system::IGraphicsSystem* gs = nullptr;
      };
      static ObserverState state;
      state.gs = runtime() ? runtime()->graphics_system() : nullptr;
      if (state.gs) {
        state.gs->SetDrawObserver([](void* user, const rex::system::GpuDrawInfo& info) {
          auto* s = static_cast<ObserverState*>(user);
          uint32_t c = ++s->count;
          if (c <= 10) {
            REXLOG_INFO("[DRAW_OBSERVER_PROBE] draw #{} packet_addr={:08X} opcode={:02X} issued={} vs_hash={:016X} ps_hash={:016X}",
                        c, info.packet_address, info.opcode, info.issued, info.vertex_shader_hash, info.pixel_shader_hash);
          }
          if (c == 25) {
            REXLOG_INFO("[DRAW_OBSERVER_PROBE] reached 25 draws, unregistering observer");
            s->gs->SetDrawObserver(nullptr, nullptr);
            REXLOG_INFO("[DRAW_OBSERVER_PROBE] observer unregistered cleanly");
          }
        }, &state);
        REXLOG_INFO("[DRAW_OBSERVER_PROBE] registered draw observer on startup");
      }
    }

    if (REXCVAR_GET(test_ben10_d3d_hooks)) {
      REXLOG_INFO("[BEN10_D3D_HOOKS] Activating Ben 10 D3D entry points observer validation");
      cosmic_destruct::SetBen10HooksActive(true);

      auto* gs = runtime() ? runtime()->graphics_system() : nullptr;
      if (gs) {
        struct ObserverCorrState {
          std::atomic<uint32_t> draw_packet_count{0};
        };
        static ObserverCorrState corr_state;
        gs->SetDrawObserver([](void* user, const rex::system::GpuDrawInfo& info) {
          auto* s = static_cast<ObserverCorrState*>(user);
          uint32_t c = ++s->draw_packet_count;
          if (c <= 10 || (c % 500 == 0)) {
            REXLOG_INFO("[GPU_DRAW_CORRELATION] packet #{} addr={:08X} opcode={:02X} vs_hash={:016X} ps_hash={:016X}",
                        c, info.packet_address, info.opcode, info.vertex_shader_hash, info.pixel_shader_hash);
          }
        }, &corr_state);
      }
    }
  }

  void OnShutdown() override {
    if (launcher_) launcher_->Cancel();
    if (REXCVAR_GET(test_ben10_d3d_hooks) || cosmic_destruct::AreBen10HooksActive()) {
      cosmic_destruct::PrintBen10HookTelemetry();
    }
  }

  bool OnWindowCloseRequested() override {
    if (launcher_) launcher_->Cancel();
    if (REXCVAR_GET(test_ben10_d3d_hooks) || cosmic_destruct::AreBen10HooksActive()) {
      cosmic_destruct::PrintBen10HookTelemetry();
    }
    return true;
  }
  // void OnPostInitLogging() override {}
  // void OnPreSetup(rex::RuntimeConfig& config) override {}
  // void OnLoadXexImage(std::string& xex_image) override {}
  // void OnPostLoadXexImage() override {}
  // void OnPostSetup() override {}
  // void OnCreateDialogs(rex::ui::ImGuiDrawer* drawer) override {}
  // std::unique_ptr<rex::ui::ImGuiDialog> CreateAchievementsOverlay() override;
  // std::unique_ptr<rex::ui::AchievementNotificationDialog>
  // CreateAchievementNotificationDialog() override;
  // void OnShutdown() override {}

  // Finder / Dock launches pass no CLI args, so resolve a user-visible default
  // instead of a machine-specific absolute path: "cosmicR/game/" beside the app
  // (drop-in use) and ~/Library/Application Support/cosmicR/game/ (normal use).
  // tools/verify-game prints the paths it resolves so a mismatch is diagnosable.
  void OnConfigurePaths(rex::PathConfig& paths) override {
    if (paths.user_data_root.empty()) {
      auto exe = rex::filesystem::GetExecutableFolder();
      paths.user_data_root = exe / "userdata";
    }
    if (paths.game_data_root.empty()) {
      if (REXCVAR_GET(cosmic_launcher) && !REXCVAR_GET(cosmic_initial_game_data_root).empty())
        paths.game_data_root = REXCVAR_GET(cosmic_initial_game_data_root);
      const char* home = std::getenv("HOME");
      paths.game_data_root = cosmic::ResolveGameDataRoot(
          paths.game_data_root, rex::filesystem::GetExecutableFolder(), home ? home : "");
    }
  }

 private:
  std::unique_ptr<cosmic::launcher::Host> launcher_;
};
