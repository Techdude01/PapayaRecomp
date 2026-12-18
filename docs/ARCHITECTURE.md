# Architecture

Papaya (`PapayaRecomp` / `cosmicR`) statically recompiles Xbox 360 PowerPC binaries (`default.xex`) for Papaya Studio's *Ben 10* titles into native arm64 C++ via ReXGlue and links them against a macOS runtime.

## Build & codegen flow

```
game/default.xex + codegen/*_manifest.toml
        │
        ▼  (cosmic_destruct_codegen / vilgax_attacks_codegen)
generated/          (derived C++ PPC translations — gitignored)
        │
        ▼  (CMake / Ninja, C++23, cmake/metal-live.cmake)
Papaya.app  (launcher + cosmic_destruct + vilgax_attacks)
```

Guest addresses are baked into `generated/`, so the exact `default.xex` build is required (`tools/verify-game`).

## Runtime components (`src/`)

| Area | Key files | Responsibility |
| :--- | :--- | :--- |
| App lifecycle | `main.cpp`, `vilgax_main.cpp`, `cosmic_destruct_app.h`, `papaya_catalog.h`, `game_data_paths.h`, `game_validation.cpp` | Bootstrapping ReXGlue, locating/verifying game data, multi-game catalog, wiring renderer & settings |
| Launcher & settings | `papaya_launcher.mm`, `launcher_*`, `product_settings.*`, `settings_launch_overrides.*`, `save_history.*` | Pre-launch UI (WebKit + ImGui fallback), typed preferences, launch-flag precedence, save snapshots |
| Native Metal renderer | `native_metal_*.h/.mm/.cpp/.inc` (wired via `cmake/metal-live.cmake`) | Primary real-time macOS arm64 graphics backend |
| Direct D3D9 & oracle | `d3d9_direct.*`, `d3d9_oracle.*`, `d3d9_prediction.h`, `d3d9_shader_cache.h`, `native_metal_oracle.*` | Experimental Phase 0 parity oracle and Phase 1–2 direct D3D9 bypass for Cosmic Destruction |
| NativeX seam | `native_x_renderer_ben10.*`, `native_x_renderer_vilgax.*`, `native_x_renderer_papaya_impl.h` | Game-specific D3D device/register offsets and shared NativeX/Metal bridge |

## Rendering paths

### 1. Native Metal (primary performance path)

Enabled with `native_x_renderer_backend = "metal"` and `native_metal_fast_path = true`:

- **Command & presentation backend (`native_metal_backend.mm`, `native_metal_present.cpp`, `native_metal_submission.h`):** Triple-buffered `CAMetalLayer` presentation with event-synchronized presentation queue, per-frame command buffers, MetalFX/FXAA/CAS post-processing, and GPU front-buffer presentation (with guest-memory fallback).
- **Draw & EDRAM emulation (`native_metal_draw.mm`, `native_metal_edram.h`, `native_metal_deferred_clear.mm`, `native_metal_color_ops.mm`, `native_metal_depth_resolve.mm`, `native_metal_tiling.h`):** Translates Xenos draws, keeps color/depth resolves GPU-resident, defers full clears for pass coalescing, and handles tiled guest-memory writeback only when required.
- **Shader translation (`native_metal_msl_translator.cpp`, `native_metal_shader.cpp`, `native_metal_recipes.inc`, `native_metal_warmup_impl.h`):** Translates Xenos microcode directly to Metal Shading Language (MSL) with binary PSO archive caching and warmup.
- **Guest interface & telemetry (`native_metal_guest.mm`, `native_metal_timing.h`, `native_metal_census.mm`, `native_metal_classifier.mm`):** Bridges guest GPU commands and records separate submit, display, and GPU-envelope clocks.

### 2. NativeX + Diligent / Vulkan (secondary path)

Routes hooked guest D3D calls through `external/nativex/` → DiligentCore (Vulkan) → KosmicKrisp ICD (default Vulkan driver on macOS; `--vulkan_driver=moltenvk` preserved as manual override and automatic fallback). Supports FSR 3.1 and MetalFX upscaling.

### 3. ReXGlue Xenos (`external/rexglue-sdk/`)

Provides the Xbox 360 kernel, audio, input, and the baseline `--gpu_plugin=xenos` compatibility graphics plugin. Always keep `--gpu_plugin=xenos` enabled so guest GPU state advances properly.
