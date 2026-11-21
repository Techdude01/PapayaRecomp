<div align="center">

# cosmicR

**Ben 10: Ultimate Alien — Cosmic Destruction, running natively on Apple Silicon.**

Static recompilation of the Xbox 360 PowerPC binary into C++ via
[ReXGlue](https://github.com/rexglue/rexglue-sdk). No emulation, no JIT.

`pre-alpha` · `macOS 14+` · `arm64` · testable in-game, not polished

</div>

---

> **cosmicR includes no game assets.** You must own a copy of the Xbox 360
> release. cosmicR is not affiliated with, endorsed by, or supported by
> Cartoon Network, Bandai Namco, or Microsoft. See [NOTICE.md](NOTICE.md).
> Do not ask for ROMs, ISOs, or downloads.

## Quick start

### 1. Verify your game copy

Recompiled code is built for **one specific `default.xex`**. A different region,
revision, or repack will not run correctly — it is not a "works anyway" situation.

```sh
tools/verify-game "/path/to/your/game"
```

It prints either `OK` with the resolved paths, or exactly one problem to fix.
Supported builds are listed in [docs/supported-hashes.json](docs/supported-hashes.json).

Your folder must look like this — `default.xex` at the top level, next to the
asset folders:

```
game/
├── default.xex
├── system.cnf
├── fmv/  global/  l_chin/  l_cred/  l_mili/  l_pari/
├── l_romd/  l_romn/  l_rush/  l_titl/  l_tokd/  l_tokn/
└── $SystemUpdate/
```

### 2. Put it where cosmicR looks

Copy your folder to **`~/Library/Application Support/cosmicR/game/`** — or keep
it anywhere and point at it explicitly (step 3). Detailed help:
[docs/GAME-FILES.md](docs/GAME-FILES.md).

### 3. Run

- **App:** double-click `cosmicR.app` to open Play, Video and Game Files settings.
  Select a prepared game folder if needed, then press Play to verify it and start.
- **Terminal:** `tools/run-game run play` (default game folder: `./game`).
  See [run profiles and benchmarking](docs/RUNNING.md) for replay and diagnostic runs.

Custom location:

```sh
tools/run-game run play --game-data "/Volumes/Xbox/game"
# or directly:
cosmicR --game_data_root="/Volumes/Xbox/game" --gpu_plugin=xenos
```

`--gpu_plugin=xenos` is required; without a GPU plugin the guest runs with no
graphics and presents nothing.

## Status

| Area | State |
| --- | --- |
| Boot, title screen, menus | Working |
| In-game rendering | Working, with known visual defects |
| Audio | Working (guest audio completion events are required) |
| Saves | Working; stored under the user data folder |
| Full playthrough | **Not verified end to end** |
| Performance | Benchmarked on Apple Silicon; actively optimized |
| Intel Macs, Windows, Linux | Not supported |

Known defects are tracked as GitHub issues. Reports are welcome once you have
run `tools/verify-game` — a problem that reproduces with an unsupported XEX
will not be diagnosable.

## Building from source

Requires CMake 3.25+, Ninja, a C++23 clang, and the pinned ReXGlue submodule.
Recompiled code is generated at build time from your own XEX — nothing derived
is committed.

```sh
git clone --recurse-submodules <repo> cosmicR && cd cosmicR
cp -R "/path/to/your/game" ./game          # verified copy from step 1
tools/verify-game ./game
cmake --preset mac-arm64-release
cmake --build --preset mac-arm64-release
tools/package-app                          # -> build/cosmicR.app
```

Full toolchain notes, the renderer dependency and the exact SDK pin:
[docs/BUILDING.md](docs/BUILDING.md).

## Documentation

| Doc | Contents |
| --- | --- |
| [docs/GAME-FILES.md](docs/GAME-FILES.md) | What counts as a supported copy, folder layout, troubleshooting |
| [docs/BUILDING.md](docs/BUILDING.md) | Toolchain, codegen, packaging, tests |
| [docs/RUNNING.md](docs/RUNNING.md) | Run profiles, replays, and diagnostic captures |
| [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md) | ReXGlue, Native Metal, and NativeX/Vulkan rendering layout |
| [docs/BENCHMARKING.md](docs/BENCHMARKING.md) | Current performance baselines, clocks, and A/B policy |
| [docs/DEBUGGING.md](docs/DEBUGGING.md) | Diagnostics, PPC lookup helpers, and troubleshooting tips |
| [docs/supported-hashes.json](docs/supported-hashes.json) | Verified `default.xex` hashes |
| [docs/rexglue-pin.md](docs/rexglue-pin.md) | Exact ReXGlue revision this build depends on |
| [docs/dependencies.md](docs/dependencies.md) | Third-party components, licenses, provenance |
| [AGENTS.md](AGENTS.md) | Working rules for contributors (incl. AI agents) |

## How it works

The Xbox 360 executes PowerPC. ReXGlue parses `default.xex`, translates each
guest function to C++ ahead of time, and links that generated code against a
runtime implementing the Xbox 360 kernel, graphics (Xenos), audio and input.
The result is a normal native binary — there is no interpreter and no guest
instruction runs at runtime.

Because translation is static, guest addresses are baked into the generated
code. That is why the exact binary matters, and why new gameplay findings have
to be fixed in the runtime rather than "worked around".

## Attribution & License

cosmicR builds on the work of several open-source projects and platform SDKs:

- **[ReXGlue SDK](https://github.com/rexglue/rexglue-sdk)** — static PowerPC recompiler and Xbox 360 runtime (BSD-3-Clause)
- **[Xenia](https://github.com/xenia-project/xenia) / [macXenos](https://github.com/bourbonicfisky/macXenos)** — Xbox 360 Xenos GPU models and DXBC→DXIL→Metal shader translation wrappers (BSD-3-Clause)
- **[NativeXRenderer](https://github.com/ElGuslml/NativeXRenderer)** (MIT) & **[DiligentCore](https://github.com/DiligentGraphics/DiligentEngine)** (Apache-2.0) — command-queue external executor seam and optional Vulkan backend
- **[DirectXShaderCompiler (`dxilconv`)](https://github.com/microsoft/DirectXShaderCompiler)** — DXBC-to-DXIL conversion (UIUC/NCSA)
- **[Apple Metal Shader Converter](https://developer.apple.com/metal/shader-converter/) & MetalFX** — DXIL-to-Metal AIR runtime and `MTLFXSpatialScaler` upscaling (Apple EULA / macOS SDK)
- **[XenonRecomp](https://github.com/hedge-dev/XenonRecomp)**, **[xxHash](https://github.com/Cyan4973/xxHash)**, **[SDL3](https://github.com/libsdl-org/SDL)**, and supporting libraries

cosmicR's own source is **BSD-3-Clause** — see [LICENSE](LICENSE). Full third-party notices, licenses, and distribution guidelines are in [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md), [NOTICE.md](NOTICE.md), and [docs/dependencies.md](docs/dependencies.md).
