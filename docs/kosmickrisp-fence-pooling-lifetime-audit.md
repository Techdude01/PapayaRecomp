# KosmicKrisp Metal Fence Pooling Lifetime & Safety Audit

**Date**: 2026-11-08\
**Target Codebase**: Mesa KosmicKrisp commit [`c5fb1c32656da08d6a12af46fd95702a9e32c0f1`](https://github.com/Facepunch/mesa-kosmickrisp/commit/c5fb1c32656da08d6a12af46fd95702a9e32c0f1) (matching installed binary `/Applications/Astris.app/Contents/Frameworks/libvulkan_kosmickrisp.dylib`).\
**Objective**: Audit the complete lifecycle of `MTLFence` objects in KosmicKrisp to verify that fence pooling can be safely implemented without GPU-in-flight race conditions or Metal conformance violations.

---

## 1. Readiness Assessment

**Yes, we have complete, source-verified information to implement this candidate.**

All call sites touching `mtl_fence` in commit `c5fb1c3265` are accounted for in primary source files:
- Allocation: [`src/kosmickrisp/vulkan/kk_encoder.c:180`](../evidence/recomp-research/mesa-kosmickrisp/src/kosmickrisp/vulkan/kk_encoder.c#L180) (`mtl_new_fence`)
- Signaling: [`src/kosmickrisp/vulkan/kk_encoder.c:182-192`](../evidence/recomp-research/mesa-kosmickrisp/src/kosmickrisp/vulkan/kk_encoder.c#L182) (`mtl_*_update_fence`)
- Waiting: [`src/kosmickrisp/vulkan/kk_encoder.c:81, 362, 389`](../evidence/recomp-research/mesa-kosmickrisp/src/kosmickrisp/vulkan/kk_encoder.c#L81) (`mtl_*_wait_for_fence`)
- Carried Handoff: [`src/kosmickrisp/vulkan/kk_queue.c:40, 83`](../evidence/recomp-research/mesa-kosmickrisp/src/kosmickrisp/vulkan/kk_queue.c#L40) (`queue->wait_fence`)
- GPU Completion Release: [`src/kosmickrisp/vulkan/kk_encoder.c:246`](../evidence/recomp-research/mesa-kosmickrisp/src/kosmickrisp/vulkan/kk_encoder.c#L246) (`mtl_release`)

---

## 2. Complete Lifecycle Map of `mtl_fence` in `c5fb1c3265`

```
 [Submission N: CPU Replay Thread]
                │
                ▼
 1. ALLOCATION: kk_encoder_signal_fence()
    • Calls mtl_new_fence(dev) -> [dev newFence] (kernel allocation)
    • Updates fence: [enc updateFence:f (afterStages:Fragment)]
    • Sets main_enc->wait_fence = true
    • Appends to encoder->main.fences (dynarray)
                │
                ▼
 2. CONSUMPTION (INTRA-SUBMISSION): Next encoder on main
    • kk_encoder_start_render / compute / blit
    • Calls mtl_*_wait_for_fence(enc, top_fence)
    • Clears main_enc->wait_fence = false
                │
                ▼
 3. CARRIED FENCE EXTRACTION: kk_queue_submit()
    • queue->wait_fence = util_dynarray_pop(&encoder->main.fences)
    • The LAST fence is detached from Submission N's release array!
    • Remaining fences in encoder->main.fences belong ONLY to Submission N
                │
                ▼
 4. GPU SUBMISSION: kk_encoder_submit()
    • mtl_add_completed_handler(main.cmd_buffer, kk_post_execution_release, encoder)
    • mtl_command_buffer_commit(main.cmd_buffer)
                │
  ══════════════╪═══════════════════════════════════════════════════════════════
  [GPU Timeline]│ (GPU executes Submission N)
  ══════════════╪═══════════════════════════════════════════════════════════════
                │
                ├───────────────────────────────────────────────────────┐
                ▼                                                       ▼
 [Metal Dispatch Completion Thread]                 [Submission N+1: CPU Thread]
 5. INTRA-SUBMISSION RECYCLE:                       6. CARRIED FENCE INJECTION:
    • kk_post_execution_release_internal()             • util_dynarray_append(
    • Iterates encoder->main.fences                      &encoder_next->main.fences,
    • ALL producing & consuming work                     queue->wait_fence)
      in Submission N is FINISHED                      • encoder_next->wait_fence = true
    • SAFE TO RETURN TO POOL!                          • First encoder waits on it
                                                                        │
                                                    7. CARRIED FENCE RECYCLE:
                                                       • When Submission N+1 finishes
                                                         on GPU, its completion handler
                                                         releases/recycles the carried fence!
```

---

## 3. Proof of GPU Synchronization Safety

Apple Metal specification mandates:
> *An `MTLFence` tracks a single signal condition across encoders. A fence must not be updated while prior GPU commands that wait on or update that fence are still running on the hardware.*

Under KosmicKrisp's architecture:

### A. Intra-Submission Fences
- Every fence appended to `encoder->main.fences` (except the final popped fence) has both its updater (`updateFence:`) and its waiter (`waitForFence:`) encoded inside `encoder->main.cmd_buffer`.
- The completion callback registered via `mtl_add_completed_handler` is invoked by Metal only after `encoder->main.cmd_buffer` has completely finished execution on the GPU.
- **Safety Proof**: When `kk_post_execution_release_internal` runs, all GPU operations that could possibly touch these fences are completely retired. They can be pushed to an idle pool immediately.

### B. The Carried Fence (`queue->wait_fence`)
- The final fence of Submission $N$ is signaled by Submission $N$'s last encoder.
- In [`kk_queue.c:83`](../evidence/recomp-research/mesa-kosmickrisp/src/kosmickrisp/vulkan/kk_queue.c#L83), `queue->wait_fence = util_dynarray_pop(&encoder->main.fences, mtl_fence *);`.
- Because it was popped, it is **omitted** from Submission $N$'s completion release.
- In Submission $N+1$ ([`kk_queue.c:40`](../evidence/recomp-research/mesa-kosmickrisp/src/kosmickrisp/vulkan/kk_queue.c#L40)):
  ```c
  if (queue->wait_fence) {
     util_dynarray_append(&encoder->main.fences, queue->wait_fence);
     encoder->main.wait_fence = true;
  }
  ```
- Submission $N+1$ appends the carried fence to its own `encoder->main.fences` array. Its first encoder waits on it.
- When Submission $N+1$'s `main.cmd_buffer` finishes on the GPU, its completion handler executes `kk_post_execution_release_internal`, which iterates its `encoder->main.fences`.
- **Safety Proof**: The carried fence is only released (or recycled) when Submission $N+1$ finishes on the GPU. At that milestone, both the producer (Submission $N$) and the consumer (Submission $N+1$) are complete.

---

## 4. Exact Implementation Seams

### 1. Device Pool Structure and Option Gating
In [`src/kosmickrisp/vulkan/kk_device.h`](../evidence/recomp-research/mesa-kosmickrisp/src/kosmickrisp/vulkan/kk_device.h):
```c
struct kk_fence_pool {
   simple_mtx_t mutex;
   struct util_dynarray fences; // array of mtl_fence*
   bool enabled;
};
```
Add `struct kk_fence_pool fence_pool;` to `struct kk_device`.

In [`src/kosmickrisp/vulkan/kk_device.c`](../evidence/recomp-research/mesa-kosmickrisp/src/kosmickrisp/vulkan/kk_device.c):
- In `kk_CreateDevice`:
  ```c
  simple_mtx_init(&dev->fence_pool.mutex, mtx_plain);
  dev->fence_pool.fences = UTIL_DYNARRAY_INIT;
  dev->fence_pool.enabled = debug_get_bool_option("KOSMICKRISP_FENCE_POOL", false);
  ```
- In `kk_DestroyDevice`:
  ```c
  util_dynarray_foreach(&dev->fence_pool.fences, mtl_fence *, fence)
     mtl_release(*fence);
  util_dynarray_fini(&dev->fence_pool.fences);
  simple_mtx_destroy(&dev->fence_pool.mutex);
  ```

### 2. Allocation Seam (`kk_encoder_signal_fence`)
In [`src/kosmickrisp/vulkan/kk_encoder.c:180`](../evidence/recomp-research/mesa-kosmickrisp/src/kosmickrisp/vulkan/kk_encoder.c#L180):
Provide `kk_device_alloc_fence(struct kk_device *dev)`:
```c
mtl_fence *
kk_device_alloc_fence(struct kk_device *dev)
{
   if (dev->fence_pool.enabled) {
      simple_mtx_lock(&dev->fence_pool.mutex);
      if (util_dynarray_num_elements(&dev->fence_pool.fences, mtl_fence *) > 0) {
         mtl_fence *fence = util_dynarray_pop(&dev->fence_pool.fences, mtl_fence *);
         simple_mtx_unlock(&dev->fence_pool.mutex);
         return fence;
      }
      simple_mtx_unlock(&dev->fence_pool.mutex);
   }
   return mtl_new_fence(dev->mtl_handle);
}
```
Replace `mtl_new_fence(encoder->dev)` in `kk_encoder_signal_fence` with `kk_device_alloc_fence(dev)`.

### 3. Recycling Seam (`kk_post_execution_release_internal`)
In [`src/kosmickrisp/vulkan/kk_encoder.c:242`](../evidence/recomp-research/mesa-kosmickrisp/src/kosmickrisp/vulkan/kk_encoder.c#L242):
Provide `kk_device_recycle_fence(struct kk_device *dev, mtl_fence *fence)`:
```c
void
kk_device_recycle_fence(struct kk_device *dev, mtl_fence *fence)
{
   if (dev->fence_pool.enabled) {
      simple_mtx_lock(&dev->fence_pool.mutex);
      util_dynarray_append(&dev->fence_pool.fences, fence);
      simple_mtx_unlock(&dev->fence_pool.mutex);
   } else {
      mtl_release(fence);
   }
}
```
In `kk_post_execution_release_internal`:
Replace `mtl_release(*fence);` with `kk_device_recycle_fence(dev, *fence);`.

---

## 5. Potential Hazards and Defenses

1. **Thread Concurrency**:
   - `kk_post_execution_release_internal` executes on a background Metal completion thread.
   - `kk_encoder_signal_fence` executes on the submission thread.
   - **Defense**: All access to `dev->fence_pool.fences` is synchronized with `dev->fence_pool.mutex` (`simple_mtx_t`).
2. **Device Shutdown / Drain**:
   - What if `kk_DestroyDevice` is called while fences are in flight?
   - **Defense**: Vulkan requires `vkDeviceWaitIdle` or queue idle before `vkDestroyDevice`. All completion handlers fire before `kk_DestroyDevice` drains and destroys the pool.
3. **Queue Finish Leak**:
   - In [`kk_queue.c:134`](../evidence/recomp-research/mesa-kosmickrisp/src/kosmickrisp/vulkan/kk_queue.c#L134), `kk_queue_finish` checks `if (queue->wait_fence) mtl_release(queue->wait_fence);`.
   - **Defense**: If the queue finishes before a subsequent submit consumes `queue->wait_fence`, calling `mtl_release` cleanly destroys it without leaking or returning an unconsumed fence to the pool.
4. **Zero Risk When Disabled**:
   - When `KOSMICKRISP_FENCE_POOL=0`, the code path falls back strictly to `mtl_new_fence` and `mtl_release`, reproducing current baseline behavior bit-for-bit.
