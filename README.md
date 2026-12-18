<div align="center">

<img src="docs/media/papaya-icon.png" alt="Papaya icon" width="96" />

# Papaya

**Papaya Studio's Xbox 360 *Ben 10* games, statically recompiled for Apple Silicon.**

Native arm64 speed and a custom Metal renderer—no emulation, no JIT. **You need your own legally dumped copy of the game.**

[Download](https://github.com/Techdude01/PapayaRecomp/releases/latest) · [How to Play](#how-to-play) · [Build from Source](docs/BUILDING.md) · [Docs](docs/README.md) · [Contributing](CONTRIBUTING.md)

</div>

![Ben 10: Ultimate Alien: Cosmic Destruction title screen running in Papaya](docs/media/title-screen.png)

![Ben 10: Ultimate Alien: Cosmic Destruction running at 1440p on Apple M3 Pro in Papaya](docs/media/gameplay-1440p.jpg)

---

## What you get

- **The real Xbox 360 game:** Runs the original game code natively on Apple Silicon—no CPU emulation or JIT. Your saves, cheats, and gameplay work as expected.
- **Built for modern Macs:** Custom Native Metal renderer supporting 720p, 1080p, 1440p, and 4K, with FXAA, 2x/4x MSAA, CAS sharpening, and Apple MetalFX Spatial upscaling.
- **High refresh rates:** Play at 30, 60, 120, 180, or 240 FPS with timing fixes for high-frame-rate play.
- **HD texture packs:** Built-in 4x BC7 texture pack support and generator tools.
- **Quality of life:** Gamepad and keyboard/mouse support, native macOS text input for cheats, and automatic save snapshots.

## Games

| Title | Status | Notes |
| --- | --- | --- |
| *Ben 10: Ultimate Alien: Cosmic Destruction* | **Playable** | Included in standard Release builds |
| *Ben 10: Alien Force: Vilgax Attacks* | **Experimental** | Available in Dev builds ([setup & progress](docs/VILGAX-ATTACKS-BETA.md)) |

## What you need

- **An Apple Silicon Mac** (M1, M2, M3, or M4) running macOS 14 or later.
- **Your own copy of the Xbox 360 game.** Papaya ships no copyrighted game code or assets. Place your extracted copy with `default.xex` at the folder root ([supported dump & hash](docs/GAME-FILES.md)).

## How to play

1. Download the latest `Papaya.app` zip from [GitHub Releases](https://github.com/Techdude01/PapayaRecomp/releases/latest), unzip it, and drag **Papaya.app** into **Applications**.
2. Clear macOS quarantine on first launch (the app is ad-hoc signed, not notarized):
   ```sh
   xattr -cr /Applications/Papaya.app
   ```
3. Open **Papaya.app**, go to **Game Files**, click **Choose Folder...**, pick your extracted game folder, and click **Verify**.
4. Choose your resolution, frame-rate cap, and anti-aliasing in **Video**, then click **Launch Game**.

Want to build from source or try dev builds? See [docs/BUILDING.md](docs/BUILDING.md) and [docs/RUNNING.md](docs/RUNNING.md).

## Performance

On an Apple M3 Pro (**v1.2.0**, Native Metal backend, 180 Hz cap):
- **720p:** **179–180 FPS displayed** (locked to 180 Hz even in heavy scenes; 240 FPS cap available)
- **1440p:** **180 FPS displayed** in heavy scenes (`185 FPS` guest submit; `4.72 ms` GPU med)
- **4K native:** **178 FPS displayed** in normal scenes (`4.90 ms` GPU med), **~101 FPS displayed** in heavy 1,512-draw scenes (`14.43 ms` GPU med)

<details>
<summary>M3 Pro benchmark breakdown</summary>

Measured on an Apple M3 Pro using the Native Metal backend (`v1.2.0`, commit `c685044`, 180 Hz cap, `2560×1440` window with internal resolution scaling for the 720p/1440p/4K rows):

| Resolution | Available caps | Recommended cap | Observed in-game (v1.2.0) |
| --- | --- | ---: | ---: |
| 720p native (`scale=1`) | 60 / 120 / 180 / 240 | 180–240 FPS | ~185 FPS guest (~179–180 displayed @ 180 Hz cap) |
| 1080p native | 60 / 120 / 180 / 240 | 180 FPS | ~189 FPS (~179 displayed) *(prior baseline)* |
| 1440p native (`scale=2`) | 60 / 120 / 180 / 240 | 180 FPS | ~185 FPS guest (~177–180 displayed @ 180 Hz cap) |
| 4K (MetalFX Spatial) | 60 / 120 | 120 FPS | ~123 FPS (~120 displayed) *(prior baseline)* |
| 4K native (`scale=3`) | 60 / 120 | 60–120 FPS | ~102 FPS heavy / ~178 displayed normal |

30 FPS is also available in the launcher. See [docs/BENCHMARKING.md](docs/BENCHMARKING.md) and [docs/DEVELOPMENT.md](docs/DEVELOPMENT.md#m3-pro-performance) for measurement notes.

</details>

## Under the hood

Instead of emulating an Xbox 360 CPU at runtime, Papaya statically recompiles the game's PowerPC `default.xex` executable into native arm64 C++ at build time via ReXGlue, then drives graphics through a custom Native Metal renderer built for Apple Silicon.

<details>
<summary>Architecture diagram</summary>

![Papaya architecture diagram](docs/architecture.svg)

</details>

Explore [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md) or browse the full [docs index](docs/README.md).

## Known issues

- **In-game options menu text color (WIP):** Unselected labels in some options submenus (such as *Gameplay*) can render dark/low-contrast when highlighted rows move.

## Related projects

| Project | Edition | Platform / Focus |
| --- | --- | --- |
| **Papaya** | Xbox 360 | Apple Silicon macOS port with a custom Native Metal renderer, MetalFX Spatial, 4x BC7 texture packs, and high-refresh playback |
| [Cosmic Recomp by ExtremestoneGG](https://github.com/ExtremestoneGG/Cosmic-Recompi#readme) | Xbox 360 | Windows x64 (Direct3D 12) ReXGlue port with in-game video options and All Aliens support |
| [Cosmic Recomp community continuation](https://github.com/nour9264/Cosmic-Recomp-work#readme) | Xbox 360 | Windows x64 (Direct3D 12) continuation adding Alien Force / PS3 forms, 10 languages, PC mouse/music integration, and enhanced cinematics |
| [Ben10CosmicDestructionPC](https://github.com/GenissonEmilio/Ben10CosmicDestructionPC#readme) | PS2 (US) | Linux x86-64 experimental PS2Recomp port |

## Credits & License

Papaya stands on the shoulders of upstream open-source Xbox 360 and shader tooling:
- [ReXGlue](https://github.com/rexglue/rexglue-sdk) — static PowerPC recompiler and Xbox 360 runtime
- [Xenia](https://github.com/xenia-project/xenia) — Xbox 360 kernel, threading, and Xenos GPU foundations
- NativeXRenderer — D3D command-queue front-end and rendering integration

Papaya is an unofficial, non-profit community project and is not affiliated with or endorsed by Cartoon Network, D3Publisher, or Papaya Studio.

[BSD 3-Clause License](LICENSE) | [Project Notice](NOTICE.md) | [Third-Party Notices](THIRD_PARTY_NOTICES.md) | [Contributing](CONTRIBUTING.md)
