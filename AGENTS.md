# cosmicR Agent Guide

## Mission

This is a new, independent static recompilation of Ben 10: Ultimate Alien — Cosmic Destruction, targeting macOS arm64. ReXGlue is the default runtime foundation; archived old-cosmic source and artifacts remain read-only evidence.

## Resource layout after the user-authorized cleanup — 2026-10-23

- Game resources and `default.xex` now live in ignored `game/`. Launch with `--game_data_root=./game`.
- The user explicitly authorized preserving and retiring old `../cosmic` and its linked checkouts. Reviewed source snapshots are on GitHub; original histories and local evidence are retained under ignored `private/cleanup-20261023/`. This cleanup authorization does not authorize future changes to archived evidence or importing old runtime code.
- Read-only independent-toolchain PPC corroboration is under `private/legacy-reference/ppc/`, with original paths, revision and file hashes in `private/legacy-reference/provenance.json`.
- See `docs/cosmicr-folder-map.md` for the current dependency diagram and cleanup record. Historical checkpoint paths retain their original provenance.

## Non-negotiable boundaries

- Preserve original PPC guest logic. No JIT, interpreter, gameplay rewrite, fake success, fake assets, fabricated rendering, or skipped unsupported draws.
- Inspect ReXGlue's actual implementation before adding platform code. Reuse its runtime where compatible; implement only demonstrated missing game-specific behavior.
- Never modify, migrate, reset, delete, symlink wholesale, or merge history from `../cosmic`. Do not alter its active workers. Treat its evidence as read-only; record exact source path, revision/artifact hash, compatibility requirements, and verification before importing any artifact.
- Never copy user-owned XEX/assets into tracked files. Keep local inputs under ignored `private/` or `game/` paths, or use a documented external path.
- Unknown Xbox behavior stays explicitly unknown. Do not force success, invent a signed-in identity, or bypass an original guest branch.
- Keep ReXGlue and every imported source at reproducible revisions; retain applicable license notices. Audit transitive dependency licenses before distribution.

## Work sequence

1. Find the first failing guest-required contract for the next milestone.
2. Check pinned ReXGlue code and tests before implementing anything.
3. Make the smallest compatible change at the nearest runtime seam and add one focused regression test for a consumer-visible invariant.
4. Exercise the actual runtime path; tests/builds alone do not prove guest progression or rendering.
5. Record the data profile, exact command, result, next blocker, and unverified assumptions.

## Visual bug verification

- For the Ben face rendering issue, only the human user decides whether the nose/face looks fixed or remains defective. Do not use model visual judgments or automated image judgments as pass/fail evidence, and do not repeat visual capture loops for that verdict.
- Diagnose rendering mechanisms with measurements instead: actual fragment samples/derivatives, geometry, coverage, shader outputs, and surviving destination writes. Keep mechanism evidence separate from the user's visual acceptance.

## Debugging helpers (out/cosmic-compat-probe/tools/)

Thin wrappers over existing artifacts. No new framework; no manual C++ compile
commands (wire anything compiled through CMake so include paths come from the
build system). Search with `rg --no-ignore` — `out/` and `private/` are
gitignored, so plain `rg` silently skips them. Scope searches to the relevant
`generated/` or `private/legacy-reference/ppc/` directory; never recursive-repo grep.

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
  file (not stdout) carries Vulkan/guest progress.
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
- Optimization benchmarks use one matched A/B with cooldown at 90 Hz. Accept a change only for a gain of at least 3 ms with a matched workload. Traced-run timings are diagnostic, not clean A/B evidence.

## Face diagnostic resolution

Use 1× (1280×720) for future face diagnostic loops by default because it is faster. Use 2× only when a specific mechanism requires that scale, and record the reason. Never compare pixel coordinates or coverage counts across scales without an explicit mapping. The user alone judges whether nose/body/eye visuals look fixed; automated analysis may measure mechanisms but must not issue visual acceptance.
