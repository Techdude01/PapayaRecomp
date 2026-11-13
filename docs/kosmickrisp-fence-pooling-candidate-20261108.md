# KosmicKrisp Metal fence pooling candidate — 2026-11-08

Status: implemented, default off; Mesa driver source modified and patched relative to matching commit `c5fb1c32656da08d6a12af46fd95702a9e32c0f1`; runner profile registered (`fence-pool-720p`); 21 runner tests passed. No game run, visual verdict or performance gain claimed.

- **Candidate Cvar**: `--native_x_renderer_kosmickrisp_fence_pool=true` (default: `false`)
- **Driver Environment Variable**: `KOSMICKRISP_FENCE_POOL=1` (or `MESA_KK_FENCE_POOL=1`)
- **Runner Profile**: `fence-pool-720p`
- **Patch**: `patches/kosmickrisp-fence-pooling-20261108.patch` (SHA-256: `64a285062bcbb17cd8e797f227deb86d3ba938773b384bf18f5d982108d692fb`)

---

## 1. Opportunity and Boundaries

Sampling of driver submission revealed significant CPU wall time spent inside KosmicKrisp deferred command execution (`vk_cmd_queue_execute`). With asynchronous submission moving this replay off the main renderer thread, driver execution remains on the submission worker. During replay, every encoder transition (render, blit, compute) signals a fence via `kk_encoder_signal_fence()`, which calls `mtl_new_fence(dev)` (`[dev newFence]`), triggering repeated kernel allocations.

This candidate pools idle `MTLFence` objects on `struct kk_device`, reusing them across submissions once GPU execution has completed.

### Strict Synchronization Boundaries

1. **Intra-Submission Fences**:
   - Fences produced and consumed entirely within submission $N$'s `main.cmd_buffer` are queued in `encoder->main.fences`.
   - Metal invokes `addCompletedHandler` (`kk_post_execution_release_internal`) strictly after all producing and consuming GPU work on that command buffer has completed.
   - These fences are recycled into `dev->fence_pool` at that callback.

2. **The Carried Fence (`queue->wait_fence`)**:
   - The final fence of submission $N$ is signaled by submission $N$'s last encoder and popped via `queue->wait_fence = util_dynarray_pop(&encoder->main.fences)` in `kk_queue_submit()`.
   - It is deliberately **omitted** from submission $N$'s completion array.
   - In submission $N+1$, `queue->wait_fence` is pushed into submission $N+1$'s `main.fences` array, and its first encoder waits on it.
   - It is only recycled when submission $N+1$'s `addCompletedHandler` fires. At that point, both producer (submission $N$) and consumer (submission $N+1$) have retired on the GPU.

3. **Concurrency**:
   - Allocation occurs on the submission/replay thread (`kk_encoder_signal_fence`).
   - Recycling occurs on Metal's internal completion thread (`kk_post_execution_release_internal`).
   - All access to `dev->fence_pool.fences` is synchronized with `dev->fence_pool.mutex` (`simple_mtx_t`).

4. **Zero Risk When Disabled**:
   - When disabled (`false` / `0`), `kk_device_alloc_fence` falls back to `mtl_new_fence` and `kk_device_recycle_fence` falls back to `mtl_release`, reproducing unpatched baseline behavior bit-for-bit.

---

## 2. Code Changes

### A. KosmicKrisp Driver (`evidence/recomp-research/mesa-kosmickrisp` at `c5fb1c3265`)

1. **`src/kosmickrisp/vulkan/kk_device.h`**:
   - Added `struct kk_fence_pool { simple_mtx_t mutex; struct util_dynarray fences; bool enabled; } fence_pool;` to `struct kk_device`.
   - Declared `kk_device_alloc_fence(struct kk_device *dev)` and `kk_device_recycle_fence(struct kk_device *dev, mtl_fence *fence)`.

2. **`src/kosmickrisp/vulkan/kk_device.c`**:
   - In `kk_parse_device_environment_options`: parses `KOSMICKRISP_FENCE_POOL` and `MESA_KK_FENCE_POOL`.
   - In `kk_CreateDevice`: initializes `dev->fence_pool.mutex` and `dev->fence_pool.fences`.
   - In `kk_DestroyDevice`: drains and calls `mtl_release` on all pooled fences, destroys mutex and dynarray.
   - Implemented `kk_device_alloc_fence` (pops from pool if non-empty, else calls `mtl_new_fence`) and `kk_device_recycle_fence` (pushes to pool if enabled, else calls `mtl_release`).

3. **`src/kosmickrisp/vulkan/kk_encoder.h` & `kk_encoder.c`**:
   - Forward declared `struct kk_device;`, updated `struct kk_encoder` to store `struct kk_device *dev`.
   - In `kk_encoder_init`: accepts `struct kk_device *device`.
   - In `kk_encoder_signal_fence`: replaces `mtl_new_fence(encoder->dev)` with `kk_device_alloc_fence(encoder->dev)`.
   - In `kk_post_execution_release_internal`: replaces `mtl_release(*fence)` with `kk_device_recycle_fence(dev, *fence)`.
   - In `kk_post_execution_release`: passes `encoder->dev` to `kk_post_execution_release_internal`.

4. **`src/kosmickrisp/vulkan/kk_queue.c`**:
   - In `kk_queue_submit`: passes `dev` to `kk_encoder_init(dev, queue, &encoder)`.

### B. NativeXRenderer Bridge (`external/nativex/NativeXRenderer/src/device.cpp`)

- Declared cvar: `REXCVAR_DEFINE_BOOL(native_x_renderer_kosmickrisp_fence_pool, false, "NativeXRenderer", "Candidate: safe KosmicKrisp Metal fence pooling; default off");`.
- Before Vulkan device creation in `NativeXDevice::InitDevice`: if cvar is true, sets `setenv("KOSMICKRISP_FENCE_POOL", "1", 1)`.
- Logs effective state: `REXLOG_INFO("[KK_FENCE_POOL] enabled={}", pool_active);`.

### C. Runner Centralization (`tools/run-profiles.toml` & `tools/run-game`)

- Added `[profiles.fence-pool-720p]` benchmark profile with `native_x_renderer_kosmickrisp_fence_pool = true`.
- Registered `native_x_renderer_kosmickrisp_fence_pool` in `CANDIDATES` dictionary.
- Added verification check in `inspect_capture`: enforces `[KK_FENCE_POOL] enabled=true` log confirmation for candidate runs.
- Added unit test in `tools/tests/test_run_game.py`: `test_fence_pool_candidate_requires_effective_runtime_flag`.

---

## 3. Validation Completed

- **Mesa Working Tree**: Clean diff applied to commit `c5fb1c32656da08d6a12af46fd95702a9e32c0f1`.
- **Patch Generation**: `patches/kosmickrisp-fence-pooling-20261108.patch` generated and verified.
- **Runner Unit Tests**: 21 of 21 tests passed (`python3 -m unittest discover -s tools/tests`).
- **Profile Planning**: `tools/run-game plan fence-pool-720p` succeeds with matching arguments.

---

## 4. Benchmark Runner Instructions

Per `AGENTS.md`, benchmark on AC power at physical 120 Hz with matched workload and cooldown:

```sh
# 1. Run baseline (control arm with async submission on, fence pool off)
tools/run-game run baseline-720p

# 2. Run candidate (candidate arm with async submission on, fence pool on)
tools/run-game run fence-pool-720p

# 3. Compare runs
tools/run-game compare out/runs/<baseline_dir> out/runs/<candidate_dir>
```

Acceptance threshold: gain $\ge 1.0\text{ ms}$; flag $\ge 0.5\text{ ms}$ for human review. Final visual acceptance remains reserved exclusively for the human user.
