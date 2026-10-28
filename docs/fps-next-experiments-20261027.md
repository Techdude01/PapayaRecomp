# FPS follow-up — 2026-10-27

## Control and retained changes

Preserve the user-confirmed Ultimatrix depth-bias removal and the existing
dynamic-rendering coalescing and unsigned-fetch specialization. Do not restore
the reverted broad early-depth/discard promotion, persistent 512 MB resolve
buffer, or store-op pruning.

The supplied early-depth comparison is reproduced by
`out/fps-next-20261027/new-control-frame-audit.csv` and
`out/fps-next-20261027/cand1-cand4-frame-audit.csv`, copied from `/private/tmp`.
Each contains 1,001 distinct rows for frames 5000–6000 with 1,256 draws/frame.
Recorded frame means are 25.187 and 29.348 ms; medians are 25.216 and 26.107 ms;
p95 is 33.830 versus 44.545 ms. Those files lack observed swap intervals,
so their reciprocal frame times are not measured guest
swap rates. Matching route receipts were subsequently recovered: control
`b5eb6d13155441dd9140d890ae5c560c` and candidate
`0e2d4c30f3e64111817e58674201c40b`, with distinct staged plugin hashes archived
under the experiment directory. The data do not establish a hardware
primitive-serialization cause.

## Measurement repairs

- Count each main render-target scope once, separately from transfer scopes.
- Record swap-entry intervals alongside the narrower GPU-frame wall scope.
- Reject duplicate, missing and unequal frame IDs in comparisons; show tails.
- Preserve legacy CSV support without calling its reciprocal wall time FPS.
- Archive the exact audit configuration and staged plugin hash in each replay
  receipt. Compare the same signed binary with one startup option changed.

The first control was a warmup before the final candidate synchronization
guard. It is retained as `out/fps-next-20261027/warmup-720.csv`, not paired with
the final candidate. Its 5000–5999 mean recorded duration was 30.797 ms while
mean swap interval was 38.550 ms. Workload: 1,256 draws, 236.752 main scopes and
30 transfer scopes/frame. This illustrates the missing time, not an FPS gain.

## Candidate: bound load-only dynamic rendering to the scissor

Hypothesis: repeatedly loading/storing padded framebuffer areas wastes GPU work.
Prediction: conservative scissor bounds reduce main rendering-area pixels and
swap intervals, particularly at 2x, without changing draw/resolve/clear work.

The opt-in `vulkan_scissor_render_area` applies only to host-render-target
dynamic rendering. Pending clears and transfer rendering retain the full
framebuffer area. A later draw outside the active area ends the scope and begins
a new one, with an explicit attachment memory dependency. Guest scissor, shader,
depth/blend state, load/store operations and resolve behavior are preserved.

This follows Vulkan's [render-area attachment rules](https://github.khronos.org/Vulkan-Site/spec/latest/chapters/renderpass.html)
and [explicit dynamic-rendering synchronization requirements](https://docs.vulkan.org/features/latest/features/proposals/VK_KHR_dynamic_rendering.html).
Reduced area is only a work counter, not proof of reduced GPU time or FPS gain.

Validation: CMake `render_area_tests` covers scaled bounds, clear preservation,
clipping/overflow, and expansion requiring a restart. Parser tests exercise
invalid comparisons and observed-vs-derived rate reporting. Runtime acceptance
requires interleaved hidden control/candidate runs at 1x and 2x; capture/readback
occurs after the measured 10000–10999 window. Earlier 5000–5999 runs sometimes
crossed different route phases and were rejected as unmatched. Images are separate correctness
evidence and do not replace the user's visual authority.

Status: experimental, default off. First matched 720p pair: 1000 frames each,
1256 draws/frame, equal per-frame resolve counts/bytes, 266.75 rendering scopes.
Mean observed swap interval fell from 30.100 to 28.183 ms (33.22 to 35.48 swaps/s,
+6.8%); main area fell from 548.18M to 196.03M pixels/frame. One pair is
preliminary; 1440p and repeatability checks remain pending. Both settings used
the same signed plugin SHA256
`7e55c40bd1a834604e18094f9bbee83f22616bf90d009877e3d4a302c772997c`.

## Next attribution seams

`VulkanCommandProcessor::IssueSwap` closes the frame with `EndSubmission(true)`
inside its `RefreshGuestOutput` callback. Work after that point is absent from
the existing `wall_ms` row. In `VulkanPresenter::RefreshGuestOutputImpl`, the
callback is followed by submission-tracker fence acquisition and an empty
`vkQueueSubmit`; `Presenter::RefreshGuestOutput` then takes `paint_mode_mutex_`
and may synchronously call `PaintAndPresent(false)`. Measure those phases before
changing queue/fence or presentation semantics. Their presence does not prove
which phase accounts for the missing time.

Add an opt-in completed-swap record with entry, callback completion, refresh
return, swap return and next-entry timestamps, correlated by frame and queue
submission ID. Retain the original submission record. Report mutually exclusive
CPU phase spans separately from nested fence waits and asynchronous GPU queries.
This avoids assigning the old wall-to-swap difference directly to GPU execution.
