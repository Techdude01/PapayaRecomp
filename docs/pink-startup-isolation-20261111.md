# Startup pink flicker isolation

The user reports a repeatable pink flicker during startup. A right-edge pink strip
after an Ultimate transformation is also reported, but a shared cause is unverified.

Visible tests use 720p internal rendering, 120 Hz guest mode, FIFO presentation,
and the pinned KosmicKrisp driver. Each row retains the preceding disables.

| Run suffix / profile | Newly disabled | Human result |
| --- | --- | --- |
| `022900Z-play-120-vsync-no-resolve-skip-2c765b` | Resolve overwrite skipping | Startup flicker persists |
| `023024Z-play-120-vsync-no-texture-spec-4083eb` | Texture-constant specialization | Startup flicker persists |
| `023129Z-play-120-vsync-no-aa-d3d757` | SMAA | Startup flicker persists |
| `023221Z-play-120-vsync-no-async-a6bd7c` | Async submission | Startup flicker persists |

Artifacts live under `out/runs/20261111T<suffix>`. These are visual diagnosis
runs, not performance measurements. Production defaults were not changed.
The last run logs `[NXR_ASYNC_SUBMISSION] enabled=false`.

These settings are not individually sufficient fixes. This does not exclude
multiple defects or establish that the transformation strip is the same bug.

Other checked controls: attachment load/store pruning defaults off in the older
Xenos renderer. NativeX disables host rendering there. Draw-ablation counters
are zero. Retaining unused color remains enabled, but its branch requires an
actual compatible depth-only draw; the first renderer summary reports no draws
completed. The exact flickering frame is not captured, so that summary cannot
rule out later draw behavior.

Next evidence: capture a short startup sequence and identify its affected frame,
then compare the resolve source, resolve destination, and composed presentation.
Existing `native_x_renderer_readback_frame` captures resolve source/destination
for a selected frame; `NXR_PRESENT_PROBE` captures front/present images but is
currently an environment-only helper. Route any new capture through a named
runner profile rather than an ad-hoc launch. Readbacks perturb execution and
must not be used as clean performance or race-absence evidence.

Ranked mechanisms to distinguish: undefined or incompletely initialized source
contents; incorrect copy/scissor/texture dimensions; presentation/driver behavior.
No mechanism has been established. Further flag flips without captures provide
less information than locating the first stage containing the pink pixels.

## Captured evidence

`out/runs/20261111T023843Z-startup-pink-capture-0938b4` completed successfully,
saved 556 stage images covering presentation frames 0–59, and stopped its game
after 13.46 seconds. Build and all 27 tooling tests passed. Capture support is
opt-in and recorded in the NativeX provenance and incremental patch.

- Frame-zero 1280×720 resolve source is RGB (255, 0, 255) across all 921,600 pixels.
- The pink propagates into the resolved front buffer and composed presentation.
- Frame-zero captured guest ClearF is black: flags `3F`, RGBA `(0,0,0,0)`.
  This establishes the clear request, not that its affected surface/region is
  identical to the pink resolve source.
- Presented frames 1–59 contain no pixels passing the broad pink threshold
  R/B ≥160, G ≤112. One intermediate destination in frame 1 still contains a
  pink band; it is overwritten before that frame's final front/present capture.
- First-frame inventory includes both 1280×384 and 1280×720 color surfaces.
  Clear/resolve surface identity and tiled EDRAM alias coverage are the next
  specific seams to trace. A missing clear propagation is a hypothesis, not a
  verified root cause.

`pink-pixel-analysis.json` records per-image pixel counts and bounds;
`frame0-present.png` shows the captured flash. This is independent of the human
verdict for the Ultimate transformation strip, whose mechanism is still unknown.

The first capture (`023502Z-startup-pink-capture-446045`) produced the same image
pattern but hit its 90-second manager timeout because a replay-specific completion
check expected intervals. The startup profile now completes on a renderer-written
marker after the final image closes; startup logs are associated by a newly created
log file instead of a replay trace string. The initial timeout status is preserved.

## Offline follow-up: demonstrated correctness gaps

### Nested tiling clear targets the smaller texture

Original guest BeginTiling (`sub_82487218`, generated `cosmic_destruct_recomp.61.cpp`)
calls ClearF with flags `63` at guest return address `824873E0`. It constructs a
local rectangle from the maximum individual tile dimensions and forwards the
caller's color/depth/stencil values. NativeX captures this ClearF immediately in
`OnEnter`, including nested calls. However, it captures BeginTiling in `OnLeave`.
The resulting renderer order is clear first, tiling setup second.

The capture log confirms black ClearF → creation of color 1280×384 at base 0,
2× guest MSAA → two-tile setup covering 1280×720 → creation of a separate color
1280×720 at the same base/MSAA → first resolve with `source_written=0` and pink
readback. `RenderTargets::SurfaceKey` includes dimensions, so these textures have
separate pending-clear state. `Tiled()` enlarges only operations executed after
the BeginTiling command. The original clear does not initialize that resolve source.

Moving BeginTiling capture to entry alone is insufficient: the original clear
rectangle is tile-local. Applying only its 384 rows to the expanded texture can
still leave the lower region untouched. A repair must capture actual tile
rectangles and initial-clear nesting, map that observed clear over tile coverage,
preserve partial-clear semantics/aspects, and avoid creating a clear when the
guest did not request one. This is not evidence that every BeginTiling clears.

### Fullscreen first-use draw is omitted during translation

The same first-frame log explicitly reports `draws skipped: 1 while a shader was
translated`, and zero completed draws. The first 1× guest-MSAA 1280×720 target is
allocated for that draw; its later resolve to `0F018000` and presentation are pink.
`SetWaitForPipelines` in `ExecuteDraw` waits only when target dimensions differ
from the profile's output size. `DrawInternal` returns false while translation
is pending otherwise. Fullscreen intermediate effects are not protected by the
offscreen wait policy. Zero failed/ablation/pipeline-compiling counters therefore
do not exclude an omitted translation-pending draw.

Related bookkeeping: `ExecuteDraw` advances all target `written` versions before
`DrawPath::Draw`. That void API does not report whether a GPU draw was issued.
`FindMsaaAlias` and `FindColorOverDepth` compare those versions, so a skipped draw
can incorrectly make an unwritten target appear newest. This is consequential
alias state, not just a misleading log counter.

Next repair boundaries:

- Preserve tiling setup and initial clear coverage in command order. Test two
  tiles, partial clears, and BeginTiling paths that omit the initial clear.
- Preserve first-use draw execution by waiting or retaining/replaying the original
  draw in order. Dimensions alone do not establish whether its result is disposable.
- Publish write versions for actual writes, including clears, preserving the latest
  genuine alias when a draw does not execute.

Replacing unknown contents with black or suppressing the first presented frame
would hide these gaps. No rendering fix, build, or runtime launch was performed
in this offline follow-up. First-use effect omission could be relevant to the
Ultimate transformation strip, but that connection remains unverified.
