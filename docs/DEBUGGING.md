# Debugging & Diagnostics

## Searching ignored directories

`out/`, `evidence/`, `game/`, `generated/`, and `external/nativex/` are gitignored. Use `rg --no-ignore` scoped to the specific directory you need (for example `generated/` or `evidence/legacy-ppc/ppc/`). Never run recursive `--no-ignore` greps across the whole repo.

## Runtime diagnostics

- **Game copy check:** `tools/verify-game ./game` — run before investigating any boot or asset bug.
- **Plan before running:** `tools/run-game plan <profile>` prints exact resolved flags, paths, and cvars without launching.
- **Metal timing & presentation:** `tools/metal-timing-summary <run_dir>` and `tools/metal-present-audit <run_dir>`.
- **Logs:** Managed runs archive logs under `out/runs/<run-id>/`. Direct binary runs write Vulkan/guest progress to `build/logs/cosmic_destruct_NNN.log` (not stdout).
- **Audio deadlock warning:** Never set `SDL_AUDIODRIVER=dummy`. The guest waits on audio completion events and deadlocks around frame 600 (`KeWaitForSingleObject`).

## Face & visual diagnostic loops

- Use **1× (1280×720)** by default for faster iteration (`tools/face-lod-diagnostic.py`). Use 2× only when investigating a scale-specific mechanism, and document why.
- Never compare pixel coordinates or coverage counts across scales without explicit coordinate mapping.
- Measure mechanisms (coverage, derivatives, surviving writes, ROI error) objectively, and present captures to the user for visual acceptance.

## Legacy PPC & crash inspection helpers

Located in `out/cosmic-compat-probe/tools/` (thin wrappers over generated code and read-only evidence — do not add new source there):

- `ppc-inspect 0xADDR` — Registration status, ReXGlue decoder comments, init-table neighbor gaps, and read-only PPC corroboration.
- `recomp-lookup 0xADDR` — Declaration, definition file, partition entry, and direct `bl` callers.
- `smoke-run [--timeout N]` — Bounded windowed run with `--gpu_plugin=xenos` (use `tools/run-game` for routine work).
- `memprobe <pid> <guest-phys-addr> [words]` — Read-only guest memory peek via `lldb` (requires dev-tools attach permission; prefer launching under `lldb` with `tools/*.lldb`).
- `tools/*.lldb` — `abortbt` (crash backtrace), `tracefault` (handler-entry breakpoints; note `lldb` intercepts signals first), `afprobe` / `memdump` (guest memory views).

Always wire compiled test helpers through `CMakeLists.txt` rather than ad-hoc compiler invocations.
