# EDRAM uniform-tile optimization: implementation and offline gate

Applied the Carbon design at the existing ClearedEdram seam, with corrections.
No guest logic, clear rectangles, MSAA, resolves, RAM scatter or GPU scheduling
were changed. No live game/replay was launched for this change.

## Implementation

- Iterate physical 80x16 sample tiles. Full clears store a uniform value in
  per-tile metadata; full invalidations mark the tile unknown. Neither operation
  requires backing flag/value stores. Partial tiles retain exact authority.
- Uniform reads return the stored value without materialization, including
  zero-valued clears. Partial modifications materialize only the affected tile.
- Corrected Carbon's stale-flag bug: an unknown tile's obsolete backing flags
  are cleared before a partial write exposes backing storage. The same rule
  permits metadata-only Reset without exposing values from earlier sessions.
- Kept the existing Read contract and scalar physical addressing. Added bounded
  eight-byte flag counting for mixed partial spans.
- Added separate flag-store bytes, value-store bytes, initial backing allocation
  initialization bytes, scanned flags, uniform tile operations and tile
  materializations. These are logical implementation work counts, not hardware
  cache/DRAM counters. Lazy backing allocation initialization is counted separately.

Runtime frame-timing.jsonl emits per-frame edram_work and cumulative
edram_work_totals with edram_work_schema=2. Existing span_words_touched now
explicitly means logical processed span words, not backing stores; do not compare
it as an unchanged physical-memory-write metric across representations. Metadata
stores, vector output from Read and hardware cache effects are not backing-store
byte counters. Metadata adds about 10 KiB; backing vectors retain their previous
maximum sizes and are allocated only on partial materialization.

## Correctness evidence

The focused stale-data sequence first creates materialized flags, overwrites the
tile with a uniform clear, fully invalidates it, then writes another word. With
the fix intentionally disabled, the CMake-built regression exits 1 with:
`lazy tile reuse resurrected stale backing flags`. Restoring the fix passes.

The independent scalar oracle compares every physical known bit, known value,
per-tile known count and active-tile count. Added cold lazy reads, changing/zero
clear values, same-value partial clears, unknown/partial reuse, Reset reuse,
depth lane swaps, 4x-to-1x aliases, 1280x720 2x workloads, 1024-square shadow
patterns and physical boundary clipping.

An aligned 1280x720 2x full-clear/changed-clear/invalidation workload performs
zero backing stores and scans. A cold full clear followed by an aliased read
does not allocate backing arrays. The broader mixed test reports 7,774,400
logical processed words, 253,440 flag bytes stored, 639,744 value bytes stored,
76,800 flags scanned and 6,006 uniform tile operations. This is deterministic
work reduction, not a measured gameplay frame-time gain.

## Validation

Built cosmic_destruct and the affected CMake targets successfully. The initial
sandboxed build could not reserve ReXGlue's guest address space; the build passed
with the required host address-space access. All 12 offline Metal suites passed:
EDRAM, timing, resolve sampling, write watch, depth texture, guest, draw replay,
partial clear/depth, scene coverage, title background, color and GPU census.
The final cold-read test addition was rebuilt and the EDRAM suite passed again.
Two Python timing-summary tests passed; git diff --check passed.

Exact commands, per-suite exits, logs, before snapshots and the assignment-only
patch are in out/edram-uniform-offline-tests/. No FPS or visual acceptance claim
is made before a later matched run.

## Subsequent verification

The authorized single replay completed at
out/runs/20261116T035609Z-metal-resolve-verification-8005a0 with valid_capture=true
and 8,880 presents. Final-100 gameplay interval was 8.332 ms (~120.02 guest FPS)
versus the saved 9665d3 diagnostic control's 12.616 ms (~79.27 FPS), at essentially
identical draw/primitive counts and phase capture dimensions. EDRAM CPU fell
from 3.330 to 0.229 ms. No recurring conversion/fallback sync or instrumented
allocation/scratch growth appeared in the candidate's tail.

This is a saved diagnostic comparison with build/instrumentation differences;
the older control lacks positive presentation confirmation. The new run passes
the runner gate, and captures are retained for the user's fine visual review.
Detailed windows, work counters and limits are in that run's
edram-verification-report.md and edram-verification-comparison.json. The 120 Hz
configuration remains unchanged; this does not establish uncapped 180 FPS.
