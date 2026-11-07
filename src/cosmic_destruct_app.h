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
#include <vector>

#include "native_x_renderer_ben10.h"

REXCVAR_DEFINE_BOOL(test_draw_observer, false, "Diagnostic",
                    "Test draw observer seam on startup");
REXCVAR_DEFINE_BOOL(test_native_handoff_failure, false, "Diagnostic",
                    "Test native presenter handoff and Xenos restoration on startup");
REXCVAR_DEFINE_BOOL(test_ben10_d3d_hooks, false, "Diagnostic",
                    "Enable Ben 10 D3D entry point hooks and telemetry validation");
REXCVAR_DECLARE(bool, native_x_renderer);

class CosmicDestructApp : public rex::ReXApp {
 public:
  using rex::ReXApp::ReXApp;

  static std::unique_ptr<rex::ui::WindowedApp> Create(
      rex::ui::WindowedAppContext& ctx) {
    return std::unique_ptr<CosmicDestructApp>(new CosmicDestructApp(ctx, "cosmic_destruct",
        PPCImageConfig));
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
        cosmic_destruct::SetBen10HooksActive(true);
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
    if (REXCVAR_GET(test_ben10_d3d_hooks) || cosmic_destruct::AreBen10HooksActive()) {
      cosmic_destruct::PrintBen10HookTelemetry();
    }
  }

  bool OnWindowCloseRequested() override {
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
      for (const auto& candidate : GameDataCandidates()) {
        if (std::filesystem::is_regular_file(candidate / "default.xex")) {
          paths.game_data_root = candidate;
          break;
        }
      }
    }
  }

 private:
  static std::vector<std::filesystem::path> GameDataCandidates() {
    std::vector<std::filesystem::path> out;
    const auto exe = rex::filesystem::GetExecutableFolder();
    out.push_back(exe / "game");
    // Bare binary: <root>/out/<preset>/, so the repo's game/ is two levels up.
    out.push_back(exe / ".." / ".." / "game");
    out.push_back(exe / ".." / ".." / ".." / "game");
    const char* home = std::getenv("HOME");
    if (home != nullptr) {
      out.emplace_back(std::filesystem::path(home) / "Library" / "Application Support" /
                       "cosmicR" / "game");
    }
    return out;
  }
};
