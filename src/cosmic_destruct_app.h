// cosmic_destruct - ReXGlue Recompiled Project
//
// Customize your app by overriding virtual hooks from rex::app::TitleApp.

#pragma once

#include <rex/app/title_app.h>
#include <rex/guest.h>
#include <rex/kernel/title_runtime.h>
#include <rex/setting.h>
#include <rex/settings_registry.h>
#include <rex/ui/ui_event.h>

#include <atomic>
#include <chrono>
#include <condition_variable>
#include <filesystem>
#include <fstream>
#include <memory>
#include <mutex>
#include <optional>
#include <string>
#include <string_view>
#include <thread>
#include <vector>

#include "launcher_host.h"
#include "native_metal_backend.h"
#include "native_metal_guest.h"
#include "papaya_game.h"
#include "save_history.h"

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
  REX_SETTING(bool, direct_d3d9, true,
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
  ~CosmicDestructApp() override;

  rex::AppSysRequirements GetRequirements() const override;

  bool IsWaitingForLauncher() const { return waiting_for_launcher_; }
  bool IsMetalLifecycleProbe() const { return metal_selected_; }

  void ReleaseTitleHandles();
  std::filesystem::path GuestEvidenceDir() const;

 protected:
  [[nodiscard]] rex::Result<void> OnConfigure(rex::SettingsRegistry& settings) override;
  [[nodiscard]] rex::Result<void> OnInit() override;
  [[nodiscard]] rex::Result<void> OnTitleLaunch(rex::kernel::TitleRuntime& title) override;
  void OnShutdown() override;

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
    void OnUIEvent(const rex::ui::UIEvent& event) override;
    void OnInputEvent(rex::InputEvent&) override {}

   private:
    CosmicDestructApp& app_;
  };

  static bool ReadBoolSetting(std::string_view name, bool fallback);
  static double ReadDoubleSetting(std::string_view name, double fallback);
  static bool HiddenWindowEnabled();

  void ApplySavedConfigDirect();
  rex::Result<void> StartMetalLifecycleProbe();
  void HandleWindowResize();
  void HandleWindowMinimized();
  void HandleWindowClose();

  struct MetalSchedule {
    std::mutex mutex;
    std::condition_variable condition;
    bool stop = false;
    std::atomic<bool> pending{false};
  };

  bool MetalFailure(const std::string& error);
  rex::Result<void> MetalFailureResult(const std::string& error);
  void StopMetalProducer();
  bool SetMetalWindowSize(uint32_t stage);
  void FinishMetal();
  void TickMetal();
  void StopStandaloneMetalVsync();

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
  void FinishShaderWarmup();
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
  static ExternalExecutorGate& GetExternalExecutorGate();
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
