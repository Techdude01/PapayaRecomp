# KosmicKrisp Command Finalization and Submission Source Map

> **Runtime mismatch observed:** the 2026-11-08 CPU sample contains deferred
> `vk_cmd_queue_execute`, `kk_encoder_signal_fence_and_end`, and
> `mtl_command_buffer_commit` under submission. The latter two functions are absent
> from this checkout's KosmicKrisp source, which uses a different MTL4 path.
> Do not use this map as the implementation of the installed driver.
> See [the sample audit](kosmickrisp-submit-sample-audit-20261108.md).

> Primary-agent audit: the inspected checkout is at the recorded `1e92f5b` revision.
> The native-timeline/immediate-submit selection, inline driver callback, unconditional
> residency commit/request, and command-finalization calls below are corroborated by that source.
> This is a **provisional source map**, not proof that the installed binary was built from this
> exact tree. Matching paths, symbols and a reported upstream base do not establish that identity.
> The recorded full base object is not available in the local shallow checkout, so its ancestry
> was not independently verified. Stack examples are hypotheses for sampling, not observed stacks.
> A Metal wrapper call alone does not establish its CPU blocking behavior or cost. In particular,
> “None” in the wait column means no explicit wait found in inspected wrapper code, not a timing guarantee.


## 1. Installed Driver Revision and Provenance Limitations

### Installed Binary Record
- **Binary Path**: `/Applications/Astris.app/Contents/Frameworks/libvulkan_kosmickrisp.dylib`
- **Reported Driver Info**: `Mesa 26.2.0-devel (git-c5fb1c3265)`
- **SHA-256**: `98f3259c7c53ea3c263bb62574bbe9f8148aa991ff19c2eb5753b06f03ce0ac0`
- **Active ICD Manifest**: `out/kosmickrisp-trial-20261028/trial-icd.json` (pointing to the system library above)
- **Local Record**: [`docs/dependencies.md`](../docs/dependencies.md#L8-L12) and `out/kosmickrisp-trial-20261028/driver-provenance.json`

### Provenance Limitations and Primary Source Identification
The installed binary reports `git-c5fb1c3265`. In upstream Mesa, commit [`c5fb1c32656da08d6a12af46fd95702a9e32c0f1`](https://gitlab.freedesktop.org/mesa/mesa/-/commit/c5fb1c32656da08d6a12af46fd95702a9e32c0f1) is a standard freedreno commit dated 2026-05-27, prior to KosmicKrisp integration. Embedded string inspection of `/Applications/Astris.app/Contents/Frameworks/libvulkan_kosmickrisp.dylib` establishes that the driver contains the `src/kosmickrisp/vulkan/kk_*.c` and `src/kosmickrisp/bridge/mtl_*.m` implementation.

A candidate primary source repository was located at:
- **Remote**: [`https://github.com/Facepunch/mesa-kosmickrisp.git`](https://github.com/Facepunch/mesa-kosmickrisp.git)
- **Branch**: `sbox-macos`
- **Inspected Commit**: [`1e92f5bcbcb06c1739a5210d5602f6dcf2ff6f7b`](https://github.com/Facepunch/mesa-kosmickrisp/commit/1e92f5bcbcb06c1739a5210d5602f6dcf2ff6f7b) (HEAD of `sbox-macos`)
- **Upstream Mesa Base Commit**: [`c5fb1c32656da08d6a12af46fd95702a9e32c0f1`](https://github.com/Facepunch/mesa-kosmickrisp/commit/c5fb1c32656da08d6a12af46fd95702a9e32c0f1)
- **License**: MIT
- **Local Research Checkout**: [`evidence/recomp-research/mesa-kosmickrisp/`](../evidence/recomp-research/mesa-kosmickrisp/) (recorded in [`evidence/recomp-research/provenance.json`](../evidence/recomp-research/provenance.json))

> [!NOTE]
> Because the local binary is an installed third-party artifact whose full build environment is not captured in-tree, this source map is **provisional** on the exact match between the compiled binary and the inspected `Facepunch/mesa-kosmickrisp` source tree. The embedded strings, symbol names, and debug paths (`../src/kosmickrisp/vulkan/kk_*.c`, `../src/vulkan/runtime/vk_*.c`) strictly match the inspected source files.

---

## 2. Compact Function Chain and Operation Map

The following table traces the complete path from Vulkan entry points through KosmicKrisp and the Objective-C Metal bridge (`src/kosmickrisp/bridge/`) to Metal API calls.

| Entry Point | Function Chain | Operation | Calling Thread | Possible Wait | Exact Source Permalink |
|---|---|---|---|---|---|
| `vkEndCommandBuffer` | `kk_EndCommandBuffer` → `end_recording` | Guard check `cmd->vk.state == RECORDING` | Renderer thread | None | [`kk_cmd_buffer.c:238`](https://github.com/Facepunch/mesa-kosmickrisp/blob/1e92f5bcbcb06c1739a5210d5602f6dcf2ff6f7b/src/kosmickrisp/vulkan/kk_cmd_buffer.c#L238) |
| `vkEndCommandBuffer` | `end_recording` → `cs_end` → `end_encoder` | Emits Metal memory barrier across all stages: `mtl_barrier_after_stages(MTL_STAGE_ALL, MTL_STAGE_ALL)` | Renderer thread | None | [`kk_cmd_buffer.c:334`](https://github.com/Facepunch/mesa-kosmickrisp/blob/1e92f5bcbcb06c1739a5210d5602f6dcf2ff6f7b/src/kosmickrisp/vulkan/kk_cmd_buffer.c#L334) |
| `vkEndCommandBuffer` | `end_encoder` → `mtl_end_encoding` | Ends active Metal command encoder: `[(id<MTL4CommandEncoder>)enc endEncoding]` | Renderer thread | None | [`mtl_encoder.m:17`](https://github.com/Facepunch/mesa-kosmickrisp/blob/1e92f5bcbcb06c1739a5210d5602f6dcf2ff6f7b/src/kosmickrisp/bridge/mtl_encoder.m#L17) |
| `vkEndCommandBuffer` | `end_encoder` → `mtl_release` | Releases Metal encoder reference | Renderer thread | None | [`kk_cmd_buffer.c:339`](https://github.com/Facepunch/mesa-kosmickrisp/blob/1e92f5bcbcb06c1739a5210d5602f6dcf2ff6f7b/src/kosmickrisp/vulkan/kk_cmd_buffer.c#L339) |
| `vkEndCommandBuffer` | `end_recording` → `mtl_end_command_buffer` | Finalizes Metal command buffer: `[(id<MTL4CommandBuffer>)cmd_buf endCommandBuffer]` | Renderer thread | None | [`mtl_command_buffer.m:39`](https://github.com/Facepunch/mesa-kosmickrisp/blob/1e92f5bcbcb06c1739a5210d5602f6dcf2ff6f7b/src/kosmickrisp/bridge/mtl_command_buffer.m#L39) |
| `vkEndCommandBuffer` | `end_recording` → `kk_cmd_pool_return_allocator` | Pushes Metal command allocator back into `pool->metal.free_allocators` dynarray | Renderer thread | None | [`kk_cmd_pool.c:101`](https://github.com/Facepunch/mesa-kosmickrisp/blob/1e92f5bcbcb06c1739a5210d5602f6dcf2ff6f7b/src/kosmickrisp/vulkan/kk_cmd_pool.c#L101) |
| `vkEndCommandBuffer` | `vk_command_buffer_end` | Mesa runtime state transition (`RECORDING` → `EXECUTABLE`) | Renderer thread | None | [`vk_command_buffer.c:147`](https://github.com/Facepunch/mesa-kosmickrisp/blob/1e92f5bcbcb06c1739a5210d5602f6dcf2ff6f7b/src/vulkan/runtime/vk_command_buffer.c#L147) |
| `vkQueueSubmit` / `vkQueueSubmit2` | `vk_common_QueueSubmit2` → `vk_queue_submit_create` / `vk_queue_merge_submit` | Mesa runtime allocates and merges submits into `struct vk_queue_submit` | Renderer thread | None (heap allocation) | [`vk_queue.c:1278`](https://github.com/Facepunch/mesa-kosmickrisp/blob/1e92f5bcbcb06c1739a5210d5602f6dcf2ff6f7b/src/vulkan/runtime/vk_queue.c#L1278) |
| `vkQueueSubmit` | `vk_queue_submit` | Evaluates `device->submit_mode`. In KosmicKrisp, `submit_mode == VK_QUEUE_SUBMIT_MODE_IMMEDIATE` | Renderer thread | None | [`vk_queue.c:1080`](https://github.com/Facepunch/mesa-kosmickrisp/blob/1e92f5bcbcb06c1739a5210d5602f6dcf2ff6f7b/src/vulkan/runtime/vk_queue.c#L1080) |
| `vkQueueSubmit` | `vk_queue_submit_final` → `vk_queue_lock` | Locks Mesa queue: `simple_mtx_lock(&queue->lock)` | Renderer thread | Lock contention if concurrent thread accesses queue | [`vk_queue.c:650`](https://github.com/Facepunch/mesa-kosmickrisp/blob/1e92f5bcbcb06c1739a5210d5602f6dcf2ff6f7b/src/vulkan/runtime/vk_queue.c#L650) |
| `vkQueueSubmit` | `vk_queue_submit_final` → `queue->driver_submit` | Dispatches to driver callback `kk_queue_submit` | Renderer thread | None | [`vk_queue.c:651`](https://github.com/Facepunch/mesa-kosmickrisp/blob/1e92f5bcbcb06c1739a5210d5602f6dcf2ff6f7b/src/vulkan/runtime/vk_queue.c#L651) |
| `vkQueueSubmit` | `kk_queue_submit` → `mtl_wait_for_event` | Loops over wait semaphores; calls `[(id<MTL4CommandQueue>)q waitForEvent:e value:val]` | Renderer thread | Non-blocking CPU call (instructs GPU queue scheduler to wait) | [`kk_queue.c:189`](https://github.com/Facepunch/mesa-kosmickrisp/blob/1e92f5bcbcb06c1739a5210d5602f6dcf2ff6f7b/src/kosmickrisp/vulkan/kk_queue.c#L189) |
| `vkQueueSubmit` | `kk_queue_submit` → `kk_device_make_resources_resident` | Acquires residency mutex: `simple_mtx_lock(&dev->residency_set.mutex)` | Renderer thread | Mutex contention if asset allocation runs concurrently | [`kk_device.c:483`](https://github.com/Facepunch/mesa-kosmickrisp/blob/1e92f5bcbcb06c1739a5210d5602f6dcf2ff6f7b/src/kosmickrisp/vulkan/kk_device.c#L483) |
| `vkQueueSubmit` | `kk_device_make_resources_resident` → `mtl_residency_set_commit` | Commits residency set: `[(id<MTLResidencySet>)set commit]` | Renderer thread | Kernel/Metal residency commit overhead | [`mtl_residency_set.m:47`](https://github.com/Facepunch/mesa-kosmickrisp/blob/1e92f5bcbcb06c1739a5210d5602f6dcf2ff6f7b/src/kosmickrisp/bridge/mtl_residency_set.m#L47) |
| `vkQueueSubmit` | `kk_device_make_resources_resident` → `mtl_residency_set_request_residency` | Enforces GPU residency: `[(id<MTLResidencySet>)set requestResidency]` | Renderer thread | Kernel memory residency evaluation | [`mtl_residency_set.m:56`](https://github.com/Facepunch/mesa-kosmickrisp/blob/1e92f5bcbcb06c1739a5210d5602f6dcf2ff6f7b/src/kosmickrisp/bridge/mtl_residency_set.m#L56) |
| `vkQueueSubmit` | `kk_queue_submit` → `mtl_command_queue_wait_for_drawable` | If `cmd_buffer->drawable` (WSI swapchain only): `[(id<MTL4CommandQueue>)q waitForDrawable:d]` | Renderer thread | Can block if display compositor drawable pool is exhausted | [`kk_queue.c:202`](https://github.com/Facepunch/mesa-kosmickrisp/blob/1e92f5bcbcb06c1739a5210d5602f6dcf2ff6f7b/src/kosmickrisp/vulkan/kk_queue.c#L202) |
| `vkQueueSubmit` | `kk_queue_submit` → `rerecord_and_commit_cmd_buffer` | **Only if `cmd_buffer->submitted` is true** (re-submission of command buffer): pops or creates secondary command buffer, executes `vk_cmd_queue_execute`, and commits | Renderer thread | Full re-recording overhead; acquires `mtx_lock(&queue->mutex)` | [`kk_queue.c:209`](https://github.com/Facepunch/mesa-kosmickrisp/blob/1e92f5bcbcb06c1739a5210d5602f6dcf2ff6f7b/src/kosmickrisp/vulkan/kk_queue.c#L209) |
| `vkQueueSubmit` | `kk_queue_submit` → `kk_queue_commit` | Normal submission (first submit): creates `MTL4CommitOptions` and registers feedback handler | Renderer thread | Heap allocation (`[MTL4CommitOptions new]`) | [`kk_queue.c:98`](https://github.com/Facepunch/mesa-kosmickrisp/blob/1e92f5bcbcb06c1739a5210d5602f6dcf2ff6f7b/src/kosmickrisp/vulkan/kk_queue.c#L98) |
| `vkQueueSubmit` | `kk_queue_commit` → `mtl_command_queue_commit` | Submits command buffer: `[(id<MTL4CommandQueue>)q commit:cmds count:1 options:opt]` | Renderer thread | Kernel transition (`IOAccelerator` / `IOConnectCallMethod`) and Metal driver batch dispatch | [`mtl_command_queue.m:108`](https://github.com/Facepunch/mesa-kosmickrisp/blob/1e92f5bcbcb06c1739a5210d5602f6dcf2ff6f7b/src/kosmickrisp/bridge/mtl_command_queue.m#L108) |
| `vkQueueSubmit` | `kk_queue_submit` → `mtl_command_queue_signal_drawable` | If `cmd_buffer->drawable` (WSI swapchain only): `[(id<MTL4CommandQueue>)q signalDrawable:d]` | Renderer thread | None | [`kk_queue.c:219`](https://github.com/Facepunch/mesa-kosmickrisp/blob/1e92f5bcbcb06c1739a5210d5602f6dcf2ff6f7b/src/kosmickrisp/vulkan/kk_queue.c#L219) |
| `vkQueueSubmit` | `kk_queue_submit` → `mtl_signal_event` | Loops over signal semaphores; calls `[(id<MTL4CommandQueue>)q signalEvent:e value:val]` | Renderer thread | Non-blocking CPU call (enqueues GPU-side event signal) | [`kk_queue.c:230`](https://github.com/Facepunch/mesa-kosmickrisp/blob/1e92f5bcbcb06c1739a5210d5602f6dcf2ff6f7b/src/kosmickrisp/vulkan/kk_queue.c#L230) |
| `vkQueueSubmit` | `vk_queue_submit_final` → `vk_queue_unlock` | Unlocks Mesa queue: `simple_mtx_unlock(&queue->lock)` | Renderer thread | None | [`vk_queue.c:652`](https://github.com/Facepunch/mesa-kosmickrisp/blob/1e92f5bcbcb06c1739a5210d5602f6dcf2ff6f7b/src/vulkan/runtime/vk_queue.c#L652) |

---

## 3. Structural Findings

### A. Metal Command Encoding and Finalization
- **During Recording**: Draws and dispatches directly record commands into Metal render/compute encoders (`cmd->metal.render` / `cmd->metal.compute`) via Objective-C bridge functions in `mtl_encoder.m`.
- **At `vkEndCommandBuffer`**:
  - `cs_end()` executes [`mtl_barrier_after_stages(encoder, MTL_STAGE_ALL, MTL_STAGE_ALL)`](https://github.com/Facepunch/mesa-kosmickrisp/blob/1e92f5bcbcb06c1739a5210d5602f6dcf2ff6f7b/src/kosmickrisp/vulkan/kk_cmd_buffer.c#L337).
  - It calls `mtl_end_encoding()` (`[enc endEncoding]`) to close the active encoder.
  - It calls `mtl_end_command_buffer()` (`[cmd_buf endCommandBuffer]`) to close the underlying `MTL4CommandBuffer`.
- **At `vkQueueSubmit`**:
  - In the standard execution path, `vkQueueSubmit` **does not encode any Metal commands**. It takes the already-ended `MTL4CommandBuffer` and commits it to the Metal command queue.
  - **Exception (Re-recording)**: If a `VkCommandBuffer` is submitted multiple times without re-recording (`cmd_buffer->submitted == true`), Metal's restriction that command buffers are strictly single-use forces KosmicKrisp to execute [`rerecord_and_commit_cmd_buffer()`](https://github.com/Facepunch/mesa-kosmickrisp/blob/1e92f5bcbcb06c1739a5210d5602f6dcf2ff6f7b/src/kosmickrisp/vulkan/kk_queue.c#L106). This path replays the entire command buffer through `vk_cmd_queue_execute()`, creating and encoding a fresh secondary `MTL4CommandBuffer` inline inside `vkQueueSubmit`. *(In cosmicR, DiligentCore resets/re-records command buffers each frame, avoiding this re-record penalty).*

### B. Lock Acquisition
1. **DiligentCore Queue Lock**: [`CommandQueueVkImpl::Submit`](../external/nativex/DiligentCore/Graphics/GraphicsEngineVulkan/src/CommandQueueVkImpl.cpp#L154) locks `m_QueueMutex` before calling `vkQueueSubmit`.
2. **Mesa Vulkan Runtime Queue Lock**: [`vk_queue.c:650`](https://github.com/Facepunch/mesa-kosmickrisp/blob/1e92f5bcbcb06c1739a5210d5602f6dcf2ff6f7b/src/vulkan/runtime/vk_queue.c#L650) takes `simple_mtx_lock(&queue->lock)`.
3. **KosmicKrisp Device Residency Lock**: [`kk_device.c:483`](https://github.com/Facepunch/mesa-kosmickrisp/blob/1e92f5bcbcb06c1739a5210d5602f6dcf2ff6f7b/src/kosmickrisp/vulkan/kk_device.c#L483) takes `simple_mtx_lock(&dev->residency_set.mutex)` to commit and request residency on `MTLResidencySet`.
4. **Queue Re-record Lock**: [`kk_queue.c:117`](https://github.com/Facepunch/mesa-kosmickrisp/blob/1e92f5bcbcb06c1739a5210d5602f6dcf2ff6f7b/src/kosmickrisp/vulkan/kk_queue.c#L117) takes `mtx_lock(&queue->mutex)` only during command buffer re-recording or completion callbacks.

### C. Waits for GPU Completion or Available Resources
- **GPU Semaphore Waits**: In `kk_queue_submit`, wait semaphores execute [`mtl_wait_for_event(queue->mtl_handle, sync->mtl_handle, wait->wait_value)`](https://github.com/Facepunch/mesa-kosmickrisp/blob/1e92f5bcbcb06c1739a5210d5602f6dcf2ff6f7b/src/kosmickrisp/bridge/mtl_command_queue.m#L90), which maps to `[q waitForEvent:e value:value]`. **This is an asynchronous GPU-side queue wait.** It does not block the calling CPU thread.
- **GPU Signal Semaphores**: Signal semaphores execute `mtl_signal_event` (`[q signalEvent:e value:value]`), which is also an asynchronous GPU-side signal.
- **Potential CPU Waits**:
  - `mtl_command_queue_wait_for_drawable`: Maps to `[q waitForDrawable:d]`. On Metal, if swapchain presentation is back-pressured by the display compositor, this call can block the calling thread. In cosmicR's presentation flow, this is associated with swapchain presentation, not standard command buffer flushes.
  - Driver commit blocking: While `[MTL4CommandQueue commit:count:options:]` does not wait for GPU execution to complete, it may block on internal kernel queues (`IOAccelerator`) if the driver's command ring buffer is full.

### D. Allocation and Recycling of Command Buffers
- KosmicKrisp pools `MTL4CommandAllocator` and `MTL4CommandBuffer` in `struct kk_cmd_pool` ([`kk_cmd_pool.c:88-124`](https://github.com/Facepunch/mesa-kosmickrisp/blob/1e92f5bcbcb06c1739a5210d5602f6dcf2ff6f7b/src/kosmickrisp/vulkan/kk_cmd_pool.c#L88-L124)):
  - `kk_cmd_pool_get_allocator`: Pops from `pool->metal.free_allocators` dynarray; if empty, invokes `mtl_new_command_allocator(dev->mtl_handle)`.
  - `kk_cmd_pool_return_allocator`: Pushes back to `free_allocators`.
  - `kk_cmd_pool_get_cmd_buf`: Pops from `pool->metal.free_cmd_bufs` dynarray; if empty, invokes `mtl_new_command_buffer(dev->mtl_handle)`.
  - `kk_cmd_pool_return_cmd_buf`: Pushes back to `free_cmd_bufs`.
- At `vkEndCommandBuffer`, `end_recording` returns the allocator (`cmd->metal.allocator`) to the pool.
- At `kk_reset_cmd_buffer_internal` / `kk_destroy_cmd_buffer`, the command buffer is returned to the pool.

### E. Hand-Off to Other Threads
- In KosmicKrisp's native timeline mode, **`vkQueueSubmit` does not hand work off to a Mesa worker thread**; execution occurs synchronously on the calling thread down to `[MTL4CommandQueue commit:count:options:]`.
- The call to `[MTL4CommandQueue commit:count:options:]` hands the command buffers to Metal's underlying driver threads and the kernel (`IOAccelerator`).
- Asynchronous completion is monitored via `addFeedbackHandler:` ([`mtl_command_queue.m:28`](https://github.com/Facepunch/mesa-kosmickrisp/blob/1e92f5bcbcb06c1739a5210d5602f6dcf2ff6f7b/src/kosmickrisp/bridge/mtl_command_queue.m#L28)), which executes `commit_callback` or `rerecord_commit_callback` asynchronously on a Metal dispatch queue when the GPU finishes the submission.

---

## 4. Configuration Controls and Defaults

| Configuration Control | Implementation Seam | Default | Actual Runtime Effect |
|---|---|---|---|
| `MESA_VK_ENABLE_SUBMIT_THREAD` | [`vk_device.c:237`](https://github.com/Facepunch/mesa-kosmickrisp/blob/1e92f5bcbcb06c1739a5210d5602f6dcf2ff6f7b/src/vulkan/runtime/vk_device.c#L237) | Not set (`false`) | **No effect in KosmicKrisp.** KosmicKrisp registers native timeline support (`VK_SYNC_FEATURE_WAIT_BEFORE_SIGNAL` backed by `MTLSharedEvent`), causing `get_timeline_mode()` to return `VK_DEVICE_TIMELINE_MODE_NATIVE`. In native mode, [`vk_device.c:229`](https://github.com/Facepunch/mesa-kosmickrisp/blob/1e92f5bcbcb06c1739a5210d5602f6dcf2ff6f7b/src/vulkan/runtime/vk_device.c#L229) sets `submit_mode = VK_QUEUE_SUBMIT_MODE_IMMEDIATE` unconditionally; the environment check for `MESA_VK_ENABLE_SUBMIT_THREAD` is inside the `VK_DEVICE_TIMELINE_MODE_ASSISTED` branch and is never reached. |
| `MESA_KK_GPU_CAPTURE` | [`kk_physical_device.c:1091`](https://github.com/Facepunch/mesa-kosmickrisp/blob/1e92f5bcbcb06c1739a5210d5602f6dcf2ff6f7b/src/kosmickrisp/vulkan/kk_physical_device.c#L1091) | `false` | When true, enables Metal GPU trace capture on device creation via `mtl_start_gpu_capture()`. |
| `MESA_KK_GPU_CAPTURE_DIRECTORY` | [`kk_device.c:336`](https://github.com/Facepunch/mesa-kosmickrisp/blob/1e92f5bcbcb06c1739a5210d5602f6dcf2ff6f7b/src/kosmickrisp/vulkan/kk_device.c#L336) | `NULL` | Specifies output path for `.gputrace` archives if capture is enabled. |
| `MESA_KK_DISABLE_WORKAROUNDS` | [`kk_physical_device.c:1093`](https://github.com/Facepunch/mesa-kosmickrisp/blob/1e92f5bcbcb06c1739a5210d5602f6dcf2ff6f7b/src/kosmickrisp/vulkan/kk_physical_device.c#L1093) | `""` | Comma-separated list (or `"all"`) to bypass driver workarounds. |
| `MESA_VK_ABORT_ON_DEVICE_LOSS` | [`vk_queue.c:136`](https://github.com/Facepunch/mesa-kosmickrisp/blob/1e92f5bcbcb06c1739a5210d5602f6dcf2ff6f7b/src/vulkan/runtime/vk_queue.c#L136) | `false` | Calls `abort()` immediately if a queue or device loss occurs. |
| `MESA_VK_MAX_TIMEOUT` | [`vk_sync.c:311`](https://github.com/Facepunch/mesa-kosmickrisp/blob/1e92f5bcbcb06c1739a5210d5602f6dcf2ff6f7b/src/vulkan/runtime/vk_sync.c#L311) | `0` (disabled) | Clamps absolute timeout nanoseconds in `vk_sync_wait_many()`. |
| `MESA_KK_DEBUG` | [`kk_debug.c:17`](https://github.com/Facepunch/mesa-kosmickrisp/blob/1e92f5bcbcb06c1739a5210d5602f6dcf2ff6f7b/src/kosmickrisp/vulkan/kk_debug.c#L17) | `0` | Debug flags: `nir`, `msl`, `force_robustness`. |

---

## 5. CPU Stack Signatures for Disambiguating Flush Bottlenecks

When sampling the renderer thread during the 1.57 ms present flush, the following CPU stack frame patterns distinguish command encoding, lock contention, and blocking kernel waits:

### 1. Metal Command Buffer & Encoder Finalization (`flush_finalize`)
Characterized by active user-space Objective-C messaging and Metal state finalization without kernel traps:
```text
DeviceContextVkImpl::Flush()
  CommandBufferVkImpl::EndCommandBuffer()
    kk_EndCommandBuffer()
      end_recording()
        cs_end()
          end_encoder()
            mtl_barrier_after_stages()
              -[MTL4CommandEncoder memoryBarrierWithScope:afterStages:beforeStages:]
            mtl_end_encoding()
              -[MTL4CommandEncoder endEncoding]
        mtl_end_command_buffer()
          -[MTL4CommandBuffer endCommandBuffer]
```

### 2. Metal Driver Queue Commit & Kernel Submission (`queue_driver_submit`)
Active CPU time spent inside Apple's user-mode Metal driver framework preparing hardware command descriptors:
```text
CommandQueueVkImpl::Submit()
  vk_common_QueueSubmit2()
    vk_queue_submit_final()
      kk_queue_submit()
        kk_queue_commit()
          mtl_command_queue_commit()
            -[MTL4CommandQueue commit:count:options:]
              -[IOGPUMetalCommandQueue submitCommandBuffers:count:]
                IOConnectCallMethod() / mach_msg2_trap
```

### 3. Lock Contention (`queue_lock` or internal mutexes)
Threads blocked waiting on mutexes will show operating system synchronization traps:
- **Diligent Queue Mutex**:
  ```text
  CommandQueueVkImpl::Submit()
    std::mutex::lock()
      __psynch_mutexwait
  ```
- **Mesa Runtime Queue Lock**:
  ```text
  vk_queue_submit_final()
    vk_queue_lock()
      simple_mtx_lock()
        pthread_mutex_lock() / __psynch_mutexwait
  ```
- **KosmicKrisp Residency Lock**:
  ```text
  kk_device_make_resources_resident()
    simple_mtx_lock()
      pthread_mutex_lock() / __psynch_mutexwait
  ```

### 4. Blocking Resource or Synchronization Waits
If `vkQueueSubmit` stalls on resource availability or presentation throttling:
- **Swapchain Backpressure (Waiting for Drawable)**:
  ```text
  kk_queue_submit()
    mtl_command_queue_wait_for_drawable()
      -[MTL4CommandQueue waitForDrawable:]
        dispatch_semaphore_wait() / semaphore_wait_trap
  ```
- **CPU Timeline Wait (Synchronous Fence or Semaphore Wait)**:
  ```text
  kk_timeline_wait()
    mtl_shared_event_wait_until_signaled_value()
      -[MTLSharedEvent waitUntilSignaledValue:timeoutMS:]
        __psynch_cvwait
  ```

---

## 6. Unresolved Factual Questions

1. **Kernel vs. User-Space Time in `[MTL4CommandQueue commit:count:options:]`**:
   - *Question*: In `kk_queue_commit`, how much of the wall duration inside `mtl_command_queue_commit` is spent in user-mode descriptor batching vs. blocking inside `IOConnectCallMethod` kernel transitions?
   - *Required Evidence*: A CPU sampling trace (e.g. via `sample cosmic_destruct` or Instruments Time Profiler) isolating the call tree beneath `-[MTL4CommandQueue commit:count:options:]`.

2. **Residency Set Overhead in Active Frames**:
   - *Question*: In `kk_queue_submit`, does `kk_device_make_resources_resident()` ([`kk_device.c:481`](https://github.com/Facepunch/mesa-kosmickrisp/blob/1e92f5bcbcb06c1739a5210d5602f6dcf2ff6f7b/src/kosmickrisp/vulkan/kk_device.c#L481)) contribute significantly to CPU wall time via `[MTLResidencySet commit]` when large numbers of textures are bound?
   - *Required Evidence*: Profile trace showing exclusive CPU time in `mtl_residency_set_commit` / `mtl_residency_set_request_residency`.

3. **Re-recording Frequency in cosmicR**:
   - *Question*: Does cosmicR ever trigger `cmd_buffer->submitted == true` inside `kk_queue_submit`, which would force synchronous command buffer re-recording via [`rerecord_and_commit_cmd_buffer()`](https://github.com/Facepunch/mesa-kosmickrisp/blob/1e92f5bcbcb06c1739a5210d5602f6dcf2ff6f7b/src/kosmickrisp/vulkan/kk_queue.c#L209)?
   - *Source Check*: In [`DeviceContextVkImpl::Flush()`](../external/nativex/DiligentCore/Graphics/GraphicsEngineVulkan/src/DeviceContextVkImpl.cpp#L1741), Diligent disposes the command buffer to the release queue after execution (`DisposeCurrentCmdBuffer`), and `CommandBuffer::Reset()` is called on line 1758, implying normal frames are one-time submissions. Real-run verification via DTrace or log probe is needed to confirm re-recording never fires during routine presentation.
