// vilgax_attacks - Papaya Multi-Game ReXGlue Target
// Ben 10: Alien Force — Vilgax Attacks (Xbox 360)

#include "generated/vilgax_attacks/vilgax_attacks_init.h"

#include "cosmic_destruct_app.h"
#include "macos_keyboard_ui.h"
#include "native_x_renderer_vilgax.h"

DECLARE_REX_FUNC(__imp__XamShowKeyboardUI);

REX_HOOK_RAW(sub_8241C3B0) {
  if (papaya::HandleMacosKeyboardUI(ctx, base)) return;
  __imp__XamShowKeyboardUI(ctx, base);
}

#include <rex/ppc/hook.h>

// Vilgax Attacks' save-game overlapped ReadFile callers (LR=0x821F37F4 and
// 0x821F4830) unconditionally call GetLastError() expecting ERROR_IO_PENDING
// (997) without checking whether ReadFile returned TRUE on synchronous
// completion. On real Xbox 360 hardware, overlapped HDD/MU reads return
// STATUS_PENDING (259 -> LastError=997) and the game polls GetOverlappedResult.
REX_EXTERN(__imp__sub_8241BDF0);
REX_EXTERN(__imp__sub_82420760);
REX_HOOK_RAW(sub_8241BDF0) {
  const uint32_t caller_lr = static_cast<uint32_t>(ctx.lr);
  __imp__sub_8241BDF0(ctx, base);
  if ((caller_lr == 0x821F37F4u || caller_lr == 0x821F4830u) && ctx.r3.u32 == 1) {
    const uint64_t saved_lr = ctx.lr;
    ctx.r3.u64 = 259;  // STATUS_PENDING -> RtlNtStatusToDosError -> ERROR_IO_PENDING (997)
    __imp__sub_82420760(ctx, base);
    ctx.lr = saved_lr;
    ctx.r3.u64 = 0;  // FALSE, matching async Xbox 360 overlapped ReadFile
  }
}

namespace {

const native_x_renderer::Profile* GetVilgaxNativeXProfile() {
  return &vilgax_attacks::GetVilgaxProfile();
}

constexpr papaya::GameDescriptor kVilgaxGame{
    .id = "vilgax_attacks",
    .display_name = "Ben 10: Alien Force — Vilgax Attacks",
    .window_prefix = "Papaya (Vilgax Attacks)",
    .save_dir_name = "vilgax_attacks",
    .game_dir_name = "game_vilgax",
    .supports_launcher = false,
    .hooks =
        {
            .get_nativex_profile = &GetVilgaxNativeXProfile,
            .set_nativex_hooks_active = &vilgax_attacks::SetVilgaxHooksActive,
            .are_nativex_hooks_active = &vilgax_attacks::AreVilgaxHooksActive,
            .print_nativex_hook_telemetry = &vilgax_attacks::PrintVilgaxHookTelemetry,
        },
};

class VilgaxAttacksTitleApp final : public CosmicDestructApp {
 public:
  VilgaxAttacksTitleApp() : CosmicDestructApp(kVilgaxGame, kPPCImageConfig) {}
};

}  // namespace

static int VilgaxAttacksMain(VilgaxAttacksTitleApp& app, const rex::CLIArgList& args) {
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

REX_TITLE_APP_MAIN(VilgaxAttacksTitleApp, VilgaxAttacksMain)
