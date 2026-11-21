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
#include <algorithm>
#include <atomic>
#include <chrono>
#include <cstdlib>
#include <filesystem>
#include <fstream>
#include <vector>
#include <condition_variable>
#include <mutex>
#include <thread>
#include <nlohmann/json.hpp>

#include "native_metal_backend.h"
#include "native_metal_color_ops.h"
#include "native_metal_guest.h"
#include "native_metal_scale.h"
#include "native_metal_census.h"
#include "native_metal_present.h"
#include "external_executor.h"

#include "native_x_renderer_ben10.h"
#include "rex/ui/flags.h"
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

REXCVAR_DEFINE_STRING(native_x_renderer_backend, "vulkan", "GPU",
                     "Native renderer backend: vulkan, or explicitly opted-in experimental Metal")
    .lifecycle(rex::cvar::Lifecycle::kInitOnly);
REXCVAR_DEFINE_BOOL(native_metal_lifecycle_probe, false, "Diagnostic",
                   "Synthetic native Metal lifecycle only; no guest execution")
    .lifecycle(rex::cvar::Lifecycle::kInitOnly);
REXCVAR_DEFINE_STRING(native_metal_probe_dir, "", "Diagnostic", "Metal probe artifact directory")
    .lifecycle(rex::cvar::Lifecycle::kInitOnly);
REXCVAR_DEFINE_UINT32(native_metal_probe_frames, 24, "Diagnostic",
                     "Hidden probe frames; zero means unlimited visible operation")
    .lifecycle(rex::cvar::Lifecycle::kInitOnly);
REXCVAR_DEFINE_BOOL(native_metal_probe_device_failure, false, "Diagnostic",
                   "Inject Metal device initialization failure")
    .lifecycle(rex::cvar::Lifecycle::kInitOnly);
REXCVAR_DEFINE_BOOL(native_metal_guest, false, "Diagnostic",
                   "Experimental authentic guest Metal executor; fails on unsupported contracts")
    .lifecycle(rex::cvar::Lifecycle::kInitOnly);
REXCVAR_DEFINE_STRING(native_metal_guest_dir, "", "Diagnostic", "Run-owned authentic Metal evidence")
    .lifecycle(rex::cvar::Lifecycle::kInitOnly);
REXCVAR_DEFINE_BOOL(native_metal_guest_retain_all, false, "Diagnostic",
                   "Keep every bulky per-command Metal dump (multi-GB); default keeps first 4 per kind, captured Presents and the failure")
    .lifecycle(rex::cvar::Lifecycle::kInitOnly);
REXCVAR_DEFINE_BOOL(native_metal_fast_path, true, "Performance",
                   "Fast real-time playback: bypass CPU readbacks, per-draw target blits, and routine file writes")
    .lifecycle(rex::cvar::Lifecycle::kInitOnly);
REXCVAR_DEFINE_BOOL(native_metal_defer_color_resolve, true, "Performance",
                   "Defer fast-mode GPU color resolve completion wait until submission boundaries")
    .lifecycle(rex::cvar::Lifecycle::kInitOnly);
REXCVAR_DEFINE_BOOL(native_metal_gpu_census, false, "Performance",
                   "Enable fine-grained Metal GPU census and submission telemetry")
    .lifecycle(rex::cvar::Lifecycle::kInitOnly);
REXCVAR_DEFINE_BOOL(native_metal_defer_full_clears, true, "Performance",
                   "Defer proven full-attachment clears into subsequent draw render passes")
    .lifecycle(rex::cvar::Lifecycle::kInitOnly);
REXCVAR_DEFINE_BOOL(native_metal_direct_single_color_resolve, true, "Performance",
                    "Copy single-sample RGBA8 directly into retained resolve textures")
    .lifecycle(rex::cvar::Lifecycle::kInitOnly);
REXCVAR_DEFINE_BOOL(native_metal_dedup_residency, true, "Performance",
                   "Deduplicate useResource declarations within encoder lifetime")
    .lifecycle(rex::cvar::Lifecycle::kInitOnly);
REXCVAR_DEFINE_STRING(native_metal_perf_profile, "full", "Performance",
                      "Native Metal optimization preset block: full (all accepted wins), safe (core fast path only), or off (reference)");
REXCVAR_DEFINE_BOOL(native_metal_pipelined_signal_gate, true, "Performance",
                    "Allow 1-frame producer/consumer pipelining at the GPU signal gate while keeping queries synchronous");
REXCVAR_DEFINE_UINT32(native_metal_metalfx_base_scale, 0, "Performance",
                      "Internal render scale (1 or 2) when MetalFX is enabled; 0 = auto");
REXCVAR_DECLARE(bool, hidden_window);

class CosmicDestructApp : public rex::ReXApp {
 public:
  using rex::ReXApp::ReXApp;
  ~CosmicDestructApp() override { StopMetalProducer(); }

  static std::unique_ptr<rex::ui::WindowedApp> Create(
      rex::ui::WindowedAppContext& ctx) {
    std::set_terminate([]() {
      try {
        std::exception_ptr e = std::current_exception();
        if (e) std::rethrow_exception(e);
      } catch (const std::exception& exc) {
        fprintf(stderr, "FATAL TERMINATE EXCEPTION: %s\n", exc.what());
      } catch (...) {
        fprintf(stderr, "FATAL TERMINATE UNKNOWN EXCEPTION\n");
      }
      abort();
    });
    return std::unique_ptr<CosmicDestructApp>(new CosmicDestructApp(ctx, "cosmic_destruct",
        PPCImageConfig));
  }

  std::filesystem::path GuestEvidenceDir() const {
    const auto dir_str = REXCVAR_GET(native_metal_guest_dir);
    if (!dir_str.empty()) return std::filesystem::path(dir_str);
    auto p = std::filesystem::temp_directory_path() / "cosmicR-metal";
    std::error_code ec;
    std::filesystem::create_directories(p, ec);
    return p;
  }

  bool SetupEnvironment() override {
    if (!rex::ReXApp::SetupEnvironment()) return false;
    const auto& backend = REXCVAR_GET(native_x_renderer_backend);
    const bool probe = REXCVAR_GET(native_metal_lifecycle_probe);
    metal_guest_selected_ = REXCVAR_GET(native_metal_guest);
    metal_selected_ = backend == "metal" && probe;
    if (backend != "vulkan" && backend != "metal")
      return MetalFailure("Unknown native renderer backend: " + backend);
    if (!REXCVAR_GET(cosmic_launcher)) {
      if (backend == "metal" && !probe && !metal_guest_selected_)
        return MetalFailure("Metal requires explicit lifecycle OR authentic guest opt-in");
      if (metal_guest_selected_ && (backend != "metal" || probe || !REXCVAR_GET(native_x_renderer)))
        return MetalFailure("Authentic Metal requires backend=metal, native_x_renderer=true, no synthetic probe");
    }
    if (probe && (!metal_selected_ || REXCVAR_GET(cosmic_launcher)))
      return MetalFailure("Metal lifecycle probe requires backend=metal and cosmic_launcher=false");
    if (metal_selected_) {
      metal_directory_ = REXCVAR_GET(native_metal_probe_dir);
      metal_frame_limit_ = REXCVAR_GET(native_metal_probe_frames);
      if (metal_directory_.empty()) return MetalFailure("Metal lifecycle probe requires an artifact directory");
      if (REXCVAR_GET(hidden_window) && (metal_frame_limit_ < 24 || metal_frame_limit_ > 240))
        return MetalFailure("Hidden Metal probe requires 24..240 frames");
      if (!REXCVAR_GET(hidden_window) && metal_frame_limit_)
        return MetalFailure("Visible Metal probe must be unlimited (native_metal_probe_frames=0)");
      return true;
    }
    if (REXCVAR_GET(cosmic_launcher)) {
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
              if (line.find("graphics_backend") != std::string::npos) {
                if (line.find("metal") != std::string::npos) {
                  cosmic::settings::ApplySavedLaunchFlag("native_x_renderer", "true");
                  cosmic::settings::ApplySavedLaunchFlag("native_x_renderer_backend", "metal");
                  cosmic::settings::ApplySavedLaunchFlag("native_metal_guest", "true");
                  cosmic::settings::ApplySavedLaunchFlag("native_metal_fast_path", "true");
                  cosmic::settings::ApplySavedLaunchFlag("native_metal_defer_color_resolve", "true");
                  cosmic::settings::ApplySavedLaunchFlag("native_metal_direct_single_color_resolve", "true");
                  cosmic::settings::ApplySavedLaunchFlag("native_metal_defer_full_clears", "true");
                  cosmic::settings::ApplySavedLaunchFlag("native_metal_dedup_residency", "true");
                  cosmic::settings::ApplySavedLaunchFlag("native_metal_compact_resolves", "true");
                  cosmic::settings::ApplySavedLaunchFlag("native_metal_discard_before_full_clear", "true");
                  cosmic::settings::ApplySavedLaunchFlag("native_metal_native_small_targets", "true");
                  cosmic::settings::ApplySavedLaunchFlag("native_metal_private_guest_textures", "true");
                  cosmic::settings::ApplySavedLaunchFlag("native_metal_compressed_resolves", "true");
                  cosmic::settings::ApplySavedLaunchFlag("native_x_renderer_specialize_texture_constants", "false");
                } else if (line.find("diligent") != std::string::npos || line.find("vulkan") != std::string::npos) {
                  cosmic::settings::ApplySavedLaunchFlag("native_x_renderer", "true");
                  cosmic::settings::ApplySavedLaunchFlag("native_x_renderer_backend", "vulkan");
                  cosmic::settings::ApplySavedLaunchFlag("native_metal_guest", "false");
                }
              } else if (line.find("metal_hud") != std::string::npos) {
                if (line.find("true") != std::string::npos || line.find("1") != std::string::npos) {
                  setenv("MTL_HUD_ENABLED", "1", 1);
                } else if (line.find("false") != std::string::npos || line.find("0") != std::string::npos) {
                  setenv("MTL_HUD_ENABLED", "0", 1);
                }
              } else if (line.find("frame_rate_mode") != std::string::npos) {
                if (line.find("240") != std::string::npos) {
                  cosmic::settings::ApplySavedLaunchFlag("video_mode_refresh_rate", "240.0");
                } else if (line.find("180") != std::string::npos) {
                  cosmic::settings::ApplySavedLaunchFlag("video_mode_refresh_rate", "180.0");
                } else if (line.find("120") != std::string::npos) {
                  cosmic::settings::ApplySavedLaunchFlag("video_mode_refresh_rate", "120.0");
                } else if (line.find("60") != std::string::npos) {
                  cosmic::settings::ApplySavedLaunchFlag("video_mode_refresh_rate", "60.0");
                } else if (line.find("30") != std::string::npos) {
                  cosmic::settings::ApplySavedLaunchFlag("video_mode_refresh_rate", "30.0");
                }
              } else if (line.find("metal_msaa") != std::string::npos) {
                if (line.find("2") != std::string::npos) cosmic::settings::ApplySavedLaunchFlag("native_metal_msaa", "2");
                else if (line.find("1") != std::string::npos) cosmic::settings::ApplySavedLaunchFlag("native_metal_msaa", "1");
                else cosmic::settings::ApplySavedLaunchFlag("native_metal_msaa", "0");
              } else if (line.find("metal_fx") != std::string::npos) {
                if (line.find("true") != std::string::npos) cosmic::settings::ApplySavedLaunchFlag("native_metal_metalfx", "true");
                else if (line.find("false") != std::string::npos) cosmic::settings::ApplySavedLaunchFlag("native_metal_metalfx", "false");
              } else if (line.find("audio_mute") != std::string::npos) {
                if (line.find("true") != std::string::npos) cosmic::settings::ApplySavedLaunchFlag("audio_mute", "true");
                else if (line.find("false") != std::string::npos) cosmic::settings::ApplySavedLaunchFlag("audio_mute", "false");
              } else if (line.find("render_resolution") != std::string::npos) {
                if (line.find("4k") != std::string::npos || line.find("4K") != std::string::npos) {
                  cosmic::settings::ApplySavedLaunchFlag("native_x_renderer_resolution_scale", "3");
                } else if (line.find("1440p") != std::string::npos) {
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

  void OnPreSetup(rex::RuntimeConfig& config) override {
    if (metal_selected_) {
      config.graphics.reset();
      config.gpu_plugin.clear();
    }
  }

  bool ConstructRuntime(const rex::PathConfig& paths) override {
    if (!metal_selected_) return rex::ReXApp::ConstructRuntime(paths);
    try {
      std::filesystem::create_directories(metal_directory_);
      metal_frames_.open(metal_directory_ / "frames.jsonl");
      if (!metal_frames_) return MetalFailure("Cannot open Metal frame evidence");
    } catch (const std::filesystem::filesystem_error& error) {
      return MetalFailure(error.what());
    }
    window()->SetTitle("cosmicR — synthetic native Metal lifecycle (no guest)");
    if (!metal_backend_.Initialize(window()->GetNativeWindowHandle(),
                                   window()->GetActualPhysicalWidth(),
                                   window()->GetActualPhysicalHeight(), metal_error_,
                                   REXCVAR_GET(native_metal_probe_device_failure)))
      return MetalFailure(metal_error_);
    REXLOG_INFO("[METAL_LIFECYCLE] device={} synthetic=true guest_started=false",
                metal_backend_.device_name());
    if (!metal_backend_.Resize(0, 0, metal_error_)) return MetalFailure(metal_error_);
    metal_suspension_ = metal_backend_.ClearPresent(0x00FF00FF, {}, metal_error_) ==
                        cosmic::metal::SubmitResult::suspended;
    if (!metal_suspension_) return MetalFailure("Zero-area drawable acquisition was not suspended");
    return SetMetalWindowSize(0);
  }

  void LaunchModule() override {
    if (!metal_selected_) {
      rex::ReXApp::LaunchModule();
      return;
    }
    metal_schedule_ = std::make_shared<MetalSchedule>();
    auto state = metal_schedule_;
    auto* context = &app_context();
    metal_producer_ = std::thread([this, state, context] {
      std::unique_lock lock(state->mutex);
      while (!state->condition.wait_for(lock, std::chrono::milliseconds(16),
                                       [&] { return state->stop; })) {
        if (state->pending.exchange(true)) continue;
        std::weak_ptr<MetalSchedule> weak = state;
        lock.unlock();
        context->CallInUIThreadDeferred([this, weak] {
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
  }

  void OnWindowPixelSizeChanged(uint32_t width, uint32_t height) override {
    if ((metal_selected_ || metal_guest_selected_) && !metal_finished_ && !metal_backend_.device_name().empty()) {
      std::string error;
      const uint32_t target_w = metal_expected_width_ ? metal_expected_width_ : width;
      const uint32_t target_h = metal_expected_height_ ? metal_expected_height_ : height;
      if (!metal_backend_.Resize(target_w, target_h, error)) MetalFailure(error);
    }
  }

  void OnWindowMinimized() override {
    if ((metal_selected_ || metal_guest_selected_) && !metal_finished_) {
      std::string error;
      if (!metal_backend_.Resize(0, 0, error)) MetalFailure(error);
    }
  }

  void OnWindowRestored() override {
    if ((metal_selected_ || metal_guest_selected_) && !metal_finished_)
      OnWindowPixelSizeChanged(window()->GetActualPhysicalWidth(), window()->GetActualPhysicalHeight());
  }

  void OnDpiScaleChanged(float) override {
    if ((metal_selected_ || metal_guest_selected_) && !metal_finished_)
      OnWindowPixelSizeChanged(window()->GetActualPhysicalWidth(), window()->GetActualPhysicalHeight());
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
    metal_guest_selected_ = REXCVAR_GET(native_metal_guest) && (REXCVAR_GET(native_x_renderer_backend) == "metal");
    if (metal_guest_selected_) {
      const std::string perf_profile = REXCVAR_GET(native_metal_perf_profile);
      if (perf_profile == "off" || perf_profile == "safe") {
        const bool safe_only = (perf_profile == "safe");
        for (const char* name : {
                 "native_metal_compact_resolves",
                 "native_metal_discard_before_full_clear",
                 "native_metal_native_small_targets",
                 "native_metal_private_guest_textures",
                 "native_metal_compressed_resolves",
                 "native_metal_defer_tiled_ram_scatter",
                 "native_metal_swizzle_rb_resolves",
                 "native_metal_blit_depth_resolves",
                 "native_metal_trust_dxt_write_watch",
                 "native_metal_pipelined_signal_gate"}) {
          rex::cvar::SetFlagByName(name, "false");
        }
        if (!safe_only) {
          for (const char* name : {
                   "native_metal_fast_path",
                   "native_metal_defer_color_resolve",
                   "native_metal_direct_single_color_resolve",
                   "native_metal_defer_full_clears",
                   "native_metal_dedup_residency"}) {
            rex::cvar::SetFlagByName(name, "false");
          }
        }
      }
      std::string error;
      window()->SetPresenter(nullptr);
      const double requested_scale = rex::cvar::Query<double>("native_x_renderer_resolution_scale");
      const bool use_metalfx = (rex::cvar::GetFlagByName("native_metal_metalfx") == "true");
      uint32_t metal_scale = 1u;
      if (!use_metalfx) {
        if (requested_scale >= 2.5) metal_scale = 3u;
        else if (requested_scale >= 1.75) metal_scale = 2u;
        else if (requested_scale >= 1.25) metal_scale = cosmic::metal::RenderScale::k1_5x;
      } else {
        const uint32_t base = REXCVAR_GET(native_metal_metalfx_base_scale);
        if (requested_scale >= 2.5) {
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
        REXLOG_WARN("[METAL_GUEST] render scale {} is not directly supported on Native Metal; clamping to {}",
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
        metal_expected_width_ = target_w;
        metal_expected_height_ = target_h;
        const uint32_t cur_w = window()->GetActualPhysicalWidth();
        const uint32_t cur_h = window()->GetActualPhysicalHeight();
        const uint32_t cur_log_w = window()->GetActualLogicalWidth();
        const uint32_t cur_log_h = window()->GetActualLogicalHeight();
        if (cur_w && cur_h && cur_log_w && cur_log_h) {
          window()->SetLogicalSize(
            uint32_t(uint64_t(target_w) * cur_log_w / cur_w),
            uint32_t(uint64_t(target_h) * cur_log_h / cur_h));
        } else {
          window()->SetLogicalSize(1280, 720);
        }
      }
      const uint32_t init_w = metal_expected_width_ ? metal_expected_width_ : window()->GetActualPhysicalWidth();
      const uint32_t init_h = metal_expected_height_ ? metal_expected_height_ : window()->GetActualPhysicalHeight();
      const auto guest_dir = GuestEvidenceDir();
      if (!metal_backend_.Initialize(window()->GetNativeWindowHandle(),
            init_w, init_h, error) ||
          !metal_guest_.Initialize(metal_backend_.borrowed_device(), metal_backend_.borrowed_queue(),
            guest_dir, error) ||
          !native_x_renderer::renderer::InstallExternalExecutor({&metal_guest_,
            [](void* user, const native_x_renderer::Command& c, std::string& e) {
              return static_cast<cosmic::metal::GuestExecutor*>(user)->Execute(c, e);
            }})) {
        REXLOG_ERROR("[METAL_GUEST] initialization failed: {}", error);
        std::abort();
      }
      metal_guest_.SetRetainAllEvidence(REXCVAR_GET(native_metal_guest_retain_all));
      metal_guest_.SetFastPath(REXCVAR_GET(native_metal_fast_path));
      if(!metal_guest_.SetRenderScale(metal_scale,error)){
        REXLOG_ERROR("[METAL_GUEST] unsupported fixed render scale {}: {}",metal_scale,error);
        std::abort();
      }
      metal_guest_.SetDeferColorResolve(REXCVAR_GET(native_metal_defer_color_resolve));
      metal_guest_.SetGpuCensusEnabled(REXCVAR_GET(native_metal_gpu_census));
      metal_guest_.SetDeferFullClears(REXCVAR_GET(native_metal_defer_full_clears));
      metal_guest_.SetResidencyDedupEnabled(REXCVAR_GET(native_metal_dedup_residency));
      metal_guest_.SetDirectSingleColorResolve(REXCVAR_GET(native_metal_direct_single_color_resolve));
      SetGuestFrameStats([this]() -> rex::ui::FrameStats {
        const auto s = metal_guest_.GetFrameStats();
        return rex::ui::FrameStats{
          .frame_time_ms = s.frame_time_ms,
          .fps = s.fps,
          .frame_count = s.frame_count,
        };
      });
      auto* memory=runtime()->memory();
      metal_guest_.SetGuestMemory(memory?memory->physical_membase():nullptr);
      if(memory){
        metal_memory_watch_=memory->RegisterPhysicalMemoryInvalidationCallback(
          [](void* context,uint32_t address,uint32_t length,bool)->std::pair<uint32_t,uint32_t>{
            static_cast<cosmic::metal::GuestExecutor*>(context)->NotifyCpuWrite(address,length);
            return {address,length};
          },&metal_guest_);
        metal_guest_.SetCpuWriteWatch([memory](uint32_t address,uint32_t size){
          memory->EnablePhysicalMemoryAccessCallbacks(address,size,true,false);
        });
      }
      auto* membase = memory ? memory->TranslatePhysical(0) : nullptr;
      metal_guest_.SetGuestDirectWriter([memory, membase](uint32_t address, uint32_t word) {
        if(!membase || address >= 0x20000000u - 4) return false;
        *reinterpret_cast<uint32_t*>(membase + address) = word;
        return true;
      });
      metal_guest_.SetPresenter([memory](uint32_t address) {
        return memory ? memory->GetPhysicalAddress(address) : UINT32_MAX;
      }, [this,membase](const cosmic::metal::FrontBuffer& front, std::span<const uint8_t> rgba,
                void* front_texture,
                const std::filesystem::path& dir, bool& displayed, std::string& error) {
        displayed=false;
        using PresentClock=std::chrono::steady_clock;
        const uint64_t guest_frame = cosmic::metal::MetalGpuCensus::encoding_frame_id;
        const auto present_start=PresentClock::now();
        auto elapsed=[](auto start){return std::chrono::duration<double,std::milli>(PresentClock::now()-start).count();};
        double dispatch_ms=0,poll_ms=0,compose_ms=0,submit_ms=0,capture_wait_ms=0;
        bool nonblack=false;
        uint32_t nonblack_count=0;
        const auto capture_root=GuestEvidenceDir();
        std::vector<uint8_t> oracle_rgba;
        // CPU decoding is retained for explicit startup evidence discovery and
        // captured-frame comparison only. Normal frames use the compute decoder.
        const bool fast_present=REXCVAR_GET(native_metal_fast_path)&&!REXCVAR_GET(native_metal_guest_retain_all);
        // Mailbox coalescing: presents are the only place the guest can be
        // throttled by the compositor (CAMetalLayer hands back one drawable per
        // vsync). Coalesce fast presents to the guest video mode rate with a
        // small slack so the layer never exhausts its pool; the guest continues
        // uncapped either way. Frames in between are simply not displayed.
        const bool decode_oracle=metal_backend_.statistics().submitted<=2 || (!fast_present && (
          !std::filesystem::exists(capture_root/"metal-video-window-capture.json") ||
          (metal_backend_.statistics().presentation_callbacks>500 && !std::filesystem::exists(capture_root/"metal-title-window-capture.json"))));
        if (fast_present && !decode_oracle) {
          uint32_t w = metal_backend_.width();
          uint32_t h = metal_backend_.height();
          if (w == 0 || h == 0) return true;
          rex::system::GammaRamp ramp{};
          auto* graphics=runtime()->graphics_system();
          std::array<uint32_t,256> gamma{};
          if(graphics&&graphics->GetGammaRamp(ramp))std::copy(std::begin(ramp.table),std::end(ramp.table),gamma.begin());
          float scale=std::min(float(w)/front.width,float(h)/front.height);
          uint32_t rect_w=uint32_t(float(front.width)*scale),rect_h=uint32_t(float(front.height)*scale);
          float letterbox[4]={float((w-rect_w)/2),float((h-rect_h)/2),float(rect_w),float(rect_h)};
          std::vector<uint8_t> fallback_rgba;
          if (!front_texture && membase) {
            cosmic::metal::ReadFrontBufferPixels(front, {reinterpret_cast<const uint8_t*>(membase), 0x20000000u}, fallback_rgba, error);
          }
          std::vector<uint8_t> bgra;
          auto result=metal_backend_.PresentQuad(fallback_rgba,front.width,front.height,front.swizzle,gamma,letterbox,bgra,std::filesystem::path(),error,&front,front_texture,guest_frame);
          if (result == cosmic::metal::SubmitResult::submitted) {
            displayed = true;
          }
          // Not submitted means the guest frame was never handed to the
          // compositor. Do not treat that as displayed, and keep it out of the
          // error path (mailbox backpressure is normal). The periodic
          // [METAL_PRESENT] line reports the cumulative drop counters.
          // Publish display truth so the HUD and frame log show the same
          // cadence the window does, not the guest submit rate.
          const auto display=metal_backend_.displayMetrics(1.0);
          metal_guest_.SetDisplayStats(display.fps, display.frame_time_ms,
                                       display.presented, display.coalesced,
                                       display.last_interval_ms);
          static std::atomic<uint64_t> presents_seen{0};
          if (++presents_seen % 1024 == 0) {
            const auto stats=metal_backend_.statistics();
            REXLOG_INFO("[METAL_PRESENT] submits={} completed={} presented={} coalesced={} busy_slots={} no_drawable={} pacing_timeouts={} displayed_fps={:.1f} displayed_ms={:.2f} on_glass_ms={:.2f}",
                        stats.submitted, stats.completed, stats.presented,
                        stats.coalesced_presents, stats.dropped_busy_slots,
                        stats.dropped_no_drawable, stats.pacing_timeouts,
                        display.fps, display.frame_time_ms, display.last_interval_ms);
          }
          error.clear();
          return true;
        }
        auto oracle_front=front;
        if(front_texture && decode_oracle && metal_guest_.GetRenderScale()>1){
          // Validate composition against the actual high-resolution source. Guest
          // RAM retains its original dimensions and one representative host texel.
          const cosmic::metal::RenderScale rs{metal_guest_.GetRenderScale()};
          oracle_front.width = rs.HostCoord(oracle_front.width);
          oracle_front.height = rs.HostCoord(oracle_front.height);
          std::vector<uint32_t> words;
          if(!cosmic::metal::ReadColor(metal_backend_.borrowed_device(),metal_backend_.borrowed_queue(),front_texture,
              {0,0,oracle_front.width,oracle_front.height},-1,false,words,error))return false;
          oracle_rgba.resize(words.size()*sizeof(uint32_t));
          std::memcpy(oracle_rgba.data(),words.data(),oracle_rgba.size());
          rgba=oracle_rgba;
        }else if(rgba.empty() && decode_oracle){
          if(!cosmic::metal::ReadFrontBufferPixels(front,{reinterpret_cast<const uint8_t*>(membase),0x20000000u},oracle_rgba,error))return false;
          rgba=oracle_rgba;
        }
        rex::system::GammaRamp ramp{};
        auto* graphics=runtime()->graphics_system();
        std::array<uint32_t,256> gamma{};
        if(graphics&&graphics->GetGammaRamp(ramp)){
          std::copy(std::begin(ramp.table),std::end(ramp.table),gamma.begin());
        }
        bool retain_gamma = !fast_present;
        if(retain_gamma) {
          std::filesystem::create_directories(dir);
          std::ofstream gamma_file(dir/"gamma-table.bin",std::ios::binary);
          gamma_file.write(reinterpret_cast<const char*>(gamma.data()),sizeof(gamma));gamma_file.close();
          if(!gamma_file){error="Present gamma evidence write failed";return false;}
        }
        bool submitted=false,complete=false;uint64_t before=0,before_callbacks=0;uint32_t number=0;
        bool present_skipped=false;
        const auto deadline=std::chrono::steady_clock::now()+std::chrono::seconds(10);
        while(std::chrono::steady_clock::now()<deadline){
          const auto dispatch_start=PresentClock::now();
          bool ui_ok=app_context().CallInUIThreadSynchronous([&] {
            const auto poll_start=PresentClock::now();
            auto completions=metal_backend_.Poll();poll_ms+=elapsed(poll_start);
            for(const auto& c:completions) {
              if(!c.error.empty()||!c.pixels_match)error=c.error.empty()?"guest drawable readback mismatch":c.error;
              else {
                complete=true;
                if(retain_gamma) std::ofstream(dir/"surface.txt")<<metal_backend_.surface_description();
                if(metal_backend_.statistics().submitted==1) {
                  const auto root=GuestEvidenceDir();
                  std::ofstream ready(root/"metal-present-ready.json");ready<<nlohmann::json({{"window_number",metal_backend_.window_number()},{"directory",dir.string()}}).dump();
                }
              }
            }
            if(!error.empty()||submitted)return;
            uint32_t w=metal_expected_width_?metal_expected_width_:window()->GetActualPhysicalWidth();
            uint32_t h=metal_expected_height_?metal_expected_height_:window()->GetActualPhysicalHeight();
            if(!metal_backend_.Resize(w,h,error))return;

            before=metal_backend_.statistics().presented;
            before_callbacks=metal_backend_.statistics().presentation_callbacks;
            const auto submit_start=PresentClock::now();
            auto current_stats = metal_backend_.statistics();
            const bool title_capture=(nonblack_count>100000)&&(before_callbacks>500)&&!std::filesystem::exists(capture_root/"metal-title-window-capture.json");
            const bool video_capture=(nonblack_count>100000)&&!std::filesystem::exists(capture_root/"metal-video-window-capture.json");
            const bool content_capture=nonblack&&!std::filesystem::exists(capture_root/"metal-content-window-capture.json");
            const std::filesystem::path capture_path = (decode_oracle && (current_stats.submitted <= 2 || content_capture || video_capture || title_capture)) ? (dir/"drawable.ppm") : std::filesystem::path{};
            if(!capture_path.empty())std::filesystem::create_directories(dir);

            cosmic::metal::SubmitResult result = cosmic::metal::SubmitResult::error;
            {
              float scale=std::min(float(w)/front.width,float(h)/front.height);
              uint32_t rect_w=uint32_t(float(front.width)*scale),rect_h=uint32_t(float(front.height)*scale);
              float letterbox[4] = {float((w-rect_w)/2),float((h-rect_h)/2),float(rect_w),float(rect_h)};
              std::vector<uint8_t> bgra;
              if(!capture_path.empty()) {
                const auto compose_start=PresentClock::now();
                const bool composed=cosmic::metal::ComposeFrontBuffer(oracle_front,rgba,gamma,w,h,bgra,error);
                compose_ms+=elapsed(compose_start);if(!composed)return;
              }
              if(front_texture){
                result=metal_backend_.PresentQuad({},front.width,front.height,front.swizzle,gamma,letterbox,bgra,capture_path,error,&front,front_texture,guest_frame);
              } else {
                std::vector<uint32_t> addresses;
                if(!cosmic::metal::FrontBufferAddresses(front,0x20000000u,addresses,error))return;
                const auto last=*std::max_element(addresses.begin(),addresses.end());
                const auto* raw= reinterpret_cast<const uint8_t*>(membase)+front.physical_address;
                result=metal_backend_.PresentQuad({raw,size_t(last-front.physical_address)+4},front.width,front.height,front.swizzle,gamma,letterbox,bgra,capture_path,error,&front,nullptr,guest_frame);
              }
            }
            submit_ms+=elapsed(submit_start);
            if(result==cosmic::metal::SubmitResult::busy){
              // Mailbox semantics: drawable-pool backpressure must not stall
              // the guest. Skip this frame's presentation — WindowServer
              // composites whatever the drawable pool frees. Only fast present
              // mode may skip; capture/oracle runs keep the retry behaviour.
              if(fast_present && !decode_oracle)present_skipped=true;
              error.clear();return;
            }
            if(result!=cosmic::metal::SubmitResult::submitted){if(error.empty())error="guest drawable suspended";return;}
            submitted=true;number=metal_backend_.window_number();
          });
          dispatch_ms+=elapsed(dispatch_start);
          if(!ui_ok){error="Present UI dispatch failed";return false;}
          if(!error.empty())return false;
          if(present_skipped)return true;
          // FIFO queue ordering protects the resolved source. Completion and
          // drawable errors are collected by Poll on subsequent submissions.
          if(submitted && fast_present && !decode_oracle)return true;
          if (decode_oracle) {
            metal_backend_.WaitForPresentation(before_callbacks, std::chrono::milliseconds(200));
          }
          auto stats=metal_backend_.statistics();
          if(complete && (stats.presentation_callbacks>before_callbacks || stats.completed >= stats.submitted)){
            displayed=stats.presented>before || (REXCVAR_GET(hidden_window) && stats.completed >= stats.submitted);
            if(retain_gamma) {
              std::ofstream evidence(dir/"presentation.json");evidence<<nlohmann::json({{"gpu_completed",true},{"readback_matches_upload",true},{"positive_presented_time",displayed},{"presentation_outcome",displayed?"displayed":"not_displayed"},{"presentation_callbacks",stats.presentation_callbacks},{"last_presented_time",stats.last_presented_time},{"submitted",stats.submitted},{"completed",stats.completed},{"presented",stats.presented},{"window_number",number},{"gamma_version",ramp.version},{"alpha_oracle_verified",false}}).dump(2);evidence.close();
              if(!evidence){error="Present completion evidence write failed";return false;}
            }
            if(!displayed)REXLOG_WARN("[METAL_GUEST_PRESENT] GPU completed but drawable was not displayed (presentedTime=0)");
            // The managed diagnostic captures this exact retained window
            // before the next unsupported guest command can terminate the process.
            const bool title_capture=displayed&&(nonblack_count>100000)&&(before_callbacks>500)&&!std::filesystem::exists(capture_root/"metal-title-window-capture.json");
            const bool video_capture=displayed&&(nonblack_count>100000)&&!std::filesystem::exists(capture_root/"metal-video-window-capture.json");
            const bool content_capture=displayed&&nonblack&&!std::filesystem::exists(capture_root/"metal-content-window-capture.json");
            // Only managed hidden runs service screenshot requests. Visible
            // interactive playback must not wait for an absent capture worker.
            if(REXCVAR_GET(hidden_window) && (stats.submitted==1 || (displayed && before==0) || content_capture || video_capture || title_capture)) {
              const auto capture_start=PresentClock::now();
              const auto root=capture_root;
              const std::string stem=title_capture?"metal-title-":video_capture?"metal-video-":content_capture?"metal-content-":(displayed&&before==0)?"metal-positive-":"metal-";
              const auto ready_path=root/(stem+"present-ready.json");
              const auto receipt_path=root/(stem+"window-capture.json");
              auto temp=ready_path;temp+=".tmp";
              std::ofstream ready(temp);ready<<nlohmann::json({{"window_number",number},{"directory",dir.string()},{"positive_presented_time",displayed}}).dump();ready.close();
              if(!ready){error="managed window capture request write failed";return false;}
              std::filesystem::rename(temp,ready_path);
              const auto capture_deadline=std::chrono::steady_clock::now()+std::chrono::seconds(10);
              nlohmann::json receipt;
              bool parsed=false;
              std::string parse_error;
              while(std::chrono::steady_clock::now()<capture_deadline){
                if(std::filesystem::exists(receipt_path)){
                  try {
                    std::ifstream rf(receipt_path);
                    if(rf && rf.peek()!=std::ifstream::traits_type::eof()){
                      receipt=nlohmann::json::parse(rf);
                      parsed=true;
                      break;
                    }
                  } catch(const std::exception& e){
                    parse_error=e.what();
                  }
                }
                std::this_thread::sleep_for(std::chrono::milliseconds(10));
              }
              if(!parsed){
                if(!std::filesystem::exists(receipt_path)){error="managed window capture acknowledgement missing";return false;}
                error="invalid managed window capture receipt: "+parse_error;return false;
              }
              if(receipt.at("returncode")!=0 || receipt.at("exists")!=true){error="managed window capture failed; inspect "+receipt_path.filename().string();return false;}
              capture_wait_ms+=elapsed(capture_start);
            }
            if(retain_gamma) {
              std::ofstream timing_file(dir/"present-timing.json");
              timing_file<<nlohmann::json({{"total_ms",elapsed(present_start)},{"ui_dispatch_inclusive_ms",dispatch_ms},{"poll_readback_validation_and_dump_ms",poll_ms},
                {"compose_ms",compose_ms},{"acquire_upload_encode_submit_ms",submit_ms},{"window_capture_wait_ms",capture_wait_ms},
                {"positive_presentation",displayed},{"note","UI dispatch includes poll/compose/submit; do not add parent and children. CPU wall times, not GPU execution."}}).dump(2);
              timing_file.close();if(!timing_file){error="Present timing evidence write failed";return false;}
            }
            return true;
          }
          if (submitted && !complete) {
            metal_backend_.WaitForPresentation(before_callbacks, std::chrono::milliseconds(2));
          } else {
            std::this_thread::sleep_for(std::chrono::microseconds(200));
          }
        }
        auto stats=metal_backend_.statistics();
        std::ofstream evidence(dir/"presentation.json");evidence<<nlohmann::json({{"gpu_completed",complete},{"readback_matches_upload",complete},{"positive_presented_time",stats.presented>before},{"submitted",stats.submitted},{"completed",stats.completed},{"presented",stats.presented},{"presentation_callbacks",stats.presentation_callbacks},{"last_presented_time",stats.last_presented_time},{"window_number",number}}).dump(2);
        error=submitted?"Present GPU completion/positive drawable presentation timed out":"Present drawable acquisition timed out";
        return false;
      });
      window()->SetTitle("cosmicR — experimental authentic Metal (fail-closed)");
      REXLOG_INFO("[METAL_GUEST] synthetic=false device={}", metal_backend_.device_name());
    }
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
    if(metal_memory_watch_){
      runtime()->memory()->UnregisterPhysicalMemoryInvalidationCallback(metal_memory_watch_);
      metal_memory_watch_=nullptr;metal_guest_.SetCpuWriteWatch({});
    }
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
        nlohmann::json result = {{"schema", 1}, {"backend", "metal"}, {"synthetic", true},
          {"guest_started", false}, {"success", success}, {"cleanup_complete", metal_cleanup_},
          {"submitted", stats.submitted}, {"completed", stats.completed},
          {"presented", stats.presented}, {"in_flight", stats.in_flight},
          {"sizes", metal_sizes_}, {"suspension_verified", metal_suspension_},
          {"error", metal_error_}};
        std::ofstream output(metal_directory_ / "metal-lifecycle.json");
        output << result.dump(2) << '\n';
        if (!output) REXLOG_ERROR("[METAL_LIFECYCLE] Failed to write lifecycle result");
      }
      REXLOG_INFO("[METAL_LIFECYCLE] success={} submitted={} completed={} presented={} cleanup={}",
                  success, stats.submitted, stats.completed, stats.presented, metal_cleanup_);
      return;
    }
    if (launcher_) launcher_->Cancel();
    if (REXCVAR_GET(test_ben10_d3d_hooks) || cosmic_destruct::AreBen10HooksActive()) {
      cosmic_destruct::PrintBen10HookTelemetry();
    }
  }

  bool OnWindowCloseRequested() override {
    if (metal_selected_) {
      FinishMetal();
      return false;
    }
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
  bool metal_guest_selected_ = false;
  cosmic::metal::GuestExecutor metal_guest_;
  void* metal_memory_watch_=nullptr;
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
    const uint32_t pixels_w = window()->GetActualPhysicalWidth();
    const uint32_t pixels_h = window()->GetActualPhysicalHeight();
    if (!pixels_w || !pixels_h) return MetalFailure("Initial Metal window has no physical area");
    metal_stage_ = stage;
    metal_expected_width_ = width;
    metal_expected_height_ = height;
    if (!window()->SetLogicalSize(
          uint32_t(uint64_t(width) * window()->GetActualLogicalWidth() / pixels_w),
          uint32_t(uint64_t(height) * window()->GetActualLogicalHeight() / pixels_h)))
      return MetalFailure("Cannot resize Metal lifecycle window");
    return metal_backend_.Resize(window()->GetActualPhysicalWidth(),
                                 window()->GetActualPhysicalHeight(), metal_error_);
  }

  void FinishMetal() {
    if (metal_finished_) return;
    metal_finished_ = true;
    StopMetalProducer();
    std::string error;
    metal_cleanup_ = metal_backend_.Shutdown(error);
    if (!metal_cleanup_) MetalFailure(error);
    app_context().RequestDeferredQuit();
  }

  void TickMetal() {
    if (metal_finished_) return;
    for (const auto& completion : metal_backend_.Poll()) {
      nlohmann::json frame = {{"frame", completion.frame}, {"width", completion.width},
        {"height", completion.height}, {"pixels_match", completion.pixels_match},
        {"error", completion.error}};
      metal_frames_ << frame.dump() << '\n';
      metal_frames_.flush();
      if (!completion.error.empty() || !completion.pixels_match)
        MetalFailure(completion.error.empty() ? "Metal clear readback mismatch" : completion.error);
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
        if (std::chrono::steady_clock::now() - *metal_completed_at_ >= std::chrono::milliseconds(250))
          FinishMetal();
      }
      return;
    }
    if ((metal_frame_limit_ || stats.submitted < 24) &&
        (window()->GetActualPhysicalWidth() != metal_expected_width_ ||
         window()->GetActualPhysicalHeight() != metal_expected_height_))
      return;
    if (metal_sizes_.size() <= stage)
      metal_sizes_.push_back({metal_expected_width_, metal_expected_height_});
    const auto capture = stats.submitted == uint64_t(stage) * per_stage ?
                         metal_directory_ / ("capture-" + std::to_string(stage) + ".ppm") :
                         std::filesystem::path{};
    const uint32_t color = stage == 1 ? 0x0000FFFF : 0x00FF00FF;
    std::string error;
    if (metal_backend_.ClearPresent(color, capture, error) == cosmic::metal::SubmitResult::error) {
      MetalFailure(error);
    }
  }

  cosmic::metal::Backend metal_backend_;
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
};
