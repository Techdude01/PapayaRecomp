# FPS Frame-Time Audit Plan

## Goal

Build a repeatable, source-backed breakdown of work associated with guest frames
at both draw-resolution scales: 1x (1280x720) and 2x (2560x1440). The goal is
to identify candidate improvements shared across both settings. A guest swap
rate alone is not a CPU/GPU/presentation breakdown.

The Vulkan command processor, render-target cache, texture cache, and shader
translator are shared across scales. The dimensions and scaling-dependent
shader/resolve work change, so a 1x result cannot stand in for 2x.

## Current evidence and limits

- `gpu_profile_cpu` periodically samples draw recording. The newer opt-in
  `gpu_frame_audit_enable` records every frame in its configured window and
  resets draw and fence statistics per frame. Use those CSV rows for matched
  measurements rather than mixing old sampled and interval totals.
- The CSV's original `wall_ms` spans opening to closing the GPU frame; it omits
  work outside that scope. The new `swap_interval_ms` measures consecutive
  `IssueSwap` entry timestamps and includes that omitted time. Historical CSVs
  do not contain observed swap intervals: `1000 / mean(wall_ms)` must not be
  labelled measured guest FPS.
  The interval on row N ends at swap N entry, whereas `wall_ms` closes later
  inside that swap. They are distinct windows: do not subtract individual rows
  to assign an exact per-frame residual. Window means expose missing scope but
  do not locate it on a thread or prove a GPU bottleneck.
- The main render-pass counter formerly incremented twice per begin. It now
  increments once, and separate main/transfer counts describe render-target
  cache scopes (not UI presentation or every Vulkan rendering operation).
- A fence wait is CPU blocked on earlier queue work; it is not GPU execution
  time. It often overlaps GPU execution. Never add wait time to GPU busy time
  to estimate wall-clock frame duration.
- Guest-swap rate is measured over host-clock intervals around guest swaps. It
  is not emulated guest tick rate, host display refresh, or actual presentation
  cadence. The UI presenter can paint independently of guest swaps.
- The current Release CMake configuration has performance-counter and Tracy
  definitions disabled. Historical pass-level GPU timestamps came from a
  temporary profile build that is no longer present. Treat retained checkpoint
  summaries as historical evidence, not as timing data that can be reprocessed
  from the current binary.
- Historical Catacombs measurements found high raster work at both scales and
  a dominant frame-local profiler pass around indices 211/212. Those indices
  are sequence ordinals, not stable guest operation IDs: the index changed
  between frames with a similar 310-draw workload. Identify work with a
  semantic signature, not an ordinal alone.
- The unsigned texture-fetch specialization is the only retained change with a
  documented matched gain at both scales. Its profile-build gains are
  historical and need current-bundle verification before serving as a new
  control.
- Current P5 descriptor reuse is already present; historical cache-hit
  measurements did not show a throughput gain. Do not assume bindless closes
  P5 or commit to a bindless redesign without evidence that descriptor writes
  or binds dominate.
- Current P8 work is a single-range `SharedMemory::RequestRanges` fast path
  that avoids heap-vector construction and sorting while retaining bounds,
  residency, invalidation, and upload checks. It is not established as a
  per-range epoch memoization cache. Keep the unconditional dynamic-vertex
  `RequestRange` synchronization.

## Required timing model

Report the wall-clock interval separately from time spent by concurrent CPU
threads and GPU work. A single frame can have overlapping command recording,
GPU execution, waits, and UI presentation. Keep independent timelines and
frame/submission identifiers; do not sum overlapping durations.

For each measured window, include:

- guest frame range and count, guest swap count and host elapsed time;
- draw scale, output dimensions, scene/route marker, input sequence, and
  capture frame;
- executable, runtime, and GPU-plugin hashes, build configuration, shader
  cache state/version, and relevant CVar values;
- CPU category sample/aggregation window and frame count;
- fence-wait count and elapsed blocked time over the same exact frame window;
- async GPU timestamp availability and per-frame results, including dropped or
  unavailable query counts;
- host presenter acquire, record/submit, and queue-present timings, explicitly
  labelled as API timing rather than display scanout timing.

## Minimal instrumentation additions

1. **Align P10 windows.** Aggregate every draw-recording category and fence
   wait over the same explicit N guest frames, or retain per-frame samples in a
   bounded ring and summarize exactly the same frame IDs. Label sampled versus
   interval totals. Include category time, unaccounted draw time, draw count,
   wait count/time, and elapsed host wall time. Avoid high-volume per-draw logs.
2. **Count resolve and clear work.** Per guest frame, count attempted/empty
   resolves, compute copy dispatches and destination bytes, color/depth clears,
   attachment-clear promotions, EDRAM dumps and bytes/tiles, and direct-resolve
   attempts/outcomes. Record reason codes for no-op/empty paths. These counters
   describe work; they do not authorize skipping a guest operation.
3. **Identify passes semantically.** Alongside the transient sequence ordinal,
   key pass summaries by render-target bases/formats/sample count, attachment
   mask, dimensions/scissor, clear/load/store operations, resolve/copy mode,
   guest frame and stable shader/state signature. Record draw and submitted
   element counts. Verify signatures across frames and scales before grouping
   timings.
4. **Correlate asynchronous GPU timings.** Tag timestamp-query ranges with
   guest frame ID, queue submission ID, and semantic pass signature. Read query
   results after completion without blocking the producer. Include query
   period, valid bits, unavailable results, and query-pool capacity. Keep GPU
   busy separate from CPU fence waits.
5. **Correlate guest and host presentation events.** Propagate the guest frame
   ID through output refresh/capture into the presenter. Record host monotonic
   timestamps at guest swap, command submission, fence completion, presenter
   image acquire, presenter submit, and `vkQueuePresentKHR`. A present-call
   return is not proof of scanout; report display-present cadence only with a
   separate display timing source.
6. **Measure pipeline compilation only when relevant.** Record newly requested
   pipelines, actual create duration, queue delay, placeholder frames, and
   skipped presents. Keep startup/warmup separate from steady gameplay. Prior
   matched runs saw pipeline creation during startup/transition but none in a
   late steady interval; shader-pair changes and pipeline runs are not compile
   events.

All instrumentation should be opt-in or isolated to the profiling build,
bounded in storage, low overhead, tagged, and emitted in a machine-readable
format that an offline parser can aggregate by exact frame interval.

## Safe matched A/B procedure

1. Verify and record the exact loaded executable/runtime/plugin hashes and
   source revisions. Do not replace unrelated dirty artifacts or assume the
   source tree matches the deployed bundle.
2. Use the same authentic gameplay route, scene marker, input sequence, cache
   warmup, profile settings, and timing interval at 1x and 2x. Interleave
   control/candidate runs and repeat enough times to estimate run variation.
3. Keep timing windows free of frame readback/provenance work that alters the
   measured path. Capture matching authentic output in a separate correctness
   pass. The user alone judges visual acceptance.
4. Existing P6/P7/P8 and unsigned-fetch implementations have no general
   runtime on/off switch. Test them with isolated, ABI-matched builds; do not
   toggle incompatible descriptor layouts or shader variants mid-frame.
   Preserve pipeline/shader cache keys and versions, frame-in-flight ring
   retirement, shared-memory write-watch synchronization, attachment
   load/store semantics, and guest resolve behavior.
5. For any shader specialization, include every specialized property in the
   shader/pipeline modification key and persisted cache version, retain the
   generic signed/mixed/unsupported fallback, and verify cold and warm caches.
6. Do not accept lower fence waits, fewer descriptor writes, or different
   pass/clear counts alone as a performance win. Require repeated improvement
   in guest-swap wall intervals with equivalent scene/config and no demonstrated
   correctness regression.

## Offline reporting

The report should be generated from retained result metadata, app logs, and
machine-readable profiling rows. It should validate that config, frame range,
scale, and artifact hashes match before pairing runs; report median and tail
statistics plus control variation; and mark missing GPU/present measurements
as unavailable. Keep historical profile-build results in a separate section
from measurements of the current deployed bundle.
