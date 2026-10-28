# Storage audit and proposed cleanup

Prepared 2026-10-27 as a read-only audit and future cleanup plan. No files
were deleted, moved, archived, truncated, or recompressed. Only this spec and
the review index were edited. Gemini can consult this later; it does not
interrupt the current GPU work or authorize deletion.

## Findings

The project occupies approximately **29.9 GiB**, mostly ignored experiment
output. A separate **7.7 GiB** lives in the sibling GPU runner's bridge records.
Together they account for about **37.6 GiB** of folder usage. The Data volume
reported **19 GiB available**, with 95% capacity used. These are a point-in-time
inventory, not a guarantee of reclaimable APFS physical space.

Default `dust` block accounting was used without following symlinks. Rounded
MiB values below come from `dust -P -c -b -o m`; nested rows overlap their
parents and must not be added twice. APFS clones, compression, hardlinks,
snapshots and concurrent writes can make physical reclamation differ.

| Location | Approx. MiB | What it contains / decision |
| --- | ---: | --- |
| Project total | 30,639 | Audit scope |
| `out/` | 18,482 | Main source of growth; mixes source and evidence with build products |
| `game/` | 5,186 | Required original game data; preserve |
| `external/` | 3,665 | SDK source/dependencies plus build products |
| `private/` | 2,105 | Recovery archives/reference evidence; preserve |
| `.git/` | 1,166 | Mostly submodule history; preserve |
| `out/cosmic-compat-probe/build/logs/` | 3,056 | 1,164 files; strongest first cleanup candidate after retention review |
| `out/cosmic-compat-probe/build-lto/` | 725 | Separate Release build; check current users before retiring |
| `out/cosmic-compat-probe/build-tf14probe/` | 55 | Diagnostic build; check provenance and current users |
| `out/cosmic-sdk-tests/` | 390 | Test build; currently useful, preserve by default |
| `external/rexglue-sdk/out/` | 3,118 | SDK build tree and Debug/Release/RelWithDebInfo products; not all disposable |
| `out/face-lod0-ab-20261021/` | 1,923 | Many capture runs, plus source/configuration/provenance |
| `out/face-stage-20261020/` | 1,443 | Captures, snapshots, pixel history, diagnostic logs |
| `out/face-shoulder-eye-audit-20261023/` | 1,025 | Numerous diagnostic frame/session files |
| `out/fps-next-20261027/` | 283 | Active FPS work, backups, reports and rollback libraries; preserve now |
| Sibling `.gpu-bridge/jobs/` | 6,565 | Per-job captures/logs/results; separate future scope |
| Sibling `.gpu-bridge/route-runs/` | 1,348 | Route-level records referencing jobs; separate future scope |

The sibling path is
`../cosmicR-gpu-runner/.gpu-bridge/`. It was inspected
read-only to explain related growth. No sibling cleanup is implied by this
project cleanup spec.

## What is growing

A regular-file extension scan of `out/` and `external/rexglue-sdk/out/`
found the following **logical file lengths**, excluding symlink targets.
These figures use a different accounting basis from the block table above.

| Type | Files | Logical GiB | Interpretation |
| --- | ---: | ---: | --- |
| `.ppm` | 872 | 8.749 | Largest category; raw captured images |
| `.log` | 2,478 | 3.489 | Includes 2.971 GiB in the active build's logs alone |
| `.bin` | 2,018 | 2.386 | Snapshots and diagnostic binary evidence; not automatically disposable |
| `.pch` | 63 | 1.710 | Compiled headers, usually regenerable inside verified build directories |
| `.o` | 5,623 | 1.463 | Object files, usually regenerable inside verified build directories |
| `.a` | 137 | 0.759 | Build libraries |
| `.dylib` | 123 | 0.700 | Runtime/plugin copies and rollback artifacts; retain selected complete sets |

Large concrete examples:

- `build/logs/memseed3.log` under the app project is 290,661,329 bytes.
  Numerous rotated `cosmic_destruct_*.log` files are about 5 MiB each.
- `out/face-stage-20261020/tf14-fp32-probe/status.log` accounts for about
  210 MiB in the rounded directory inventory.
- Several `face-stage-20261023-*` experiment folders are about 205 MiB each,
  about 200 MiB of which is captures. Distinct experiments are not duplicates
  merely because their sizes match.
- `face-lod0-ab-20261021` contains many 179–200 MiB capture subfolders,
  including runs named `fail` and `void`. Those names do not establish that
  their evidence is dispensable.

Three streaming gzip-level-6 trials compressed data in memory only:

| Sample | Raw bytes | Compressed bytes | Reduction |
| --- | ---: | ---: | ---: |
| `out/face-uv-diffuse-20261021/decoded-face-uv-diffuse.ppm` | 91,215 | 71,700 | 21.4% |
| `out/face-stage-20261023-multislot/captures/frame_8690.ppm` | 11,059,217 | 9,168,172 | 17.1% |
| `out/face-3x-terms-20261020/captures/frame8680.ppm` | 24,883,217 | 15,084,813 | 39.4% |

These are three samples, not an aggregate compression forecast. If the full
8.749 GiB PPM population happened to compress within those latter rates, the
reduction would be roughly 1.5–3.4 GiB, before archive overhead and retention
exclusions. Measure the selected corpus before promising savings. Exact
duplicate content has not been established by this audit.

## Protected paths and dependencies

Preserve the existing boundaries in [AGENTS.md](../AGENTS.md) and the
[folder map](../docs/cosmicr-folder-map.md):

- `game/`, all user-owned assets/XEX inputs, `private/cleanup-20261023/`,
  `private/legacy-reference/`, provenance manifests and original histories.
  The previous cleanup authorization does not authorize new archive changes.
- All source and Git data, including dirty/untracked SDK edits, patches,
  generated PPC evidence, manifests, scripts, tests and supporting docs.
- The custom app project **inside ignored `out/cosmic-compat-probe/`**:
  `src/`, `tools/`, CMake files, TOML manifests, notes and generated code.
  Never delete `out/` wholesale or infer disposability from `.gitignore`.
- Active experiment workspaces, `.before` source backups, accepted and
  rejected comparison evidence still needed for unresolved bugs, and at
  least one coherent signed known-good executable/runtime/plugin set.

The bridge configuration currently points to its `native-probe`, whose
`build` symlink resolves to
`./out/cosmic-compat-probe/build`.
That active build is not a cleanup candidate. Its old closed logs can be
considered separately. Do not follow the runner symlink and count/delete the
same build twice.

The inspected SDK build cache uses Ninja Multi-Config; the app and test
builds use Unix Makefiles. SDK products under `out/mac-arm64/` can be outputs
of `out/build/mac-arm64/`, not independent redundant installations. Inspect
actual target output paths before removing a configuration or build tree.

## Proposed execution sequence, when cleanup is requested

### 1. Prepare an exact allowlist before deleting anything

Refresh usage, worker/process state, bridge status and loaded/configured
paths. A live bridge service alone does not prove either idle or busy.
Enumerate open writers/readers for selected candidates, queued jobs, and
builds. Coordinate with the active worker rather than stopping its jobs.

Create a small local cleanup manifest containing each exact candidate path,
file type, logical/allocated size, mtime, hash where evidence matters,
retention reason, references, intended action, and reconstruction/archive
location. Hash or snapshot selected closed files and recheck that size/mtime
have not changed before acting. Reject symlinks or paths resolving outside
the reviewed roots. Never use a broad `out/*`, age filter, or `fail`/`void`
glob as the deletion allowlist.

Preserve the small source/configuration subset of each candidate experiment
even when retiring its bulk captures. Ignored source needs an independent
recoverable copy; a clean Git status is insufficient.

### 2. First target: closed historical logs

Review `out/cosmic-compat-probe/build/logs/` first. Retain current and recent
active-run logs, logs cited by unresolved issues/specs, first-failure evidence,
and logs needed to explain accepted/rejected comparisons. Losslessly archive
the remaining closed logs with path/hash mappings, or explicitly select
truly disposable logs for deletion. Do not truncate a file an app may still
hold open. Merely unlinking an open log may not free its space yet.

**Budget:** about 3 GiB exists in this directory; actual savings are less than
that after retained material and compressed copies. No exact reclaim amount
is approved or guaranteed by this spec.

### 3. Review inactive alternate builds

Check `build-lto/` (725 MiB) and `build-tf14probe/` (55 MiB). Confirm no worker,
script, rollback workflow, or runtime uses them. Preserve cache/preset/command
metadata, custom files, patches and any unique reference binary before
selecting regenerable products for removal.

**Upper bound:** roughly 780 MiB from those two complete directories if both
are wholly regenerable and unused. Their names and dates alone do not prove
that. Keep the active app build and test build initially.

Next review SDK Debug/RelWithDebInfo products and their intermediates only
if more space is needed. The SDK output pool totals about 3 GiB, but no
specific removable fraction was established. Do not remove Release staging
artifacts or the current hardening test executable while they are in use.

### 4. Compact older experiment evidence

Start with the three largest face experiment folders listed above. Map the
files cited by reports and keep the evidence for unresolved rendering
mechanisms; do not choose retention based on a model deciding the face is
fixed. Consider all remaining face folders afterward.

For selected immutable data:

1. Hash candidate files and identify exact duplicates by size then content
   hash; verify byte identity before discarding any copy. Preserve every
   original path's provenance in a manifest with its canonical storage key.
2. Prefer a separate archive of immutable evidence over hardlinking live
   experiment paths. Shared writable inodes can corrupt both apparent copies.
3. Compress losslessly, retaining exact original PPM bytes or a documented
   reversible container. Do not replace originals with JPEGs, crops, resized
   images or lossy screenshots. Companion `.bin`/shader/config data may be
   necessary to reproduce mechanism evidence.
4. Read back/decompress each archived entry and verify its hash, file count,
   path mapping and permissions before selecting its source copy for deletion.
   Keep a tested restore command and update evidence links or add an archive
   lookup index so reports remain usable.

With only 19 GiB currently available, work in bounded batches sized to fit
the archive plus temporary verification data. A rename/quarantine elsewhere
on the same volume saves no space. An archive remaining beside unremoved
originals initially increases usage. External storage can provide actual
offloading only after a verified copy and an authorized source removal.

### 5. Optional separate runner cleanup

The sibling runner's 7.7 GiB is significant but is outside this folder's
cleanup scope. If separately requested, build a retained-job set from active
and queued runs, route references, reports, accepted/rejected comparisons,
and unresolved bugs. Preserve job/route IDs, configs, receipts, timing CSVs,
required captures, replay input and artifact hashes. Check route → job links
before considering old per-job logs/captures. Do not prune by age alone,
restart the bridge, or delete its database/configuration/service state.

## Acceptance and prevention

Before execution, present the concrete allowlist and estimated savings for
the requested batch. This audit/spec request does not itself authorize
destructive cleanup. Any required sandbox approval for future filesystem
actions remains separate from reviewing this plan.

After an executed batch, verify kept assets/source/archives are unchanged,
retained evidence can be restored, and bridge/build paths still resolve.
Compare both `dust` folder usage and `df -h .`; record actual reclaimed
space and residual open files/snapshots rather than promising immediate
physical reclamation. Run an affected build or bounded existing hidden smoke
path only if executable/runtime dependencies changed, at an idle authorized
boundary. Log-only cleanup does not justify rerunning a long GPU benchmark.

For later tooling changes, use unique experiment IDs, cap/rotate verbose
logs with a retention policy, compress closed captures, and retain curated
evidence sets rather than copying every job's bulk files into multiple
directories. Warn before capture-heavy runs when their estimated peak storage
exceeds the current free-space budget. Keep important custom app source
independently preserved before any future build-layout reorganization.

## Reproduce the read-only inventory

Run from the project root; do not add `-L` (symlink traversal):

```sh
dust -P -c -b -o m -d 1 -n 15 .
dust -P -c -b -d 3 -n 35 out/cosmic-compat-probe
dust -P -c -b -d 3 -n 25 external/rexglue-sdk/out out/cosmic-sdk-tests
dust -P -c -b -d 2 -n 20 out/fps-next-20261027
dust -P -c -b -o m -d 1 -n 8 ../cosmicR-gpu-runner/.gpu-bridge
df -h .
```

No destructive command is embedded in this spec. Exact candidates and
reclaimable savings remain to be established at execution time.
