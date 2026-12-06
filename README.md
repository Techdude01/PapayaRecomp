# cosmicR

cosmicR is an Apple Silicon port of the Xbox 360 version of *Ben 10: Ultimate Alien — Cosmic Destruction*. It recompiles the game's PowerPC executable at build time and renders through Metal. Bring your own supported Xbox 360 copy.

## Play on Mac

You need an Apple Silicon Mac, `cosmicR.app`, and an extracted copy of the supported Xbox 360 release. Keep `default.xex` at the top level of the game folder alongside the assets. [Game files and supported hash](docs/GAME-FILES.md)

1. Open **cosmicR.app**.
2. In **Game Files**, click **Choose Folder…**, select your game folder, then click **Verify**.
3. In **Video & Metal**, choose your resolution, frame-rate target, and optional MetalFX Spatial upscaling.
4. Click **Launch Game**.

Building the app yourself? See the [developer guide](docs/DEVELOPMENT.md).

The game boots, reaches the menus, and runs in-game. Some rendering bugs remain and a full playthrough is still unverified.

## Why cosmicR on Mac?

cosmicR is built specifically for Apple Silicon performance and fidelity rather than gameplay mods or extra content. The recompiled game runs natively as arm64 code on ReXGlue `v0.11.0`, while a custom Native Metal renderer bypasses the stock Xenia host GPU backend to drive Apple Silicon's TBDR architecture directly — targeting high-refresh native 720p–4K and MetalFX Spatial playback while keeping guest gameplay authentic.

| Project | Game edition | Platform & focus |
| --- | --- | --- |
| **cosmicR** | Xbox 360 | **Apple Silicon macOS** — performance-focused custom Native Metal renderer (direct standalone no-Xenos mode by default), MetalFX Spatial, 4× BC7 HD texture packs, high-refresh (up to 240 Hz), authentic guest gameplay |
| [Cosmic Recomp by ExtremestoneGG](https://github.com/ExtremestoneGG/Cosmic-Recompi#readme) | Xbox 360 | **Windows 10/11 x64 (Direct3D 12)** — foundational ReXGlue PC port with in-game video options and All Aliens support |
| [Cosmic Recomp community continuation](https://github.com/nour9264/Cosmic-Recomp-work#readme) | Xbox 360 | **Windows 10/11 x64 (Direct3D 12)** — feature-rich community continuation adding playable Alien Force / PS3 forms, 10 languages, PC mouse/music integration, and enhanced cinematics |
| [Ben10CosmicDestructionPC](https://github.com/GenissonEmilio/Ben10CosmicDestructionPC#readme) | PS2, US release | **Linux x86-64** — experimental PS2Recomp port |

## M3 Pro frame-rate targets

The launcher offers the targets below in Metal mode. Recommendations are based on measured in-game M3 Pro replays; step down one tier if you want extra headroom for busier scenes.

| Resolution | Launcher targets (FPS) | Recommended M3 Pro cap | Observed M3 Pro gameplay |
| --- | --- | ---: | ---: |
| 720p native | 60 / 120 / 180 / 240 | 240 FPS | ~250 FPS guest (~231 displayed) |
| 1080p native | 60 / 120 / 180 / 240 | 180 FPS | ~189 FPS guest (~179 displayed) |
| 1440p native | 60 / 120 / 180 / 240 | 120 FPS | ~133 FPS guest (~127 displayed) |
| 4K with MetalFX Spatial | 60 / 120 | 120 FPS | ~123 FPS guest (~120 displayed) |
| 4K native | 60 | 60 FPS | ~61 FPS guest (~60 displayed) |

The launcher also offers 30 FPS. All rows are matched ReXGlue `v0.11.0` Native Metal replays on M3 Pro (`6a54a6`, `af1c42`, `1b4b4b`, `f22de2`, `c776da`). [Run details and measurement notes](docs/DEVELOPMENT.md#m3-pro-performance)

## How it works

```mermaid
flowchart LR
    A["Xbox 360 default.xex"] -->|ReXGlue codegen| B["arm64 game + Xbox 360 runtime"]
    C["macOS launcher"] -->|Verifies files and starts| B
    B -->|Xenos commands| D["Native Metal renderer"]
    D --> E["macOS window"]
```

[Architecture and renderer backends](docs/ARCHITECTURE.md)

## Experimental / Beta: *Vilgax Attacks* & Papaya Launcher

Early beta support for *Ben 10: Alien Force — Vilgax Attacks* (Xbox 360) and an optional **Papaya** multi-game launcher is also being developed on the same Native Metal stack. *Cosmic Destruction* (`cosmicR`) remains the primary default target while *Vilgax Attacks* undergoes full playthrough testing. See [Vilgax Attacks beta progress & opt-in guide](docs/VILGAX-ATTACKS-BETA.md).

## Reporting a bug

Verify your copy in **Game Files** first. Include your Mac model, macOS version, cosmicR revision, renderer and video settings, and the level or menu where the problem occurs. A screenshot and the run log help with rendering issues. [Debugging guide](docs/DEBUGGING.md)

## Credits

cosmicR uses ReXGlue and Xenia for recompilation, the Xbox 360 runtime, and Xenos GPU models; macXenos, DirectXShaderCompiler (dxilconv), and Apple's Metal Shader Converter for shader conversion; and NativeXRenderer and DiligentCore for graphics integration. [ReXGlue](https://github.com/rexglue/rexglue-sdk) · [Third-party notices](THIRD_PARTY_NOTICES.md)

cosmicR is an unofficial project. The repository contains no game files. [BSD 3-Clause license](LICENSE) · [Project notice](NOTICE.md)
