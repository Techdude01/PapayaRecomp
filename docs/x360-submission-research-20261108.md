# Submission research — audited 2026-11-08

Source inventory verified by the primary agent. This is not a benchmark or approval to implement
asynchronous submission. The original Gemini report is retained under ignored
`evidence/recomp-research/gemini-submission-report-original.md`; its hash and audit status are in
`evidence/recomp-research/provenance.json`. No external implementation was imported into runtime code.

## What was verified

| Source | Verified revision | Finding |
| --- | --- | --- |
| UnleashedRecomp | `cf829a9eca8fb680fba4b0409ddeb6ca92f22e3c` | `Video::Present` enqueues commands for its render worker. |
| Its pinned Plume submodule | `11926860e878e68626ea99ec88562ce2b8badc4f` | `VulkanCommandQueue::executeCommandLists` calls `vkQueueSubmit` synchronously under the queue mutex. |
| DXVK | `829e377d2d5cf4b07455412fcabed66a1bf4390c` | `DxvkSubmissionQueue` creates submission and finish workers. Submission handles both command lists and presentation; finishing waits for timeline completion before notification and recycling. |
| WizitStrogg SDK PR #3 | Gemini reported `0c48a8e96697c8bdc4d169dbae6ecf0b34ef9b9e` | The directory recorded in provenance does not exist on audit. The claimed inspection is not locally corroborated; do not treat it as verified evidence. |

The first three checkout revisions match their provenance entries. Unleashed's Git tree also
confirms that the inspected Plume revision is its actual submodule pin.

Primary source permalinks:

- [Unleashed Video::Present](https://github.com/hedge-dev/UnleashedRecomp/blob/cf829a9eca8fb680fba4b0409ddeb6ca92f22e3c/UnleashedRecomp/gpu/video.cpp#L2791).
- [Plume VulkanCommandQueue::executeCommandLists](https://github.com/renderbag/plume/blob/11926860e878e68626ea99ec88562ce2b8badc4f/plume_vulkan.cpp#L3534).
- [DXVK worker creation and submission/finish logic](https://github.com/doitsujin/dxvk/blob/829e377d2d5cf4b07455412fcabed66a1bf4390c/src/dxvk/dxvk_queue.cpp).

No isolated performance gain applicable to cosmicR was established for these mechanisms.
DXVK is translation-layer evidence, not a static recompilation result.

## Our current path

Guest hooks publish into NativeX's 4096-slot queue. Its renderer consumes each command before
advancing the consumed counter. The guest command processor's signal gate waits for the renderer
queue's published work to be consumed.

Presentation uses Diligent's immediate context: finalize command buffers and synchronization
structures, execute submission, perform memory/release-queue housekeeping, recycle command state,
then queue presentation and finish the frame. The current submit path acquires the queue mutex,
calls the driver and records sync points synchronously. Deferred acquire and upload batching are
already implemented. Synchronous submission is an existing design, not proof of a performance bug.

Sources: `external/nativex/NativeXRenderer/src/commands.{h,cpp}`, `src/renderer.cpp`, `src/device.cpp`;
`external/nativex/DiligentCore/Graphics/GraphicsEngineVulkan/src/DeviceContextVkImpl.cpp`,
`RenderDeviceVkImpl.cpp`, `CommandQueueVkImpl.cpp`, `SwapChainVkImpl.cpp`.

The measured fully contained heavy window reported 1.568 ms for the present flush. Its detailed
breakdown has been implemented and built, but the next real diagnostic is still pending. Parent
wall times include child stages. They do not identify CPU encoding, GPU execution or a driver wait
without further evidence.

## Corrections to Gemini's conclusions

1. **Two frames in flight is a limit, not measured overlap.** It does not establish that the next
   frame is ready, nor supply 7–9 ms of free CPU work. Current presentation immediately follows
   synchronous submission on the same queue. Offloading submit alone can make present block on
   that queue instead. A viable design must handle ordered submit/present jobs, owned immutable
   submit data, retained resources, fence publication, guest signal gates, backpressure, failure,
   resize and shutdown. Prove next-frame producer readiness before promising overlap.
2. **Moving finalization earlier is not an optimization by itself.** It may reduce the named
   flush scope while preserving the same frame cost. An actual candidate must remove redundant
   barriers/pass breaks or demonstrate useful overlap. Earlier closure can introduce extra
   rendering scopes and tile stores. The proposed pre-close experiment is rejected as stated.
3. **A large driver-call wall time does not establish Metal encoding.** It may include driver CPU
   work, synchronization, scheduling or backpressure. Inspect CPU/GPU evidence before assigning
   its cause. KosmicKrisp and MoltenVK are distinct drivers, not interchangeable explanations.
4. **The 0.8 ms invalidation claim was overstated.** For a single call measured at 0.8 ms, removing
   only that direct contribution cannot supply a 1 ms gain by itself; it could still fall in the
   0.5 ms review band. Multiple submissions, overlap and downstream effects require measurement.
   No exact gain ceiling follows from a possibly overlapping parent wall scope alone.
5. **Cleanup must be measured separately.** Post-present global retirement measured only ~0.022 ms,
   but per-submit shrink/purge is inside flush and not yet isolated. Do not conflate the two.
   A background worker adds contention/lifetime obligations; bounded amortization is the simpler
   first candidate only if a substantial, deferrable cost is demonstrated.

## Conditional next steps

- Run one fresh `present-720p` diagnostic at the user-confirmed 120 Hz display setting. Return only
  the heavy scene's complete phase window and the nested flush breakdown.
- If `queue_driver_submit` dominates: investigate driver CPU/wait attribution and actual producer
  readiness. DXVK supplies a design reference for ordered submit/present ownership, not a drop-in
  worker or a guaranteed speedup. Do not move a live Diligent context onto another thread.
- If command finalization dominates: identify the particular closure/barrier work and redundant
  pass interruptions. Do not merely relocate the same call before the timer.
- If shrink/purge dominates: establish completion/lifetime rules and bounded memory cost before
  trying amortization. Do not begin with an unmeasured retirement thread.

No speculative gain estimates or unconditional candidate ranking survive this audit. The pending
phase measurement selects the branch. Fine visual acceptance remains the user's decision; timing
acceptance requires one matched clean 120 Hz A/B, with at least 1 ms gain (0.5 ms for review).
