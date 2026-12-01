# Debugging & Diagnostics

## Searching ignored directories

`out/`, `evidence/`, `game/`, `generated/`, and `external/nativex/` are gitignored. Use `rg --no-ignore` scoped to the specific directory you need (for example `generated/` or `evidence/legacy-ppc/ppc/`). Never run recursive `--no-ignore` greps across the whole repo.

## Runtime diagnostics

If a launch repeatedly crashes, inspect the failed run’s logs and crash report before retrying. If they point to a Metal toolchain failure, check the active toolchain before launching again.

- **Game copy check:** `tools/verify-game ./game` — run before investigating any boot or asset bug.
- **Plan before running:** `tools/run-game plan <profile>` prints exact resolved flags, paths, and cvars without launching.
- **Metal timing & presentation:** `tools/metal-timing-summary <run_dir>` and `tools/metal-present-audit <run_dir>`.
- **Logs:** Managed runs archive logs under `out/runs/<run-id>/`. Direct binary runs write logs under the configured app log directory (not stdout).
- **Audio deadlock warning:** Never set `SDL_AUDIODRIVER=dummy`. The guest waits on audio completion events and deadlocks around frame 600 (`KeWaitForSingleObject`).

## Visual & diagnostic loops

- Use **1× (1280×720)** by default for faster iteration. Use 2× only when investigating a scale-specific mechanism, and document why.
- Never compare pixel coordinates or coverage counts across scales without explicit coordinate mapping.
- Measure mechanisms (coverage, derivatives, surviving writes, ROI error) objectively, and present captures to the user for visual acceptance.

Always wire compiled test helpers through `CMakeLists.txt` rather than ad-hoc compiler invocations.
