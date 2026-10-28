# Projects folder cleanup audit — 2026-10-23

This is the **pre-cleanup inventory**. The user subsequently authorized retiring old cosmic after source preservation and resource relocation. See [the current folder map](./docs/cosmicr-folder-map.md) for the resulting layout and verification; sizes and statuses below describe the earlier discovery snapshot.

Discovery used a Luna subagent as requested. This audit changes no build, runtime, worktree, service, or game data. Only this report was added.

## Findings

`/Users/<user>/Projects` occupies approximately **63 GB**. Roughly **56 GB** belongs to cosmicR, old cosmic, their linked checkouts, and diagnostic tooling. Directory names that look like duplicates often represent different Git worktrees with uncommitted work.

The practical first cleanup target is retained logs and redundant captures. Folder consolidation should follow source preservation and dependency mapping. No whole sibling folder has been established as safe to delete.

Sizes below are rounded `dust` results, not promised recoverable space. APFS sharing, hard links, compression, and subsequent writes can affect actual reclaimed space. Repository/process status is a point-in-time observation.

## Current dependency map

| Folder | Size | Observed use | Disposition |
|---|---:|---|---|
| `cosmicR` | 18 GB | Current project; actual runtime loaded Vulkan from its `out/cosmic-compat-probe/build` on Oct 23 | Keep in place |
| `cosmic` | 13 GB | Read-only evidence; `game/` supplies runtime data and `private/default.xex` supplies codegen input | Keep in place; project instructions prohibit modifying it or its workers |
| `cosmicR-gpu-runner` | 3.8 GB | Bridge service, runner, quiet-window adapter, run logs and captures; service PID 85811 observed running, status idle | Keep in place; idle means available, not retired |
| `.diagnostic-no-witness-20261023` | 858 MB | Oct 23 isolated source/build used for multi-slot face shader diagnostics | Preserve pending comparison with canonical SDK |
| `rexglue-120fps` | 159 MB | SDK worktree explicitly referenced by optimization integration spec | Candidate for later retirement review; clean at inspection |
| `cosmicR-diagnostic-tools` | 159 MB | SDK worktree on `codex/diagnostic-tools`; no direct use found in the focused docs/log scan | Candidate for later retirement review; clean at inspection, usage uncertain |
| `CosmicDestructionRecomp` | 10 MB | Historical comparison source in checkpoint history; standalone repository has no initial commit and local contents | Preserve as evidence until provenance review |
| `UnleashedRecomp` | 8.1 MB | Historical comparison source in checkpoint history; clean standalone repository | Preserve; negligible cleanup benefit |

Directly verified connections:

1. [Bridge config](../cosmicR-gpu-runner/.gpu-bridge/config.json) points to the runner, adapter, `.gpu-bridge/native-probe`, and `../cosmic/game`.
2. `.gpu-bridge/native-probe/build` is a symlink to `./out/cosmic-compat-probe/build`. Moving that build breaks this connection.
3. [smoke-run:12](./out/cosmic-compat-probe/tools/smoke-run:12) defaults to old cosmic's `game/`.
4. [Codegen manifest](./out/cosmic-compat-probe/cosmic_destruct_manifest.toml) uses `../../../cosmic/private/default.xex`. Moving the generated project changes relative input resolution.
5. [Current runtime log:1](./out/cosmic-compat-probe/build/logs/cosmic_destruct_862.log:1) records loading Vulkan from cosmicR's active build at `2026-10-23 20:04:34` (log timestamp as recorded).
6. [Optimization spec:8](./docs/gpu-optimization-integration-spec.md:8) selects `rexglue-120fps`; [line 172](./docs/gpu-optimization-integration-spec.md:172) selects the runner.
7. [Oct 23 diagnostic result:5](./out/face-stage-20261023-multislot/DIAGNOSTIC-RESULT.md:5) names the hidden diagnostic build. The same report documents an exact runtime gate under `out/face-stage-20261020/tf14-fp32-probe/enable.txt`; moving diagnostic directories can affect runtime behavior.
8. [Face issue:45](./bugs/003-ben-face-rendering/issue.md:45) and many later entries link runner job logs/captures. Retention must preserve referenced evidence or update links with a verified mapping.

## Old cosmic worktrees

These are linked to `../cosmic/.git/worktrees`, rather than independent copies of Git history. Historical usage is documented in [checkpoint:1888](./SESSION_CHECKPOINT.md:1888). The Oct 14 checkpoint explicitly retained them because they held other agents' work. Current status confirms most still contain changes, but does not establish whether an owner is currently working in each one.

| Folder | Size | Branch / state at inspection | Tracked changes / untracked entries |
|---|---:|---|---:|
| `cosmic-renderer-implementation` | 16 GB | `agent/renderer-implementation` | 60 / 114 |
| `cosmic-worktree-session-suspicious-quail-g8vm` | 2.6 GB | `session/suspicious-quail-g8vm` | 14 / 28 |
| `cosmic-preseed-frontier` | 765 MB | `session/preseed-perf-frontier-work` | 3 / 3 |
| `cosmic-agent-luna-diagnostic` | 428 MB | Detached at `243272f…` | 60 / 116 |
| `cosmic-review-optionb` | 259 MB | `agent/optionb-native-foundation` | 0 / 2 |
| `cosmic-agent-luna-research` | 164 MB | `agent/luna-research` | 0 / 0 |
| `cosmic-agent-luna-provenance` | 159 MB | `agent/luna-provenance` | 62 / 79 |
| `cosmic-preseed-perf` | 0 B reported | No `.git` marker observed | Not established |

Untracked-entry counts use Git's status summary and may represent entire directories. They are not counts of individual files. Clean status alone does not prove a branch is merged, a checkout is unused, or ignored evidence is expendable.

The renderer worktree is the largest potential storage opportunity, but its source changes and untracked contents must be preserved. Under the current cosmicR instructions, this audit recommends no changes to old cosmic or its worktrees.

## SDK worktree relationships

`cosmicR-diagnostic-tools` and `rexglue-120fps` have `.git` pointers into cosmicR's SDK submodule repository at `.git/modules/external/rexglue-sdk/worktrees/`. They share repository ownership with `external/rexglue-sdk`.

- Canonical SDK: branch `investigate/ben-head-defect`, HEAD `a43fac63d6946792a40eb7460d19ecd5561d3fc8`, with 14 modified tracked paths and 4 untracked status entries.
- `rexglue-120fps`: branch `perf/120fps-roadmap`, same HEAD, clean tracked/untracked status. Equal HEAD does not mean equal effective source because the canonical SDK has uncommitted changes.
- `cosmicR-diagnostic-tools`: branch `codex/diagnostic-tools`, HEAD `8ceba58e1446cfaa39244f61c693337d6023214a`, clean tracked/untracked status. Unique commits and ignored files were not audited.
- SDK worktree metadata lists six missing temporary checkouts as prunable: `cosmicR-current-pre6124-test`, `cosmicR-face-c94`, `cosmicR-no-pillars`, `cosmicR-sdk-362`, `cosmicR-sdk-38cbd`, `cosmicR-test-6124` under `/private/tmp`.
- Old cosmic separately lists missing `/private/tmp/cosmic-optionb-correctness` as prunable.

Prunable metadata is a bookkeeping cleanup candidate, not a material disk-space recovery estimate. No prune was performed. Do not move linked worktrees using a plain filesystem move.

## Storage inside cosmicR

| Location | Approximate size | Cleanup implications |
|---|---:|---|
| `out/` | 13 GB | Mix of builds, custom source, manifests, tools, experiment reports, captures and probes; never delete wholesale |
| `out/cosmic-compat-probe/` | 3.9 GB | Active generated application project, including hand-maintained source/configuration |
| `out/cosmic-compat-probe/build/` | 3.0 GB | Active binary/plugin/runtime and logs; linked from runner |
| `out/cosmic-compat-probe/build/logs/` | 2.2 GB | First retention-review candidate; includes a 277 MB `memseed3.log` |
| `out/cosmic-compat-probe/build-lto/` | 644 MB | Alternate build; stale/unused status not established |
| `out/cosmic-compat-probe/generated/` | 220 MB | Generated PPC; preserve input/configuration/provenance before considering regeneration |
| `out/face-lod0-ab-20261021/` | 1.9 GB | Large experiment evidence set; deduplicate only after hash and reference checks |
| `out/face-causal-20261019/` | 659 MB | Experiment evidence; `sustained/` accounts for about 523 MB |
| `out/cosmic-sdk-tests/` | 380 MB | Separate test build; CMake cache points at canonical SDK |
| `external/rexglue-sdk/out/` | 3.0 GB | Includes ~2.0 GB `build/` and ~1.0 GB `mac-arm64/`; compare configurations before retiring either |
| Runner `.gpu-bridge/jobs/` (outside cosmicR) | 3.8 GB | Main runner footprint; referenced captures mixed with historical jobs |

Rows overlap; do not add them. The 2.2 GB of logs plus 3.8 GB of runner jobs is a **~6 GB review pool**, not a claim that 6 GB can safely be deleted.

The root cosmicR repository has **no initial commit** (`git rev-parse --verify HEAD` fails). Root documentation and much project scaffolding are untracked; important app sources are also inside ignored `out/cosmic-compat-probe/src`, alongside CMake files, manifests and helper scripts. Git history currently cannot recover all of those files. The runner also has 6 tracked changes and 2 untracked status entries.

## Recommended consolidation order

1. **Preserve project-owned source first.** Inventory and back up the app's CMake files, `src/`, manifests, helper sources/scripts and SDK/runner changes. Keep user XEX/assets outside tracked source. Preserve exact SDK revision, local patch, generation inputs and artifact hashes. Do not commit or copy old-cosmic artifacts without the required provenance audit.
2. **Consolidate evidence logically before relocating it.** Keep `bugs/003` as the canonical diagnostic narrative; add an index of essential run IDs, reports, hashes and original paths. The parent-level `/Users/<user>/Projects/SESSION_CHECKPOINT.md` is also cosmicR face-diagnostic history from Oct 18 and should be captured in that index before considering relocation. Its stale bridge report is superseded by the observed running service.
3. **Review the ~6 GB log/job pool.** Map references from issues, checkpoint, diagnostic reports and job metadata; hash duplicates, retain decisive baseline/regression captures, and identify unreferenced completed runs. Preserve metadata and an original-to-archive mapping. Do not remove a job merely because no text link was found.
4. **Review alternative builds separately.** Compare CMake options, source revisions and plugin hashes for `build-lto`, SDK `out/build`, SDK `out/mac-arm64`, and the isolated diagnostic build. Retire a build only after a replacement is exercised through the actual runtime path.
5. **Review the two clean SDK worktrees.** They total only ~318 MB. Confirm branch ancestry/unique commits, ignored files and current task ownership before worktree-aware retirement. Keep the optimization spec consistent with the chosen canonical source.
6. **Leave old cosmic worktrees alone within this task.** They contain historical evidence and substantial local work. Any future consolidation requires a separately scoped preservation/ownership review consistent with the project boundary.

Suggested eventual layout: tracked game-specific application source/configuration in a dedicated source directory under cosmicR; local generated PPC and game inputs in ignored locations; compiled outputs under `out/`; a single evidence index under `docs/` pointing to preserved artifacts. This is a proposed layout, not an implemented migration. Current relative paths and runtime gates must be accounted for first.

## Other parent folders

No cosmicR dependency was established for these folders in the focused scan. This does not establish that they are unused by their own projects.

| Folder | Size |
|---|---:|
| `voile-lkd` | 3.9 GB |
| `kushal-fol` | 600 MB |
| `lid-fold` | 523 MB |
| `nyush-rm-control` | 160 MB |
| `MatMult` | 66 MB |
| `NJLegit` | 59 MB |
| `humanizer` | 45 MB |
| `archive` | 25 MB |
| `.pi` | 12 MB |
| `TMI` | 1.7 MB |
| `kushal-mamillapalli` | 1.4 MB |
| `proj1` | 292 KB |
| `RustTrading` | 228 KB |
| `testScala` | 188 KB |
| `JSBS` | 152 KB |
| `OS` | 120 KB |
| `node_modules` | 104 KB |
| `JS` | 4 KB |
| `.cursor`, `FSapp`, `HFT`, `downloadOrg`, `rl` | 0 B reported each |

Parent `package.json` declares `pi-bolt`; `bun.lock`, `package-lock.json`, `node_modules` and `electron-detector.sh` should be reviewed as parent tooling, rather than assumed to be cosmicR dependencies. Empty-size folders were not independently proved disposable.

## Method and limits

- Read top-level inventory with `eza`; measured storage with `dust -d 1 -n 50 /Users/<user>/Projects` and targeted deeper measurements.
- Luna inspected Git markers, branch/status summaries and worktree relationships. Used read-only process discovery; a running bridge service was observed, but no comprehensive worker-ownership census was established.
- Scanned 859 selected files: cosmicR checkpoint/docs/issues, probe helpers, `out/**/CMakeCache.txt`, and probe build `*.log` files. Absolute Projects paths in that selection named `cosmic`, `cosmicR-gpu-runner`, `rexglue-120fps`, and cosmicR itself. Relative paths and historical worktree names required separate inspection.
- Read selected Oct 23 diagnostic reports, bridge configuration/status, symlink target and runtime log. Did not recursively inspect every sibling repository, all runner job payloads, or private game assets. Did not read chat histories outside filesystem records.
- No claim that builds are reproducible or candidates are deletable has been validated by rebuilding or launching the game during this audit. No tests were needed for this documentation-only inventory.

Next action: a file-level retention manifest for logs/captures, coupled with preservation of source currently living in ignored output folders. This audit itself performs no moves or deletions.
