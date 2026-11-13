# Presentation candidates and runner handoff — 2026-11-08

Current runner commands are centralized in [RUNNING.md](RUNNING.md): use `present-720p`, then
`baseline-720p` and the selected `acquire-720p` or `retire-720p` profile. The manual environment
recipes below describe the underlying settings; do not assemble them for routine managed runs.

Ready to diagnose and benchmark; **no runtime speedup or visual acceptance claimed**. The earlier
sparse-specialization and compact-sampler candidates remain disabled. The following changes retain
the existing default behavior and add two separately controlled experiments.

## Controls

| Control | Baseline | Candidate | Purpose |
| --- | --- | --- | --- |
| `native_x_renderer_acquire_wait_us` | `0` | `1000` | Give Vulkan a bounded 1 ms wait for an image, rather than always requesting an immediate result then sleeping 200 us and polling again. |
| `native_x_renderer_release_stale_interval` | `1` | `4` | Perform the post-present global stale-resource sweep every fourth present. Submission already shrinks memory and purges its queue in `RenderDeviceVkImpl::ExecuteCommandBuffer`. |
| `native_x_renderer_present_diagnostics` | `false` | `true` for diagnosis only | Aggregate phase timings every 600 presents, with no per-draw attribution. |

The settings are clamped to 0–1000 us and 1–4 presents. Acquisition remains deferred until the
back buffer is needed. Its semaphore reuse fence, result handling, retry loop, and rendering wait
semaphore remain in place. Finite timeout/not-ready responses still retry; no frame or draw is
skipped. A driver may spin during the finite wait: this is a scheduling experiment, not a promise
that acquisition itself becomes cheaper.

The retirement experiment defers only the swapchain's post-present `ReleaseStaleResources` call.
Command submission, all completion checks, per-submit release-queue purges, `FinishFrame`, frame
fences, and dynamic upload-memory retirement remain unchanged. Minimized presents and NativeX's
separate `FinishHiddenFrame` path still clean up every time. The periodic sweep can retain stale
resources for three extra presents, so monitor memory and hitches; it does not bypass GPU completion
or release anything early.

## Diagnostic output

`[NXR_PRESENT_CANDIDATE]` records effective settings at initialization.
`[NXR_PRESENT_PHASE]` reports calls, total milliseconds divided by 600 presents, and maximum
single-call wall time for:

- `acquire_including_throttle` — deferred acquire including its semaphore reuse throttle and retries;
- `prepare` — present layout/semaphore/fence preparation;
- `flush` — immediate-context submission;
- `queue_present` — queue lock plus driver present;
- `finish_frame` — immediate-context frame housekeeping;
- `release_stale` — the global stale-resource sweep;
- `throttle_subset_of_acquire` — the nested reuse throttle, **already included in acquire**.

The flush breakdown, added after the first diagnosis, is enabled by the same switch and profile:

| Parent | Children (wall time per present) |
| --- | --- |
| `flush` | `flush_finalize`, `flush_submit_setup`, `flush_execute_inclusive`, `flush_recycle` |
| `flush_execute_inclusive` | `submit_queue_and_fences_inclusive`, `submit_shrink_memory`, `submit_release_queue` |
| `submit_queue_and_fences_inclusive` | `queue_lock`, `queue_prepare`, `queue_driver_submit`, `queue_track_fences`, plus wrapper overhead |

`flush_finalize` includes closing render/command scopes and deferred command lists; submit setup
builds synchronization arrays. `queue_driver_submit` brackets the actual `vkQueueSubmit` call.
Queue lock measures acquisition of Diligent's queue mutex; preparation allocates a sync point and
assembles the driver's submit info. Recycling disposes command buffers/semaphores and resets
context state after submission. GPU-completion checks remain unchanged.

Each row is **nested inside its parent**: do not add all rows together. Thread-local binding limits
these probes to this swapchain's present flush. Unrelated submissions and other threads do not
contribute. Disabled runs do not read clocks for these stages. A driver call's wall time can include
CPU encoding or blocking; it is not GPU execution time.

Next runner action, with the display now manually set to 120 Hz: one `present-720p` run using the
fresh rebuilt executable, then `summary` on its printed directory. Report the fully contained heavy
phase window and all flush children; do not rerun acquire/retirement A/B or choose a new candidate
before this breakdown identifies the paid cost. Full attribution stays off.

Flush update validation: supported game verified; `cosmic_destruct` and
`native_present_timing_test` built successfully. The host timing test passed cross-translation-unit
binding, thread isolation, restoration after disabled nested scopes, and exact stage counts.
Patch: `patches/nativex-flush-breakdown-20261108.patch`; hash and local base recorded in provenance.
No real diagnostic run or GPU-time claim accompanies this update; the runner performs that step.

Do not add the throttle subset again. These are CPU **wall** durations, not thread CPU or GPU
encoder durations. In particular, they cannot distinguish a driver CPU cost from a driver wait
without CPU/GPU trace evidence. No per-stage formatting or clock calls run with diagnostics off;
there are small disabled-flag checks per presentation boundary.

## Runner: minimize wasted runs

1. Build and package from the current tree. The local Diligent Vulkan interface gained a method,
   so executable and Diligent libraries must come from the same build. Do not reuse an old bundle
   or compare to run 096/097's binary.
2. One bounded hidden diagnostic run on AC, established heavy replay, baseline rendering options,
   actual verified 120 Hz, KosmicKrisp, full attribution off:
   `--native_x_renderer_present_diagnostics=true --native_x_renderer_acquire_wait_us=0
   --native_x_renderer_release_stale_interval=1`. Keep both earlier cache switches false.
   Capture warmed ~800-draw phase windows and interval CSV; preserve current-run logs. Do not use
   a finite timer on a visible interactive run. Hidden diagnostic/benchmark runs require a timer.
3. If both acquire and retirement cost less than 0.5 ms/present, **stop**: these experiments cannot
   directly remove enough time to justify further A/B runs. Return the phase report. If flush or
   queue-present dominates, the next code target belongs there; these controls do not fix it.
4. If a target phase has sufficient cost, test **only that candidate** in one matched A/B with
   cooldown. Disable diagnostics and full attribution in both arms. A uses `0 / 1`; B changes
   acquire to `1000` OR retirement to `4`, leaving the other setting at baseline. If both phases
   justify testing, prioritize the larger one rather than combining unrelated scheduling changes.
5. Same fresh binary, input trace/save, resolution/output dimensions, rendering flags and power
   state. Keep each arm's command, binary hash, interval CSV, current-run log, and screenshot in
   a separate directory. Confirm startup settings, warm caches, no failed/skipped/compiling draws,
   and comparable draw-count distribution. Record mean/median/p95/p99 and memory use.
6. At least 1 ms matched gain is required for acceptance; 0.5–1 ms is for user review. A smaller
   gain leaves the default unchanged. Fine visual acceptance belongs to the user. If actual 120 Hz
   cannot be established, report the setup failure; do not accept a capped/180 Hz diagnostic as
   the required benchmark.

This decision gate prevents repeatedly benchmarking a phase whose entire cost is below our gain
threshold. Research into other ports runs separately; see `x360-recomp-performance-research-20261108.md`
and the self-contained `claude-x360-performance-research-prompt.md`.

## Source and verification

- NativeX control wiring: `external/nativex/NativeXRenderer/src/device.cpp`.
- Swapchain path, policy and diagnostics: `external/nativex/DiligentCore/Graphics/GraphicsEngineVulkan/`
  `src/SwapChainVkImpl.cpp`, `include/SwapChainVkImpl.hpp`, `interface/SwapChainVk.h`,
  `include/SwapChainPresentPolicy.hpp`, `include/SwapChainPresentTiming.hpp`.
- Inspected runtime seams before implementation: `RenderDeviceVkImpl::ExecuteCommandBuffer`,
  `ReleaseStaleResources`, `DeviceContextVkImpl::FinishFrame`, NativeX `Device::FinishHiddenFrame`.
- `cmake --build out/build/mac-arm64-release --target native_present_policy_test cosmic_destruct -j 6`: passed.
- `out/build/mac-arm64-release/native_present_policy_test`: passed. Covers default per-present
  retirement, bounded three-present deferral, unconditional minimized cleanup, and settings bounds.
- Root, NativeX and Diligent diff whitespace checks: passed.
- In-game progression, frame captures, driver timeout behavior and end-to-end timing are **pending
  the runner**. Host tests/builds do not prove them.

Candidate-only patch: `patches/nativex-present-candidates-20261108.patch`, applied from project root
against the corresponding pre-candidate working tree. Do not apply it again here. Existing dirty
SDK/NativeX/Diligent changes were preserved; local base revisions and patch hash are recorded in
`external/nativex/provenance.json`.

## First runner result — diagnostic, not accepted

Artifacts: `out/runs/20261108T201230Z-present-720p-b9ce68` (phase diagnosis),
`20261108T201445Z-baseline-720p-3b5664` (control), and
`20261108T201610Z-acquire-720p-e32a52` (candidate), all under `out/runs/`.

Each arm captured 600 frames, approximately 799 draws/frame, no failed/compiling/undrawn draws,
SMAA and IMMEDIATE presentation to 2560×1378 output. Control/candidate means were
9.305179 / 8.872537 ms: **0.432641 ms mean gain**, below the 0.5 ms review threshold. Medians
were 8.899145 / 8.771770 ms; p99 slightly worsened (13.5488 / 13.6568 ms). Defaults remain unchanged.

The first runner report mistakenly selected startup aggregates: the 1.913 / 0.773 ms acquisition
windows ended at frames 600 / 1200, whose final draws numbered only 6 / 27. They are not the heavy
scene. The interval capture spans frames 6232–7431. Its relevant phase windows are:

| Phase | Frames 6001–6600 (369 frames overlap capture) | Frames 6601–7200 (fully inside capture) |
| --- | ---: | ---: |
| Acquire including throttle | 0.518 ms | 0.880 ms |
| Flush | 1.600 ms | 1.568 ms |
| Queue present | 0.061 ms | 0.061 ms |
| Global retirement | 0.022 ms | 0.022 ms |
| Finish frame | 0.016 ms | 0.017 ms |

**Flush is the larger measured target**, not acquire. Retirement is not worth an A/B. Large acquisition
spikes suggest waiting or scheduling but wall duration alone does not distinguish driver CPU work,
presentation availability or GPU completion. The ~0.003 ms nested throttle is a semaphore-reuse
**fence wait before acquisition**. It does not measure the separate 200 us sleep/retry loop inside
the broader acquire scope; do not infer polling cost from that throttle measurement.

The current summary associates aggregates with their matching renderer frame counters, labels
partial overlaps and exposes only fully contained windows in `presentation_phases`. Original
saved artifacts remain unchanged; recompute with `tools/run-game summary <run-directory>`.

The runner reports mismatched signed executable hashes. Re-signing is consistent with that
difference, but these old manifests did not record verified pre-sign package inputs. Preserve the
INVALID result rather than rewrite their evidence. New runs record `build-identity.json` to avoid
this ambiguity (see RUNNING.md).

The runner reports physical display refresh of 180 Hz, with only guest pacing verified at 120 Hz.
This does not satisfy the required 120 Hz benchmark setup. These results justify leaving the
candidate off, not an acceptance or a precisely established gain. Correct the display setup before
future acceptance benchmarks; do not repeatedly rerun this subthreshold candidate looking for a pass.

## New flush breakdown result and next runner step

`out/runs/20261108T211211Z-present-720p-055e69` captured frames 6134–7333, 1200 contiguous
rows, mean 798.999 draws/frame, no failed/compiling/undrawn draws. The fully contained window
6601–7200 reports:

| Phase | ms/present |
| --- | ---: |
| flush | 1.563010 |
| queue_driver_submit | 1.496160 |
| queue_lock | 0.0000319 |
| flush_finalize | 0.000710 |
| submit_release_queue | 0.059697 |
| submit_shrink_memory | 0.001716 |

The manifest contains verified package build identity. The runner reports AC power and physical
120 Hz display configuration. This is diagnostic evidence, not a clean candidate A/B. The driver
call accounts for almost all flush wall duration; lock contention, finalization and housekeeping
are not sufficient direct optimization targets in this window. It does not establish driver CPU
encoding versus blocking inside the driver.

Next, use `tools/run-game run submit-sample-720p`, then summarize the printed directory. No game
rebuild is required for this runner/profile-only update. Return `cpu-sample.txt` and the heavy
window's submit timing. Inspect the NativeXRenderer thread, especially stacks beneath driver
submission, residency commit/request, Metal queue commit, drawable handling and waits. Preserve
unknown/unresolved symbols; do not label a kernel IPC call as a proven GPU wait without evidence.

This single five-second sample is diagnostic. Do not rerun acquire/retirement or infer a clean
performance gain from the sampled run. A CPU-heavy submit, residency work and a blocking submit
lead to different implementation choices; the sample informs that choice before an async-worker
change is attempted. Tests cover the bounded diagnostic profile and exact owned-PID sample command;
real attach behavior and sample quality remain pending the runner.
