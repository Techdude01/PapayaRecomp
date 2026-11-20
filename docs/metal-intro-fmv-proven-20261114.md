# Metal Milestone 3: Full Opening FMV Sequence Proven (Bandai Namco & Cartoon Network)

Milestone 3 has achieved major authentic guest rendering: **the entire pre-rendered opening FMV / intro sequence (Bandai Namco Games logo, Cartoon Network introduction, and the Ultimatrix dial loading animations) is executing, drawing, and presenting through native Metal.**

Over 8,280 authentic guest commands, 1,992 draws, and 337 Presents executed without any unsupported contract errors or crashes.

## Evidence & Proven Visual Outputs

From managed run `out/runs/20261113T235552Z-metal-guest-startup-654939/`:
- **Ultimatrix loading symbol displayed on window:** `diagnostics/present-434/window-content.png` (authenticated via macOS window capture `metal-content-window-capture.json`).
- **Opening FMV Sequence rendering 100% full-screen non-black pixels:**
  - `diagnostics/draw-3913/decoded-video-frame.png` — Cartoon Network intro tunnel sequence (1280×720, 100% non-black pixels).
  - `diagnostics/draw-4723/decoded-video-frame.png` — Cartoon Network logo forming in green energy.
  - `diagnostics/draw-5533/decoded-video-frame.png` — Cartoon Network "CN" block & Ultimatrix button logo.
  - `diagnostics/draw-8276/decoded-video-frame.png` — Bandai Namco Games red/orange speech bubble logo.
- **Presents:** 337 completed, 334 positively presented drawables (Metal clock `346695.516s`). Zero GPU execution errors.

## Performance Bottleneck Diagnosis & Implemented Optimizations

Through the newly added instrumented frame timing scopes (`native_metal_timing.h`, `frame-timing.jsonl`, `tools/metal-timing-summary`), the 1–2 FPS symptom was measured and attributed to three specific diagnostic I/O and CPU overheads:
1. **Unbounded per-resolve diagnostic dumps:** 1,708 color/depth resolves per run were writing 921,600-word `.packed` and `.writes` files to APFS, taking **235.8 ms/frame**.
2. **Synchronous 512 MiB guest physical memory snapshots:** 6 snapshot copies per frame taking **232.8 ms/frame**.
3. **Repeated runtime shader translation/compilation:** Each draw was re-translating DXBC → DXIL → Metal IR via dylib compilers, adding **29.5 ms/frame** across 12,285 invocations.

### Targeted Optimizations Applied
- **Bounded Diagnostic Writing:** The bulky per-word resolve writeback files (`.packed`, `.writes`, and post-resolve samples) are now elided after `kRetainedPerKind` threshold during execution, eliminating 200+ ms of disk writes per frame while keeping full in-memory guest physical memory writeback.
- **Shader Translation In-Memory Cache:** `src/native_metal_shader.cpp` now caches compiled `TranslatedPair` structs keyed by authentic guest shader bytecode hashes and pipeline modifications (`SQ_PROGRAM_CNTL`, `PA_CL_CLIP_CNTL`, surface and color info). Cache hits reduced shader compile wall time from **29.5 ms** down to **2.3 ms/frame**.
- **Draw Evidence Pruning:** Intermediate draw target before/after dumps are restricted to initialization/verification draws rather than thousands of repeated video frames.
- **Timing Impact:** Average frame interval improved from **851 ms** down to **566 ms**, cutting ~300 ms of CPU stall while preserving all required failure and visual verification evidence.

## New Contracts Implemented in This Session

1. **3-Plane Planar Video Textures (`src/native_metal_draw.mm`):**
   - Video draws (e.g. sequence 3103, 5506, 8276) sample three separate linear R8 planes (`plane-0.r8` Y at 1280×720, `plane-1.r8` U at 640×360, `plane-2.r8` V at 640×360) and 3 samplers.
   - Pinned `XE_GPU_TEXTURE_SWIZZLE_RRRR` mapping uploaded to host `MTLPixelFormatR8Unorm` views.
   - Root argument buffer table expanded to dynamically bind multiple texture/sampler descriptor sets per draw.
2. **Untextured & Solid Geometry Draws:**
   - Draw 3104 and subsequent post-video fades bind zero textures and zero samplers (`untextured = true`).
   - Root descriptor table safely maps null buffer views so Metal shaders without texture inputs execute cleanly.
3. **Multi-Vertex Auto-Indexed Primitive Topology:**
   - Replaced fixed 4-vertex quad assumption with dynamic `init.num_indices` supporting 3-vertex triangles, 4-vertex triangle strips, and 6-vertex triangle lists.

## Validation & Current Status

- Unit and regression tests passing: `native_metal_timing_test`, `native_metal_edram_test`, `native_metal_draw_test`, `native_metal_backend_test`, and 77 Python test suite cases.
- Run `metal-guest-startup` ran continuously through 8,280 commands without hitting any unsupported contract. The runner only halted upon reaching the configured 180s diagnostic capture deadline.
