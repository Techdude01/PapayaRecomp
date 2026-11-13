# Specification: Startup Pink Flicker & First-Draw Preservation Fix

Date: 2026-11-11\
Related documents: `docs/pink-startup-isolation-20261111.md`, `evidence/recomp-research/Cosmic-Recomp-work/`, `out/Cosmic-Recompi/`

## 1. Problem Statement & Root Cause Analysis

Visual diagnosis run `out/runs/20261111T023843Z-startup-pink-capture-0938b4` revealed that the startup pink flash occurs on frame 0, where the 1280×720 resolve source is entirely magenta (`0xFF00FF` / uninitialized memory on KosmicKrisp / Metal).

Detailed tracing established two root causes in `external/nativex/NativeXRenderer/`:

### 1.1 Inverted Clear/Tiling Ordering & Mismatched Clear Coverage
1. **Inverted Command Sequence**:
   - Original guest `BeginTiling` (`sub_82487218`, guest recomp) calls `ClearF` (`sub_82489110`) at return address `0x824873E0` with flags `0x3F` (`63`), color `(0,0,0,0)`, and a local tile rectangle `[0, 0, 1280, 384]`.
   - In `renderer.cpp`, `OnEnter` intercepts `ClearF` immediately and enqueues a `Command::Type::kClear`.
   - However, `BeginTiling` is intercepted only in `OnLeave` (`CaptureBeginTiling`).
   - Consequently, in the command queue, `kClear` precedes `kBeginTiling`.
   - On the renderer thread, `ExecuteClear` executes while `g_tiling` is still `false`. `Tiled()` does not expand the surface dimensions, so the clear creates and clears a `1280×384` texture at EDRAM base 0.
   - `ExecuteBeginTiling` then runs and sets `g_tiling = true; g_tiled_width = 1280; g_tiled_height = 720;`.
   - Subsequent draws/resolves allocate and reference the tiled `1280×720` surface, whose pending-clear state was never set. That `1280×720` surface remains uninitialized/pink.

2. **Tile-Local Rectangle Truncation**:
   - The guest `ClearF` rect inside `BeginTiling` is tile-local: `[0, 0, 1280, 384]`.
   - Even if `kBeginTiling` executed first, `ClipToTarget(*target, r)` on the `1280×720` target would see `r.height (384) < target.guest_height (720)` and return `false` (partial clear).
   - Because the target has 2× guest MSAA (`samples > 1`), `FillableTarget` rejects partial clears on multisampled surfaces and skips the fill completely, logging:
     `a clear of part of a 1280x720 target with 2 samples was skipped: not supported`.
   - The guest intended to clear the full buffer for all tiles. In NativeX's collapsed single-pass tiling architecture (D60), this clear must map across the complete tiled coverage `[0, 0, 1280, 720]`.

### 1.2 Premature "Written" Bookkeeping & First-Use Draw Omission
1. **Premature Target "Written" Advance**:
   - In `renderer.cpp` `ExecuteDraw`, `targets[i]->written = ++g_target_writes;` and `CloseOpenResolves` are executed *before* `g_draw->Draw(...)` is invoked.
   - `DrawPath::Draw(...)` returns `void` and drops the return value of `DrawInternal(...)`.
   - If `DrawInternal` fails or is skipped (e.g. while shaders translate), the target has already been stamped with a newer `written` timestamp.
   - Later alias lookups (`FindMsaaAlias`, `FindColorOverDepth`) compare `target->written` versions, misleading NativeX into believing the empty/uninitialized texture holds the newest valid rendering.

2. **Fullscreen First-Use Draw Dropped**:
   - In `ExecuteDraw`, pipeline waiting is restricted to offscreen targets:
     `g_draw->SetWaitForPipelines(REXCVAR_GET(native_x_renderer_wait_offscreen_pipelines) && first_target && (first_target->guest_width != g_profile->output_width || first_target->guest_height != g_profile->output_height));`
   - For a fullscreen draw (`1280×720`), `guest_width == output_width && guest_height == output_height`, so `SetWaitForPipelines(false)` is set.
   - When the first fullscreen draw executes while the SPIR-V/Metal shader translator worker thread is still in flight, `DrawInternal` hits `if (translating) { ++stats_.translating; return false; }`.
   - The fullscreen draw is completely dropped! Because the draw was dropped and its target was marked "written", the first presentation or resolve reads an unwritten buffer.

---

## 2. Fix Architecture & Implementation Specifications

### Component 1: Tiled-Clear Ordering & Coverage Expansion
**Files**: `external/nativex/NativeXRenderer/src/renderer.cpp`, `external/nativex/NativeXRenderer/src/commands.h`

1. **Capture `BeginTiling` on `OnEnter`**:
   - In `OnEnter`:
     - When `call == Call::kBeginTiling`:
       - Read arguments: `count = ctx.r5.u32`, `rects = ctx.r6.u32`.
       - Parse tile rectangles:
         ```cpp
         struct TileRect { int32_t x1, y1, x2, y2; };
         ```
       - Compute union bounds: `tiled_width = max(x2)`, `tiled_height = max(y2)`.
       - Record active tiling context in thread-local / renderer capture state:
         ```cpp
         struct ActiveBeginTiling {
           bool active = false;
           uint32_t count = 0;
           uint32_t width = 0;
           uint32_t height = 0;
           std::array<Blitter::Rect, 32> rects{};
         };
         ```
       - Enqueue `Command::Type::kBeginTiling` immediately into the command stream *before* any nested calls execute.
     - In `OnLeave`:
       - When `call == Call::kBeginTiling`:
         - Clear `g_active_begin_tiling.active = false`.
         - Do *not* enqueue a duplicate `kBeginTiling`.

2. **Map Nested Tile Clears to Tiled Coverage**:
   - In `CaptureClear(PPCContext& ctx, const uint8_t* base)`:
     - Check if `g_active_begin_tiling.active` is true.
     - If true, the clear is occurring inside `BeginTiling`:
       - If `c.has_rect`:
         - Check if `c.rect` matches or covers the tile dimensions (e.g. `c.rect[0] == 0 && c.rect[1] == 0 && c.rect[2] >= tile_w && c.rect[3] >= tile_h`).
         - If it covers the tile area, map the clear over the entire tiled extent:
           `c.rect = {0, 0, int32_t(g_active_begin_tiling.width), int32_t(g_active_begin_tiling.height)};`
           (or mark `c.has_rect = false` indicating full target clear).
         - If it is a partial clear within the tile, map the partial clear across the tile grid.
     - Ensure `c.surfaces` use `g_active_begin_tiling` dimensions if tiling is active so surface keys match the upcoming draws.
   - In `ExecuteClear(const Command& c)`:
     - Since `kBeginTiling` was executed prior to `kClear`, `g_tiling` is true.
     - `TargetFor(Tiled(c.surfaces[i]))` resolves the full `1280×720` target.
     - With `c.rect` covering `1280×720`, `ClipToTarget` returns `true`.
     - The target receives `DeferClearColor` / `DeferClearDepthStencil`, properly initializing all pixels to black/cleared state.

3. **Preserve Guest Intent**:
   - Do NOT invent a clear if `flags` does not request one or if `ClearF` is not called.
   - Preserve color, depth, and stencil values directly from guest registers.

---

### Component 2: First-Use Draw Preservation & True Write Bookkeeping
**Files**: `external/nativex/NativeXRenderer/src/draw.h`, `external/nativex/NativeXRenderer/src/draw.cpp`, `external/nativex/NativeXRenderer/src/renderer.cpp`

1. **`DrawPath::Draw` Return Status**:
   - Change `void DrawPath::Draw(...)` to `bool DrawPath::Draw(...)`.
   - Return the result of `DrawInternal(...)`:
     ```cpp
     bool DrawPath::Draw(...) {
       ...
       bool drawn = DrawInternal(vertex_program, pixel_program, copies, targets);
       if (drawn) {
         ++stats_.drawn;
       }
       return drawn;
     }
     ```

2. **Defer Target "Written" Advance Until Confirmed Draw**:
   - In `renderer.cpp` `ExecuteDraw`:
     - Do NOT increment `targets[i]->written` or call `CloseOpenResolves` before `Draw()`.
     - Execute `const bool draw_executed = g_draw->Draw(...)`.
     - Only if `draw_executed` is true:
       ```cpp
       if (draw_executed) {
         for (uint32_t i = 0; i < 5; ++i) {
           if (targets[i]) {
             CloseOpenResolves(targets[i], 'd');
             targets[i]->written = ++g_target_writes;
           }
         }
       }
       ```
     - If the draw was skipped, targets retain their prior `written` version, preventing unwritten targets from masquerading as newer aliases.

3. **Preserve First-Use Fullscreen Draws**:
   - In `ExecuteDraw`, expand pipeline wait policy to protect first-use targets:
     ```cpp
     const bool first_use = first_target && (first_target->written == 0);
     const bool is_offscreen = first_target && (first_target->guest_width != g_profile->output_width ||
                                                first_target->guest_height != g_profile->output_height);
     const bool should_wait = REXCVAR_GET(native_x_renderer_wait_offscreen_pipelines) && (is_offscreen || first_use);
     g_draw->SetWaitForPipelines(should_wait);
     ```
   - This ensures the first fullscreen draw waits for translation to complete rather than dropping the draw and leaving the surface blank.

---

## 3. Regression Test Specification

Create two focused host regression tests:

### 3.1 `tests/tiled_clear_coverage.cpp` (`native_x_tiled_clear_test`)
- Test invariant 1: When a `ClearF` rect `{0, 0, 1280, 384}` occurs within a 2-tile setup totaling `1280×720`, the mapped clear rectangle must cover `{0, 0, 1280, 720}`.
- Test invariant 2: When `BeginTiling` has no clear flags, no clear command or rect expansion is produced.
- Test invariant 3: Partial clears within a tile (e.g. `{10, 10, 100, 100}`) map correctly without corrupting coordinates.

### 3.2 `tests/draw_written_tracking.cpp` (`native_x_draw_written_test`)
- Test invariant 1: If a draw is skipped or returns false, target `written` version and open resolve tracking must remain identical to before the draw.
- Test invariant 2: When a draw succeeds, all bound targets advance their `written` version monotonically.
- Test invariant 3: First-use predicate (`first_target->written == 0`) correctly identifies uninitialized targets regardless of whether their dimensions match the display output size.

---

## 4. Verification & Validation Steps
1. Build regression test targets using CMake:
   `cmake --build out/build/mac-arm64-release --target native_x_tiled_clear_test native_x_draw_written_test`
2. Run regression test binaries and verify 100% pass.
3. Re-run tooling test suite:
   `python3 -m unittest discover -s tools/tests`
4. Confirm no compiler warnings or regressions in `external/nativex/NativeXRenderer/`.
