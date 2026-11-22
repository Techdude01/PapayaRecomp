# ReXGlue SDK pin

## Current local pin — ReXGlue v0.11.0

The parent repository pins `external/rexglue-sdk` to ReXGlue **`v0.11.0`** on branch **`v0.11.0-cosmicr`**, commit **`bc8bba88`** (`bc8bba885efc593d46057f7ca91822398157afe0`, `Port cosmicR runtime integration to ReXGlue v0.11.0`).

| Field | Value |
| --- | --- |
| SDK version | `v0.11.0` |
| Branch | `v0.11.0-cosmicr` |
| Commit | `bc8bba885efc593d46057f7ca91822398157afe0` (`bc8bba88`) |
| Commit subject | *Port cosmicR runtime integration to ReXGlue v0.11.0* |

> **Before publishing cosmicR publicly:** Ensure `v0.11.0-cosmicr` (`bc8bba88`) is pushed to the public ReXGlue fork referenced in `.gitmodules` so `git clone --recurse-submodules` works cleanly for external users.

## Previous local pin — 2026-11-20

The parent repository pins `external/rexglue-sdk` to **`f11e96d2d81ceb347fda3290e2c731af485f84a3`** (`Add GetGammaRamp, input trace finalization, bulk constant writes, and diagnostics`), with a clean submodule working tree.

Changes on top of `a716bdc`:
- `GetGammaRamp()` + atomic `gamma_ramp_version_` in `CommandProcessor` / `GraphicsSystem` (used by Native Metal direct presentation)
- Bulk shader-constant register copy in `ExecutePacketType0`
- Clean `END` finalization and parent-directory creation in `InputTrace`
- Optional face-LOD probe in `SpirvShaderTranslator` and `menu.ds` readability patch in `xboxkrnl_io.cpp`

> **Before publishing cosmicR publicly:** `f11e96d` (and its ancestor commits back to `28ca7d9`) live on a local branch not yet pushed to `origin`. Push this branch to your public ReXGlue fork and update `.gitmodules` to point at that fork URL so `git clone --recurse-submodules` works cleanly for external users.

## Previous local pin — 2026-11-12

The parent records `a716bdca44ef8210d930bc8f091fef2229ef9f00`. This adds the
existing default-off register-diagnostic helper on top of the UI checkpoint
below. The focused known/unknown-register and live-log-level test passed.
`gpu_lazy_register_debug` remains false; this is not acceptance of the rejected
performance experiment. The bulk shader-constant write path, gamma access,
input recording and game-specific menu file-read edits remain uncommitted.
All SDK commits recorded here are local and were not pushed.

## Current local UI checkpoint — 2026-11-12

The earlier UI-only checkpoint records SDK commit
`61959360f67567d3562d183e2afdb53e69d39638`, on top of previously pinned
`f7fb39e7482c2f38fbd5ea962356947e7e743d21`. Two focused local commits record
the existing UI implementation: `c309c21` adds logical window resizing for the
launcher; `6195936` records offscreen diagnostic-window positioning. No source
behavior was changed while creating these commits.

The complete two-commit source delta is retained in
`patches/rexglue-launcher-and-offscreen-window-20261112.patch`, relative to
`f7fb39e`. It supersedes the earlier resize-only patch for this UI checkpoint;
do not apply both patches. The new commits are local and were not pushed.

Other SDK working-tree edits remain excluded from this pin: input recording,
bulk register writes, gamma access/versioning, lazy register-debug metadata,
and the game-specific menu file-read patch. This checkpoint does not claim
that those edits or all local renderer dependencies are reproducible from the
pin. Headless launcher and HUD contracts pass against the unchanged working
implementation. The records below describe earlier stages and historical pins.

Local bounded-capture delta (2026-11-11):
`patches/nativex-startup-pink-400-diagnostics-20261111.patch` extends opt-in
NativeX capture to 400 frames, preserves operation/texture identity, and rejects
incomplete persistence before completion. It is incremental against saved
pre-capture working-tree files, not a clean upstream checkout; earlier tiled-clear
and actual-draw fixes remain intact. SHA-256:
`f7b4eef02ec9737e5cf05bafc1e23537b690f6cfb2c7069d5b40ca578c02f310`.
NativeX base commit is `978391770e0e5664a7bc87e61d91ba4025a38b1a`.
The existing SDK off-screen path was retained; no new never-shown SDK mode remains.
Build, bounded capture, count/persistence tests and 32 offline tooling tests passed.
See `pink-400-hidden-capture-findings.md`; root runner/profile/tests and pixel-analysis
CMake target are separate changes. This is diagnostic evidence, not a rendering fix.

Local launcher delta (2026-11-11):
`patches/rexglue-launcher-window-size-20261111.patch` records the UI-thread
`Window::SetLogicalSize` interface and SDL implementation used before NativeX
initialization. It was made against the current checkout at
`f7fb39e7482c2f38fbd5ea962356947e7e743d21`, preserving other working-tree changes.
The SDK's BSD notices remain in place. Full build and offline launcher tests
passed; actual macOS resize behavior still requires interactive verification.
The pin table below is historical and is not updated by this local delta.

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

### Local register diagnostic candidate — 2026-11-11

`patches/rexglue-lazy-register-debug-20261111.patch` records an opt-in
`gpu_lazy_register_debug` candidate (default false). It gates register metadata
lookup on the GPU logger's current debug level; volatile register writes and
scratch/COHER/gamma side effects remain in the existing command processor path.
Unknown-register diagnostics remain active when debug logging is enabled,
including runtime log-level changes. The standalone `register_debug_test`
exercises the actual diagnostic helper with known/unknown registers and live
logger levels. This adds no external dependency and retains SDK BSD licensing.

Patch SHA-256: `0cee353f2c0c1eb3b07ad4e54cba52a981dda09453629cc25f5d733a9bcd03f0`.
The SDK revision is unchanged. Candidate-only build/run identity and results are
retained under `out/register-debug-gate-20261111/`; comparison uses the saved A
per the user's November 11 instruction, not a new control run.
The [candidate-only test](amazon-register-debug-20261111.md) showed no accepted
gain (12.5286 → 12.8206 ms mean); the flag remains off by default.

Do not patch the SDK by hand-editing files under `external/` without recording
the change. Capture it as a patch under `patches/` with a one-line rationale,
or commit it on the pinned branch.
