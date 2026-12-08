# Contributing to Papaya

Thanks for helping make Papaya better! Whether you're testing on a new Mac, reporting a rendering glitch, or digging into the Native Metal backend, your help moves the project forward.

## How you can help

- **Playtest on different Macs:** Reports from M1, M2, M3, and M4 machines (especially across different macOS versions and refresh rates) are huge.
- **File clear bug reports:** Use the [Bug Report](.github/ISSUE_TEMPLATE/bug_report.yml) or [Beta Game Report](.github/ISSUE_TEMPLATE/beta_game_report.yml) forms so we have your Mac model, commit hash, and video settings right away.
- **Improve docs:** Spot a confusing step in the [build](docs/BUILDING.md) or [running](docs/RUNNING.md) guides? PRs to make the docs clearer are always welcome.
- **Contribute code:** Fixes for Native Metal rendering, input/audio, launcher UX, or multi-game support are welcome—please check the ground rules below first.

## Ground rules

1. **Preserve original guest logic.** No JITs, CPU interpreters, gameplay rewrites, fake assets, fabricated rendering, or silently skipped unsupported draws.
2. **Reuse ReXGlue first.** Check `external/rexglue-sdk/` before adding new platform code. Keep game-specific fixes minimal and close to the boundary where they belong.
3. **Never commit copyrighted game files or private state.** Keep `default.xex` and game assets inside the gitignored `game/` folder, and never commit `generated/`, `out/`, `evidence/`, or personal local paths.
4. **Verify at runtime on Apple Silicon.** A green build isn't enough—exercise the actual runtime path (game boot, gameplay, or rendering) and note how you tested in your PR.

## Getting set up

- **Build & dependencies:** [docs/BUILDING.md](docs/BUILDING.md)
- **Dev workflow & beta builds:** [docs/DEVELOPMENT.md](docs/DEVELOPMENT.md)
- **Debugging & logs:** [docs/DEBUGGING.md](docs/DEBUGGING.md)
- **Renderer & settings code map:** [docs/NATIVE-METAL-MAP.md](docs/NATIVE-METAL-MAP.md)
