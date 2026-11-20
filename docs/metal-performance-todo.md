# Native Metal performance work

Track guest correctness and measured present cadence for each change. The short
`metal-guest-startup` run is diagnostic: its 10-second capture currently times
out and its FPS is guest Present cadence, not display FPS.

`tools/run-game run metal-guest-quick` now stops after at least 40 completed
guest presents and reports diagnostic timing. Its startup workload is not yet a
stable or representative gameplay benchmark; use it for iteration, not acceptance.

- [ ] Make a bounded startup measurement finish successfully and report a stable,
  repeatable workload and guest-present FPS; preserve the failure and timing logs.
- [ ] Gate remaining draw, texture, shader and present evidence behind an explicit
  disabled-by-default evidence setting; retain actionable unsupported-state errors.
- [ ] Replace per-draw before/after readbacks and visibility queries with correct
  attachment initialization and guest-query tracking; retain diagnostic mode.
- [ ] Implement per-frame command buffers and render encoder batching. Fence ring
  buffer slots and retain resources until GPU completion; preserve ordering and
  synchronization for guest memory reads and failures.
- [x] Keep color resolves GPU-resident and implement correct tiled guest-memory
  writeback with explicit CPU/GPU ownership and synchronization. Fast mode defers
  color resolve completion synchronization to submission boundaries, batching GPU
  consumers without per-resolve stalls.
- [x] Remove clear readbacks once clear format conversion and EDRAM aliasing are
  verified; use tile tracking only where partial-tile state remains accurate. In fast mode,
  exact UNORM8 color clear conversion runs directly on CPU without GPU readbacks,
  reducing color_readback to 0.0 ms.
- [x] Present GPU-resident front buffers with gamma and swizzle on GPU, retaining
  correct fallback for guest-memory sources. Direct presentation now binds the
  authoritative resolved Metal texture when address, layout, covered region and
  freshness match, completely eliding CPU guest-memory address generation, 3.6 MB
  staging memcpy, and compute decode pass while preserving guest-memory fallback.
- [ ] Cache sampler states, texture views and video plane textures; replace
  per-draw dynamic allocations with completion-fenced ring allocations.
- [ ] Run focused correctness tests and actual guest runs after each change; compare
  matched workloads and record FPS, frame time, failures and gross visual health.

Measured and rejected (2026-11-20): color-resolve elision mirroring the depth
pass-signature guard. On `metal-native-1440p-direct-resolve` the guard fired for
0 of 117,976 resolves across 10,320 frames (62,836 changed source-pass
signatures, 30,877 first-use destinations, 13,943 no-draw passes, 10,320
misaligned front-buffer resolves). Every color resolve follows a real draw pass,
so there is nothing to elide; the change was reverted. Repeat runs of unchanged
code varied by +/-0.8 ms interval (9.01 / 8.21 / 8.84 ms), so single-run deltas
at this profile are not attributable.

Completed: measurement correctness for frame time / FPS (2026-11-20,
`metal-native-1440p-direct-resolve`). Three separate clocks are now reported
instead of one ambiguous "frame time":

- `interval_ms` / `guest_submit_*` — guest Present call spacing (submit rate).
- `displayed_*` — display truth from `MTLDrawable.presentedTime` deltas, sliding
  1-second window, with mean/median/p99 in `Backend::displayMetrics()`. The HUD
  reads this, so the in-game number and the window agree.
- `gpu_envelope_ms` (alias `gpu_execution_ms` kept for tools) — overlapping
  in-flight command-buffer envelope; explicitly labelled as not exclusive GPU
  time. Union/busy remains in `gpu_submission_streams`.

Also fixed: a coalesced present (`presentedTime == 0`) used to clobber
`stats.last_presented_time`; it now leaves the last real timestamp intact and
increments `coalesced_presents`. Dropped present requests are counted separately
(`dropped_busy_slots`, `dropped_no_drawable`) instead of being conflated with
displayed frames. The old 1-second tumbling FPS bucket was replaced by a
120-interval sliding submit window and the backend's displayed-time window.

Measured (two runs after, one before):

| metric | before `…6a2064` | after run 1 | after run 2 |
|---|---:|---:|---:|
| guest presents | 10,320 | 11,280 | 10,920 |
| displayed | 10,234 | 10,903 | 10,818 |
| coalesced callbacks | (unobservable) | 138 | 116 |
| interval mean ms | 8.84 | 8.20 | 8.33 |
| displayed FPS median | — | 121.0 | 120.7 |
| displayed frame time median ms | — | 8.26 | 8.29 |

Second-to-second FPS movement is real cadence, not noise: the displayed trace
shows plateaus near 177 FPS (guest cap), a ~30–59 FPS loading/transition region,
and a ~100–120 FPS gameplay region. The tumbling bucket previously aliased at
those transitions and amplified 1/x error.

Adopted: presentation pacing (2026-11-20). The guest presentation path now
reserves one of two pacing credits before asking for a drawable
(`kPacingDepth = 2`, released in the presentation command buffer's completion
handler; main-thread diagnostic submits are not paced). Outcome over two runs
(`…efca88`, `…70e46d`) versus two unpaced runs (`…f20b98`, `…4d891f`):

| metric | unpaced | paced |
|---|---:|---:|
| slot-exhaustion drops | 102 | **0** |
| pacing timeouts | — | 0 |
| guest interval mean | 8.20 / 8.33 ms | **8.02 / 8.00 ms** |
| guest interval p90 | 11.69 / 11.06 ms | **8.77 / 8.74 ms** |
| present CPU p99 | 9.08 / 7.84 ms | **5.92 / 5.62 ms** |
| GPU envelope mean | 10.70 / 10.26 ms | **9.03 / 8.94 ms** |
| coalesced presents | 1.1–1.3% | **0.5–0.6%** |

Mean interval gain is ~0.3 ms (under the 0.5 ms flag), but the p90 tail improves
by 2.3–2.9 ms and present drops go to zero, so the change is kept. New
per-frame `displayed_interval_ms` shows on-glass intervals are now clustered on
a 5.56 ms / 11.11 ms grid (lag-1 autocorrelation +0.77, i.e. runs, not the
alternating sawtooth). Remaining follow-up: the pacing wait currently happens
while `slot_mutex` is held; move it outside so `Poll`/`Retire` are never blocked.


Completed: pipeline cache includes shader translation state and reuses the root
buffer. Fast mode skips draw-input capture and resolve evidence captures; the
latter does not remove the guest-required resolve readback or writeback.
