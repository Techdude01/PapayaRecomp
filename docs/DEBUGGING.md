# Debugging & Diagnostics

## Searching ignored directories

`out/`, `evidence/`, `game/`, `generated/`, and `external/nativex/` are gitignored. Use `rg --no-ignore` scoped to the specific directory you need (for example `generated/` or `evidence/legacy-ppc/ppc/`). Never run recursive `--no-ignore` greps across the whole repo.

## Build targets & app bundles

- **CMake binary targets:** `cosmic_destruct` (main game executable, not `cosmicR`) and `papaya` (multi-game launcher). Build with `cmake --build out/build/mac-arm64-release --target cosmic_destruct -j8`.
- **Re-package before testing `.app`:** Run `tools/package-app` (updates `out/build/mac-arm64-release/cosmicR.app` and `/Applications/cosmicR.app`) or `tools/package-papaya` (updates `Papaya.app`).

## Runtime diagnostics

If a launch repeatedly crashes, run `tools/crash-last` to inspect the latest macOS `.ips` crash report and runtime log before retrying. If they point to a Metal toolchain failure, check the active toolchain before launching again.

- **Crash & log triage:** `tools/crash-last` (parses latest `~/Library/Logs/DiagnosticReports/{cosmicR,cosmic_destruct,papaya}-*.ips` and tails the newest runtime log).
- **Capture & gross visual check:** `tools/crop-inspect <image.ppm|png|latest> [--crop X,Y,W,H]` (verifies dimensions, non-black/magenta sanity, and produces 4× zoomed PNG crops).
- **Game copy check:** `tools/verify-game ./game` — run before investigating any boot or asset bug.
- **Plan before running:** `tools/run-game plan <profile>` prints exact resolved flags, paths, and cvars without launching.
- **Metal timing & presentation:** `tools/metal-timing-summary <run_dir>`, `tools/metal-present-audit <run_dir>`, `tools/encoder-census latest --top 15`, and `tools/frame-last <run_dir>`.
- **Logs & prefs:** Managed runs archive logs under `out/runs/<run-id>/`. App bundle runs write logs under `out/build/mac-arm64-release/cosmicR.app/Contents/MacOS/logs/` (or `Papaya.app/Contents/MacOS/logs/`), and launcher config lives in `~/Library/Application Support/cosmicR/config.toml`.
- **Audio deadlock warning:** Never set `SDL_AUDIODRIVER=dummy`. The guest waits on audio completion events and deadlocks around frame 600 (`KeWaitForSingleObject`).

## Visual & diagnostic loops

- See [Native Metal & settings code map](NATIVE-METAL-MAP.md) before reading multi-thousand-line renderer files or wiring new settings.
- Use **1× (1280×720)** by default for faster iteration. Use 2× only when investigating a scale-specific mechanism, and document why.
- Never compare pixel coordinates or coverage counts across scales without explicit coordinate mapping.
- Measure mechanisms (coverage, derivatives, surviving writes, ROI error) objectively with `tools/crop-inspect` or `tools/compare-ab-frames`, and present captures to the user for visual acceptance.

Always wire compiled test helpers through `CMakeLists.txt` rather than ad-hoc compiler invocations.
