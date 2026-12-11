# Developing cosmicR

## Build the app

Install CMake, Ninja, and the renderer dependencies in the [build guide](BUILDING.md). ReXGlue v0.11.0 requires Apple Clang 17 (Xcode 26) or LLVM Clang 20 or newer. The `external/rexglue-sdk` submodule pins cosmicR's `v0.11.0-cosmicr` branch (`docs/rexglue-pin.md`).

From the repository root, initialize the SDK and put your own extracted Xbox 360 copy in `game/`. [Game files and supported hash](GAME-FILES.md)

```sh
git submodule update --init --recursive
tools/verify-game ./game
cmake --preset mac-arm64-release
cmake --build --preset mac-arm64-release
tools/package-app
```

Open `out/build/mac-arm64-release/cosmicR.app` for the launcher, or use `tools/run-game run play` for a terminal launch with `./game`. The launcher normally saves video settings in `~/Library/Application Support/cosmicR/config.toml`. The v0.11.0 migration uses `~/.local/share/cosmic_destruct/` for Xbox 360 saves by default.

## Check changed code

Run `tools/code-check` before handing off a patch. It reads changed files under `src/` and `tools/`, previews ClangFormat edits, runs Ruff correctness checks for Python, and checks shell scripts with ShellCheck. It uses Xcode's formatter when needed and reports when it falls back to syntax checks for Python or Bash.

```sh
tools/code-check
tools/code-check --base main src tools
tools/code-check --clang-tidy src
```

Formatting diffs are advisory. A failed whitespace, lint, or explicitly requested analysis check exits nonzero. The analysis option uses `clang-tidy` from `PATH` and the compilation database from `cmake --preset mac-arm64-release`. Select only files relevant to the patch when the working tree contains concurrent edits.

## Verify a build

1. Run the host settings tests. They exercise preferences and launch overrides.

   ```sh
   cmake --build --preset mac-arm64-release --target product_settings_test
   ./out/build/mac-arm64-release/product_settings_test
   ```

2. Verify the game folder from the packaged app, launch, and load into a level. Check controller input, audio, and the rendered scene in addition to the title and menus.
3. For rendering changes, run a recorded route and inspect the gameplay captures for black, pink, or corrupted frames. [Run guide](RUNNING.md) · [Debugging guide](DEBUGGING.md)

## M3 Pro performance

These are selected Native Metal diagnostic replays on an Apple M3 Pro using ReXGlue `v0.11.0`. **Gameplay avg** is the steady-state in-game replay window (`t=[60,92)s`), while **Full replay avg** is `aggregate_guest_present_fps` across the entire capture (including boot, menus, and transitions).

| Mode | Guest target | Recommended cap | Gameplay avg (guest / displayed) | Full replay avg | Saved run suffix |
| --- | ---: | ---: | ---: | ---: | --- |
| 720p native | 240 | 240 | 250.3 / 231.4 | 193.9 | `6a54a6` |
| 1080p native | 240 | 180 | 189.4 / 179.1 | 152.5 | `af1c42` |
| 1440p native | 180 | 120–180 | 157.3 / 156.0 | 152.8 | `935678` |
| 4K MetalFX Spatial | 120 | 120 | 123.0 / 119.5 | 101.5 | `f22de2` |
| 4K native | 60 | 60 | 60.8 / 59.7 | 54.0 | `c776da` |

The `1440p native` row (`935678`, commit `74f5850`) uses the ThinLTO/PGO `metal-native-1440p-standalone` Amazon trace (`1,512` draws/frame heavy section; `158.0` median displayed FPS, `6.069 ms` heavy mean); the other rows reflect earlier saved captures on their listed targets.

The launcher exposes 30, 60, 120, 180, and 240 FPS on native 720p, 1080p, and 1440p. At 4K, the maximum selectable target is 60 FPS in native mode and 120 FPS with MetalFX Spatial. The current 4K MetalFX default renders at 1080p before upscaling to 4K. A target indicates the guest setting, and actual cadence varies by scene and settings.

To repeat a 1440p Metal run or plan the same profile at another resolution, use the local recorded route configured for the profile. Override both settings explicitly when testing a different target.

```sh
tools/run-cvar metal-native-1440p-bandwidth
tools/run-cvar metal-native-1440p-bandwidth --dry-run \
  --cvar native_x_renderer_resolution_scale=1.5 \
  --cvar video_mode_refresh_rate=180
tools/run-game summary
```

Remove `--dry-run` to execute the planned run. Before comparing, match the trace hash, render mode, frame-rate target, and measurement window. Check the saved frames as well as the timings. [Benchmark methodology and timing clocks](BENCHMARKING.md)

## Documentation index

- [Architecture and renderer backends](ARCHITECTURE.md) · [Native Metal & settings code map](NATIVE-METAL-MAP.md)
- [Build guide](BUILDING.md)
- [Game files and verification](GAME-FILES.md) · [Supported hashes](supported-hashes.json)
- [ReXGlue SDK pin](rexglue-pin.md)
- [Dependencies and licensing](dependencies.md)
- [Run guide](RUNNING.md) · [Benchmarking](BENCHMARKING.md) · [Visual & performance acceptance log](level-visual-acceptance.md) · [Debugging](DEBUGGING.md)
- [Agent guide](../AGENTS.md)
