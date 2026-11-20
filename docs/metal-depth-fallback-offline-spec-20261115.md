# Gemini implementation spec: tiled implicit resolves (offline only)

## Assignment and required output

Implement and validate the remaining tiled depth-resolve fallback fix in the
existing cosmicR checkout. This is an implementation assignment, superseding the
earlier recommendations-only request. Read AGENTS.md and preserve unrelated work.
Do not reset, clean, commit, change dependencies, or edit guest logic.

Return one UTF-8 file named **gemini-depth-fallback-offline-results.txt** containing:

1. Changes and evidence supporting the source-rectangle contract.
2. Exact commands, exit statuses, test results, and artifact paths.
3. A unified diff for this assignment only, including test changes.
4. Remaining uncertainties and whether the offline gate passed.

If working without repository execution, return a complete proposed diff in that
same TXT, explicitly label every unexecuted check NOT RUN, and do not claim the
gate passed. Never claim a downloadable file exists without creating it.

**Stop after offline validation. Do not launch the game, replay, run-game run,
launch-app, smoke-run, or any live performance experiment.** Offline Metal test
binaries may use the GPU. A later game run is a separate task.

## Problem and evidence

Accepted rendering and baseline:
`out/runs/20261115T163645Z-metal-resolve-verification-741071`.
The user accepted its visual appearance. Final 100 frames: 27.196 ms interval,
~36.77 guest FPS, 287.28 draws/frame; Draw 19.466 ms inclusive; Clear 2.192 ms;
Resolve 2.755 ms. GPU execution 10.322 ms overlaps CPU; CPU completion waits
10.188 ms are already included in enclosing scopes.

Depth fetch 0x0e8e8000: format 22/D24S8, tiled, endian 2, pitch 1280,
logical extent 1280x720. The producer has a captured 1280x384, 2x-MSAA
surface, but its actual Metal attachment and active tiling extent are 1280x720.
There is no explicit source rectangle or destination point. Current resolve
copies only 384 rows and accurately reports incomplete coverage. The ensuing
full-height fetch causes one CPU fallback synchronization/frame, 3,686,400
decoded/uploaded bytes/frame, ~3.831 ms decode and ~0.510 ms upload.

The source discrepancy is present in current code:

- GuestExecutor::Impl::ResolveDepth expands `full` for source lookup, then
  initializes its implicit rectangle from unexpanded `s.width/s.height`.
- ResolveColor also initializes its implicit rectangle from captured dimensions.
- NativeX ExecuteResolve first applies `Tiled(c.surfaces[0])`, then initializes
  its default rectangle from the expanded surface. Explicit rectangles override.
- NativeX also clips to source/destination extents. Do not silently adopt or
  change clipping policy in this assignment: preserve Metal's bounds rejection.

Check current files rather than trusting old line numbers or Gemini's numerical
confidence. NativeX establishes the existing host executor convention; do not
present it as independent proof of every Xbox hardware semantic.

## D01: smallest executor fix

Inspect the pinned NativeX implementation and SDK helpers before editing.
Keep captured commands authentic; do not modify CaptureResolve.

In src/native_metal_guest.mm:

- ResolveDepth: initialize the implicit source rectangle from the same expanded
  `full` dimensions used to find the source. During tiling this is the union
  image extent; outside tiling it remains the original captured extent.
- ResolveColor: use the equivalent expanded GuestSurface dimensions used by
  Existing/Target. Prefer an explicit shared dimension calculation when needed;
  do not accidentally use unrelated allocation padding as logical image size.
- Keep explicit source rectangles, destination points, source/destination bounds
  checks, sample selection and rejection of unsupported combinations unchanged.
- Populate coverage only for pixels actually copied. Do not weaken
  HasCompleteCoverage or manufacture missing bottom-row contents.

Do not hardcode 384, 720, or the resource address as a rendering rule. Existing
address-filtered diagnostics may remain. Retain existing GPU quantization,
stencil scatter, endian conversion, tiled addressing, write watches, pending
writer tracking, resource lifetime, and clear behavior.

## D02: diagnostic/slow path rectangle parity

ReadDepthSample currently reads a width/height rectangle at origin zero, and
ResolveDepth passes captured dimensions even when its effective rectangle differs.

Extend ReadDepthSample in src/native_metal_depth_resolve.h/.mm with optional
source x/y parameters defaulting to zero. Pass effective w/h/x/y from
ResolveDepth. Keep existing callers source-compatible.

The compute kernel must offset both depth and stencil texture reads while
packing output densely as width*height words. Validate nonempty extent and
source offsets with overflow-safe bounds checks. Apply offsets to both 1x and
MSAA reads; preserve selected sample and exact UNORM24 conversion. Ensure
writeback indexing and RetainResolvedDepth receive exactly w*h words.

No unrelated readback pooling, shader cache, map, encoder-state, write-watch
syscall, or clear-pass optimization belongs in this change.

## D03: focused regression tests

Extend existing CMake-wired resolve/depth/guest/write-watch tests. Use real
GuestExecutor commands for the consumer invariant rather than testing only a
new dimension helper. Reuse existing fixtures and SDK seams.

Required checks:

1. Reproduce tiled implicit depth resolve: captured 1280x384, active image
   1280x720, 2x MSAA, sample 1, destination 1280x720. Before the fix the new
   assertion must fail for incomplete coverage or missing lower rows. Afterward
   GPU producer coverage is complete and top/bottom data agree with quantized
   guest D24S8. Use distinct top/bottom depth and stencil values so a constant
   full-image clear alone cannot hide copying the wrong rows. Check sample
   selection with distinguishable samples where existing fixtures allow.
2. Verify guest tiled/endian writeback in lower rows as well as upper rows;
   initialize sentinel bytes and check untouched holes/guards. Compute addresses
   with GetTiledOffset2D, never assume linear row offsets in tiled memory.
3. Explicit partial source rect still leaves lower rows untouched/incomplete;
   two adjacent explicit rectangles with matching destination points produce
   complete coverage; separated rectangles with a hole must not become complete.
4. Non-tiled implicit resolve retains captured dimensions. Destination overflow
   and invalid sample selection still fail. Add tiled implicit color coverage
   and explicit color subrectangle regression cases for the companion change.
5. Exercise fast and diagnostic depth paths. Include nonzero source x/y and
   destination offsets with varying values to catch origin-zero readback. Verify
   exactly w*h packed words and unchanged quantization/stencil semantics.
6. Queue resolve then sample its GPU producer without an intermediate CPU wait;
   observe output only after final synchronization. Require no CPU decode/upload
   or pending-GPU fallback synchronization for that fetch. Use existing authentic
   shader fixtures. If an end-to-end sampling fixture is unavailable, explicitly
   report that limitation; a producer-selection-only test is not equivalent.
7. Mutate a lower-row address through the SDK guest virtual alias after resolve.
   Assert write notification and producer invalidation before next consumption.
   Calculate the row's actual tiled offset. Preserve conservative fallback.

Do not fabricate a clear-after-copy implementation based on an ambiguous flag.
Inspect current handling and retain existing tests. If a separate missing flag
contract is discovered, document it as a separate blocker rather than silently
expanding scope or claiming it was fixed.

## Offline gate and execution record

Build with the existing configured CMake tree; no manual compiler commands:

```sh
cmake --build out/build/mac-arm64-release --target cosmic_destruct native_metal_edram_test native_metal_timing_test native_metal_resolve_sampling_test native_metal_write_watch_test native_metal_depth_texture_test native_metal_guest_test native_metal_draw_replay_test native_metal_partial_clear_depth_test native_metal_scene_coverage_test native_metal_title_background_test native_metal_color_test -j6
```

Run affected/new tests first, then the existing ten-suite gate recorded in
out/edram-followup-tests/offline-gate.json plus native_metal_color_test.
Executables are directly under out/build/mac-arm64-release/. Use fresh output
directories under out/depth-fallback-offline-tests/; do not delete prior evidence.
Reuse the gate's authentic replay and scene fixtures, checking their existence.
If a fixture or GPU capability is unavailable, report BLOCKED/NOT RUN precisely;
do not replace authentic fixtures with invented success.

Run the existing runner and timing Python unit suites after locating their
actual test files. Finish with git diff --check. Preserve per-test exit codes
and logs in out/depth-fallback-offline-tests/. Record an assignment-specific
patch so unrelated pre-existing edits do not enter the returned diff.

Offline acceptance requires the regression to demonstrate the old defect,
all required new assertions passing, existing affected suites passing, a clean
whitespace check, and no weakened coverage/order/invalidation checks.
Build/test success establishes this gate only, not gameplay performance.

## Later verification criteria (document only; DO NOT RUN)

The later single saved-trace profile is metal-resolve-verification. Preserve
its configuration and captures. Compare against the accepted saved run using
the final matched 100 gameplay frames and heavy-transition-relative +41..+140;
report workload/config differences and valid_capture.

Expected mechanism: 0x0e8e8000 obtains genuine 720-row producer coverage,
its recurring CPU conversion disappears, and its dependency no longer forces
CPU fallback synchronization. Decode/upload bytes should drop by 3,686,400 per
frame; full hash bytes by that resource's 3,768,320-byte tiled footprint.
Other legitimate fallbacks/waits may remain; do not force global counters to
zero or promise an additive 14.5 ms gain. Inspect actual remaining waits after
measurement. Retain title/menu and two gameplay captures for the user's verdict.
