# Building from source

Target: **macOS 14+ on Apple Silicon (arm64)**. Intel Macs, Windows and Linux
are not currently supported.

## Prerequisites

| Requirement | Notes |
| --- | --- |
| macOS 14+ on arm64 | Other targets are unsupported and untested |
| Xcode command line tools | Provides clang with C++23 support |
| CMake 3.25+ | `brew install cmake` |
| Ninja | `brew install ninja` |
| Python 3.9+ | For `tools/verify-game` and `tools/storage-gc` |
| Your own game copy | See [GAME-FILES.md](GAME-FILES.md) |

The Vulkan loader used by the renderer comes from the build. The default driver
is Mesa's KosmicKrisp (installed separately, resolved through an ICD manifest);
MoltenVK is the automatic fallback and a manual override. Details and pins:
[dependencies.md](dependencies.md).

## 1. Clone with submodules

```sh
git clone --recurse-submodules <repo> cosmicR
cd cosmicR
```

Already cloned? `git submodule update --init --recursive`.

### External renderer dependencies (fresh clone)

`external/nativex/` and `out/research/macXenos` are gitignored local checkouts
(see [THIRD_PARTY_NOTICES.md](../THIRD_PARTY_NOTICES.md) for licenses):

1. **NativeXRenderer & DiligentCore:**
   ```sh
   git clone -b cosmicr-main https://github.com/Techdude01/NativeXRenderer.git external/nativex/NativeXRenderer
   git clone --recursive -b cosmicr https://github.com/Techdude01/DiligentCore.git external/nativex/DiligentCore
   ```
   *(DiligentCore carries cosmicR's `AsyncSubmissionApple.mm` and Vulkan present-timing additions on branch `cosmicr`.)*
2. **Apple Metal Shader Converter & `macXenos` (`dxilconv`):**
   - Install Apple's official [Metal Shader Converter](https://developer.apple.com/metal/shader-converter/) (installs to `/usr/local/lib/libmetalirconverter.dylib` and `/usr/local/include/metal_irconverter*`, which CMake detects automatically).
   - Clone [`macXenos`](https://github.com/bourbonicfisky/macXenos) (and build `dxilconv`), then either place it at `out/research/macXenos` or pass `-DCOSMICR_MACXENOS=/path/to/macXenos` (and optionally `-DCOSMICR_DXILCONV_LIB=...` / `-DCOSMICR_METAL_IRCONVERTER_LIB=...`) to CMake.

## 2. Place and verify game data

```sh
cp -R "/path/to/your/game" ./game
tools/verify-game ./game
```

The build **fails at configure time** if `./game/default.xex` is missing, with
instructions. To build against a folder elsewhere, pass
`-DCOSMICR_GAME_DIR=/abs/path/to/game`.

Recompiled code is generated from your XEX. `generated/` is derived and never
committed — nothing about your copy is checked in.

On a fresh clone, the **first configure** builds the `rexglue` CLI if needed and
runs codegen, because CMake needs the generated source list before it can create
the `cosmic_destruct_recomp` library. After that, codegen re-runs as a build step
only when an input in `codegen/` changes.

To inspect the generated code later, configure with
`-DREXGLUE_RECOMP_DEBUG_INFO=full` (default `line-tables-only`).

## 3. Configure and build

```sh
cmake --preset mac-arm64-release
cmake --build --preset mac-arm64-release
```

Available `mac-arm64-*` presets: `debug`, `release`, `relwithdebinfo`. Build
directories land in `out/build/<preset>`.

Useful targets:

| Target | Purpose |
| --- | --- |
| `cosmic_destruct` | The host executable (builds codegen first) |
| `cosmic_destruct_codegen` | Regenerate recompiled PPC code only |
| `ben10_surface_profile_test` | Host-only surface decoder test |
| `native_shader_memory_test` | Host-only shader memory test |
| `ben10_guest_read_test` | Guest-address resolver test |

Force a full regeneration after editing a `codegen/*.toml`:

```sh
cmake --build out/build/mac-arm64-release --target cosmic_destruct_codegen --clean-first
```

The codegen step invokes the `rexglue` tool built from the pinned submodule. If
you replace that binary by hand, a stale codegen stamp will not notice — touch
or delete `generated/default/codegen.build.stamp`.

## 4. Run

Routine profiles and isolated benchmark captures are documented in [RUNNING.md](RUNNING.md).
Use `tools/run-game run play` for visible live play, or `tools/run-game list` for other profiles.

```sh
./out/build/mac-arm64-release/cosmic_destruct \
    --game_data_root="$PWD/game" --gpu_plugin=xenos
```

`--gpu_plugin=xenos` is mandatory. Without it there is no GPU emulation and the
guest produces no frames.

For an interactive session with Game Mode, packaging and the standard argument
set:

```sh
tools/launch-app                 # GAME_DATA_ROOT=./game by default
```

## 5. Package an app bundle

```sh
tools/package-app                # -> out/build/mac-arm64-release/cosmicR.app
```

`package-app` copies the executable and runtime dylibs, applies the icon and
Game Mode `Info.plist` keys, bundles the Vulkan loader and ICD manifest,
ad-hoc signs the result, and symlinks `/Applications/cosmicR.app` for Launch
Services. It does **not** copy game data; the bundle locates your game folder
at launch.

It reads from `out/build/mac-arm64-release` by default; override with
`PRESET=<preset>` or `BUILD_DIR=<dir>`. KosmicKrisp is loaded from an installed
driver, not redistributed: the ICD manifest points at
`/Applications/Astris.app/Contents/Frameworks/libvulkan_kosmickrisp.dylib`.
Point `KOSMICKRISP_LIB` at a different `libvulkan_kosmickrisp.dylib` if yours
lives elsewhere. With no driver found, packaging warns and the app falls back to
MoltenVK, which is slower — see [dependencies.md](dependencies.md).

## Troubleshooting

| Symptom | Cause and fix |
| --- | --- |
| `Game data not found: .../game/default.xex` at configure | Pass `-DCOSMICR_GAME_DIR=/abs/path`, or place your copy at `./game/`. |
| `Failed to build the rexglue CLI` at configure | The SDK submodule was not initialised: `git submodule update --init`. |
| `Error copying file ... /cmake/MoltenVK_icd.json` | Stale CMake cache from before the SDK path was set. Delete `out/build/<preset>/CMakeCache.txt` and reconfigure. |
| `rexglue::codegen` failures mentioning a function address | The XEX is not the supported build. Run `tools/verify-game`. |

## Renderer dependency

The native renderer lives in `external/nativex/NativeXRenderer` (NativeX +
Diligent). It is intentionally not vendored in this repository — supply it at
`external/nativex/` with the revisions recorded in [`docs/dependencies.md`](dependencies.md).
Without it, `add_subdirectory` in `CMakeLists.txt` fails at configure time.

## ReXGlue pin

The submodule commit is the SDK the recompiled code and the `rexglue` tool both
come from. It is not upstream `main`; see
[rexglue-pin.md](rexglue-pin.md) before upgrading or switching branches.

## Tests

```sh
cmake --build out/build/mac-arm64-release
ctest --test-dir out/build/mac-arm64-release --output-on-failure
```

Tests are host-side unit tests. They do not prove guest progression or
rendering — run the game for that.
