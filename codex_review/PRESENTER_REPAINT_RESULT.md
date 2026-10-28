# Presenter repaint fix — 2026-10-28

Step 5 now skips duplicate guest-output paints even when an idle achievement
toast listener remains registered. The runtime shows approximately one actual
paint per guest publish, versus 1.82–1.94 with skipping disabled. **No FPS gain
or general visual acceptance is established by these runs.** The existing
`present_skip_unchanged_guest_output` setting remains default **false**.

## Diagnosis and implementation

The initial diagnostic loaded a runtime staged at 23:45 while the current
counter placement had been built at 23:54. The current SDK runtime was staged
after preserving the older library. A repeated diagnostic then reported
8,638 UI-drawer rejections in 8,640 predicate calls, and zero skips.

`ReXApp::LaunchModule` creates an achievement notification dialog even with
the FPS overlay disabled. That toast stays registered when its queue is
empty. Previously, registration alone made `execute_ui_drawers` reject the
skip, and the empty dialog kept requesting repaint through ImGui.

The fix adds a conservative `NeedsPaint()` contract:

- Unknown UI drawers and ordinary dialogs return true by default.
- ImGui asks its actual registered dialogs whether they need painting.
- The achievement toast reports whether its mutex-protected queue has work.
- The existing skip predicate still checks the setting, required surface/UI
  refresh, first successful present, and the actual acquired publish serial.
  Its UI rejection now depends on content needing painting, rather than mere
  registration. Guest draw commands are unaffected.
- A newly queued toast wakes the UI, including when no guest frames arrive.
  The wake runs on the UI thread through a shared request object invalidated
  at drawer destruction, so a queued callback does not dereference a destroyed
  drawer/window.
- UI-list mutations invalidate the retained paint once, preserving removal
  of old overlay pixels when an idle toast keeps the drawer registered.

The change does not disable notifications, fabricate guest state, alter game
timing, remove required GPU draws, or change shader/attachment behavior.

Touched SDK files:

- `include/rex/ui/{ui_drawer,imgui_dialog,imgui_drawer,presenter}.h`
- `include/rex/ui/overlay/achievement_toast.h`
- `src/ui/{imgui_drawer,presenter}.cpp`
- `src/ui/overlay/achievement_toast.cpp`
- `tests/unit/CMakeLists.txt` and
  `tests/unit/ui/presenter_repaint_test.cpp`

The activity methods add virtual interfaces, and ImGuiDrawer gains state;
SDK consumers need a coherent rebuild. Do not combine an older saved runtime
library with the newly built application merely to roll back this change.

## Focused regression and build verification

The first test used the real unopened Window, ImGuiDrawer and achievement
dialog objects and failed two idle-listener assertions before the fix.
Afterward, **15 assertions in 3 test cases passed**, also through CTest:

- Idle listener versus ordinary visible dialog and queued toast.
- Actual production presenter skip predicate, first present, UI removal,
  swapchain invalidation and guest-thread notification enqueue.
- A queued wake processed after its drawer was destroyed.

The presenter test backend supplies no GPU/surface implementation; it calls
the real predicate and registration path. Hidden runtime replays below supply
the actual Vulkan-path evidence. These tests do not establish onscreen host
resize/expose recovery or human acceptance of graphics.

Build commands used existing CMake projects only:

```sh
cmake -S external/rexglue-sdk -B out/cosmic-sdk-tests
cmake --build out/cosmic-sdk-tests --target presenter_repaint_tests --parallel 8
ctest --test-dir out/cosmic-sdk-tests -R '^presenter_repaint\.' --output-on-failure
cmake --build out/cosmic-compat-probe/build --target cosmic_destruct rexgpu-xenos --parallel 8
```

The app uses Release (`-O3 -DNDEBUG`). SDK HEAD at inspection:
`a43fac63d6946792a40eb7460d19ecd5561d3fc8`, with existing dirty work preserved.
The rebuilt SDK runtime was explicitly copied from `external/rexglue-sdk/out/mac-arm64/`
beside the app. Executable, runtime and plugin passed strict codesign verification.

Frozen benchmark SHA-256:

```text
73df315d3ff4faef9807f3d7b17951d4082550d1f71050c85bfe83fd687c6ce0  cosmic_destruct
b0f532e72b958e75a69bed4ad13112e29f5c1143bfeed71dfd62a76f19565092  librexruntime.dylib
ee8dfeea87739a58531a0f1fd851beff2272f513fff9e9f2b8f8a3ab69b95339  librexgpu-xenos.dylib
```

## Actual runtime results

Profile: original retail data in `game/`, Apple M3 Pro, native 1× 1280×720,
hidden and muted. Async submits, shared-memory hoisting and C5 were explicitly
ON throughout. No dedicated presenter queue. The same binary set was used in
all three arms; only the skip flag changed between control and candidate.

Route v2 recording: `50400aa0a9fc4532b0160afb4d387eba`, 4,482 polls,
79.233 seconds recorded, trace SHA-256
`9cad5c8dca354520f099c3495d45c9bcee519fd034e0fc2712e413078aaa5d19`.

The requested diagnostic at frames 3,000–3,999/capture 4,500 reproduced the
problem but ended before input replay completion. Therefore the later A/B
used **5,000–5,999**, capture **6,001**, after the trace completed. Each later
run retained 1,000 contiguous measured rows with valid GPU timing values.
They took roughly 100 seconds each; the original 60-second estimate was not
enough for this route and complete replay requirement.

| Arm | Job ID | Skip |
| --- | --- | --- |
| Initial older-runtime diagnostic | `5b874f8066744934b1551eeb36256084` | ON |
| Current-runtime pre-fix diagnostic | `45ed8544f98943a1a67620af1b2c4d3b` | ON |
| A: control | `b0ba94c6829e4d69a0685eb6b8a5b819` | OFF |
| B: candidate | `86ccc850cb334fc190ac5355deebc99c` | ON |
| A repeat: variation check | `a39418b1840c45fb8d5995440fe831b4` | OFF |

| Metric | A | B | A repeat |
| --- | ---: | ---: | ---: |
| Actual paints per guest publish, sampled window | 1.939 | **1.000** | 1.824 |
| Sampled actual paint / skip / publish deltas | 1,920 / 0 / 990 | 960 / 960 / 960 | 1,680 / 0 / 921 |
| Swap mean ms | 16.849 | 16.851 | 16.867 |
| Swap p95 / p99 ms | 17.815 / 32.659 | 17.801 / 31.932 | 17.829 / 32.265 |
| Nominal one-vblank bin share | 98.9% | 98.9% | 98.8% |
| GPU frame mean ms | 16.665 | 16.630 | 16.753 |
| GPU frame p95 / p99 ms | 19.826 / 25.551 | 18.242 / 27.829 | 18.835 / 25.593 |
| GPU submit-duration mean ms | 15.842 | 16.271 | 16.111 |
| CPU wall mean ms | 16.642 | 16.609 | 16.573 |
| Draws/frame | 742.524 | 742.604 | 742.616 |
| Successful resolves/frame | 17 | 17 | 17 |
| Main passes/frame | 60.583 | 59.617 | 60.389 |
| Barrier breaks/frame | 47.950 | 46.914 | 47.737 |
| Hoist fallbacks/frame | 16.450 | 15.455 | 16.360 |

Paint deltas use cumulative presenter log samples whose guest-refresh count
falls within the window; sampling endpoints differ between arms. Nominal
one-vblank bins use swap intervals below 25 ms, rather than measuring physical
display refresh. The new runtime's duplicate-paint mechanism is verified;
neither these bins nor the smaller paint count imply an FPS gain.

All three later arms report input replay complete, outer and nested cleanup
verified, no visible game windows observed, and capture completion. Temporary
launch TOML, gates and staged plugin were restored by the harness. The rebuilt
runtime/app remain installed with the skip feature still default OFF. The
bridge was idle at final verification.

## Capture/workload limitations

Frame 6,001 numerical comparisons:

| Pair | Different pixels | Mean absolute RGB-channel difference, 0–255 |
| --- | ---: | ---: |
| A vs B | 899,139 / 921,600 (97.56%) | 3.252 |
| A vs identical-config A repeat | 896,003 / 921,600 (97.22%) | 2.382 |
| B vs A repeat | 797,077 / 921,600 (86.49%) | 1.864 |

A vs B draw counts differ in 699 of 1,000 corresponding rows, despite very
similar means and distribution percentiles. Equal average draws/17 resolves
do not make the guest state frame-exact. The control repeat demonstrates
substantial run-to-run image variation without changing the setting; it does
not prove every A/B difference is harmless. The old route's animated ROI
must not be used to excuse this full-image difference.

Consequently these are **mechanism diagnostics, not a fully matched accepted
FPS/correctness A/B**. The GPU mean difference is only 0.034 ms versus a
0.088 ms control-to-control mean difference, and GPU p99 increased in B.
No additional headroom claim is justified. No model visual acceptance or
face/body/eye verdict was made. Host visible presentation recovery remains
unverified by hidden guest readbacks.

## Reproduction and retained artifacts

All local evidence is under
[out/presenter-repaint-20261028](../out/presenter-repaint-20261028/), including
immutable `control/`, `candidate/`, `control-repeat/` receipts, results, configs,
CSV rows, logs, captures, summaries and file hashes. See
[capture-variation.json](../out/presenter-repaint-20261028/capture-variation.json)
and [comparison.json](../out/presenter-repaint-20261028/comparison.json).
The separate replay helper leaves the active older route scripts unchanged.

Exact A command (add `--present-skip-unchanged` for B):

```sh
uv run --no-project out/presenter-repaint-20261028/replay-v2.py \
  --fps-audit --fps-audit-start 5000 --fps-audit-end 5999 \
  --capture-frame 6001 --duration 180 --resolution-scale 1 \
  --scissor-render-area --hoist-shmem-uploads \
  --plugin-source ./out/cosmic-compat-probe/build/librexgpu-xenos.dylib \
  --env MVK_CONFIG_SYNCHRONOUS_QUEUE_SUBMITS=0
```

The generated TOML records `present_skip_unchanged_guest_output=false` for A
and `true` for B. Each receipt also records executable/runtime/plugin hashes.

## Verdict and next contract

Keep the fix and its focused tests **as opt-in behavior**. Do not promote it
or claim an FPS improvement from this replay. A later accepted comparison
needs a reproducible equivalent guest state and meaningful host-presentation
checks; no further capture loop is proposed for an automated face verdict.

For subsequent C/D or transfer work, first refresh attribution on the chosen
scene. This v2 interval has about 47–48 barrier breaks and 15–16 hoist
fallbacks per frame, so the earlier static scene's “32 breaks, zero fallbacks”
is not the current workload. Production Option A fallback coverage remains
worth hardening separately. No C/D, EDRAM transfer, or Option B change was made
as part of this Step 5 fix.
