// cosmic_destruct - ReXGlue Recompiled Project

#include "generated/default/cosmic_destruct_init.h"

#include "cosmic_destruct_app.h"
#include "high_fps_fixes.h"
#include "macos_keyboard_ui.h"
#include "native_x_renderer_ben10.h"

DECLARE_REX_FUNC(__imp__XamShowKeyboardUI);

REX_HOOK_RAW(sub_82473728) {
  if (papaya::HandleMacosKeyboardUI(ctx, base)) return;
  __imp__XamShowKeyboardUI(ctx, base);
}

namespace {

const native_x_renderer::Profile* GetCosmicNativeXProfile() {
  return &cosmic_destruct::GetBen10Profile();
}

constexpr papaya::GameDescriptor kCosmicDestructGame{
    .id = "cosmic_destruct",
    .display_name = "Ben 10: Ultimate Alien — Cosmic Destruction",
    .window_prefix = "Papaya — Cosmic Destruction",
    .save_dir_name = "cosmic_destruct",
    .game_dir_name = "game",
    .supports_launcher = true,
    .hooks =
        {
            .set_high_fps_fixes_enabled = &cosmic::SetHighFpsFixesEnabled,
            .set_draw_distance_scale = &cosmic::SetDrawDistanceScale,
            .print_high_fps_fixes_summary = &cosmic::PrintHighFpsFixesSummary,
            .get_nativex_profile = &GetCosmicNativeXProfile,
            .set_nativex_hooks_active = &cosmic_destruct::SetBen10HooksActive,
            .are_nativex_hooks_active = &cosmic_destruct::AreBen10HooksActive,
            .print_nativex_hook_telemetry = &cosmic_destruct::PrintBen10HookTelemetry,
            .start_d3d9_oracle = &cosmic_destruct::StartD3D9Oracle,
            .set_direct_d3d9 = &cosmic_destruct::SetDirectD3D9,
        },
};

class CosmicDestructTitleApp final : public CosmicDestructApp {
 public:
  CosmicDestructTitleApp() : CosmicDestructApp(kCosmicDestructGame, kPPCImageConfig) {}
};

}  // namespace

static int CosmicDestructMain(CosmicDestructTitleApp& app, const rex::CLIArgList& args) {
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
  if (app.Init(args)) {
    while (app.IsWaitingForLauncher() && app.RunFrame()) {
    }
    if (!rex::app::IsShutdownRequested()) {
      if (app.IsMetalLifecycleProbe()) {
        app.Run();
      } else if (app.LaunchTitle()) {
        app.Run();
      }
    }
  }
  app.ReleaseTitleHandles();
  return app.Shutdown();
}

REX_TITLE_APP_MAIN(CosmicDestructTitleApp, CosmicDestructMain)
