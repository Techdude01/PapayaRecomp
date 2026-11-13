# DXVK submission ownership — audited source notes

Inspected revision: `829e377d2d5cf4b07455412fcabed66a1bf4390c` in
`evidence/recomp-research/dxvk/`. This is translation-layer evidence, not a cosmicR performance
result. The original Gemini report is archived under the same evidence directory's parent;
its hash is recorded in provenance. No DXVK source was imported into runtime code.

## Verified normal path

- `DxvkContext::flushCommandList` calls `endRecording` before handing the command list to device
  submission. It then begins recording on a list obtained from `createCommandList`. This avoids
  an unconditional wait for the submitted list's GPU completion; it does not guarantee that
  enqueue, allocation, descriptor synchronization or every related call is nonblocking.
- `DxvkSubmissionQueue::submit` moves the submit entry into `m_submitQueue`. `present` inserts
  presentation into the same FIFO. The submission worker processes each entry under the device
  queue mutex. It moves the front entry into a local object, then removes the queue element only
  after attempting submission; it does not pop before executing the driver operation.
- Successful submissions are forwarded to `m_finishQueue` with their timeline values. The finish
  worker normally waits for the graphics and transfer timeline values, calls `notifyObjects`,
  removes the finish entry, resets the command list and recycles it.
- `notifyObjects` clears tracked object references and notifies signal trackers. `reset` also
  clears tracking state and performs additional pool/descriptor/pipeline housekeeping.
- Ref-counted command-list and resource references retain the required lifetimes. `Rc` does not
  establish unique ownership; claims of exclusive mutation require checking the call sites.

Source permalinks at the inspected revision:

- [Context flush and fresh recording](https://github.com/doitsujin/dxvk/blob/829e377d2d5cf4b07455412fcabed66a1bf4390c/src/dxvk/dxvk_context.cpp#L145).
- [Submission queue, capacity, workers and shutdown](https://github.com/doitsujin/dxvk/blob/829e377d2d5cf4b07455412fcabed66a1bf4390c/src/dxvk/dxvk_queue.cpp).
- [notifyObjects](https://github.com/doitsujin/dxvk/blob/829e377d2d5cf4b07455412fcabed66a1bf4390c/src/dxvk/dxvk_cmdlist.h#L390).
- [Command-list reset](https://github.com/doitsujin/dxvk/blob/829e377d2d5cf4b07455412fcabed66a1bf4390c/src/dxvk/dxvk_cmdlist.cpp#L455).
- [Command-list acquisition](https://github.com/doitsujin/dxvk/blob/829e377d2d5cf4b07455412fcabed66a1bf4390c/src/dxvk/dxvk_device.cpp#L179).

## Corrections important to any design comparison

| Earlier claim | What the inspected code supports |
| --- | --- |
| Hard bound of 32 queue entries | `submit` waits until combined sizes are **at most 32 before pushing**, allowing 33 immediately afterward. `present` bypasses that capacity wait entirely. This is not a universal 32-entry bound on the shared queues. |
| CPU submission timeline proves successful driver submission | `m_submitTimeline.signal` occurs after the worker attempt, including failure/device-loss paths. It establishes processing progress in this loop, not GPU completion or unconditional successful acceptance. Error state must be checked separately. |
| Recycling strictly requires a successful semaphore wait | That describes the normal successful path. Device loss skips the wait; a timeout is converted to device loss. Cleanup can proceed through the terminal-error path without successful GPU completion. This is not a valid-rendering success signal. |
| Shutdown broadcasts all conditions and drains the queues | The queue destructor sets stopped, notifies append/submit conditions, then joins workers. Worker loops can return on stopped rather than drain. Wider caller lifecycle must establish any prior idle/drain guarantee; this destructor alone does not prove it. |
| Producer immediately resumes without blocking | Submission capacity, locks and command-list acquisition can cost or block. The important distinction is that ordinary enqueue does not explicitly wait for that submitted list to finish on the GPU. |

These qualifications are not claims that DXVK's design is defective. They distinguish a queue
component's behavior from the broader device teardown and error-handling contracts around it.

## Implications for cosmicR

The useful precedent is the complete pipeline: immutable/owned work packages, ordered submit and
present processing, explicit processing-progress versus GPU-completion states, retained resource
lifetimes, bounded backpressure and terminal-error handling. Merely moving `vkQueueSubmit` to a
thread would not reproduce these contracts or establish useful CPU overlap.

Local Diligent seams to inspect if the new flush diagnostic supports this direction:

1. `DeviceContextVkImpl::Flush`: ownership of submitted command buffers and synchronization arrays
   while the immediate context resets and records subsequent work.
2. `RenderDeviceVkImpl::ExecuteCommandBuffer` / release queues: ownership and completion values
   required by deferred destruction, command-buffer recycling and dynamic memory.
3. `CommandQueueVkImpl::Submit`: queue mutex, reserved fence values, sync-point creation/publication,
   driver errors and interactions with other queue operations.
4. `SwapChainVkImpl::Present`: ordered submission/presentation, semaphore reuse, resize and teardown.
5. NativeX signal gates: when renderer-consumed work must also be submitted or completed before
   guest-visible synchronization can proceed.

No Diligent threading change is approved by these notes. The next missing evidence remains the
fresh heavy-scene flush breakdown at 120 Hz, followed by critical-path/overlap measurements if
submission dominates. Do not spend more research effort ranking an asynchronous design before
those results exist.
