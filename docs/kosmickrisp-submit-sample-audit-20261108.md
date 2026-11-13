# Submit sample audit — 2026-11-08

Evidence: `out/runs/20261108T211902Z-submit-sample-720p-99ecc9/cpu-sample.txt`.
These are aggregated stack samples, not call counts, CPU cycle counts, or clean
benchmark timings. The earlier untraced phase diagnostic measured approximately
1.496 ms/present inside the driver submit call.

## Observed path

The NativeXRenderer thread has 833 samples. The present flush contains 143
samples under driver submission: 142 in deferred `vk_cmd_queue_execute` and one
in `mtl_command_buffer_commit`. The replay branch is about 17% of this thread's
samples; it aggregates many calls during sampling, not one flush.

Summing only direct children of the replay dispatcher gives disjoint categories:

| Direct replay child | Samples |
| --- | ---: |
| Begin rendering | 63 |
| End rendering | 30 |
| Draw | 14 |
| Copy buffer | 13 |
| Pipeline barrier | 8 |
| Copy image | 4 |
| Draw indexed | 4 |
| Bind graphics pipeline | 4 |
| Clear attachments | 1 |
| Dispatcher with no sampled child | 1 |
| Total | 142 |

Rendering-scope operations are the largest observed category. Do not sum nested
encoder initialization, fence, IOKit and
kernel frames: those describe the same sampled stacks at different depths.

There are 23 samples containing `mtl_new_fence` in the 142-sample replay branch
(24 across the present subtree). This does **not** establish a number of fence
creations per frame or flush. Fence creation reaches
IOKit/kernel IPC; no explicit GPU-completion wait appears in the replay stacks.
This supports a translation/encoding target, but does not prove all submit wall
time is active CPU work, explain clean-run p95, or rule out GPU bottlenecks elsewhere.

## Source identity blocks a driver patch

The sample contains `kk_encoder_signal_fence_and_end`,
`mtl_command_buffer_commit`, and classic Metal command-buffer encoder methods.
The inspected Facepunch checkout at `1e92f5b` lacks those two C functions and
describes a different MTL4 path. Its resubmission-only replay explanation cannot
be applied to this binary. Diligent already records with
`VK_COMMAND_BUFFER_USAGE_ONE_TIME_SUBMIT_BIT`; enabling that flag is not a candidate.

## Next implementation targets

1. Reduce unnecessary render-scope breaks and copies at the NativeX/Diligent seam,
   preserving barriers, attachment load/store contents and guest-visible resolves.
   This removes encoding work instead of merely moving it. First identify exact
   repeated transitions and whether an intervening operation requires each break.
2. Keep asynchronous submit as an overlap candidate, not an assumed 1.5 ms win.
   Present ordering and guest queue gates may immediately wait for the worker.
   Owned jobs must retain command buffers, submit arrays and resources until their
   appropriate completion milestones; shutdown, resize and errors need ordered drains.
3. Investigate fence reuse only against matching driver source. Reusing a live
   fence or removing synchronization based on sampling alone is unsafe.

No candidate is accepted from this diagnostic. Cleanup and finalization remain
low-value targets according to the earlier phase measurements.
