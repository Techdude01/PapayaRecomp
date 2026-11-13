# cosmicR stack and alternatives — 2026-11-08

Source review only. No new runtime test or benchmark was performed. Local working-tree implementation takes precedence over older notes; implementation availability does not prove runtime execution.

## Current path

```text
User-owned Xbox 360 executable
  → ReXGlue static PPC-to-C++ code generation → compiled arm64 game logic
  → ReXGlue kernel / memory / audio / input services
  → Ben 10 XDK D3D hooks → NativeX capture queue / renderer thread
  → DiligentCore Vulkan device and swapchain → Vulkan driver → Metal → display
```

The Ben 10 hooks enter and leave NativeX around the original recompiled D3D routines; they do not replace gameplay. NativeX draws to host targets while retaining SDK shader translation, guest texture/shared-memory machinery and synchronization. Thus NativeX is already an alternative to the SDK's lower-level Xenos rendering path, rather than an additional renderer layered after it. Sources: [build integration](../CMakeLists.txt), [code generation](../cmake/rexglue.cmake), [game hooks](../src/native_x_renderer_ben10.cpp), [NativeX architecture](../external/nativex/NativeXRenderer/docs/architecture.md), [performance design](../external/nativex/NativeXRenderer/docs/performance.md).

KosmicKrisp is the project baseline; MoltenVK remains compatibility recovery. Upstream identifies KosmicKrisp as Vulkan implemented over Metal 4, and MoltenVK identifies itself as a Vulkan portability implementation over Metal. They are alternatives at the same layer; the current stack should not be drawn as KosmicKrisp → MoltenVK. Local MetalFX comments that describe KosmicKrisp as a MoltenVK wrapper are not evidence of its architecture. Sources: [Mesa KosmicKrisp](https://docs.mesa3d.org/drivers/kosmickrisp.html), [MoltenVK](https://github.com/KhronosGroup/MoltenVK), [project driver policy](../AGENTS.md).

## Practical alternatives

| Layer | Alternative | Opportunity and tradeoff |
|---|---|---|
| Recompiled game CPU and runtime | Optimize generated native code or a demonstrated runtime seam | Preserve PPC behavior. Current heavy-scene evidence points toward renderer work and backpressure, so replacing the runtime is not a supported first target. JIT/interpreter and gameplay rewrites are outside project boundaries. |
| Graphics interception | SDK Xenos packet-level renderer | More hardware-level emulation; NativeX already avoids much of that route's EDRAM/tiling work. Returning to it is a compatibility investigation, not an established FPS improvement. |
| NativeX command preparation | Memoize pure prepared draw state; cheaper cache keys; later parallel preparation | Directly targets the measured per-draw work without changing the guest's draw list. Best short-term architectural fit. Correct invalidation and lifetime handling matter. |
| DiligentCore | Direct Vulkan command recording | Could remove abstraction or repeated binding overhead, but replaces useful pipeline, resource, memory and synchronization management. First attribute costs inside Diligent/driver before committing to this work. No speedup has been measured here. |
| Diligent Vulkan backend | Diligent native Metal backend | NativeX currently forces Metal off and uses Vulkan-specific interfaces, shader output and FSR integration. Diligent's Metal backend requires its commercial module. This is a port, not a backend dropdown. |
| Graphics API | Custom Metal renderer | Gives direct control over encoder lifetimes, bindings and Apple-specific behavior; also requires a shader pipeline and resource/synchronization implementation. Cannot remove NativeX-side redundant preparation by itself. High-cost exploratory option after profiling. |
| Vulkan driver | MoltenVK | Compatibility fallback under current project policy. No further comparative performance runs are requested or justified by this review. |
| Presentation | Separate present/acquire work from recording; fold an equivalent copy into an existing pass | Potentially useful if the opaque present scope exposes pacing waits or redundant work. Requires measured subscopes and preserved image/latency behavior. A separate thread does not make GPU work disappear. |
| Resolution/upscaling | FSR 3.1 temporal; native rendering; MetalFX temporal; spatial FSR1 | Lower scene resolution reduces pixel work, not per-draw CPU preparation. FSR 3.1 remains the selected performance path. Native rendering is useful for diagnosis. MetalFX needs a working and efficient bridge. FSR1 is deprioritized by project policy. |

Diligent evidence: [NativeX Vulkan-only CMake](../external/nativex/NativeXRenderer/CMakeLists.txt), [Vulkan device implementation](../external/nativex/NativeXRenderer/src/device.cpp), [Metal module detection](../external/nativex/DiligentCore/CMakeLists.txt), [official Diligent overview](https://diligentgraphics.github.io/docs/df/dbe/DiligentCore_README.html).

## Upscaler documentation drift

The older `docs/dependencies.md` paragraph describes the SDK presenter's spatial FSR1 and its `metalfx` alias. It does not describe the active NativeX FSR 3.1 integration. NativeX contains a source-built Apple FSR backend, and its provenance records a previous 600-frame applying run. It also contains a separate real MetalFX Temporal provider and `metalfx_*` modes. Neither source presence nor an availability log proves the MetalFX dispatch works on the pinned driver.

The present MetalFX provider depends on MVK-specific device/texture interop. Its `Dispatch` flushes Vulkan work, waits on a CPU fence, constructs a new temporal scaler, dispatches Metal, and calls `waitUntilCompleted`. These are substantial integration concerns before any performance claim. In particular, scaler recreation per dispatch warrants investigation for temporal-history persistence. Apple's temporal API consumes color, depth and motion; it is not a substitute that only needs the final image. Sources: [NativeX FSR](../external/nativex/NativeXRenderer/src/fsr.cpp), [MetalFX provider](../external/nativex/NativeXRenderer/src/metalfx.mm), [provider selection](../external/nativex/NativeXRenderer/src/renderer.cpp), [provenance](../external/nativex/provenance.json), [Apple MetalFX](https://developer.apple.com/documentation/metalfx).

## What the accepted review establishes

The heavy section has 893 draws/frame, with reported exclusive CPU costs of 3.55 ms for `execute_draw`, 0.78 ms for resource lookup and 0.73 ms for binding preparation. These are concrete places to investigate repeated work. The 1.39 ms present scope remains opaque in the reviewed capture; GPU queries returned no rows. More draws can increase CPU work at 720p even when pixel cost stays small. This supports a CPU submission/backpressure hypothesis, not a definitive GPU exclusion. Source: [accepted review](nativex-optimization-review-20261108.md).

The present proposal needs a source-level correction: `Device::Present` encloses mode selection, frame-fence signal, swapchain present and the frames-in-flight wait. The fence wait already has nested attribution, so exclusive timing excludes that child scope. AA/gamma/copy/overlay occur outside it, so they cannot explain its entire recorded cost. Diligent's `SwapChainVkImpl::Present` includes transitions, flushing, queue locking, queue present, finishing the frame and releasing stale resources; acquisition is deferred to a subsequent back-buffer request. Moving this entire operation to another thread while sharing an immediate context requires a synchronization design. Sources: [Device::Present](../external/nativex/NativeXRenderer/src/device.cpp), [Diligent swapchain](../external/nativex/DiligentCore/Graphics/GraphicsEngineVulkan/src/SwapChainVkImpl.cpp).

The current attribution scope implementation already has an atomic enabled guard. The review's estimated capture-off savings are therefore not guaranteed for the current working tree; distinguish residual disabled-path overhead from enabled capture work before selecting that target. Source: [attribution](../external/nativex/NativeXRenderer/src/attribution.h).

Do not treat that document's 11.47 ms sum as an elapsed frame time: it adds renderer CPU (8.96 ms), game-thread gate time (2.23 ms), and capture CPU (0.28 ms). Cross-thread costs can overlap. The review's claim that roughly 3 ms must come off the renderer for 120 Hz does not follow from that sum. Real frame intervals and renderer/GPU critical-path measurements are needed. Likewise the quoted 180 → 90 FPS user observation does not establish an exact 5.56 ms regression without matched scenes and pacing.

The review also conflicts internally on texture-cache gain (0.48 ms in the body versus approximately 0.2 ms in the proposal table), and its heading's “1,700 µs/draw” is a unit error: 1.51 ms / 893 draws is about 1.69 µs/draw combined. These estimates are diagnostic, not accepted A/B results.

Use a clean matched 120 Hz A/B with cooldown for a concrete candidate; accept at least 1 ms gain and flag at least 0.5 ms for user review. Preserve the draw list. Fine visual acceptance belongs to the user. Source: [current project policy](../AGENTS.md).
