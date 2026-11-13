# New-level Metal System Trace — 2026-11-09 UTC

Run: `out/runs/20261109T001121Z-level-metal-1440p-50f21a`.
Command: `tools/run-game run level-metal-1440p`.

One hidden run, native 2560×1440 internal rendering, 2560×1378 window output,
SMAA, async on, device-local reserve 256 MB, requested guest refresh 120 Hz.
AC power. The pinned Mesa 27/Metal 4 artifact and effective options were confirmed
by the managed runner. The 1800-row interval capture is valid, approximately
349 draws/frame, no failed/compiling/undrawn draws. Physical refresh is not
independently verified by the runner.

After replay completion and capture startup, Instruments attached to the owned
PID 14483 for one eight-second Metal System Trace. Recording exited successfully,
saved `metal.trace` (approximately 284 MB), and the managed runner stopped its
own game process. All timings here are diagnostic, not clean performance evidence.

## GPU findings

The analysis resolves XML references and filters GPU intervals to cosmicR.
Overlapping intervals are unioned, not added. It trims 0.5 seconds from both
ends of the target GPU interval range, giving a central 7.410-second window.

| Measurement | Result |
| --- | ---: |
| cosmicR GPU-active union / inspected wall interval | 92.65% |
| All-process GPU-active union / same interval | 94.52% |
| Fragment-channel active union / inspected interval | 80.92% |
| Valid interior Metal frame groups | 627 |
| GPU-active union per frame group, mean / median | 10.85 / 10.58 ms |
| GPU-active union per frame group, p95 | 12.80 ms |
| Fragment-associated GPU encoder IDs per group, median | 55 |
| Compute-associated GPU encoder IDs per group, median | 8 |

Frame groups use the trace's Metal frame-number field, not guest frame IDs.
Empty/zero groups and boundary groups are excluded from the per-frame figures.
GPU encoder IDs do not identify guest passes, draw count, or transfer semantics.
MTL4 command-buffer objects are reused; unique object counts are not submit counts.

This supports a substantial GPU-side constraint in this scene, dominated by
fragment-channel activity. Other GPU activity adds about 1.9 percentage points
to the wall-time busy union in this capture; it does not explain a large loss
through sustained competing GPU occupancy here. It does not prove absence of
CPU scheduling, power-state or compositor effects.

## CPU/presentation findings and limits

The application interval table records 441 `Wait for Next Drawable` intervals
on NativeXRenderer: mean 1.68 ms, median 0.94 ms, p95 5.02 ms per recorded wait,
total 741.6 ms over the full trace. These are waits, not independent GPU work
to add to the GPU duration. They support presentation/acquisition backpressure.

The Metal 4 application-encoder table is empty. GPU rows remain usable, but
there are no labeled application encoder durations to join to guest draws or
passes. CPU samples export raw kperf addresses without resolved function stacks
in this export; no function-level CPU encoding attribution is claimed. Existing
renderer-thread submit scopes time enqueue work with async enabled, not the
worker's actual driver call.

MSAA sample counts, shader depth writes/discards, per-pass fragment costs and
copy/resolve byte costs are not established by these exported tables. Compute
activity is not automatically classified as transfer work. Resolving those
requires additional labels/descriptor or shader evidence, not another reading
of the old Mesa driver's sample.

## Implication

Prioritize fragment/raster bandwidth cost and the intended 1080p FSR 3.1 to
1440p output path. More CPU submission flags have no demonstrated throughput
benefit on the pinned driver in this level. CPU churn can still affect tails;
the trace does not establish that all frame-time variability is GPU work.

## Inspectable evidence

The run directory contains `manifest.json`, `summary.json`, `intervals.csv`,
`metal-trace-command.log`, `metal.trace`, `metal-toc.xml`, `metal-data.xml`,
`metal-app.xml`, `metal-analysis.json`, and `analyze-metal.py`.
The exported application-encoder table has zero rows; the GPU table has 85,687
target rows before trimming, and 75,977 target rows inside the central window.
The separate application-table export includes its schema and drawable waits.
Tooling tests: 26 passed after adding the bounded named trace profile and owned-PID
trace invocation. No rendering defaults or dependency revisions changed for this run.
