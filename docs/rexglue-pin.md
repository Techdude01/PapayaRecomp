# ReXGlue SDK pin

The submodule `external/rexglue-sdk` is **not** upstream `main`. It points at a
development branch carrying the rendering and performance work this port
depends on. Treat the recorded commit as the pin, not the branch name.

| Field | Value |
| --- | --- |
| Remote | <https://github.com/rexglue/rexglue-sdk.git> |
| Branch | `investigate/ben-head-defect` |
| Commit | `28ca7d90ecff4074478fbe784d35a6ac63bdb50f` |
| Commit subject | *Default macOS to KosmicKrisp with bounded MoltenVK recovery* |
| Reported SDK version | `0.10.0` |
| Position vs `origin/main` | 42 commits ahead, 0 behind |
| Local uncommitted edits at time of recording | 60 (39 modified, 21 untracked) |

## Why this branch and not `main`

The 42 commits ahead of upstream include the pieces without which this port
does not run acceptably:

- KosmicKrisp as the default macOS driver, with bounded MoltenVK recovery
- TBDR attachment pruning, transfer-scope reuse, upload hoisting
- Dynamic uniform buffers and the epoch-coherent residency fast path
- FSR / presentation upscaler work and presenter fixes
- Vulkan pipeline-cache and swapchain-pipeline fixes
- GPU scope-profiling infrastructure

`main` lacks all of it. Dropping back to `main` is not a supported rebuild.

## Uncommitted local edits

At the time of recording, the working tree has 39 modified files and 21
untracked ones on top of the commit above, concentrated in
`src/graphics/vulkan/` (command processor, texture cache, render target cache),
plus `src/system/xthread.cpp`, `src/kernel/xam/*`, and
`src/ui/vulkan/vulkan_presenter.cpp`.

Only two of these are captured as patches in `patches/`:

- `patches/rexglue-thread-start-name-lock.patch`
- `patches/rexglue-xam-save-invoke-logging.patch`

**Consequence:** the remaining ~58 edits exist only in the author's working
copy. See "Reproducibility gap" below.

### Local edit: no hardcoded KosmicKrisp ICD path

`28ca7d9` defaults the `vulkan_kosmickrisp_icd` cvar to an absolute path under
the author's home directory, and a bare run on any other machine therefore
resolves to a missing manifest. The working copy changes that default to empty
and, when it is empty, looks for `kosmickrisp_icd.json` then
`vulkan/kosmickrisp_icd.json` beside the executable. An explicit
`--vulkan_kosmickrisp_icd=<path>` or `cosmic_destruct.toml` entry still wins.

This edit is not in `28ca7d9`, so a machine that has only the pinned commit
falls back to MoltenVK unless a launcher passes the path. `tools/launch-app`
does; `tools/package-app` writes the manifest to
`out/build/<preset>/vulkan/kosmickrisp_icd.json` and copies it into the bundle
at `Contents/MacOS/kosmickrisp_icd.json`.

## Reproducibility gap — must be closed before a source release

1. `28ca7d9` is not reachable from `origin/main`. A fresh `git submodule
   update --init` will fail to check it out unless the branch is published to a
   remote (upstream fork or project-owned fork). This is an owner action.
2. The uncommitted edits are not captured anywhere complete. A build from the
   published branch will differ from the reference build.

Until both are resolved, `docs/BUILDING.md` describes a build that works on
the author's machine but is not reproducible elsewhere. Do not claim otherwise
in release notes.

To inspect the current diff:

```sh
git -C external/rexglue-sdk diff --stat
git -C external/rexglue-sdk status --short
```

## Upgrading

Do not rebase or merge the submodule casually. Recompiled guest behaviour,
shader translation and GPU synchronization are all sensitive to SDK changes.
Any move requires:

1. A matched before/after run in the same scene, at the same resolution/refresh
   rate, with identical input.
2. Evidence that guest progression is unchanged (not merely that it builds).
3. A note recording the old and new commits and what was re-verified.

## Rule

Do not patch the SDK by hand-editing files under `external/` without recording
the change. Capture it as a patch under `patches/` with a one-line rationale,
or commit it on the pinned branch.
