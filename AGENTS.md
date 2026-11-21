# cosmicR Agent Guide

Static recompilation of *Ben 10: Ultimate Alien — Cosmic Destruction* (Xbox 360) for macOS arm64, built on ReXGlue with a Native Metal renderer.

## Non-negotiable boundaries

- **Preserve guest logic:** No JIT, interpreter, gameplay rewrites, fake success, fake assets, fabricated rendering, or skipped unsupported draws.
- **Reuse ReXGlue first:** Inspect `external/rexglue-sdk/` before adding platform code; add only demonstrated game-specific behavior at the nearest seam.
- **Keep external archives read-only:** Never modify `../cosmic` or dump new files into deprecated `private/`.
- **Never commit user assets or private state:** Keep `default.xex`/assets in ignored `game/`; never commit `generated/`, `out/`, `evidence/`, `.agents/`, `.pi/`, `.qoder/`, `.cursor/`, or any personal absolute path (`/Users/...`).
- **Unknown Xbox behavior stays explicit:** Never fabricate signed-in identities or bypass guest branches.
- **Runtime proof required:** Builds/unit tests alone do not prove guest progression or rendering; exercise the actual runtime path.

## Repository layout

| Path | Role |
| :--- | :--- |
| `src/` | App entry, launcher/settings, Native Metal renderer (`native_metal_*`), NativeX Ben 10 seam |
| `codegen/` | ReXGlue codegen config (`*.toml`) |
| `tools/` | Runner (`run-game`, `run-cvar`), `metal-ab`, `metal-test`, `encoder-census`, `verify-game`, `package-app`, `storage-gc` |
| `docs/` | Current build, run, architecture, benchmarking, and debugging guides (`docs/archive/` = historical) |
| `external/rexglue-sdk/` | Pinned ReXGlue submodule (`docs/rexglue-pin.md`) |
| `game/`, `generated/`, `out/`, `evidence/`, `external/nativex/` | Ignored local inputs, derived codegen, run outputs, and read-only evidence |

## Standard commands

- **Verify game copy:** `tools/verify-game ./game`
- **Build:** `cmake --preset mac-arm64-release && cmake --build --preset mac-arm64-release`
- **Regenerate PPC codegen:** `cmake --build build --target cosmic_destruct_codegen`
- **Run / replay / benchmark:** `tools/run-game list` → `tools/run-game plan <profile>` → `tools/run-game run <profile>`
- **Cvar A/B & Metal perf:** `tools/run-cvar <profile> --cvar k=v` · `tools/metal-ab [b] [a]` · `tools/encoder-census [run]`
- **Metal unit tests:** `tools/metal-test [target...|all] [--no-build]`
- **Package app:** `tools/package-app` (outputs `build/cosmicR.app`)
- **Storage cleanup:** `tools/storage-gc` (dry-run), then `tools/storage-gc --apply`

## Active runtime & policy rules

- **GPU plugin required:** Always pass `--gpu_plugin=xenos` when invoking the binary directly (handled automatically by `tools/run-game`).
- **Audio:** Never set `SDL_AUDIODRIVER=dummy` — the guest waits on audio completion events and deadlocks around frame 600.
- **Run timers:** Visible interactive runs must be unlimited (`--duration 0`); hidden benchmark runs keep finite timers.
- **HUD:** Keep `show_fps = false` for perf runs; use `MTL_HUD_ENABLED=1` when a HUD is requested.
- **Visual verification:** Flag gross failures (solid pink/black/uninitialized/corrupted buffers) directly; only the human user decides fine visual acceptance.
- **Current perf baseline:** Native Metal 1440p @ 180 Hz — accepted profile `metal-native-1440p-bandwidth`, control `metal-native-1440p-direct-resolve`, acceptance threshold ≥0.05 ms matched mean interval gain.

## Deep-dive docs (read only when needed)

- [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md) — Native Metal, NativeX/Vulkan fallback, and ReXGlue layout
- [docs/BENCHMARKING.md](docs/BENCHMARKING.md) — Baselines, clocks, A/B rules, and noise caveats
- [docs/RUNNING.md](docs/RUNNING.md) — `tools/run-game` profiles and managed run artifacts
- [docs/DEBUGGING.md](docs/DEBUGGING.md) — `rg --no-ignore` scoping, PPC/lldb helpers, face diagnostics
- [docs/BUILDING.md](docs/BUILDING.md) — Toolchain, presets, codegen, and packaging
- [docs/metal-performance-todo.md](docs/metal-performance-todo.md) — Active Native Metal optimization checklist
