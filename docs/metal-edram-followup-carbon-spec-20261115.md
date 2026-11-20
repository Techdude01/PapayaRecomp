# Gemini implementation request: redundant EDRAM tracking

Return one downloadable UTF-8 text file named
**`gemini-metal-edram-followup.patch.txt`**. Put the complete applicable unified
diff first, then exact offline validation commands and a short explanation.
Do not paste the response only into chat. If file attachment is unavailable,
return one plain-text code block with that filename stated above it, so it can
be saved without reconstructing multiple messages. No ZIP, PDF or notebook.

## Deliverable and scope

Implement the primary offline optimization below against the supplied current
source snapshot. Include regression tests and CMake wiring only where needed.
The secondary depth issue is an investigation/diagnostic task unless the supplied
evidence proves a compatible fix. Do not launch the game or claim tests passed
without execution. Codex will review/apply your patch and run the offline gate.
One later combined replay may be run by Codex; you should not schedule it.

Use repo-relative `--- a/...` / `+++ b/...` unified diffs with real context,
complete code, and no ellipses. Do not return entire unchanged files, pseudocode,
or another optimization essay. Defer unrelated map, shader, index, encoder-state,
renderer, guest-logic and runner changes.

## Current measured problem

Latest run: `out/runs/20261115T162355Z-metal-resolve-verification-78ec55`.
It completed replay and a stable tail: 5,040 presents, `valid_capture=true`.
Actual title background and full-height gameplay were captured. Fine visual
acceptance is the user's decision. This candidate did **not** improve speed.

| Final 100-frame mean | P01–P05 saved run | Current run |
|---|---:|---:|
| Interval | 46.159 ms | 47.481 ms |
| Draw CPU | 39.781 ms | 39.491 ms |
| Decode CPU | 9.982 ms | 3.876 ms |
| Decoded/uploaded bytes | 11,567,104 | 3,686,400 |
| GPU completion waits | ~0.002 ms | 6.859 ms |

New scopes identify **23.503 ms/frame in `DrawAttachmentTracking`**. This is
post-draw CPU bookkeeping, not Metal shader execution. It encloses repeated
`cleared_edram.Update(layout,0,0,target.width,target.height,false)` calls in
`GuestExecutor::Impl::Draw`. `ClearWordTracker::Update` traverses physical
tile-row spans and fills known-word bits even when successive draws already
made exactly those words unknown. Treat the enclosing measurement as strong
evidence, but do not claim every nanosecond belongs to one statement.

Hashing now costs ~0.831 ms, actual upload ~0.533 ms, residency/binding ~0.402 ms,
shader parent ~0.356 ms, index conversion ~0.064 ms, measured draw submission
~0.108 ms. Do not prioritize these smaller costs over known-word invalidation.

## A. Primary change: idempotent, bounded known-word invalidation

Main files: `src/native_metal_edram.h`, `src/native_metal_guest.mm`,
`tools/native-metal-edram-test.cpp`, relevant guest/replay tests.

Choose the smallest sound implementation that avoids revisiting an already
unknown physical region on repeated draws. Options include a correctly
invalidated coverage cache or more efficient known-word representation. The
implementation must preserve the existing physical EDRAM model and Read result.

Required invariants:

1. The tracker records **known clear values**, not a general valid rendered
   surface. Drawn pixels become unknown. Never make rendered pixels known by
   assuming full coverage or a color value.
2. Repeating the same unknown update without an intervening operation that makes
   any overlapping words known is idempotent and takes a cheap path.
3. An intervening known-color clear, partial clear or resolve-clear must defeat
   that cheap path for all affected overlapping physical words. A cached logical
   surface identity is insufficient: different layouts may alias the same EDRAM.
4. Preserve tile base, pitch, MSAA sample-space expansion (1×/2×/4×), depth half-
   tile lane mapping, clipping/non-wrapping behavior, bounds and partial regions.
5. Updating one view must neither expose stale clear values through an alias nor
   erase unrelated known clear regions. Preserve exact nonblack and zero clears.
6. Keep cache/memory bounded across long repeated frames and layout alternation.
   Do not grow one entry per frame/generation. Reset object-local state properly.
7. Preserve both the normal playback and diagnostic semantics. Do not simply
   disable the tracker in fast_path: cross-layout clear inheritance depends on it.
8. No GPU readbacks, per-draw waits, fabricated success, skipped draws, approximate
   ownership or new dependencies. Preserve the user-accepted menu background.

Tests must exercise the real tracker methods used by the guest executor. Include
an independent straightforward physical-word reference for a small deterministic
operation sequence or extend existing reference tests. Verify externally visible
Read results as well as a work counter proving repeated invalidation avoids the
original span walk. Do not rely on flaky exact timing thresholds for correctness.

Required cases: repeated invalidation; clear -> invalidate -> partial clear ->
invalidate again; zero-valued known clears; disjoint clear retention; overlapping
and adjacent rectangles; aliased layouts/pitches/tile bases; depth layout;
1×/2×/4×; clipped/out-of-range rectangles; long operation stream with bounded
state; and existing clear-inheritance/undefined-target rejection behavior.
If useful, include a bounded standalone offline microbenchmark reporting old/
new work and elapsed time on identical inputs. Results must be executed or
clearly labeled NOT RUN.

## B. Secondary issue: one incomplete depth producer

The remaining fallback is **physical 0x0e8e8000**, guest format 22 (k24_8),
1280×720, pitch 1280, tiled, endian 2. Resource records identify rejection
`Coverage` (enum value 5), then a full 3,686,400-byte CPU decode/upload.
This fallback causes one GPU synchronization per steady frame.

GPU reuse already succeeds for shadow depth **0x0d820000** (1024²) and scene
depth **0x0e1b8000** (1280×720). Do not undo these contracts or simply delete
the fallback synchronization: pending guest-RAM scatter must finish before CPU
reads it. CPU write observation and guest mutation handling must remain intact.

Do not "fix" the remaining texture by claiming full coverage, resolving extra
uncaptured pixels, relaxing coverage, reading raw host depth without guest
quantization, or inventing a missing tile command. Logical fetch dimensions are
not proof that the guest resolved the whole image.

Inspect supplied code/evidence. If a missing tile/source-rect normalization can
be demonstrated against actual capture semantics, provide the compatible fix
and an authentic regression. Otherwise provide a small bounded diagnostic patch
that records, per relevant producer: source surface identity/dimensions/sample
count, tiled logical image dimensions, explicit/implicit source rect,
destination point/pitch/height, selected sample, destination address, sequence,
coverage before/after, and the failing fetch's required logical coverage.
Capture only relevant producer history around 0x0e8e8000, with an overflow flag;
no unbounded command log or per-draw file I/O. Clearly state that a live fix is
deferred until this missing evidence exists.

## Integration and response format

- Preserve current quantized GPU depth sampling, exact logical-size GPU crops,
  SDK physical-write notifications, submitted-writer fallback coherency, and
  the repaired metric schema. Do not suppress real errors for speed.
- The last run's GPU execution timing omitted already-submitted buffers drained
  during CPU fallback. That accounting was fixed and tested offline afterward;
  supplied source includes the fix, while the recorded run predates it.
- Two older generic draw/stencil fixture failures are documented in the included
  implementation report. Do not change production winding or stencil routing
  merely to make those legacy fixtures green. Focused current title, scene,
  resolve and actual SDK write-watch tests pass.
- Patch A (tracker optimization + tests) should be independently reviewable.
  Patch B (proven depth fix or bounded diagnostics) follows it. They may appear
  in one unified diff in the requested single `.patch.txt` file.
- After the diff, list commands and their status. This environment uses binaries
  in `out/build/mac-arm64-release/`, not an assumed `bin/` subdirectory. Some
  tests require a fresh output directory and capture arguments; read their usage.
- Finish with at most a short explanation of mechanism, correctness risks and
  deferred work. No estimated FPS promises and no unmeasured savings claims.
