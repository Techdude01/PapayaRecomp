# Rendering stack — what replaced what (2026-11-07)

Verified from source in `external/nativex/`, `external/rexglue-sdk/` and
`src/`. Numbers are file counts / line counts, not estimates.

## Path A — the path this build actually runs

```
guest PPC draw call  (recompiled C++)
        │
        ▼
+-- src/native_x_renderer_ben10.cpp ................. the seam (401 lines)
│     GetBen10Profile()      device struct offsets, register banks,
│                            object field offsets for THIS game build
│     SetBen10HooksActive()  flips the hook fast path
│     PrintBen10HookTelemetry()
        │
        ▼
+-- NativeXRenderer  (external/nativex/NativeXRenderer)   15,775 lines
      hooks.h         NATIVE_X_RENDERER_HOOK(addr, Call) — runs the ORIGINAL
                      guest function, observes state before/after
      sdk_draw.cpp           draw submission
      sdk_texture_cache.cpp  guest texture → host texture
      sdk_primitive_processor.cpp
      draw.cpp / pipelines.cpp / shaders.cpp / state.cpp
      guest_memory.cpp       reads guest RAM as the D3D device shadow
      targets.cpp            render targets, passes, resolves
      upscaler.cpp / fsr.cpp FSR 3.1      metalfx.mm  MetalFX temporal
        │
        ▼
+-- DiligentCore  (GraphicsEngineVk-static)   ← Vulkan ONLY, Metal disabled
      DILIGENT_NO_DIRECT3D11 / D3D12 / OPENGL / METAL / WEBGPU  all set
        │
        ▼
+-- Vulkan loader (volk, bundled libvulkan.1.dylib)
        │
        ▼
+-- KosmicKrisp ICD  →  Metal   (loaded from Astris.app; MoltenVK fallback)
```

**ReXGlue's own renderer is still in the binary** (`src/graphics/`: command
processor, primitive processor, Vulkan backend) but is bypassed for draws on
this path. NativeX does not replace it wholesale — it replaces the *draw,
texture, and target* layer while the guest still executes the original
recompiled D3D entry points.

## Path B — the fallback

`--native_x_renderer=false` → ReXGlue's Xenos plugin (`--gpu_plugin=xenos`)
renders. This is the compatibility path, not the performance baseline.

## What is already swappable, verified

| Layer | Current | Can it be replaced? |
| --- | --- | --- |
| Guest → host seam | `native_x_renderer_ben10.cpp` + hooks | Yes, it is a thin profile file. Data, not logic. |
| Draw/target/texture engine | NativeXRenderer | Yes, but 15.8k lines and every game-specific offset lives in the profile. |
| Scalers | FSR 3.1 (FFX) + MetalFX temporal | Yes — `upscaler.cpp` already abstracts two providers. |
| RHI | Diligent + Vulkan | See below. |
| Driver | KosmicKrisp (default), MoltenVK (fallback) | Already switchable at runtime. |

## The Metal question — answered

`DiligentCore/Graphics/GraphicsEngineMetal/readme.md`:

> Implementation of Metal backend is available for commercial clients.

The directory contains an **interface only, zero `.cpp`/`.mm` files**. Diligent
Metal is not open source. So "just switch Diligent to Metal" is not available,
and NativeX explicitly sets `DILIGENT_NO_METAL`.

## Where the measured cost actually is

From `run-008-analysis.md`: FPS falls monotonically with draws/swap
(`<2 → 38.7`, `2-3 → 27.6`, `3+ → 10.0` swaps/s). Per-draw cost dominates, and
per-draw cost sits **above** Diligent — in the draw submission and state
binding layer, which on this path is `sdk_draw.cpp` plus the stream binding
seen in the logs (`SetStreamSource`/swap rising 4.3 → 11.5 in the slow band).

So the highest-value replacement target is **not** the RHI. It is the per-draw
submission path inside NativeXRenderer — the layer that the stream-rebinding
anomaly points at.

## Candidates, ranked by evidence

1. **NativeX draw submission / stream binding** — the measured bottleneck.
   Replace or restructure only after pinpointing it; this is where the 30 fps
   band lives.
2. **Diligent → direct Metal** — would require writing an RHI, because Diligent
   Metal is closed and KosmicKrisp already translates Vulkan→Metal underneath.
   Large effort, unclear gain: there would be two Vulkan→Metal translations
   removed (KosmicKrisp) but the whole draw layer rewritten. Not justified by
   current data.
3. **ReXGlue Xenos renderer** — already bypassed. No gain from touching it.
4. **Scalers** — already pluggable; only worth revisiting if scaling shows up in
   the cost breakdown, which it does not in these logs.

## Caveat

`run-008-analysis.md` is a single unbenchmarked run at 180 Hz with the HUD on.
Per project policy, a replacement decision needs a matched 120 Hz A/B before
any layer is rewritten.
