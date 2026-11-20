# EDRAM known-word invalidation follow-up

Integrated Gemini's tile-counter approach, with strengthened offline verification.
No production winding, draw selection, depth coverage or guest logic changed.

## Implementation

`ClearedEdram` now stores byte known flags and exact per-tile known-word counts
(2,048 entries), plus the count of tiles containing known words. Unknown updates
skip the span walk if no relevant physical tile has known clear words. Actual
clears update both byte authority and counters; overlapping depth writes and
aliases invalidate the same physical words. Unknown state is never promoted to
known rendered content. Metadata remains bounded and Reset removes authority.

Compared with the proposed patch:

- Fixed the disjoint-clear test to use a genuinely disjoint physical tile range.
  Tile base 1024 overlaps the tested 2× full-frame footprint; base 1600 does not.
- Added a physical-known-word query and an independent scalar reference that
  checks all physical known flags, values and active-tile counts after mixed
  operations. The supplied reference arrays were otherwise largely unchecked.
- Added deterministic layout/alias/MSAA/depth mixtures, zero clears, partial
  writes, clipped/out-of-range updates, reset, and repeated-invalidation work
  counters. Ten thousand repeated invalidations touched zero span words.
- Added a bounded depth-producer table with overflow counts. Captured surface
  dimensions, expanded Metal dimensions, and active tiling dimensions remain
  separate. Source rectangles are explicitly labeled XYWH; coverage is LTRB.
- EDRAM work counters have per-frame deltas and separately named cumulative
  totals, avoiding treating lifetime work as the current frame's cost.

The incomplete depth producer is deliberately not "fixed" by inventing coverage.
Its resolve metadata is now recorded for investigation.

## Offline gate

All ten suites passed: EDRAM reference/work counters, timing/trace bounds,
resolve sampling, actual SDK CPU alias write watch, depth texture, guest resolves,
authentic sequence-16 replay, partial clears/depth, authentic scene coverage, and
current title background. Runner tests: 57 passed. Python timing tests: 2 passed.
CMake build and `git diff --check` passed.

Exact commands/arguments/results are in
`out/edram-followup-tests/offline-gate.json`; per-test logs are alongside it.
The local micro-observation was 44.5 microseconds for 10,000 redundant updates;
this is not a gameplay performance measurement or a correctness threshold.

## Combined replay

Command: `tools/run-game run metal-resolve-verification`.
Run: `out/runs/20261115T163645Z-metal-resolve-verification-741071`.
Uses the saved input trace, 1× Native Metal, 120 Hz, bounded phase captures and
replay-complete plus 100 stable gameplay presents. Completed **6,000 presents**,
with `valid_capture=true`, no runtime error, and successful menu/first/later
gameplay capture receipts. Fine visual acceptance remains the user's decision.

## Performance result

Saved diagnostic comparison against
`20261115T162355Z-metal-resolve-verification-78ec55`, not a fresh matched A/B.
Replay hashes match. Heavy-scene onset moves from frame 4082 to 4546; align by
transition-relative +41..+140 rather than raw index.

| Metric | Previous | EDRAM candidate |
|---|---:|---:|
| Aligned 100-frame interval | 46.744 ms | 26.704 ms |
| Aligned draws/frame | 282.85 | 282.03 |
| Final-100 interval | 47.481 ms | 27.196 ms |
| Final-100 guest FPS | 21.06 | 36.77 |
| Final-100 draws/frame | 287.30 | 287.28 |
| Draw CPU | 39.491 ms | 19.466 ms |
| Attachment tracking | 23.503 ms | 0.592 ms |
| Clear CPU | 1.985 ms | 2.192 ms |
| Resolve CPU | 2.986 ms | 2.755 ms |
| Texture decode | 3.876 ms | 3.831 ms |
| GPU completion waits | 6.859 ms | 10.188 ms |

The final window saves **20.285 ms/frame (42.7%)**, about **75% more guest FPS**.
Attachment tracking alone falls by 22.911 ms; higher exposed completion waits
consume some of that saving. Approximately 272 repeated unknown updates/frame
take the skip path. Genuine clears/first invalidations still touch ~17.67 million
span words per frame; no known writes were simply suppressed.

The CPU change is retained: independent offline correctness checks pass and the
runtime diagnostic gain substantially exceeds 1 ms. Frame alignment/draw counts
are workload proxies, not proof of identical every-frame geometry. Captured
window pixel dimensions also differ between runs, so this is not a clean
same-output GPU/presentation benchmark. Guest render scale remains 1× and the
identified CPU tracker reduction is directly measured. No fine-fidelity verdict
is inferred from these timings.

Run-specific numeric comparison: `edram-comparison.json` in the candidate run.

## Remaining depth producer evidence

The diagnostic now establishes that **0x0e8e8000** is resolved while tiling is
active. Captured source surface: **1280×384**, 2× MSAA. Actual expanded Metal
source: **1280×720**; active tiling logical size: **1280×720**. There is **no
explicit source rect or destination point**. Current ResolveDepth defaults to
XYWH **[0,0,1280,384]**, sample **1**, destination **1280×720**, origin [0,0].
Coverage remains LTRB **[0,0,1280,384]** before and after the repeated resolve.

That confirms why the later 720-row fetch falls back. It does not by itself
authorize claiming the remaining rows were resolved. The next offline contract
to establish is implicit-source-rectangle behavior for a captured tiled resolve
against a whole-image host target, using the pinned runtime/capture semantics.
Do not relax coverage or fabricate an extra tile write. The fallback remains
correctly synchronized and costs ~3.8 ms conversion plus the associated wait.

The new gameplay capture shows Ben and the full-height environment. Menu and
gameplay PNGs are retained under `diagnostics/`. The user reviewed the result
and accepted its appearance on 2026-11-15 ("this lgtm when i looked at it so tis
fine"). This is human visual acceptance, separate from the timing evidence.
No second game run occurred after this verification.
