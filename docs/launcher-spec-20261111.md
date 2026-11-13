# Clean launcher spec — macOS cosmicR — 2026-11-11

Review update: [launcher and in-game settings implementation plan](launcher-settings-plan-20261111.md)
supersedes the path layout, live-settings claims, current-integration claims and
in-game-menu exclusion below. This original draft remains a design reference;
it is not evidence those features are implemented.

Status: specification only. No code written, no guest contract changed. This is
a host-side product surface: it prepares and launches the existing
`cosmic_destruct` app, and never touches game logic, assets, or the renderer.

Reference implementations read for this spec (read-only evidence):

- UnleashedRecomp `UnleashedRecomp/main.cpp`, `app.cpp`, `ui/installer_wizard.cpp`,
  `ui/options_menu.cpp`, `user/paths.cpp`, `user/config.cpp`,
  `user/config_def.h`, `install/installer.{h,cpp}` at
  `evidence/recomp-research/unleashed-recomp` (`cf829a9e…`, GPL-3.0).
- Cosmic Recomp (PC) `ARCHITECTURE.md`, `README.md`, `SOURCES.md`,
  `docs/AI_HANDOFF.md` at `evidence/recomp-research/Cosmic-Recomp-work`
  (`b7b0b30e…`).

Neither project's source may be copied into cosmicR. Unleashed is GPL-3.0; the
PC port's launcher is C#/.NET Framework 4.8 with a Windows-only XDVDFS reader.
This spec takes their *design decisions* and implements them natively for macOS.

## 1. Why Unleashed is the better model

| Question | UnleashedRecomp | Cosmic Recomp (PC) | cosmicR today |
| --- | --- | --- | --- |
| UI toolkit | Dear ImGui inside the same SDL3 window as the game | separate C# process + Dear ImGui/OpenGL + C# bridge process | ReXGlue `ImGuiDialog` (F1 settings dialog) inside the app |
| Process model | **one** process; installer wizard runs first, then the game starts in the same process | two-plus processes (launcher → bridge → game); launcher is destroyed before play | one `.app`, `tools/launch-app` |
| Settings storage | typed `CONFIG_DEFINE` registry → TOML; hidden keys excluded from writing/UI | INI files per subsystem (`pc-video.ini`) plus bridge compile flags | scattered cvars + `tools/run-profiles.toml` |
| Install flow | game data check on every start; wizard opens automatically if missing | ISO import + "Prepare game" before Play | `game/` must already exist; `tools/verify-game` only |
| Diagnostic exposure | config sections are UI tabs; hidden keys are release-safe by default | diagnostic *profile file* selects collectors; release bridge omits them | cvars can be passed ad hoc; attribution costs ~3.5 ms/frame when on |
| Return to launcher | restart process with arg (`App::Restart`) | named event reopens frontend | not supported |

**Decision: follow Unleashed's single-process model.** A separate launcher
binary would repeat the PC port's largest source of support problems (stale
bridge, mismatched DLLs, old shortcuts) and would duplicate GPU device setup.
The wizard and the play surface share the same window, device, and config code.

## 2. Scope

In scope (host-only):

1. First-run wizard: pick `game/` data root, validate it, optional ISO extract.
2. Play surface: settings tabs, diagnostic profiles, logs, save backup/reset.
3. Start-up flow: validate → load config → start guest; abort cleanly on failure.
4. `tools/` integration: reuse `verify-game`, `driver_pin`, `run-game`.

Explicitly out of scope: in-game menus, All Aliens/Hero Time, cheat codes,
Discord presence, update checker, mod loader, DLC, translations.

## 3. Layout on disk

Follow Unleashed's portable `portable.txt` switch instead of the PC port's
`BEN10_PORTABLE_ROOT` environment variable.

```text
cosmicR.app/Contents/
  MacOS/cosmic_destruct          (existing)
  Resources/
    game/                        user-supplied XEX+assets, never in any package
    user/                        config.toml, saves, backups
    cache/                       shader/pipeline caches (regenerable)
    logs/                        runtime + launcher logs

~/Library/Application Support/cosmicR/   ← default when not portable
  config.toml, user/, cache/, logs/
```

Rules:

- `portable.txt` beside the `.app` (or `COSMICR_PORTABLE_ROOT` set) keeps
  everything beside the bundle. Same precedence Unleashed uses.
- `game/` is never written by the launcher except by the optional importer
  into a fresh temporary directory that is renamed only on success (PC port's
  `import-<id>` → `game` pattern).
- `user/` is never deleted. "Reset" archives into `user/backups/<timestamp>/`
  and requires typed confirmation, as the PC port's Wipe Data does.

## 4. Start-up sequence

Mirrors `UnleashedRecomp/main.cpp:195–367` and `KiSystemStartup`, with
cosmicR's own validation swapped in:

```
main()
 ├─ parse args: --game-data, --portable, --reset-config, --diagnostics <profile>,
 │              --no-wizard, --verify-only
 ├─ init logging → logs/launcher-<ts>.log (plain text, no paths in release zips)
 ├─ resolve root (portable? app dir : Application Support)
 ├─ if --verify-only: run tools/verify-game equivalent, print report, exit code
 ├─ Wizard needed?
 │    if game/ missing or XEX hash unsupported → Wizard::Run()
 │      page 0  Disclaimer + supported XEX hash
 │      page 1  Choose game folder (NSOpenPanel) or ISO
 │      page 2  Validate (progress: files, bytes, hash, duplicate check)
 │      page 3  Import/copy into game/ (fresh dir, rename on success)
 │      page 4  Done → Play
 ├─ Config::Load() (config.toml; unknown keys preserved but reported)
 ├─ apply diagnostics profile from config (see §6)
 ├─ recover save: if user/saves missing → optional "import existing save" page
 ├─ start guest with the same arguments tools/launch-app uses today
 └─ on exit: Config::Save(), print artifact paths, ≤1 s extra wall time
```

Failure rules (from both reference projects):

- An unsupported XEX *hash* is a hard stop with the expected hash shown. Never
  "try anyway".
- A failed import leaves the partial directory visible and named; it never
  deletes an existing `game/` or `user/`.
- A missing KosmicKrisp library logs one line and falls back per the existing
  `tools/package-app` behavior; the launcher must not fail because of the
  driver, and must not silently hide the fallback.

## 5. Play surface (settings)

A single window with three tabs, all backed by a typed config registry:

| Tab | Controls | Storage |
| --- | --- | --- |
| **Video** | internal resolution, output resolution, FSR mode, AA (SMAA/off), refresh/limit, present mode, driver (Kosmickrisp / MoltenVK), show FPS | `[Video]` |
| **Game** | game data root, validate now, open logs, backup saves, reset (archive) | `[Game]` |
| **Advanced** | diagnostic profile, capture toggles, replay input file, extra cvars (free-form, labelled "unsupported") | `[Advanced]`, `[cvars]` |

Design decisions from Unleashed worth keeping:

- **Typed `CONFIG_DEFINE` registry** (`user/config_def.h`) rather than
  raw strings. Settings map 1:1 to cvars; the registry is the single source for
  saving, loading, and drawing.
- **Hidden keys are explicit and release-safe** (`CONFIG_DEFINE_HIDDEN`).
  Any key that can cost frame time or change rendering (attribution, capture,
  draw inventory, GPU queries) is hidden and cannot be enabled by the UI.
- **Restart-required settings say so** (Unleashed `s_isRestartRequired`).
  Driver and renderer toggles are restart-only; everything else applies live.
- **"Return to launcher"** is a process restart with `--no-wizard`, matching
  `App::Restart`, not an in-place teardown of the guest.

Do not reproduce: the PC port's in-game Options menu rows. Those patch original
menu files and guest callbacks; this launcher changes nothing in the guest.

## 6. Diagnostics — what changes

This is the substantive change. Today diagnostics are cvars passed ad hoc or
via `tools/run-game` profiles; the cost of attribution is measured at
~3.5 ms/frame, and the PC port's own docs warn that instrumented profiles are
not benchmarks.

### 6.1 Profiles become named and file-selected

Port the PC port's profile-file idea, but as config values:

```toml
[Advanced]
diagnostic_profile = "standard"   # standard | phases | present | temporal | trace
```

| Profile | Enables | Must be off for benchmarks |
| --- | --- | --- |
| `standard` | nothing beyond normal logging | — |
| `phases` | `present_diagnostics`, flush breakdown | yes |
| `temporal` | FSR temporal stage scopes (7 stages) | yes |
| `trace` | requests one Metal System Trace during a managed run | yes (GPU-side trace only) |

Rules:

1. The UI shows a persistent badge when the active profile is not `standard`.
2. `tools/run-game` keeps owning benchmark runs and must reject a run whose
   config profile is not `standard` (mirrors the existing candidate checks).
3. Release packages ship `standard`; `tools/package-app` asserts the packaged
   config contains it.

### 6.2 Crash context (from both projects)

Follow `cosmic-recompi-followup-spec.md` P0 exactly, with the PC port's
`invalid_dispatch_diagnostics` shape: on invalid indirect call, log target, LR,
CTR, guest SP, `r3/r4/r11/r12`, and up to 64 bounded, fault-safe stack words
labelled as candidates. The launcher's only job is to surface the last-crash
summary from `logs/` on next start and offer to open the log. No fake null
handler, no skipped call.

### 6.3 Cadence and GPU facts the launcher must show honestly

- Game FPS is guest `VdSwap` submissions; host presents are counted separately.
  Never label host presents as FPS (both reference projects' docs say the same).
- When GPU timing is unavailable (KosmicKrisp reports no timestamps), show
  "GPU timing unavailable" instead of a blank or an inferred number.
- Swap interval mean/p95 come from the runner's interval CSV; the launcher reads
  the last run summary, it does not re-measure.

### 6.4 What stays in `tools/run-game`

Managed hidden runs, benchmarks, traces, replay, and artifact archiving stay in
the runner. The launcher may *launch* a profile, but acceptance (matched A/B,
cooldown, 120 Hz, ≥1 ms) is the runner's contract. The launcher must never
introduce a third timing path.

## 7. Keyboard and gamepad

Document only what is verified against the pinned ReXGlue SDL input driver.
The PC port publishes a full table but admits not every contextual action was
playtested; do the same: mark unverified rows. Bindings belong in `[Bindings]`
of `config.toml`, SDL scancode based, as Unleashed does.

## 8. Deliverables and tests

1. `docs/` design record (this file) and an updated `docs/RUNNING.md` start
   section pointing at the Play surface.
2. Config registry with schema, hidden-key enforcement, and migration from
   existing cvar spelling.
3. Wizard state machine with these host tests (no guest needed):
   - missing `game/` opens wizard; valid `game/` skips it;
   - wrong XEX hash aborts with hash shown, existing `user/` untouched;
   - interrupt during import leaves a named partial dir, existing `game/` intact;
   - `portable.txt` and Application Support roots resolve correctly;
   - reset archives saves and never deletes.
4. Profile gate test: a non-`standard` profile blocks benchmark classification.
5. One end-to-end visible run: wizard → Play → return to launcher → Play again,
   launched by the package, not a dev binary.

## 9. Open decisions for the user

1. **ISO extraction**: implement an XDVDFS reader in the host (PC port pattern)
   or keep "point at a prepared `game/` folder" only for the first version? The
   latter is smaller; the former matches PC-port polish.
2. **ImGui vs native AppKit** for the wizard: ImGui reuses the existing
   `ImGuiDialog`/font code and keeps one renderer; AppKit looks native on macOS
   but adds a second UI path.
3. **Update checker / release channel**: Unleashed has one; the PC port has
   GitHub release checks. Nothing here is specified until requested.

## 10. Non-goals and boundaries restated

- No guest code, asset, or menu modification.
- No bundled game data, saves, or personal paths.
- No new renderer, timing path, or benchmark authority.
- Unleashed source is GPL-3.0 and is not copied; only the design (single
  process, typed config, hidden keys, installer-first start-up) is adopted.
