# KosmicKrisp Installed Binary Source Map and Encoder Transition Analysis

**Date**: 2026-11-08\
**Target Installed Binary**: `/Applications/Astris.app/Contents/Frameworks/libvulkan_kosmickrisp.dylib`\
**Installed Binary SHA-256**: `98f3259c7c53ea3c263bb62574bbe9f8148aa991ff19c2eb5753b06f03ce0ac0`\
**Reported Version**: `Mesa 26.2.0-devel (git-c5fb1c3265)`\
**Matched Upstream Commit**: `c5fb1c32656da08d6a12af46fd95702a9e32c0f1` (Merge date: 2026-05-27, upstream Mesa merge base for LunarG's KosmicKrisp)\
**Remote Repository**: `https://github.com/Facepunch/mesa-kosmickrisp.git`\
**Checkout Location**: `evidence/recomp-research/mesa-kosmickrisp` (fetched `c5fb1c32656da08d6a12af46fd95702a9e32c0f1`)\
**Scope**: Research-only source mapping, encoder transition tracing, fence lifecycle tracking, and upstream patch inspection. Strictly no code edits, no benchmarks, no inferred allocation counts, and no claimed FPS gains.

---

## 1. Source Identification and Binary Provenance

### Why the Existing `1e92f5b` Checkout Differed
The existing checkout was at commit `1e92f5b` (`kk: add geometry shader support`) on branch `sbox-macos`. In that development branch:
- Command buffer encoding was refactored into `src/kosmickrisp/bridge/mtl_encoder.m` targeting a restructured Metal 4 interface.
- Files `src/kosmickrisp/vulkan/kk_encoder.c` and `src/kosmickrisp/vulkan/kk_encoder.h` were completely removed.
- `kk_encoder_signal_fence_and_end` and `mtl_command_buffer_commit` do not exist in `1e92f5b`.

### Corroboration with Installed Binary at `c5fb1c3265`
Fetching commit `c5fb1c32656da08d6a12af46fd95702a9e32c0f1` directly from `origin` (`Facepunch/mesa-kosmickrisp.git`) recovers the exact codebase of the installed binary:
- `src/kosmickrisp/vulkan/kk_encoder.c` and `src/kosmickrisp/vulkan/kk_encoder.h` exist.
- All sampled and exported symbols match text addresses in `/Applications/Astris.app/Contents/Frameworks/libvulkan_kosmickrisp.dylib`:
  - `_kk_encoder_signal_fence_and_end`: text address `0x000cdb30`
  - `_mtl_command_buffer_commit`: text address `0x002bcd64`
  - `_kk_queue_submit`: text address `0x000d9e24`
  - `_kk_encoder_init`: text address `0x000cd7e8`
  - `_kk_encoder_submit`: text address `0x000cdd70`
  - `_kk_encoder_start_render`: text address `0x000cd874`
  - `_kk_render_encoder`: text address `0x000cdef0`
  - `_kk_compute_encoder`: text address `0x000ce064`
  - `_kk_blit_encoder`: text address `0x000ce120`
  - `_mtl_new_fence`: text address `0x002c0114`
  - `_mtl_render_update_fence`: text address `0x002bdf04`
  - `_mtl_render_wait_for_fence`: text address `0x002bdf50`

---

## 2. Deferred Command Queue Architecture (`vk_cmd_queue_execute`)

In `c5fb1c3265`, KosmicKrisp operates as a two-phase deferred translation layer:

1. **Recording Phase (`vkBeginCommandBuffer` -> `vkEndCommandBuffer`)**:
   - `kk_BeginCommandBuffer` ([`kk_cmd_buffer.c:126-136`](../evidence/recomp-research/mesa-kosmickrisp/src/kosmickrisp/vulkan/kk_cmd_buffer.c#L126-L136)) calls `vk_command_buffer_begin(&cmd->vk, pBeginInfo)`.
   - As the client application (NativeX / Diligent) calls `vkCmdDraw`, `vkCmdCopyBuffer`, `vkCmdPipelineBarrier2`, etc., Mesa's `vk_cmd_enqueue` records the API commands and parameters into a linked list: `cmd->vk.cmd_queue`.
   - `kk_EndCommandBuffer` ([`kk_cmd_buffer.c:139-144`](../evidence/recomp-research/mesa-kosmickrisp/src/kosmickrisp/vulkan/kk_cmd_buffer.c#L139-L144)) calls `vk_command_buffer_end(&cmd->vk)`.
   - **No Metal command buffers or encoders are created during recording.**
2. **Execution Phase (`vkQueueSubmit`)**:
   - `kk_queue_submit` ([`kk_queue.c:21-82`](../evidence/recomp-research/mesa-kosmickrisp/src/kosmickrisp/vulkan/kk_queue.c#L21-L82)) creates a new heap `struct kk_encoder` via `kk_encoder_init`, creating two Metal command buffers (`main` and `pre_gfx`) on `queue->main.mtl_handle` and `queue->pre_gfx.mtl_handle`.
   - For each `VkCommandBuffer`, `kk_queue_submit` invokes:
     ```c
     vk_cmd_queue_execute(&cmd_buffer->vk.cmd_queue,
                          kk_cmd_buffer_to_handle(cmd_buffer),
                          &dev->vk.dispatch_table);
     ```
   - This replays every enqueued command directly on the submission thread into the driver dispatch table (`dev->vk.dispatch_table`). The underlying handlers (`kk_CmdDraw`, `kk_CmdCopyBuffer`, etc.) then acquire the active Metal encoder and encode the commands into Metal.
   - After replaying, `kk_queue_submit` calls `kk_encoder_end(cmd_buffer)`.
   - Finally, `kk_encoder_submit(encoder)` commits the command buffers:
     ```c
     mtl_command_buffer_commit(encoder->pre_gfx.cmd_buffer);
     mtl_command_buffer_commit(encoder->main.cmd_buffer);
     ```

---

## 3. Render / Blit / Compute Encoder Transitions

Metal commands must be recorded inside strongly-typed command encoders (`MTLRenderCommandEncoder`, `MTLComputeCommandEncoder`, or `MTLBlitCommandEncoder`), and only one encoder can be active on a command buffer at a time.

```
       ┌───────────────────┐
       │ Active Encoder    │
       │ (Render/Blit/CS)  │
       └─────────┬─────────┘
                 │ Transition requested (type change or vkCmdPipelineBarrier2)
                 ▼
  kk_encoder_signal_fence_and_end(cmd)
   ├── 1. mtl_new_fence(dev) -> Allocates new MTLFence
   ├── 2. mtl_*_update_fence(enc, fence) -> Signals fence from current encoder
   ├── 3. wait_fence = true; append to encoder->main.fences
   └── 4. mtl_end_encoding(enc); mtl_release(enc); enc = NULL
                 │
                 ▼
       ┌───────────────────┐
       │ Next Encoder      │
       │ (Render/Blit/CS)  │
       └─────────┬─────────┘
                 │ Open new encoder
                 ├── mtl_new_*_command_encoder(...)
                 └── if (wait_fence) -> mtl_*_wait_for_fence(enc, last_fence); wait_fence = false
```

### Transition Sites in Source:
1. **Render Pass Start (`kk_encoder_start_render`)** ([`kk_encoder.c:60-109`](../evidence/recomp-research/mesa-kosmickrisp/src/kosmickrisp/vulkan/kk_encoder.c#L60-L109)):
   - If `encoder->main.last_used != KK_ENC_RENDER`, calls `kk_encoder_signal_fence_and_end(cmd)`.
   - Signals and waits on `encoder->event` to synchronize with `pre_gfx` compute tasks (e.g. triangle fan indices).
   - Creates a new `MTLRenderCommandEncoder` via `mtl_new_render_command_encoder_with_descriptor`.
   - If `encoder->main.wait_fence == true`, calls `mtl_render_wait_for_fence(encoder->main.encoder, top_fence)` before `MTLRenderStageVertex`.
2. **Compute Encoder Start (`kk_compute_encoder`)** ([`kk_encoder.c:436-457`](../evidence/recomp-research/mesa-kosmickrisp/src/kosmickrisp/vulkan/kk_encoder.c#L436-L457)):
   - If `last_used != KK_ENC_COMPUTE`, calls `kk_encoder_signal_fence_and_end(cmd)`.
   - Creates `mtl_new_compute_command_encoder`.
   - If `wait_fence == true`, calls `mtl_compute_wait_for_fence`.
3. **Blit Encoder Start (`kk_blit_encoder`)** ([`kk_encoder.c:459-476`](../evidence/recomp-research/mesa-kosmickrisp/src/kosmickrisp/vulkan/kk_encoder.c#L459-L476)):
   - If `last_used != KK_ENC_BLIT`, calls `upload_queue_writes(cmd)`, then `kk_encoder_signal_fence_and_end(cmd)`.
   - Creates `mtl_new_blit_command_encoder`.
   - If `wait_fence == true`, calls `mtl_blit_wait_for_fence`.
4. **Pipeline Barriers (`kk_CmdPipelineBarrier2`)** ([`kk_cmd_buffer.c:158-171`](../evidence/recomp-research/mesa-kosmickrisp/src/kosmickrisp/vulkan/kk_cmd_buffer.c#L158-L171)):
   - Unconditionally calls `kk_encoder_signal_fence_and_end(cmd)`.
   - If the previous encoder was a render encoder, restarts it immediately via `kk_encoder_start_render` and calls `kk_cmd_buffer_dirty_all_gfx(cmd)`.
   - *Note*: While `kk_can_ignore_barrier` is defined at lines 146-156, it is **never called** in `kk_CmdPipelineBarrier2`. Every barrier forces an encoder split and a new fence.

---

## 4. Fence Allocation, Tracking, and Lifetime

1. **Allocation (`kk_encoder_signal_fence`)** ([`kk_encoder.c:166-193`](../evidence/recomp-research/mesa-kosmickrisp/src/kosmickrisp/vulkan/kk_encoder.c#L166-L193)):
   ```c
   mtl_fence *fence = mtl_new_fence(encoder->dev);
   ```
   - Each encoder transition allocates a brand-new `MTLFence` through `[dev newFence]` ([`mtl_sync.m:16`](../evidence/recomp-research/mesa-kosmickrisp/src/kosmickrisp/bridge/mtl_sync.m#L16)).
   - In `c5fb1c3265`, **there is no fence pool or cache**.
2. **Tracking**:
   - The newly allocated fence is appended to `encoder->main.fences` (`struct util_dynarray`).
   - The encoder updates the fence:
     - Render: `[enc updateFence:f afterStages:MTLRenderStageFragment]`
     - Compute / Blit: `[enc updateFence:f]`
   - `encoder->main.wait_fence = true;` guarantees the subsequent encoder calls `waitForFence`.
3. **Lifetime & Destruction**:
   - At the conclusion of `kk_queue_submit`:
     ```c
     if (util_dynarray_num_elements(&encoder->main.fences, mtl_fence *) > 0)
        queue->wait_fence = util_dynarray_pop(&encoder->main.fences, mtl_fence *);
     ```
     The last fence is retained in `queue->wait_fence` to chain execution into the next submission.
   - All other fences remain alive in `encoder->main.fences` until GPU execution completes.
   - `kk_encoder_submit` registers a completion handler:
     ```c
     mtl_add_completed_handler(encoder->main.cmd_buffer, kk_post_execution_release, encoder);
     ```
   - Upon GPU completion, Metal invokes `kk_post_execution_release`, which calls `kk_post_execution_release_internal`:
     ```c
     mtl_release(encoder->cmd_buffer);
     util_dynarray_foreach(&encoder->fences, mtl_fence *, fence)
        mtl_release(*fence);
     util_dynarray_fini(&encoder->fences);
     ```
     Every fence allocated during the frame is released via `[fence release]`.

---

## 5. Existing Upstream Patches and Optimization Candidates

Inspection of `Facepunch/mesa-kosmickrisp.git` reveals existing upstream commits addressing these exact mechanisms:

### 1. Encoder Replay Merging across Command Buffers
- **Commit**: `e5718c88adc86ee5c510dd98f48c4f359d6d9dba` (Author: Pol, 2026-09-13; present in PR #2 / PR #7).
- **Title**: `kk: merge consecutive single-pass command buffers into one encoder`
- **Mechanism**:
  - Detects consecutive single-pass `VkCommandBuffer` objects whose render passes continue each other (same attachment views, area, layers, view mask, and load ops of `LOAD` or `NONE` with no pending resolve).
  - Replays their `vk_cmd_queue` entries into a single merged recording.
  - Intercepts `vkCmdEndRendering`: instead of ending the Metal render encoder, it suspends the encoder. The next compatible `vkCmdBeginRendering` resumes it, avoiding the tile load/store and the Metal encoder restart.
  - Drops the eager recordings and recycles resource sets unsubmitted.
- **Correctness Constraints**:
  - Disallowed if any intervening compute, blit, query, barrier split, resolve, or drawable presentation occurs.
  - Attachments and load/store ops must be identical and continuous.

### 2. Device Residency Snapshot Caching
- **Commit**: `ca6732fd2d5d75e54a0db4b7e354778d55d8f4a0` (PR #7).
- **Title**: `kk: reuse immutable device residency snapshots`
- **Mechanism**:
  - Caches committed device allocation snapshots until heap membership changes, eliminating redundant allocation copies and residency commits (`mtl_residency_set_commit`) on every submission.

### 3. Redundant Barrier & Fence Elimination
- **Source Observation**:
  - In `c5fb1c3265:src/kosmickrisp/vulkan/kk_cmd_buffer.c:158`, `kk_CmdPipelineBarrier2` splits the encoder and allocates a fence **unconditionally**, without consulting `pDependencyInfo` or `kk_can_ignore_barrier`.
- **Optimization Seam**:
  - At the NativeX/Diligent seam, identify and eliminate redundant pipeline barriers (e.g. barriers between draws sharing the same render target that do not require an attachment reload).
  - Inside the driver, filtering no-op barriers or raster-order-only barriers prevents `kk_encoder_signal_fence_and_end` from splitting the active `MTLRenderCommandEncoder`.

### 4. Safe Fence Pooling
- **Mechanism**:
  - Because `mtl_new_fence` triggers kernel/IOKit allocations, a thread-safe free list of `MTLFence` objects could be maintained on `kk_device`.
  - Instead of releasing fences in `kk_post_execution_release_internal`, push completed fences into a device fence pool.
  - `kk_encoder_signal_fence` pops from the pool if available, calling `mtl_new_fence` only when the pool is empty.
- **Correctness Constraints**:
  - A Metal fence **must never** be reused or reset until the command buffer that signaled it has finished execution on the GPU (ensured by returning to the pool only inside `addCompletedHandler`).

---

## 6. Verification Status

| Item | Status | Evidence |
| :--- | :--- | :--- |
| Matching Commit ID | **Verified** | `c5fb1c32656da08d6a12af46fd95702a9e32c0f1` fetched from `Facepunch/mesa-kosmickrisp.git`. |
| Installed Binary Identity | **Verified** | Exact match of driver string `Mesa 26.2.0-devel (git-c5fb1c3265)`, SHA-256, and symbol table addresses. |
| Symbols `kk_encoder_signal_fence_and_end` & `mtl_command_buffer_commit` | **Verified** | Defined in `src/kosmickrisp/vulkan/kk_encoder.c:195` and `src/kosmickrisp/bridge/mtl_command_buffer.m:53`. |
| Deferred `vk_cmd_queue_execute` in `kk_queue_submit` | **Verified** | Defined in `src/kosmickrisp/vulkan/kk_queue.c:56`. |
| Unconditional Barrier Encoder Splits | **Verified** | Inspected in `src/kosmickrisp/vulkan/kk_cmd_buffer.c:158`. |
| Runtime Allocation Counts & Millisecond Gains | **Explicitly Unverified** | Per strict guidelines, stack sample counts are not equated to allocation frequencies or FPS gains. |
# Primary-agent audit — 2026-11-08

The fetched `c5fb1c32656da08d6a12af46fd95702a9e32c0f1` source corroborates
the sampled deferred replay architecture and relevant function names. A matching
reported revision and symbols establish a strong source correspondence, not a
reproducible build identity or proof of absence of downstream patches.

Verified directly with `git show` against that revision:

- `kk_CmdPipelineBarrier2` calls `kk_encoder_signal_fence_and_end` without
  examining dependency contents; `kk_can_ignore_barrier` is unused there.
  **Not every barrier allocates a fence:** the end helper only signals/ends an
  active encoder. A barrier can also carry an execution dependency with zero
  access masks, so zero access is not by itself permission to remove it.
- Fence allocation has no pool in this path. Most fences are released by the
  completion handler, but the last fence is transferred to `queue->wait_fence`
  and consumed by the next submission. A pool must preserve both producer and
  consumer lifetimes, including queue teardown and concurrent callbacks; returning
  every fence on producer completion would be incorrect.
- `e5718c88` is a real patch, but its diff targets the newer MTL4 eager-recording
  architecture. It merges **separate single-pass command buffers within one
  submission**, not arbitrary passes inside one buffer. Its applicability requires
  actual command-buffer counts and compatible pass boundaries in cosmicR.
- `ca6732fd` is a real residency-snapshot patch for the newer path. The sample
  does not establish residency as a significant cost in the installed driver.

Next research should map the NativeX/Diligent operations that force render-scope
closure, distinguishing required copies/transitions from redundant ones. Do not
recommend a wholesale driver upgrade or barrier deletion from these findings.

---

