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

FPS falls monotonically with draws/swap (`<2 → 38.7`, `2-3 → 27.6`,
`3+ → 10.0` swaps/s in `run-008-analysis.md`). Per-draw cost dominates and sits
**above** Diligent, on the game's thread. Measured in log 010:

```
renderer CPU = 1.68 ms fixed + 5.24 us per draw      GPU wait: 0.00 ms mean
```

The cost is publishing each command from the game's thread into
`CommandQueue` (`native_x_renderer.cpp:192` `Enter`, `commands.h:120`), before
any backend is reached. It is **not** in `sdk_draw.cpp` (6 lines: an include
with cvar forwarding) and not a stream-binding effect — that earlier reading
came from swap-normalized counts. See
[component-replacement-audit.md](component-replacement-audit.md).

So the highest-value replacement target is **not** the RHI. It is the per-draw
publish path on the game's thread.

## Candidates, ranked by evidence

1. **Per-draw publish from the game's thread** — the measured term (5.24
   us/draw). Replace or restructure only after attributing time inside
   `Enter`/`Publish`; this is where the slow band lives.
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
