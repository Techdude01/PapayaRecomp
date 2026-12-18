# Papaya Documentation

Everything you need to run, build, test, and understand Papaya (`PapayaRecomp`).

## Playing Papaya

- [Running Papaya](RUNNING.md) — Using `Papaya.app`, `tools/run-game`, video options, and controls
- [Game Files](GAME-FILES.md) — Supported Xbox 360 dump layout and expected hashes
- [Visual Enhancements & Extras](ENHANCEMENTS.md) — MetalFX, high-FPS fixes, 4x BC7 HD texture packs, and save snapshots
- [Vilgax Attacks (Beta)](VILGAX-ATTACKS-BETA.md) — Dev-build setup and current playtesting status

## Building & Development

- [Building from Source](BUILDING.md) — Prerequisites, toolchain, CMake presets, and packaging `Papaya.app`
- [Development Guide](DEVELOPMENT.md) — ReXGlue submodule workflow, dev builds, and M3 Pro performance notes
- [Debugging & Diagnostics](DEBUGGING.md) — Crash logs, replay captures, and searching ignored build trees safely
- [Benchmarking Policy](BENCHMARKING.md) — Running A/B sweeps, frame comparisons, and visual sanity checks
- [Visual & Performance Acceptance Log](level-visual-acceptance.md) — Recorded Native Metal baselines and trace seeds

## Architecture & Dependencies

- [Architecture](ARCHITECTURE.md) — PowerPC-to-arm64 static recompilation and runtime pipeline
- [Multi-Game Layout](PAPAYA-MULTI-GAME.md) — How Papaya shares the ReXGlue + Native Metal stack across titles
- [Native Metal & Settings Map](NATIVE-METAL-MAP.md) — Quick index of renderer files and launcher settings wiring
- [Direct D3D9 Oracle & Bypass](D3D9-ORACLE.md) — Experimental Phase 0–2 direct D3D9 intercept and parity verifier
- [Tools Index](../tools/README.md) — Operational CLIs, harnesses, unit tests, `uv` usage, and NativeX patches
- [Runtime Dependencies](dependencies.md) — Pinned libraries, frameworks, and distribution posture
- [ReXGlue SDK Pin](rexglue-pin.md) — Details on the pinned `v0.11.0-cosmicr` submodule branch
