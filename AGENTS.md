# cosmicR Agent Guide

## Mission

This is a new, independent static recompilation of Ben 10: Ultimate Alien — Cosmic Destruction, targeting macOS arm64. ReXGlue is the default runtime foundation; archived old-cosmic source and artifacts remain read-only evidence.

## Resource layout (updated 2026-11-07; prior cleanup 2026-10-23)

- **Tracked root is the real project.** `CMakeLists.txt`, `CMakePresets.json`, `src/`,
  `cmake/rexglue.cmake`, `codegen/*.toml`, `app-resources/` and `tools/` all live at the repo
  root. `out/cosmic-compat-probe/` is a legacy working build tree, not the source of truth —
  do not add new source there.
- `generated/` is **derived** (codegen from the user's XEX) and gitignored. Regenerate with
  `cmake --build <build> --target cosmic_destruct_codegen`. Never commit it.
- Game resources and `default.xex` live in ignored `game/`. Verify a copy with
  `tools/verify-game <dir>` before building or reporting a runtime bug; launch with
  `--game_data_root=<dir> --gpu_plugin=xenos`.
- **`private/` is deprecated** — do not write new files there. Active NativeX + Diligent are under `external/nativex/` (`external/nativex/provenance.json`). Read-only PPC corroboration is under `evidence/legacy-ppc/` (`evidence/legacy-ppc/provenance.json`). Recovery archives live under `~/Archives/cosmicR/` with pointers in `evidence/`: `cleanup-20261023/` (2026-10-23 recovery) and `notes-20261107/` (dev research moved out to keep the repo releasable). Reviewed old-cosmic source snapshots remain on GitHub; do not import old runtime code.
- Regenerable logs, Instruments `.trace`, one-off llvm/mesa trees, and old gpu-bridge jobs: run `tools/storage-gc` (dry-run) then `tools/storage-gc --apply`. Policy: `.cursor/rules/provenance-storage.mdc`.
- The dependency diagram moved to `~/Archives/cosmicR/notes-20261107/docs/cosmicr-folder-map.md` (it documented the pre-restructure `private/` + `out/` layout). Historical docs may still say `private/` or describe `out/`-relative paths; prefer the paths above.
- **Never publish**: `.agents/`, `.pi/`, `.qoder/`, `.cursor/`, or any file with a personal
  absolute path. Public-facing docs are `README.md`, `NOTICE.md`, `docs/BUILDING.md`,
  `docs/GAME-FILES.md`, `docs/dependencies.md`, `docs/rexglue-pin.md`.

## Non-negotiable boundaries

- Preserve original PPC guest logic. No JIT, interpreter, gameplay rewrite, fake success, fake assets, fabricated rendering, or skipped unsupported draws.
- Inspect ReXGlue's actual implementation before adding platform code. Reuse its runtime where compatible; implement only demonstrated missing game-specific behavior.
- Never modify, migrate, reset, delete, symlink wholesale, or merge history from `../cosmic`. Do not alter its active workers. Treat its evidence as read-only; record exact source path, revision/artifact hash, compatibility requirements, and verification before importing any artifact.
- Never copy user-owned XEX/assets into tracked files. Keep them under ignored `game/` only. Local corroboration/archives go under `evidence/` or `~/Archives/cosmicR/` with a `provenance.json` (or pointer). Never dump new work into `private/`.
- Unknown Xbox behavior stays explicitly unknown. Do not force success, invent a signed-in identity, or bypass an original guest branch.
- Keep ReXGlue and every imported source at reproducible revisions; retain applicable license notices. Audit transitive dependency licenses before distribution.

## Work sequence

1. Find the first failing guest-required contract for the next milestone.
2. Check pinned ReXGlue code and tests before implementing anything.
3. Make the smallest compatible change at the nearest runtime seam and add one focused regression test for a consumer-visible invariant.
4. Exercise the actual runtime path; tests/builds alone do not prove guest progression or rendering.
5. Record the data profile, exact command, result, next blocker, and unverified assumptions.

## Visual bug verification

- For visual inspection beyond gross/general checks, only the human user decides whether rendering looks correct, acceptable, or defective (e.g., Ben's face/eyes/nose, subtle lighting balance, shadow quality). Do not use model visual judgments as final pass/fail evidence.
- The agent is expected to identify and flag gross or basic failures directly (e.g., solid pink screen compositor fills, completely uninitialized or cleared presentation buffers, massive channel/byte corruption across the frame). Do not dismiss automated checks when identifying these gross breaks.
- For fine fidelity, diagnose rendering mechanisms with measurements (fragment samples/derivatives, geometry, coverage, surviving destination writes, ROI error metrics) and present captures to the user for visual verdict. Keep mechanism evidence separate from the user's visual acceptance.

## Running and debugging

### Runtime runner entry point

For routine play, replay, profiling and benchmark work, use `tools/run-game` and
`docs/RUNNING.md`. Start with `tools/run-game list` / `tools/run-game plan <profile>`.
Named settings live in `tools/run-profiles.toml`; each run keeps its own artifacts under
`out/runs/`. Do not assemble ad-hoc `EXTRA_ARGS` / launcher environment recipes or use
historical shared `out/nxr-diag` captures as the current run. Managed hidden runs own their
timer, replay marker, PID, log archival and summary; do not launch `watch-replay` alongside them.
Visible play/replay remains unlimited. Dated reproduction commands are historical evidence.

### Legacy debugging helpers (out/cosmic-compat-probe/tools/)

Thin wrappers over existing artifacts. No new framework; no manual C++ compile
commands (wire anything compiled through CMake so include paths come from the
build system). Search with `rg --no-ignore` — `out/`, `evidence/`, `game/`,
and `external/nativex/` are gitignored/local, so plain `rg` may skip them.
Scope searches to the relevant `generated/` or `evidence/legacy-ppc/ppc/`
directory; never recursive-repo grep.

- `tools/ppc-inspect 0xADDR` — registration status, ReXGlue decoder output
  (the `// <ppc>` comments in the generated recomp body), neighbor gap
  analysis from the init table, plus old-cosmic corroboration (read-only,
  labeled, independent toolchain — never edited).
- `tools/recomp-lookup 0xADDR` — registration, declaration, definition file,
  init-table row, partition entry, direct-bl callers. Registration is evidence
  of codegen output, not proof of a valid PPC entry.
- `tools/smoke-run [--timeout N] [--game-data PATH] [--headless]` — bounded run of the existing
 binary (windowed by default; `--headless` stalls before guest start).
 Passes `--game_data_root` (default: cosmicR `game/`) and
 `--gpu_plugin=xenos` (required — without it the guest runs with no GPU
 emulation and renders nothing). `EXTRA_ARGS` env passes extra cvars for
 bounded experiments (e.g. `--no-async_shader_compilation`). Bounded log
 under `build/logs/`, first fatal + GPU/frame markers + exit status. NOTE:
 the app also writes its own `build/logs/cosmic_destruct_NNN.log` — that
 file (not stdout) carries Vulkan/guest progress. **Do not set
 `SDL_AUDIODRIVER=dummy`** — the guest waits on audio completion events
 and deadlocks around frame 600 (`KeWaitForSingleObject`); mute by other means.
- `tools/package-app` / `tools/launch-app` — build/sync **`cosmicR.app`** (Ultimatrix
 icon, Game Mode plist keys, `libvulkan.1.dylib`, Astris ICD, in-bundle
 `userdata/`) and `open` it. Symlinks: `/Applications/cosmicR.app` (and legacy
 `CosmicDestruct.app` → same). Use this for interactive native_x 2×; bare
 `./cosmic_destruct` skips Game Mode; agent-shell background jobs often get
 SIGKILL mid-credits. `REFRESH=180.0` default. See
 `docs/cosmicr-app-packaging-20261103.md` and
 `docs/native-x-session-notes-20261102.md`.
- `tools/bench-verdict [arm_b_dir] [arm_a_dir]` — single-command A/B benchmark
  triage and gross visual sanity check. Replaces 10-15 ad-hoc tool calls by
  automatically detecting the latest runs, computing swap/fence/wall/FPS delta,
  verifying non-black/non-pink gross visual health, converting frame PPM to PNG,
  and enforcing the >= 1.0 ms acceptance threshold.
- `tools/memprobe <pid> <guest-phys-addr> [words]` — read-only guest-memory
  peek via lldb attach/read/detach+SIGCONT. Fails without dev-tools attach
  permission; prefer launching under lldb (`tools/*.lldb` scripts) instead.
- `tools/*.lldb` — `abortbt` (backtrace on crash), `tracefault` (handler-entry
  breakpoints; NOTE: lldb intercepts signals first, so handler-delivery
  questions can't be answered under lldb), `afprobe`/`memdump` (read alias +
  physical views of a guest range).

If a helper can't be made useful quickly, abandon it and return to the
execution blocker. Crash → inspect → verified fix → run again.

## Milestones

Do not claim PPC execution, initialization, first frame, title screen, menu, or gameplay without runtime evidence for that milestone. Prioritize the next observable guest milestone over broad import coverage, renderer rewrites, or tooling work.

## Driver and performance policy — user decision 2026-10-28

- KosmicKrisp is the default driver and the only performance baseline. The user explicitly reported that the current visual check passed; do not substitute model visual judgments.
- Preserve `--vulkan_driver=moltenvk` as a manual compatibility override and automatic fallback on missing/failed KosmicKrisp initialization, with one clear fallback log line. Do not run further MoltenVK performance cross-checks. Leave its driver-specific async-submit setting unchanged.
- Mesa pin and licensing/provenance are recorded in `docs/dependencies.md`; preserve that record when changing dependencies.
- For 1440p optimization work, take the requested single hidden Candidate 3 Metal System Trace and attribute encoder GPU time, MSAA sample counts, shader depth writes/discard, and transfer count/cost before selecting a target.
- Optimization benchmarks use one matched A/B with cooldown at **120 Hz only** (user decision 2026-11-04: 90 Hz masks gains by capping). Accept a change only for a gain of at least 1 ms with a matched workload (user decision 2026-11-02: was 3 ms; 3 ms was too coarse for NativeX pass work). Flag gains of at least 0.5 ms for later user review. Traced-run timings are diagnostic, not clean A/B evidence.
- **Saved control reuse — user decision 2026-11-11:** run only candidate B and compare with `out/runs/20261111T234445Z-amazon-spin-control-15ae14` until the baseline actually changes. Do not rerun A for each candidate. Record the intended candidate source/build delta, preserve driver/config/replay/workload checks, and label this a saved-baseline comparison rather than a same-build pair. Rebase the saved control only after an actual baseline change.

Current accepted performance baseline (user decision 2026-11-12): AA scratch
reuse and vertex request batching are enabled together; descriptor-bind
filtering stays off. The user explicitly accepted this combination despite
the 0.368 ms mean gain (observed p99 improvement 1.929 ms in one fresh pair).
For the current optimization series use a 180 FPS guest cap, superseding the
older 120-only instruction above. Reuse the accepted saved B
`out/runs/20261113T032200Z-amazon-next-aa-vertex-combo-180-f4a90a` until another
actual baseline change. This supersedes the November 11 saved control for
the current configuration. Record intended default/config/build changes in
saved-baseline comparisons. Details: `docs/aa-vertex-combo-20261112.md`.

## Face diagnostic resolution

Use 1× (1280×720) for future face diagnostic loops by default because it is faster. Use 2× only when a specific mechanism requires that scale, and record the reason. Never compare pixel coordinates or coverage counts across scales without an explicit mapping. The user alone judges whether nose/body/eye visuals look fixed; automated analysis may measure mechanisms but must not issue visual acceptance.

## Performance HUD preference — user decision 2026-10-30

For future interactive performance sessions, set `show_fps = false` to hide the
top-left guest Debug overlay. Use the Metal HUD (`MTL_HUD_ENABLED=1`) when a
performance HUD is requested. Guest swap rate and Metal presentation/GPU metrics
measure different stages; retain logs and do not treat the counters as identical.

## Visible vs hidden run timers — user decision 2026-11-03

- **Visible / windowed interactive runs**: no wall-clock duration cap (`--duration 0`
  / unlimited). Stop only when the user closes the window or the guest exits.
  Do not pass a finite `--duration` on `--visible-windowed` jobs.
- **Hidden / quiet benchmark runs**: keep the existing finite duration (and
  hard-stop-after-bench-window where used). Timers stay mandatory there.

## Resolution and upscaling policy — user decision 2026-11-05 (replaces 2026-10-31)

- FSR 3.1 temporal upscaling **is the primary performance path** (2026-11-05 user decision: "remove fsr restriction... 1080p FSR 3.1... much better than FSR1"). FSR1 spatial is deprioritized as lower quality. 1080p render base (1280×720 guest → 1920×1080 host) upscaled to 1440p output (2560×1440) is the benchmark target; frame cost must still be measured at 1440p output.
- The 10.1 ms native-1440p baseline remains the comparison point. Benchmarks per Driver and performance policy: one matched A/B with cooldown at 120 Hz, accept ≥1 ms gain.
- Visual quality of the upscaled result is judged by the user; automated checks cover only gross failures (same rule as before).

## Native Metal Backend Architecture Policy — user decision 2026-11-14

- **Native Metal target is real-time performance (30–60 FPS):** The native Metal backend is no longer restricted to a slow, fail-closed synchronous verification harness.
- **Architectural rewrites authorized for Metal:**
  - **No per-command stalls:** Eliminate `[command commit]; [command waitUntilCompleted];` on every draw/clear/resolve. Batch commands into a per-frame `MTLCommandBuffer` or triple-buffered command stream.
  - **GPU-driven Presentation:** Replace CPU software `ComposeFrontBuffer` scaling/letterboxing with a Metal GPU render pass straight into `CAMetalDrawable`.
  - **GPU-resident Resolves & Textures:** Maintain resolved attachments and decoded guest textures directly in `MTLStorageModePrivate` textures on the GPU to avoid round-tripping through CPU RAM.
  - **Strip hot-path readbacks & disk I/O:** Disable per-draw pixel diffing, `before`/`after` blits, and per-command JSON/evidence disk dumping in normal playback mode (`native_metal_fast_path=true`).
- **Preserved invariants:** Do not fabricate non-existent rendering or patch guest logic. Retain error logging when genuinely unsupported shader/texture features occur.
