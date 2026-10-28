# GPU optimization integration specification

Prepared by Sol 6.1 on 2026-10-17. Specification only: no source changes,
builds, gameplay runs, merges, or cherry-picks were performed for this review.

## Outcome and source of the work

Use `/Users/<user>/Projects/rexglue-120fps`, branch
`perf/120fps-roadmap`, as the intended optimization source. This is the most
likely sibling project matching the request. It is an SDK worktree sharing
Git history with `cosmicR/external/rexglue-sdk`, rather than a separately
versioned game or a replacement runtime. Its `origin` is
`https://github.com/rexglue/rexglue-sdk.git`.

**All currently committed fork changes are already in the main SDK.** Both
worktrees resolve to `6fa8da428ae446bfec018bdf2a664eb9d99fae7e` as of this
inspection. The next task is to verify which binaries the bridge actually
loads, measure the current implementation, and admit individual validated
fork changes. A blanket merge or replay of the optimization commits would
duplicate work and could reintroduce reverted changes.

Success means faster authentic Catacombs gameplay with unchanged required
rendering, controller input, progression, and stability. There is no verified
120 FPS result associated with the worktree name.

## Commit and file map

All paths below are relative to an SDK checkout. These commits are already
ancestors of both current SDK heads; do not cherry-pick them again.

| Change | Commit(s) | Principal files | Integration decision |
| --- | --- | --- | --- |
| Presenter pipeline-format cache repair | `ab2deaa` | `src/ui/vulkan/vulkan_presenter.cpp` | Preserve. Successful creation records the format; mismatch still invalidates. Historical A/B found no steady gameplay FPS gain. |
| Alpha-to-coverage and unsigned texture specialization; persisted cache version | `934ec27`, `2f5d484`, `0de4292` | `include/rex/graphics/pipeline/shader/spirv_translator.h`, `include/rex/graphics/vulkan/pipeline_cache.h`, `src/graphics/pipeline/shader/spirv_translator_fetch.cpp`, `src/graphics/vulkan/pipeline_cache.cpp` | Preserve pending new correctness evidence. Unsigned specialization has the clearest recorded modest gain. |
| Early alpha discard and opacity-based early-depth selection | `6385710`, `4a993fc`, `a85b2c3` | `src/graphics/pipeline/shader/{translator,spirv_translator_rb}.cpp`, `src/graphics/pipeline/texture/cache.cpp`, `src/graphics/vulkan/pipeline_cache.cpp` | Requires careful visual/semantic review. Fork dirty changes disable parts of this work; do not assume it is validated. |
| Stencil load/store and resolve barrier changes | `d777dc3`, `50be4bf` | `src/graphics/vulkan/{command_processor,render_target_cache}.cpp` | Already present. Establish correctness and individual benefit before crediting an FPS gain. |
| Texture/sampler descriptor and index-binding caches | `f27e08f`, `2dc501d` | `include/rex/graphics/vulkan/command_processor.h`, `src/graphics/vulkan/command_processor.cpp` | Already present. Measure; historical descriptor-cache experiment did not establish a benefit. |
| Restore explicit gradients after implicit-LOD experiment | `3790788`, corrective `fc87d7c` | `src/graphics/pipeline/shader/spirv_translator_fetch.cpp` | Preserve the correction; commit message records font corruption as the reason for reverting the heuristic. |
| Dynamic vertex synchronization and alias write-watch fixes | `bb45fde`, `ad5caac`, `18e69bf` | `src/graphics/vulkan/command_processor.cpp`, `src/system/xmemory.cpp`, `src/graphics/primitive_processor.cpp` | Compatibility safeguards. Never remove required uploads/write watches for a benchmark. |
| Transient attachments, dynamic uniform buffers, residency caching | `ee454f1`, `7127109`, `dd1adb2`; reverted by `ee0cd01`, `fe51520`, `30b4112`; reintroduced in the current dirty tree on 2026-10-18 | Vulkan render-target, command-processor, shared-memory paths | Isolated build and hidden runtime checks passed at frame 120 and authentic frame 8680/1440p with no gross scene regression. Keep the current restoration for further matched correctness/performance validation; the frame comparison was not pixel-identical. |
| CPU draw profiling; attempted upscaler default | `79d86be`; bilinear restored by `6fa8da4` | `src/graphics/vulkan/command_processor.cpp`, `src/ui/presenter.cpp` | Use profiling carefully; preserve current bilinear default. Presentation scaling is distinct from rendering the guest at higher resolution. |

The fork currently has **nine modified files**, mixing separate experiments:

- A new dynamic-uniform ring implementation in command-processor header/source.
- An early return disabling hoisted alpha kills in `spirv_translator_rb.cpp`.
- Removal of opacity bypass logic from texture cache and pipeline cache.
- Removal of unsigned-fetch specialization from translator and pipeline cache.
- Shader disassembly logging and pipeline-layout version `0x20261018`.

Those changes have no new measured validation established by this review.
Treat them as independent candidates, not a ready-to-import patch. In
particular, removing unsigned specialization removes the previously measured
optimization and must have separate correctness evidence. Disassembly probes
belong outside a production performance patch.

Main has a different uncommitted decal diagnostic in
`src/graphics/vulkan/command_processor.cpp`; preserve it. Parent `cosmicR`
has an unborn branch with staged `.gitmodules`/gitlink and untracked project
documentation. Do not assume a parent `HEAD` exists or commit its entire tree.

## What the existing measurements establish

`SESSION_CHECKPOINT.md`, entries for 2026-10-14 18:23 and following, records:

| Historical matched Catacombs interval | Control | Unsigned specialization |
| --- | --- | --- |
| 720p, guest frames 8000 to 8400 | 29.22 guest swaps/s; GPU mean 33.946 ms | 30.50 guest swaps/s; GPU mean 32.483 ms |
| 1440p, same interval | 11.76 guest swaps/s; GPU mean approximately 84.27 ms | Two runs approximately 12.47 guest swaps/s; GPU mean approximately 79.47 ms |

These were counter-enabled profile-build results: approximately 4.4% higher
guest throughput at 720p and 6% at 1440p. They are historical evidence for
`2f5d484`, not measurements of today's `6fa8da4` build or guarantees of new
gains. Guest swap rate, GPU frame duration, and host presentation rate must be
reported separately. The presenter cache repair removes substantial wasted
pipeline creation but did not increase measured steady-state gameplay rate.

Historical dominant cost was GPU raster work in Catacombs pass 211/212, with
hundreds of draws, not sustained pipeline compilation. The Argon handoff in
`/private/tmp/cosmicR-fps-argon-handoff.md` also contains predicted gains and
architectural claims; those are hypotheses, not acceptance evidence.

Historical job artifacts may have been removed or changed. For example,
`c7bc938a27cc479584753114a082fd08` currently lacks its request/PPM and its
result reports `invalid_request`; this inspection could not independently
revalidate the old image. Preserve new results in durable benchmark storage.

## Simple implementation sequence for later

1. **Record the exact starting state.** Read current checkpoint and both
   statuses; save SDK revisions, branch names, staged and unstaged patches,
   untracked-file manifest, build flags, executable/plugin hashes and bridge
   configuration. Do not reset, clean, stash someone else's work, switch the
   active SDK branch, or copy the fork over main.

2. **Verify the deployed build first.** Inspect the bridge's installed
   configuration and `.gpu-bridge/native-probe/build` target. The documented
   target is `cosmicR/out/cosmic-compat-probe/build`. Build from the intended
   SDK tree, stage its matching runtime and `librexgpu-xenos.dylib` beside the
   executable, and record hashes/signatures. Previous measurements were
   invalidated by a freshly built plugin differing from the staged plugin.
   Do not call a source commit an installed improvement until loaded artifacts
   match. Keep a complete known-good signed artifact set for rollback.

3. **Measure current main before importing anything.** Use the hidden,
   muted bridge and identical normal startup input. Capture authentic frame
   8400 and measure guest frames 8000–8400 at scales 1 and 2. Inspect the
   actual image to confirm equivalent Catacombs scenes before comparing rates.
   Use at least three runs per variant/resolution, interleaving control and
   candidate to reduce cache/thermal order bias. Keep the same profile storage,
   shader-cache policy, build configuration and diagnostics settings.

4. **Choose one bounded candidate.** If all committed work is already loaded,
   there is nothing to cherry-pick today. First separate fork dirty correctness
   repairs from the dynamic-uniform experiment and shader probes. Establish
   whether the reported alpha/face issue actually reproduces before porting a
   repair. For the uniform-ring candidate, require alignment, maximum range,
   allocation overflow, noncoherent flush, GPU retirement and frame-partition
   lifetime correctness; never recycle in-flight uniform data. Do not accept
   a fast run with altered shader/alpha/depth output.

5. **Port in a new isolated SDK worktree.** Start from the recorded main SDK
   revision and apply only the selected reviewed hunks. Commit one coherent
   candidate there, including its focused regression tests. When a new source
   commit is genuinely absent, inspect `git show` and use
   `git merge-base --is-ancestor <commit> <target>` before cherry-picking.
   Abort on unrelated conflicts and port the reviewed hunks manually; preserve
   both dirty trees. No whole-branch merge. For shader or pipeline layout
   changes, update the effective persisted-cache version, not only a smaller
   subordinate version; validate both cold- and warm-cache restarts.

6. **Build, test and benchmark the candidate.** Use existing CMake targets
   and SDK tests; enumerate registered tests before choosing relevant ones.
   The game probe has historically registered zero CTest cases, so a green
   empty CTest run is insufficient. Build the actual plugin/runtime/app,
   verify staging and signatures, then repeat step 3 with the same settings.
   Keep timing passes separate from heavy provenance capture if the capture
   changes draw/encoding cost. Run a matching capture pass for correctness.

7. **Promote only proven work.** Retain a candidate only when repeated gains
   exceed the observed control variation, frame-time tails do not regress
   materially, and required graphics/gameplay remain correct. Commit its
   measured report, exact commands, artifact hashes and limitations. Apply the
   focused commit to main only after preserving/resolving its dirty changes;
   inspect parent gitlink staging explicitly rather than running `git add .`.
   Restore the bridge to the signed main artifacts afterward and verify idle,
   cleanup and absence of visible windows.

## Existing commands and profiling constraints

Build the current application through its existing generated CMake project:

```sh
cmake --build ./out/cosmic-compat-probe/build \
  --target cosmic_destruct --parallel 8
ctest --test-dir ./out/cosmic-sdk-tests --show-only
```

Do not change the main build's profiling flags permanently. An isolated
profiling configuration must use identical compiler optimization for control
and candidate. Current SDK CMake compiles counter/Tracy definitions out in
`Release` even when their options are ON: verify actual compile definitions
before claiming counters are active. `gpu_profile_cpu` supplies draw-recording
breakdowns; those sums are not whole-frame or GPU timings. The bridge has no
documented frame-time CSV or arbitrary profiler flag; do not invent one or
assume client `EXTRA_ARGS` crosses its persistent worker boundary. Reuse the
existing profiling harness/configuration when actual swap/GPU timing is needed.

Existing supported bridge launch for a reproducible startup capture:

```sh
cd ../cosmicR-gpu-runner
./tools/gpu-bridge status
./tools/gpu-bridge run --duration 360 --capture-frame 8400 \
  --resolution-scale 1 --quiet --capture-ppm --startup-input \
  --startup-input-sequence 'start@1600:2,a@1850:2,a@4400:2,a@7600:2,a@8200:2'
./tools/gpu-bridge result <returned-job-id>
```

Repeat with `--resolution-scale 2` for 1440p. This is a future experiment
template using supported flags, not a new runtime validation from this spec.
Confirm it still reaches the target scene on the current build. Input triggers
are XInput poll counts, not GPU frame numbers. Scale 1 yields a 1280×720 guest
image even when the Retina host swapchain is 2560×1440. Audio remains muted
without `--audio`; `--quiet` must stay hidden and preserve foreground focus.

## Required proof, acceptance and rollback

For every retained patch, store the control/candidate revisions and dirty-patch
hashes, binary/runtime/plugin hashes, compiler flags, resolution, startup
sequence, bridge job IDs, warm/cold-cache state, timing window, actual swap
rate and frame-time median/p95, GPU timing availability, and authentic PPMs.
Record unavailable measurements explicitly. Separate pipeline creation counts
and fence waits from useful frame work; waiting less alone is not a speedup.

Inspect menu/legal text, Ben's face and silhouette, transparent/cutout edges,
HUD, shadows/lighting, particles, combat and a transition. Compare the same
scene/camera; PPMs prove guest output, not the macOS visible presentation.
Hidden optimization runs must preserve the existing presentation fix, physical
controller path and input-release behavior. Never skip draws, change guest
timing, force 1× MSAA, bypass alpha/depth tests, weaken memory coherence or
remove required synchronization to qualify an optimization. Upscaled output
must be labeled separately from native guest 1440p rendering.

The release gate is a successful affected build and focused tests, repeated
comparable gameplay improvement beyond noise, no demonstrated visual/gameplay
regression, valid cold/warm shader caches, and verified bounded cleanup with
zero disruptive windows. A performance-neutral correctness fix may be kept
as such but must not be reported as an FPS gain. No 4K/60 or 1440p/60 claim is
supported by the historical measurements.

Rollback means switching the bridge back to the recorded complete known-good
signed build and compatible caches/config, then verifying cleanup and a normal
capture. Keep rejected source work in its isolated branch; do not reset main
or delete user changes. If a bad patch was already integrated, use a focused
reviewed revert only after accounting for dependent changes and the dirty tree.

## Inspected evidence

- Main `AGENTS.md`, current `SESSION_CHECKPOINT.md` entries, parent/SDK status.
- Both SDK worktree revisions, Git worktree list, fork history through
  `6fa8da4`, relevant commit file maps and all nine fork dirty-file categories.
- Main presenter format-cache path, pipeline/texture/shader paths,
  `VulkanCommandProcessor::IssueDraw`, `UpdateBindings` and CPU profile output.
- Main probe `CMakeLists.txt`, generated `rexglue.cmake`, current app/SDK test
  `CMakeCache.txt`, SDK profiling options in `CMakeLists.txt`.
- Runner `GPU_BRIDGE.md`, `tools/gpu-run`, `tools/gpu-bridge`, and historical
  job `c7bc938a27cc479584753114a082fd08`'s currently available result.
- Historical `/private/tmp/cosmicR-fps-argon-handoff.md`; its proposals are not
  treated as measured gains or proof of correctness.

No files in the old `../cosmic` project were modified.
