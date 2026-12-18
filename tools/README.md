# `tools/` Index

Operational scripts, offline harnesses, unit tests, and local `external/nativex/` patches.

Python standalone tools use [`uv`](https://docs.astral.sh/uv/) (`uv 0.13.8` is installed on this host). Prefer `uv run --no-project python` for new Python scripts and `tools/hd-textures/` already manages its environment via `pyproject.toml` + `uv.lock`.

## Packaging & running

| Tool | Purpose |
| :--- | :--- |
| `package-papaya` | Primary bundler: builds `Papaya.app` (or `PAPAYA_DEV=1` dev bundle) |
| `run-papaya` | Builds (if needed) and runs `out/build/mac-arm64-release/papaya` |
| `run-game` | Managed benchmark/replay runner with profile config (`run-profiles.toml`) and isolated receipts |
| `run-cvar` | Helper for single-cvar managed runs |
| `verify-game` | Validates user-supplied `default.xex` / game directory layout and hashes |
| `storage-gc` | Reclaims old ignored run artifacts under `out/runs/` |
| `package-app`, `launch-app` | Single-game `cosmicR.app` packaging/launch harness — **still referenced by `run-game`, `runtime_identity.py`, `compare-ab-frames`, `metal-resolve-check`, and `tests/test_run_game.py`** |

## Diagnostics & benchmarking

| Tool | Purpose |
| :--- | :--- |
| `metal-ab` | Matched A/B timing comparison across runs |
| `metal-producer` | Producer-side timing analyzer (`uv run --no-project python`) |
| `metal-present-audit` | Presentation queue / drawable latency audit |
| `metal-timing-summary` | Summarizes Native Metal timing JSON |
| `metal-resolve-check` | Checks color/depth resolve behavior |
| `compare-ab-frames` | Side-by-side frame diffing across runs |
| `crop-inspect` | Gross visual sanity check (black/pink/corrupt frames) |
| `baseline-summary` | Summarizes baseline interval captures |
| `encoder-census` | Analyzes Metal encoder census output |
| `crash-last`, `frame-last` | Quick lookup of latest crash log / frame capture |
| `verify-d3d9-oracle` | Parity gate for `diagnostics/d3d9-oracle.jsonl` |
| `trim-input-trace`, `watch-replay` | Replay trace helpers |
| `code-check` | Static repo hygiene checks |

## Shared Python modules & tests

- `driver_pin.py`, `runtime_identity.py`, `kosmickrisp-pin.json` — pinned KosmicKrisp ICD and bundle identity checks.
- `tests/` — Python unit tests (`test_driver_pin.py`, `test_metal_timing_counters.py`, `test_metal_timing_summary.py`, `test_run_game.py`, `test_runtime_identity.py`, `test_storage_gc.py`).

## C++ / Obj-C++ & offline harnesses

- `metal-test` — runner for Native Metal C++/Obj-C++ unit tests (`native-metal-*-test.mm`, `native-*-test.cpp`, `msl-shader-translator-test.mm`, `d3d9-*-test.cpp`, `ben10-*-test.cpp`).
- `test-shader-packer`, `test-shader-upload`, `test-xdk-fast-leaves` — offline compiled parity/microbenchmark harnesses.
- `launcher-test.cpp`, `launcher-hud-test.mm`, `product-settings-test.cpp`, `save-history-test.cpp`, `game-data-paths-test.cpp` — app/launcher/settings unit tests.
- `postprocess_recomp_vmx.py`, `save-timetravel.py` — codegen and save-snapshot utilities.
- `hd-textures/` — 4× BC7 HD texture pack extraction & upscaling toolchain (`uv` project; see `hd-textures/README.md`).

## `external/nativex/` patches

`external/nativex/` is gitignored; apply these patches relative to the local `NativeXRenderer` checkout (see [docs/D3D9-ORACLE.md](../docs/D3D9-ORACLE.md)):

| Patch | Purpose |
| :--- | :--- |
| `nativex-d3d9-oracle.patch` | Producer observer for Phase 0 D3D9 parity oracle (`cosmic.d3d9_oracle`) |
| `nativex-direct-d3d9.patch` | Direct D3D9 intercept hooks for Phase 1–2 (`cosmic.direct_d3d9`) |
