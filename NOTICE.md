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

## Third-party software

| Component | Role | License |
| --- | --- | --- |
| [ReXGlue SDK](https://github.com/rexglue/rexglue-sdk) | Static recompiler and runtime platform | BSD-3-Clause, with portions derived from [Xenia](https://github.com/xenia-project/xenia) (BSD-3-Clause) |
| Xenia | Origin of the Xbox 360 kernel, memory, threading and Xenos GPU models | BSD-3-Clause |
| [XenonRecomp](https://github.com/hedge-dev/XenonRecomp) | PPC codegen analysis and instruction translation references | See upstream repository |
| [Diligent Engine](https://github.com/DiligentGraphics/DiligentEngine) (DiligentCore) | Native renderer backend | Apache-2.0 |
| [FidelityFX SDK](https://github.com/rexglue/FidelityFX-SDK) | Spatial upscaling (EASU/RCAS) | MIT, © 2024 Advanced Micro Devices, Inc. |
| [Mesa](https://gitlab.freedesktop.org/mesa/mesa) (KosmicKrisp) | Vulkan-to-Metal driver, used as installed | MIT (individual files may carry other SPDX terms) |
| [MoltenVK](https://github.com/KhronosGroup/MoltenVK) | Vulkan compatibility fallback | Apache-2.0 |
| Dear ImGui (via ReXGlue) | Debug/developer UI | MIT |
| spdlog, fmt, abseil, glm, toml++, CLI11 (via ReXGlue) | Support libraries | See respective upstream licenses |

Full pins, revisions and the current audit status are recorded in
[docs/dependencies.md](docs/dependencies.md).

### Distribution status

The third-party license audit for *binaries* bundled into a downloadable
`cosmicR.app` is **not complete**. Before publishing a binary release, the
following must be resolved:

- Every dylib shipped in the bundle must have its license notice reproduced in
  the app or release notes.
- The Mesa/KosmicKrisp driver is currently consumed as an installed system
  library, not redistributed. A release must either keep that arrangement or
  complete a full transitive license audit of the driver binary.
- Source builds use the pinned ReXGlue submodule and must preserve its notices.

This file describes an in-progress open project, not a completed distribution
compliance review.
