# Third-Party Notices and Licenses

`cosmicR` itself is licensed under the **BSD 3-Clause License** (see [LICENSE](LICENSE)).

`cosmicR` builds upon and integrates the following open-source projects and platform SDKs. All third-party copyrights and license notices are preserved below. No Xbox 360 game binaries or assets are included or redistributed by this repository.

---

## 1. ReXGlue SDK
- **Upstream:** <https://github.com/rexglue/rexglue-sdk> (forked at <https://github.com/Techdude01/rexglue-sdk>)
- **Copyright:** Copyright (c) 2026, Tom Clay; portions derived from Xenia, Copyright (c) 2022, Ben Vanik and Xenia project contributors
- **License:** **BSD 3-Clause** (see `external/rexglue-sdk/LICENSE`)
- **Role:** Static Xbox 360 PowerPC-to-C++ recompiler, kernel/XAM runtime, audio/input subsystems, and `DxbcShaderTranslator` (with float `SetShaderResolutionScale` extension).

## 2. Xenia & macXenos
- **Upstream:** <https://github.com/xenia-project/xenia>, <https://github.com/bourbonicfisky/macXenos>
- **Copyright:** Copyright (c) 2015–2022, Ben Vanik and Xenia contributors; macXenos contributors
- **License:** **BSD 3-Clause**
- **Role:** Xbox 360 Xenos GPU models and DXBC→DXIL→Metal shader conversion glue (`dxbc_to_dxil_converter`, `metal_shader_converter`).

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

## 5. DirectXShaderCompiler (`dxilconv`)
- **Upstream:** <https://github.com/microsoft/DirectXShaderCompiler>
- **Copyright:** Copyright (c) 2003–2015 University of Illinois at Urbana-Champaign; Microsoft Corporation
- **License:** **University of Illinois / NCSA Open Source License (LLVM Release License)**
- **Role:** Converts translated DXBC shader bytecode into DXIL (`libdxilconv.dylib`) for Apple's Metal Shader Converter.

## 6. Apple Metal Shader Converter & MetalFX
- **Upstream:** <https://developer.apple.com/metal/shader-converter/>, Apple macOS SDK (`Metal.framework`, `MetalFX.framework`)
- **Copyright:** Copyright (c) Apple Inc.
- **License:** **Apple Metal Shader Converter EULA / macOS SDK License (Proprietary)**
- **Role:** Converts DXIL shaders to Metal AIR (`libmetalirconverter.dylib`) and performs hardware spatial upscaling (`MTLFXSpatialScaler`).
- **Distribution Note:** `libmetalirconverter.dylib` and Apple headers are **not** committed to this source repository. Builders install Apple's official Metal Shader Converter package locally. Any standalone macOS `.app` redistribution bundling `libmetalirconverter.dylib` must comply with Apple's Metal Shader Converter EULA (Section 2.B: shader conversion on Apple-branded hardware only, with Apple's license/acknowledgements included).

## 7. Optional Vulkan Drivers & Libraries
- **Mesa KosmicKrisp** (<https://gitlab.freedesktop.org/mesa/mesa>) — **MIT License** (optional Vulkan-to-Metal driver; not committed or redistributed in source).
- **MoltenVK** (<https://github.com/KhronosGroup/MoltenVK>) — **Apache License 2.0** (optional Vulkan fallback).
- **AMD FidelityFX SDK** (<https://github.com/GPUOpen-LibrariesAndSDKs/FidelityFX-SDK>) — **MIT License** (optional, disabled by default).
- **SDL3**, **xxHash**, **fmt**, **spdlog**, **nlohmann/json**, **toml++**, **Dear ImGui** — Permissive open-source licenses (zlib / BSD-2 / MIT), provided via ReXGlue SDK / CMake dependencies.
