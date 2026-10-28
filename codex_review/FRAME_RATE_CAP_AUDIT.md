# Frame-rate controls checked — 2026-10-28

The inspected runtime has one explicit 60 Hz default relevant to this run:
`video_mode_refresh_rate` in `src/ui/window.cpp`. `VdQueryVideoMode` reports
that value to the guest, and `GraphicsSystem::Setup` uses it to schedule guest
vblank interrupts. Temporarily configuring 90 changes guest-visible display
timing; it is not solely a host presentation cap.

Other inspected controls:

- `vsync` defaults false in `src/graphics/command_processor.cpp`. Its
  WAIT_REG_MEM path yields rather than taking the configured sleep when false.
  The vblank worker still uses the configured video-mode refresh regardless.
- `Presenter::WaitForUITickFromUIThread` contains its wait under a Windows-only
  compile guard. It is not an additional 60 Hz limiter on macOS.
- The windowed experiment selected Vulkan IMMEDIATE presentation. macOS window
  callbacks/display scheduling can still affect presentation; IMMEDIATE does
  not guarantee unconstrained hardware throughput.
- The app's custom `src/main.cpp` had no additional frame-rate limiter in the
  scoped search. Guest clock scaling was not changed.

Runtime corroboration: job `680f71c693814efd902798d2adc32f27`, configured
90 Hz, logged 90.0 guest swaps/s at 11.11–11.12 ms during part of the route.
Thus no unconditional runtime-wide 60 FPS ceiling applied to that interval.
Later intervals slowed to about 31 swaps/s; raising a cap does not guarantee
the GPU/CPU can sustain it, and the old route had not skipped the cutscene.
The proposed 90 Hz A/B was superseded by the user's request to record v3.

The visible 1280×720 logical window had a **2560×1440 Retina swapchain**,
while guest rendering remained scale 1. Do not compare its presenter workload
directly with the earlier hidden 1280×720 swapchain runs.

No claim is made that every game-side frame cap has been ruled out. Original
guest branches, swap/vblank waits and delta-time behavior would need PPC/runtime
evidence for the particular scene. They were not patched or bypassed.

## Live v3 recording

Job `26ee0dc58432418bb169c0fd32d99e03` was launched visible/windowed, muted,
with 90 Hz guest video mode, `vsync=false`, hoisting and C5 ON, and presenter
skipping ON. No replay or startup input was supplied. The existing recording
tool enables live keyboard/mouse controller mappings as well as physical
controller input. Maximum duration is 900 seconds; closing the game ends the
run normally. The user controls navigation and cutscene skipping.

Input trace lives at the job's `.gpu-bridge/jobs/<id>/input.trace` path. The
local monitor at `out/input-recording-v3-20261028/record.py` retains the result
and trace after completion and restores the previous launch configuration if
the temporary configuration has not been changed by another worker. It does
not label the unfinished route complete or human-accepted automatically.
