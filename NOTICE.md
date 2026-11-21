# NOTICE — third-party components and legal posture

## No game assets

cosmicR does not include, download, or distribute any part of *Ben 10: Ultimate
Alien — Cosmic Destruction*. You must supply your own legally obtained copy.
Nothing under `game/` is tracked by git, and no derived asset package is
published.

"Ben 10", "Ultimate Alien", "Cosmic Destruction", Xbox, and Xbox 360 are
trademarks of their respective owners. cosmicR is an independent project and is
not affiliated with, endorsed by, or supported by Cartoon Network, Bandai Namco
Entertainment, or Microsoft.

## Running the game

The recompiled binary executes guest code from your copy of the game. cosmicR
does not bypass, patch, or circumvent any copy protection, and does not provide
a way to obtain the game.

## Third-party software & attribution

| Component | Role | License |
| --- | --- | --- |
| [ReXGlue SDK](https://github.com/rexglue/rexglue-sdk) | Static PowerPC recompiler, Xbox 360 kernel, audio, input, and Xenos GPU runtime | BSD-3-Clause (portions derived from [Xenia](https://github.com/xenia-project/xenia)) |
| [Xenia](https://github.com/xenia-project/xenia) / macXenos | Xbox 360 kernel, memory, threading, Xenos GPU models, and DXBC→DXIL→Metal shader converter integration | BSD-3-Clause |
| [Apple Metal Shader Converter](https://developer.apple.com/metal/shader-converter/) | DXIL-to-Metal AIR translation runtime (`metal_irconverter_runtime`) used by the Native Metal renderer | Apple Metal Shader Converter License |
| [XenonRecomp](https://github.com/hedge-dev/XenonRecomp) | PPC codegen analysis and instruction translation references | See upstream repository |
| NativeXRenderer & [Diligent Engine](https://github.com/DiligentGraphics/DiligentEngine) (DiligentCore) | D3D hook/command-queue front-end and secondary Vulkan renderer backend | Apache-2.0 (DiligentCore) |
| [FidelityFX SDK](https://github.com/rexglue/FidelityFX-SDK) | Spatial/temporal upscaling (optional Vulkan path) | MIT, © 2024 Advanced Micro Devices, Inc. |
| [Mesa](https://gitlab.freedesktop.org/mesa/mesa) (KosmicKrisp) | Vulkan-to-Metal driver (optional Vulkan path, used as installed) | MIT (individual files may carry other SPDX terms) |
| [MoltenVK](https://github.com/KhronosGroup/MoltenVK) | Vulkan compatibility fallback | Apache-2.0 |
| [xxHash](https://github.com/Cyan4973/xxHash) | Fast texture and shader identity hashing | BSD-2-Clause |
| [nlohmann/json](https://github.com/nlohmann/json) | Diagnostics and timing serialization | MIT |
| [SDL3](https://github.com/libsdl-org/SDL) & Dear ImGui (via ReXGlue) | Windowing, controller input, audio, and launcher/debug UI | zlib (SDL3) / MIT (ImGui) |
| spdlog, fmt, abseil, glm, toml++, CLI11 (via ReXGlue) | Support libraries | See respective upstream licenses |

Full pins, revisions, and audit notes are recorded in
[docs/dependencies.md](docs/dependencies.md) and [docs/rexglue-pin.md](docs/rexglue-pin.md).

### Distribution status

The third-party license audit for *binaries* bundled into a downloadable
`cosmicR.app` is **not complete**. Before publishing a binary release:

- Every dylib shipped in the bundle must have its license notice reproduced in
  the app or release notes.
- Apple Metal Shader Converter and Mesa/KosmicKrisp redistribution terms must
  be verified if bundled rather than consumed locally.
- Source builds use the pinned ReXGlue submodule and must preserve its notices.

This file describes an in-progress open project, not a completed distribution
compliance review.
