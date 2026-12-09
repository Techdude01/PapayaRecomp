# Third-Party Notices and Licenses

`cosmicR` itself is licensed under the **BSD 3-Clause License** (see [LICENSE](LICENSE)).

`cosmicR` builds upon and integrates the following open-source projects and platform SDKs. All third-party copyrights and license notices are preserved below. No Xbox 360 game binaries or assets are included or redistributed by this repository.

---

## 1. ReXGlue SDK
- **Upstream:** <https://github.com/rexglue/rexglue-sdk> (forked at <https://github.com/Techdude01/rexglue-sdk>)
- **Copyright:** Copyright (c) 2026, Tom Clay; portions derived from Xenia, Copyright (c) 2022, Ben Vanik and Xenia project contributors
- **License:** **BSD 3-Clause** (see `external/rexglue-sdk/LICENSE`)
- **Role:** Static Xbox 360 PowerPC-to-C++ recompiler, kernel/XAM runtime, audio/input subsystems, and Xenos shader microcode analyzer (`rex::gpu::Shader` / `ShaderTranslator`).

## 2. Xenia
- **Upstream:** <https://github.com/xenia-project/xenia>
- **Copyright:** Copyright (c) 2015–2022, Ben Vanik and Xenia contributors
- **License:** **BSD 3-Clause**
- **Role:** Xbox 360 kernel, threading, and Xenos GPU microcode/hardware models.

## 3. NativeXRenderer
- **Upstream:** <https://github.com/ElGuslml/NativeXRenderer> (forked at <https://github.com/Techdude01/NativeXRenderer>)
- **Copyright:** Copyright (c) 2026, Gustavo Garcia
- **License:** **MIT License**
- **Role:** Command-queue / external-executor bridge (`ExternalExecutor`, pipelined `WaitSignalGate`) and optional Vulkan/Diligent rendering path.

## 4. DiligentCore (Diligent Engine)
- **Upstream:** <https://github.com/DiligentGraphics/DiligentCore>
- **Copyright:** Copyright (c) Diligent Graphics LLC
- **License:** **Apache License 2.0**
- **Role:** Optional Vulkan graphics backend used by `NativeXRenderer`.

## 5. Apple Metal & MetalFX
- **Upstream:** Apple macOS SDK (`Metal.framework`, `MetalFX.framework`)
- **Copyright:** Copyright (c) Apple Inc.
- **License:** **macOS SDK License (Proprietary)**
- **Role:** Native Metal GPU rendering (Direct Xenos-to-MSL compilation via `MTLDevice`) and hardware spatial/temporal upscaling (`MTLFXSpatialScaler` / `MTLFXTemporalScaler`).

## 6. Optional Vulkan Drivers & Libraries
- **Mesa KosmicKrisp** (<https://gitlab.freedesktop.org/mesa/mesa>) — **MIT License** (optional Vulkan-to-Metal driver; not committed or redistributed in source).
- **MoltenVK** (<https://github.com/KhronosGroup/MoltenVK>) — **Apache License 2.0** (optional Vulkan fallback).
- **AMD FidelityFX SDK** (<https://github.com/GPUOpen-LibrariesAndSDKs/FidelityFX-SDK>) — **MIT License** (optional, disabled by default).
- **SDL3**, **xxHash**, **fmt**, **spdlog**, **nlohmann/json**, **toml++**, **Dear ImGui** — Permissive open-source licenses (zlib / BSD-2 / MIT), provided via ReXGlue SDK / CMake dependencies.
