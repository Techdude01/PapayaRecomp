# Architecture

cosmicR statically recompiles the Xbox 360 PowerPC binary (`default.xex`) of *Ben 10: Ultimate Alien — Cosmic Destruction* into native arm64 C++ via ReXGlue and links it against a macOS runtime.

## Build & codegen flow

```
game/default.xex + codegen/*.toml
        │
        ▼  (cosmic_destruct_codegen)
generated/          (derived C++ PPC translations — gitignored)
        │
        ▼  (CMake / Ninja, C++23)
cosmicR / cosmicR.app
```

Guest addresses are baked into `generated/`, so the exact `default.xex` build is required (`tools/verify-game`).

## Runtime components (`src/`)

| Area | Key files | Responsibility |
| :--- | :--- | :--- |
| App lifecycle | `main.cpp`, `cosmic_destruct_app.h`, `game_data_paths.h`, `game_validation.cpp` | Bootstrapping ReXGlue, locating/verifying game data, wiring renderer & settings |
| Launcher & settings | `launcher_*`, `product_settings.*`, `settings_launch_overrides.*` | Pre-launch UI, typed preferences, launch-flag precedence |
| Native Metal renderer | `native_metal_*.h/.mm/.cpp` | Primary real-time macOS arm64 graphics backend |
| NativeX seam | `native_x_renderer_ben10.*` | Game-specific D3D device/register offsets for the Vulkan/NativeX path |

## Rendering paths

### 1. Native Metal (primary performance path)

Enabled with `native_x_renderer_backend = "metal"` and `native_metal_fast_path = true`:

- **Command & presentation backend (`native_metal_backend.mm`, `native_metal_present.cpp`, `native_metal_submission.h`):** Triple-buffered `CAMetalLayer` presentation with `kPacingDepth = 2` pacing credits, per-frame command buffers, and GPU front-buffer presentation (with guest-memory fallback).
- **Draw & EDRAM emulation (`native_metal_draw.mm`, `native_metal_edram.h`, `native_metal_deferred_clear.mm`, `native_metal_color_ops.mm`, `native_metal_depth_resolve.mm`, `native_metal_tiling.h`):** Translates Xenos draws, keeps color/depth resolves GPU-resident, defers full clears for pass coalescing, and handles tiled guest-memory writeback only when required.
- **Shader translation (`native_metal_shader.cpp`):** Translates Xenos shaders into Metal shaders with pipeline caching.
- **Guest interface & telemetry (`native_metal_guest.mm`, `native_metal_timing.h`, `native_metal_census.mm`, `native_metal_classifier.mm`):** Bridges guest GPU commands and records separate submit, display, and GPU-envelope clocks.

### 2. NativeX + Diligent / Vulkan (secondary path)

Routes hooked guest D3D calls through `external/nativex/` → DiligentCore (Vulkan) → KosmicKrisp ICD (default Vulkan driver on macOS; `--vulkan_driver=moltenvk` preserved as manual override and automatic fallback). Supports FSR 3.1 and MetalFX upscaling.

### 3. ReXGlue Xenos (`external/rexglue-sdk/`)

Provides the Xbox 360 kernel, audio, input, and the baseline `--gpu_plugin=xenos` compatibility graphics plugin. Always keep `--gpu_plugin=xenos` enabled so guest GPU state advances properly.
