# Papaya

Papaya (`PapayaRecomp`) is an unofficial native macOS (Apple Silicon) static recompilation project for Papaya Studio's Xbox 360 *Ben 10* games, starting with *Ben 10: Ultimate Alien: Cosmic Destruction*.

Instead of emulating the Xbox 360 at runtime, the game's PowerPC executable is statically recompiled into native arm64 code at build time using ReXGlue and rendered through a custom Metal backend.

> **Disclaimer:** Papaya is an unofficial, non-profit community project and is not affiliated with or endorsed by Cartoon Network, D3Publisher, or Papaya Studio. This repository does not include any copyrighted game code or assets. You must provide your own legally dumped Xbox 360 copy of the game.

## Features

- **Native Apple Silicon execution:** Statically recompiled to arm64 via ReXGlue `v0.11.0` with no JIT or CPU emulation.
- **Native Metal renderer:** Custom Metal backend built directly for Apple Silicon (720p, 1080p, 1440p, and 4K).
- **High frame rates:** Supports 30, 60, 120, 180, and 240 FPS targets with frame-rate timing fixes.
- **Anti-aliasing and upscaling:** FXAA, 2x/4x MSAA, CAS sharpening, and optional Apple MetalFX Spatial upscaling.
- **HD texture packs:** Built-in 4x BC7 texture pack support and generator tools.
- **Input and saves:** Gamepad and keyboard/mouse support, native macOS text input for cheats, and automatic save snapshots.

## Requirements

- Apple Silicon Mac (M1, M2, M3, or M4) running macOS
- An extracted Xbox 360 copy of *Ben 10: Ultimate Alien: Cosmic Destruction* with `default.xex` at the root of the folder ([supported dump and hash](docs/GAME-FILES.md))

## Getting Started

1. Open **Papaya.app**.
2. Go to **Game Files**, click **Choose Folder...**, select your extracted game folder, and click **Verify**.
3. Pick your resolution, frame-rate cap, and anti-aliasing in **Video**.
4. Click **Launch Game**.

If you want to build from source, see [docs/BUILDING.md](docs/BUILDING.md) and [docs/DEVELOPMENT.md](docs/DEVELOPMENT.md).

## Performance (M3 Pro, *Cosmic Destruction*)

Measured in-game on an M3 Pro using the Native Metal backend:

| Resolution | Available caps | Recommended cap | Observed in-game |
| --- | --- | ---: | ---: |
| 720p native | 60 / 120 / 180 / 240 | 240 FPS | ~250 FPS (~231 displayed) |
| 1080p native | 60 / 120 / 180 / 240 | 180 FPS | ~189 FPS (~179 displayed) |
| 1440p native | 60 / 120 / 180 / 240 | 120 FPS | ~138-140 FPS (~127+ displayed) |
| 4K (MetalFX Spatial) | 60 / 120 | 120 FPS | ~123 FPS (~120 displayed) |
| 4K native | 60 | 60 FPS | ~61 FPS (~60 displayed) |

30 FPS is also available in the launcher. See [docs/DEVELOPMENT.md](docs/DEVELOPMENT.md#m3-pro-performance) for measurement notes.

## Release vs. Dev Builds

Papaya separates verified release builds from in-progress game ports:

- **Release builds (default, `PAPAYA_ENABLE_BETA_GAMES=OFF`):** Only build and show verified games (*Cosmic Destruction*) in `Papaya.app`.
- **Dev builds (`-DPAPAYA_ENABLE_BETA_GAMES=ON` and `PAPAYA_DEV=1 ./tools/package-papaya`):** Opt in to experimental titles currently being playtested, including *Ben 10: Alien Force: Vilgax Attacks*. See [docs/VILGAX-ATTACKS-BETA.md](docs/VILGAX-ATTACKS-BETA.md) for current progress and setup instructions.

## Related Projects

| Project | Edition | Platform / Focus |
| --- | --- | --- |
| **Papaya** | Xbox 360 | Apple Silicon macOS port with a custom Native Metal renderer, MetalFX Spatial, 4x BC7 texture packs, and high-refresh playback |
| [Cosmic Recomp by ExtremestoneGG](https://github.com/ExtremestoneGG/Cosmic-Recompi#readme) | Xbox 360 | Windows x64 (Direct3D 12) ReXGlue port with in-game video options and All Aliens support |
| [Cosmic Recomp community continuation](https://github.com/nour9264/Cosmic-Recomp-work#readme) | Xbox 360 | Windows x64 (Direct3D 12) continuation adding Alien Force / PS3 forms, 10 languages, PC mouse/music integration, and enhanced cinematics |
| [Ben10CosmicDestructionPC](https://github.com/GenissonEmilio/Ben10CosmicDestructionPC#readme) | PS2 (US) | Linux x86-64 experimental PS2Recomp port |

## Docs & Troubleshooting

- [Running Papaya](docs/RUNNING.md)
- [Building from source](docs/BUILDING.md)
- [Architecture](docs/ARCHITECTURE.md) and [Multi-game layout](docs/PAPAYA-MULTI-GAME.md)
- [Debugging & bug reports](docs/DEBUGGING.md)

When reporting a bug, verify your game folder in **Game Files** first and include your Mac model, macOS version, commit hash, video settings, and a screenshot or log if possible.

## Credits & License

Built with [ReXGlue](https://github.com/rexglue/rexglue-sdk), Xenia, macXenos, DirectXShaderCompiler (`dxilconv`), Apple's Metal Shader Converter, and NativeXRenderer.

[BSD 3-Clause License](LICENSE) | [Project Notice](NOTICE.md) | [Third-Party Notices](THIRD_PARTY_NOTICES.md)
