# Asynchronous submission candidate — 2026-11-08

Status: implemented, default off; build and host tests passed. No game run,
visual verdict or performance gain claimed. Flag:
`native_x_renderer_async_submission`. Runner: `async-submit-720p`.

## Opportunity and boundaries

The clean diagnostic measured approximately 1.496 ms/present inside driver
submission. Sampling shows deferred Vulkan-to-Metal replay there. A submit-only
worker would immediately be waited on by synchronous presentation. This candidate
instead queues both operations in one FIFO, permitting subsequent offscreen
recording before the next deferred back-buffer acquisition.

This moves work; it does not remove it. Driver contention, early next-frame
acquisition, guest gates, pool overhead or GPU pressure can consume the overlap.
The measured submit wall time is not a promised frame-time saving.

## Ownership and synchronization

- The immediate context finalizes the command buffer and reserves its fence value.
  The queued job owns copies of command-buffer/semaphore/stage arrays and timeline
  values. Unsupported submit chains drain the worker and use the synchronous path.
- A sync-point reference retains the submission fence and generated semaphores.
  Existing Diligent GPU-fence release queues retain GPU resources, dynamic heaps,
  descriptors and command buffers. Queue completion used for retirement is clamped
  to driver-returned submissions as well as GPU completion.
- In the candidate, each immediate/deferred context command buffer gets its own
  Vulkan pool, reused only after GPU completion. KosmicKrisp replay accesses its
  pool's BO free list; it must not race next-frame reset/allocation from that pool.
  This adds pools and may reduce allocator reuse; the A/B includes that overhead.
- Presentation copies the semaphore, swapchain handle and image index into its
  FIFO job. The swapchain retains their owning objects until the result is consumed
  and normal GPU idle/release handling completes. Results are checked before the
  next image acquire; out-of-date/suboptimal results use existing recreation paths.
- There are at most two pending CPU jobs plus the executing job. The existing
  NativeX two-frame GPU limit, guest command-consumption gate and captured guest
  data processing are unchanged. `UpdateBuffer` copies source bytes into the upload
  heap while recording; worker jobs do not borrow those guest/CPU source pointers.
- Sparse binds, explicit signals, idle waits, ordinary synchronous present calls
  and raw queue access drain prior jobs. Resize/destruction await pending present,
  then retain existing flush/idle teardown. Worker destruction drains accepted jobs
  and joins before queue-owned objects are released. No worker is detached.
- On Apple, each job has an autorelease pool and the worker is named
  `NativeXSubmit`. A failed queued driver submit terminates with an error log
  rather than reporting success or leaving CPU/guest fence waits hanging. Unexpected
  present errors likewise fail explicitly. This experimental path does not attempt
  device-loss recovery.

The default path remains synchronous. No KosmicKrisp source/binary or driver
configuration was changed. No draw, resolve, barrier or guest signal was removed.

## Validation and runner handoff

Supported game files verified with `tools/verify-game game`. Built through CMake:
`cosmic_destruct` and `native_async_submission_test`. The host test exercises
owned submit arrays/timeline values after caller destruction, FIFO submit/present,
producer progress while the consumer is blocked, bounded backpressure, returned
status/exceptions, and shutdown draining. It does not exercise actual Vulkan pool
allocation, driver errors, swapchain recreation or in-game rendering.

All 19 runner tests passed, including rejection of an async candidate whose runtime
log does not confirm the flag. Effective setting is logged as
`[NXR_ASYNC_SUBMISSION] enabled=true|false`.

Run one clean matched pair on AC power at physical 120 Hz:

```sh
tools/run-game run baseline-720p
tools/run-game run async-submit-720p
tools/run-game compare <control-directory> <candidate-directory>
```

Use the rebuilt executable for both arms. No sampling, tracing, extra flags or
runner edits. Stop on crash, hang, missing presents or invalid capture and return
the artifacts rather than changing synchronization to make the run pass. Report
mean/median/p95/p99, draw counts/failures, identities and validity. Keep defaults
off unless a matched gain reaches the existing acceptance policy and the human
has inspected visuals. A sub-0.5 ms gain does not justify another pair.

CSV intervals now mark renderer-side present handoff followed by the existing
GPU frame-limit wait; actual `vkQueuePresentKHR` occurs on the worker. Compare
settled throughput over the full capture, not individual handoff intervals or
input-to-display latency. Existing nested flush wall timers on the recording
thread do not include worker driver time. A decrease in that timer alone is not
performance evidence.
