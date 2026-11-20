# Q01–Q03 integration and verification

Implements `metal-cpu-resolve-followup-spec-20261115.md`, using Carbon's proposed
patch as a starting point. Carbon's response omitted tests and runner changes
and contained a malformed context line; it was integrated against actual source
rather than applied blindly. Q04 map changes and Q05 state elision are deferred.

## Changes

- Removed nested reuse of texture timing metrics. Hash, decode and upload now
  have distinct children under the texture parent. Added executor setup,
  descriptor/root assembly, residency/binding, system/viewport, cleanup and
  attachment-tracking scopes. JSONL declares metric schema 2.
- Added a bounded resource event table with explicit overflow totals, resource
  identity, producer sequence/rejection and conversion bytes.
- Fast depth resolve retains a private R32Float sampling texture while still
  scattering the quantized D24/stencil words into tiled endian guest RAM. GPU
  values equal decoding the quantized guest depth, not raw host depth.
- Producer reuse requires compatible format/endian/pitch/layout and complete
  coverage. Padded backing textures are copied into an exact logical-size GPU
  sampling image. Cropped-image ownership is shared RAII, not raw retain/release
  on a copyable producer structure.
- CPU fallback dependencies persist across asynchronous commits. The executor
  drains overlapping submitted writers before CPU memory inspection, before
  selecting resource banks or allocating draw indices. This avoids changing
  the batch ID halfway through draw setup.
- Reused the pinned SDK physical-memory invalidation callback and access-watch
  APIs for resolved targets. A guest alias CPU write queues dirty page bits
  atomically; the executor applies them before the next command. The callback
  does not mutate renderer vectors or call Metal. Untracked guest textures
  retain full-content hashing; no approximate hashes or immutability assumption.
- Added `metal-resolve-verification`: same saved neutral-prefix input trace,
  Native Metal, 1×, 120 Hz, no scene probe. Completion requires replay marker
  plus 100 stable >=230-draw presents. Hidden safety timeout remains 150 seconds.
  Title/menu and two gameplay PNGs are captured using workload phase proxies.

## Offline results

Evidence: `out/resolve-followup-tests/`; gate receipt `offline-gate.json`.

New `native_metal_resolve_sampling_test` passes: fast executor depth retention,
1×/2×/4×, source/destination subrects, quantized depth parity, endian/stencil
guest writes, partial/full coverage, exact logical color/depth crops, dirty
rejection and CPU fallback after an already-submitted writer.

New `native_metal_write_watch_test` passes using actual SDK Memory and an actual
store through guest alias `0xA0100000`, without manually calling InvalidateRange.
The callback marks the retained producer CPU-dirty before its next command.

Timing aggregation/overflow, depth/RGBA8 texture, color/MSAA, guest resolve,
topology/binding, query, authentic sequence-16 replay, current authentic title,
scene coverage, partial clears/depth, classifier, preflight, presentation,
backend lifecycle, EDRAM and authentic index checks pass. Runner: 57 tests pass;
Python timing tests: 2 pass. CMake build and diff whitespace checks pass.

Two legacy fixture failures are retained as failures, not counted green:

- `native_metal_draw_test` with startup `8e745c`: old first-draw face=1 has zero
  coverage with the unchanged winding map. The current authentic title fixture
  independently passes correct and opposite winding checks. Source-texture
  coverage declarations were added to both fixtures to reflect their actual
  fully populated patterns under the stricter producer guard.
- `native_metal_stencil_test` with startup `e18aa4`: expects the old pure-stencil
  `.packed` evidence, while the existing dispatcher sends retained raw depth-
  write state through the generalized path. An attempted unrelated dispatch
  change was reverted; it is outside Q01–Q03.

These are investigated fixture/seam limitations, not evidence that those entire
older suites passed. Runtime evidence and the focused tests remain separate.

## Combined runtime

Command: `tools/run-game run metal-resolve-verification`.
Run: `out/runs/20261115T162355Z-metal-resolve-verification-78ec55`.

Managed completion: **captured, valid_capture=true**, replay complete at 4,800
presents followed by a stable tail; 5,040 completed presents total. No intermediate
game runs were launched during implementation. Title and both gameplay capture
receipts succeeded. `title-menu.png` visibly contains the background behind
Press Start; `gameplay-later.png` contains Ben and the full-height scene. These
establish gross rendering, not a fine-fidelity verdict.

| Comparable diagnostic window | P01–P05 saved run | Q01–Q03 run |
|---|---:|---:|
| Heavy transition onset | 4396 | 4082 |
| Transition-relative +41..+140 interval | 45.345 ms | 46.744 ms |
| Same-window draws/frame | 283.86 | 282.85 |
| Final-100 interval | 46.159 ms | 47.481 ms |
| Final-100 guest FPS | 21.66 | 21.06 |
| Draw CPU | 39.781 ms | 39.491 ms |
| Decode CPU | 9.982 ms | 3.876 ms |
| Decoded/uploaded bytes | 11,567,104 | 3,686,400 |
| Completion waits | ~0.002 ms | 6.859 ms |

**Performance verdict: not accepted.** The final window is 1.322 ms slower;
the aligned workload proxy is 1.399 ms slower. This is a saved diagnostic
comparison, not a fresh matched A/B. The new correctness dependency boundary
and resolve/watch work consume the conversion savings. No claim of speedup or
30–60 FPS is made. The integrated changes remain a correctness/instrumentation
foundation, not an accepted performance optimization.

## Concrete findings from corrected attribution

- GPU producer reuse works for shadow depth at **0x0d820000** (1024²) and scene
  depth at **0x0e1b8000** (1280×720). Two of the three recurring CPU conversions
  disappear. Color producers are also selected with zero conversion.
- The remaining resource is **depth format 22 at 0x0e8e8000**, 1280×720. Its
  producer is rejected for **incomplete coverage**, not padded pitch or endian.
  It decodes/uploads 3,686,400 bytes and forces one CPU-fallback synchronization
  per steady frame. Do not remove that check or fabricate coverage to gain FPS.
  Trace the producer's actual tile/subrect coverage before choosing a fix.
- **Draw attachment tracking costs 23.503 ms/frame.** This newly instrumented
  post-draw scope contains the repeated whole-target
  `cleared_edram.Update(..., false)` invalidation in `GuestExecutor::Impl::Draw`.
  `ClearWordTracker::Update` traverses tile-row spans and fills known-word bits
  even on successive draws that have already made the same region unknown.
  This is the primary newly isolated CPU target, rather than 24 ms of Metal
  driver encoding or map lookup. A later offline fix should avoid redundant
  invalidation while respecting intervening clears, aliases and resolve clears.
- Hashing now measures **0.831 ms**, pure upload **0.533 ms**, resource binding
  **0.402 ms**, shader parent **0.356 ms** and draw API encoding **0.108 ms** in
  the final window. These are not the main remaining cost.
- No resource-table overflow occurs in the final record. New Metal allocation
  and scratch-growth counters remain zero.

Detailed means and the remaining producer events are in the run's
`last-100-analysis.json`. Menu/gameplay PNGs are in `diagnostics/`.

## Post-run diagnostic correction

The fallback drain originally failed to report GPU timestamps of already
submitted buffers. GPU execution from this run is consequently incomplete and
must not be compared as a GPU speedup. Added timestamp/wait accounting to Drain
and a regression assertion; the focused resolve-sampling test passes again.
Also made preflight honor invalid-fetch opt-out before examining ignored fetch
memory. These small corrections were rebuilt and tested offline after the run;
they were not part of the recorded executable and no second game run occurred.

The next justified work is an offline regression for redundant EDRAM known-word
invalidation and investigation of the exact partial depth producer. A further
game run should test concrete changes, not repeat this candidate unchanged.
