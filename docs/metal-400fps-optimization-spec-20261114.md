# Technical Specification: Eliminating Metal Pipeline Stalls to Reach 400+ FPS

**Date:** 2026-11-14  
**Author:** cosmicR Graphics Engineering  
**Target Reviewer:** Hydrogen  
**Status:** Ready for Implementation  
**Target Milestone:** Milestone 3 High-Cadence Optimization (35 FPS → 400+ FPS)

---

## 1. Executive Summary & Goal

Recent work on GPU color/depth resolve batching and direct GPU front-buffer ownership improved guest-present cadence from 5 FPS to ~35–38 FPS, reducing frame interval from 51.7 ms to 25.7 ms. However, the engine remains bounded by high CPU/GPU pipeline overhead on simple loading screens and UI scenes that should easily achieve 400+ FPS.

This specification details the root causes behind the ~25 ms frame ceiling and provides exact, concrete architectural solutions for each bottleneck across six core areas:
1. **Render Encoder Thrashing (TBDR Tile Flush Elimination)**
2. **Per-Draw Resource Allocation & Objective-C / STL Heap Churn**
3. **Synchronous Filesystem Syscalls & JSON Disk Serialization**
4. **Presentation LUT Re-computation, CoreAnimation Flushing, and Triple-Buffering**
5. **Asynchronous Presentation Fencing (Removing `waitUntilCompleted` Stalls)**
6. **512 MiB Private Staging Memory & Redundant Bitvector Allocation**

---

## 2. Detailed Bottleneck Analysis & Technical Solutions

### Bottleneck 1: Encoder Thrashing (One Render Pass Per Draw on TBDR)

#### Root Cause
In `ExecuteDraw` (`src/native_metal_draw.mm`), each draw call constructs a dedicated `MTLRenderPassDescriptor`:
```objc
auto pass = [MTLRenderPassDescriptor renderPassDescriptor];
pass.colorAttachments[0].texture = target;
pass.colorAttachments[0].loadAction = MTLLoadActionLoad;
pass.colorAttachments[0].storeAction = MTLStoreActionStore;
auto enc = [cmd renderCommandEncoderWithDescriptor:pass];
// ... 1 draw call ...
[enc endEncoding];
```
On Apple Silicon’s Tile-Based Deferred Rendering (TBDR) architecture, calling `[enc endEncoding]` with `storeAction = MTLStoreActionStore` forces the GPU to write tile memory out to device system memory. Re-opening a new encoder with `loadAction = MTLLoadActionLoad` forces the GPU to reload those tiles from device memory back into on-chip SRAM. For scenes with 50–100 UI quads or text glyphs, this induces 50–100 full-screen tile-memory roundtrips per frame.

#### Technical Solution
1. **Persistent Render Command Encoder inside `SubmissionBatch`**:
   Extend `SubmissionBatch` (`src/native_metal_submission.h`) to maintain an active render encoder and the current target texture:
   ```objc
   id<MTLRenderCommandEncoder> render_encoder = nil;
   id<MTLTexture> current_render_target = nil;
   ```
2. **Encoder Reuse in `ExecuteDraw`**:
   Before encoding a draw, check if `active_submission->render_encoder` is non-nil and `active_submission->current_render_target == target`.
   - If matching, reuse the active encoder directly without `[enc endEncoding]`.
   - If target differs or no encoder is open, end the previous encoder, create a new one, and record `current_render_target = target`.
3. **Explicit Boundary Drain**:
   Close `render_encoder` (calling `[render_encoder endEncoding]; render_encoder = nil; current_render_target = nil;`) whenever:
   - A compute pass begins (`ResolveColorGpu`, `ResolveDepthGpu`).
   - A clear occurs (`FillRect`, `case Command::Type::kClear`).
   - A blit pass is executed.
   - Batch flushes or completes.
4. **Vertex Staging Blit Ordering**:
   Currently, `defer_draw` opens a `blitCommandEncoder` immediately before each draw to blit fetched vertex streams into `draw_shared`, forcing any active render encoder to close.
   - **Fix**: Allocate a ring-buffered shared buffer for the active frame/batch, write vertex fetches directly into it on CPU via `memcpy`, and bind offsets directly, OR batch all vertex stream copies into a single blit encoder pass before the draw sequence starts.

---

### Bottleneck 2: Per-Draw `MTLTextureView` Allocation & NSArray / STL Churn

#### Root Cause
1. **Driver-Level `newTextureViewWithPixelFormat`**:
   `[base newTextureViewWithPixelFormat:view_format textureType:MTLTextureType2DArray levels:NSMakeRange(0,view_levels) slices:NSMakeRange(0,1) swizzle:...]` is invoked on every single textured draw call. Creating a texture view involves kernel-mode allocations and state tracking in Metal.
2. **Objective-C `NSArray` Heap Allocation**:
   `for(id<MTLBuffer> r:@[draw_shared,system,vfb,...]) [enc useResource:r ...]` creates an `NSArray` object on the heap on every draw call.
3. **Heap Allocations in Fast Path**:
   `std::vector<uint32_t> indices(32,0)`, `nlohmann::json` objects (`guest_texture_json`, `plane_evidence`, `inline_json`), and temporary string creations occur even when `fast_path == true` and `debug_evidence == false`.

#### Technical Solution
1. **Texture View Cache**:
   Maintain a persistent cache keyed by `(base_texture_ptr, pixel_format, view_levels, swizzle_key)`:
   ```cpp
   using ViewKey = std::tuple<void*, uint32_t, uint32_t, uint32_t>;
   static std::map<ViewKey, id<MTLTexture>> s_view_cache;
   ```
   Retrieve from cache; only allocate when a new tuple is encountered.
2. **C-Array Resource Declaration**:
   Replace `@[...]` with a stack-allocated C-array passed to `[enc useResources:count:usage:stages:]`:
   ```objc
   id<MTLResource> resources[12] = {
     draw_shared, system, vfb, pfb, bool_loop, fetches,
     pind, null_buffer, views, samplers, table, root
   };
   [enc useResources:resources count:12 usage:MTLResourceUsageRead stages:MTLRenderStageVertex|MTLRenderStageFragment];
   ```
3. **Eliminate Temporary Allocations**:
   - Replace `std::vector<uint32_t> indices(32,0)` with stack-allocated `uint32_t indices[32] = {};`.
   - Gate all `nlohmann::json` object construction behind `if (debug_evidence)`.
   - Write packed constants directly into `pool_slot.vfb.contents` and `pool_slot.pfb.contents`, eliminating intermediate `std::vector<uint8_t>` buffers and `memcpy` calls.

---

### Bottleneck 3: Synchronous Disk I/O & Directory Creation per Frame

#### Root Cause
In `src/native_metal_guest.mm`:
1. `std::filesystem::create_directories(dir)` runs inside `Draw()` on every single draw call (`auto dir=directory/("draw-"+std::to_string(sequence));`).
2. `std::filesystem::create_directories(dir)` runs inside `case Command::Type::kPresent` on every frame (`auto dir=directory/("present-"+std::to_string(sequence));`).
3. In `Execute()`, `timing_events.flush()` and JSON serialization run on every single frame. At 400 FPS, this executes over 800 synchronous disk flushes and hundreds of kernel directory syscalls per second.

#### Technical Solution
1. **Gate `create_directories` behind Diagnostic Flags**:
   Wrap directory creation in `if (!fast_path || retain_all)`:
   ```cpp
   if (!fast_path || retain_all) {
     std::filesystem::create_directories(dir);
   }
   ```
2. **Buffer Diagnostic Logging in Memory**:
   - Write `metal-guest.json` only upon execution failure, test termination, or shutdown.
   - Buffer `frame-timing.jsonl` lines in memory during fast-path playback; flush to disk periodically (e.g., every 120 frames) or on shutdown.
   - Bypass per-command sequence directory formatting when evidence retention is disabled.

---

### Bottleneck 4: Presentation LUT Re-computation, `[CATransaction flush]`, and Triple-Buffering

#### Root Cause
In `src/native_metal_backend.mm` (`PresentQuad`):
1. **Per-Frame `_Float16` Computation**:
   A 1024-entry lookup table (`lut`) is computed using software `_Float16` math on every frame even when display gamma has not changed:
   ```cpp
   std::array<uint32_t,1024> lut{};
   for(unsigned v=0;v<256;++v)for(unsigned c=0;c<3;++c){ ... }
   ```
2. **`[CATransaction flush]` IPC Stall**:
   `[CATransaction flush]` is called immediately after `[command commit]`. When `CAMetalLayer.presentsWithTransaction == NO`, calling `[CATransaction flush]` forces synchronous IPC roundtrips to WindowServer on the AppKit main thread.
3. **Double-Buffering Drawable Starvation**:
   `layer.maximumDrawableCount` is currently clamped to 2 (`kSlotCount = 2`). When WindowServer holds one drawable during compositing, `[layer nextDrawable]` blocks on the display refresh rate (VSync), capping framerate at the display frequency.

#### Technical Solution
1. **Gamma LUT Memoization**:
   Cache `lut` along with a hash or version of the `gamma` table:
   ```cpp
   static std::array<uint32_t,1024> s_cached_lut;
   static std::array<uint32_t,256> s_last_gamma{};
   if (s_last_gamma != gamma) {
     for(unsigned v=0;v<256;++v) for(unsigned c=0;c<3;++c) { ... }
     s_last_gamma = gamma;
   }
   ```
2. **Remove Unnecessary `[CATransaction flush]`**:
   Delete `[CATransaction flush]` from the presentation hot path when `presentsWithTransaction == NO`.
3. **Triple-Buffered `maximumDrawableCount = 3`**:
   Increase `kSlotCount` and `layer.maximumDrawableCount` from 2 to 3. Set `layer.displaySyncEnabled = NO` in non-vsync diagnostic modes to allow presentation to decouple from the 60 Hz/120 Hz display compositor.

---

### Bottleneck 5: `SubmissionBatch::Flush` Stalling CPU Before `PresentQuad`

#### Root Cause
In `GuestExecutor::Run`, when `kPresent` arrives, `submission.Flush(error)` is called:
```cpp
if (c.type==Command::Type::kPresent || ...)
  if (!submission.Flush(error)) return false;
```
Inside `Flush()`, the command buffer executes `[pending waitUntilCompleted]`. This causes the CPU thread to block until the entire frame has finished rendering on the GPU, preventing the CPU from queueing `PresentQuad` or processing the next frame's commands in parallel with GPU execution.

#### Technical Solution
1. **Single-Queue FIFO Execution**:
   Because `GuestExecutor` and `Backend::PresentQuad` share the exact same `MTLCommandQueue`, Metal guarantees that commands submitted to the queue execute in strict FIFO order.
2. **Asynchronous Batch Commit at Present**:
   When `kPresent` arrives and `front_tex` is an authoritative GPU-resident texture (`MTLStorageModePrivate`):
   - Commit `submission.command` using `[pending commit]` **without** `waitUntilCompleted`.
   - Submit `PresentQuad` to the same queue. Metal will automatically start the quad pass only after the preceding resolve pass has finished writing `front_tex`.
3. **Lightweight Completion Fencing with Dispatch Semaphores**:
   To prevent the CPU from running more than 3 frames ahead of the GPU:
   - Use a `dispatch_semaphore_t` initialized to 3 (`kMaxInFlightFrames = 3`).
   - In `addCompletedHandler` of the presentation command buffer, call `dispatch_semaphore_signal(sem)`.
   - At the beginning of a new frame's submission, call `dispatch_semaphore_wait(sem, DISPATCH_TIME_FOREVER)`.

---

### Bottleneck 6: 512 MiB Private Staging Memory & `color_written` Allocation

#### Root Cause
1. **512 MiB Allocation**:
   `gpu_guest_buffers` creates a 512 MiB private buffer to hold vertex stream snapshots.
2. **16 MB `color_written` Vector**:
   `color_written.resize(0x20000000u/4, false)` allocates a 16 MiB bitvector (134 million bits). In fast-path mode where `front_texture` is matched via `resolved`, `color_written` is never read.

#### Technical Solution
1. **Shared Ring Buffer for Vertex Streams**:
   Allocate a persistent 16 MiB shared buffer (`MTLResourceStorageModeShared`). Copy vertex streams for each draw directly into this buffer at an advancing offset. If the offset wraps, fence it with the 3-frame semaphore. Bind offsets directly via Metal argument buffers or vertex buffer offsets.
2. **O(1) Resolve Bounding Box Coverage**:
   Rely on `ResolvedTexture`'s `covered_min_x/y` and `covered_max_x/y` bounding boxes. Skip allocating or updating `color_written` entirely when `fast_path == true`, falling back to allocate `color_written` only if an unverified fallback presentation is required.

---

## 3. Implementation Plan & File Modification Index

| Priority | Target File | Modifications |
|---|---|---|
| **P1** | `src/native_metal_submission.h` | Add `id<MTLRenderCommandEncoder> render_encoder` and `current_target` to `SubmissionBatch`. Add encoder reuse and explicit end methods. Add asynchronous commit mode. |
| **P1** | `src/native_metal_draw.mm` | Reuse persistent `render_encoder` across consecutive draws on identical targets. Replace NSArray resource lists with C arrays. Cache `MTLTextureView`s. |
| **P2** | `src/native_metal_guest.mm` | Gate `create_directories` and per-command evidence writes behind `!fast_path \|\| retain_all`. Buffer `frame-timing.jsonl`. Defer `color_written` allocation. |
| **P2** | `src/cosmic_destruct_app.h` | Asynchronously commit batch at `kPresent` without `waitUntilCompleted` when `front_texture` is active. Implement 3-frame in-flight semaphore. |
| **P3** | `src/native_metal_backend.mm` | Cache 1024-byte gamma LUT. Remove `[CATransaction flush]`. Increase `kSlotCount` and `maximumDrawableCount` to 3. |
| **P3** | `src/native_metal_draw.mm` | Replace 512 MiB private buffer blits with 16 MiB shared vertex ring buffer. |

---

## 4. Verification & Benchmarking Loop

1. **Unit and Correctness Testing**:
   - Run `cmake --build out/build/mac-arm64-release --target native_metal_color_test native_metal_present_test native_metal_timing_test`.
   - Verify that partial clears, MSAA resolves, and endian conversions pass bit-identically.
2. **Authentic Guest Benchmark**:
   - Execute: `tools/run-game run metal-guest-present-check`.
   - Inspect timing via: `tools/metal-timing-summary <run-dir> --skip 40`.
   - Target metrics:
     - Mean guest present interval: **≤ 2.5 ms (≥ 400 FPS)**.
     - `resolve` CPU wall time: **≤ 0.5 ms**.
     - `draw` CPU wall time: **≤ 0.8 ms**.
     - `present` CPU wall time: **≤ 0.5 ms**.
     - Allocation churn: **0 new heap buffers/textures per frame**.
