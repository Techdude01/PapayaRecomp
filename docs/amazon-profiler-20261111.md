# Amazon profiling — 2026-11-11

The current Amazon workload is 1280×720 internal rendering, 2560×1378 actual
window output and 1512 guest draws/frame. This session collected CPU stacks,
CPU scopes and draw/shader inventory, plus Instruments recordings. These are
diagnostics, not an optimization A/B or proof of a hardware ceiling. Fine visual
acceptance remains the user's decision. All managed guest processes were bounded;
trace finalization has its own bounded save allowance.

## Tools selected from Apple's documentation

Apple describes [Metal System Trace](https://developer.apple.com/metal/tools/)
as a timeline of CPU, GPU and memory activity. [Game Performance Overview](https://developer.apple.com/videos/play/wwdc2026/388/)
combines Metal metrics and Time Profiler CPU samples. The [Metal debugger](https://developer.apple.com/documentation/xcode/metal-debugger)
provides GPU-frame, counter and shader-level analysis. These are complementary:
a system trace does not automatically provide per-shader arithmetic utilization.
Apple also explains that [isolated pass counter profiling](https://developer.apple.com/documentation/xcode/analyzing-apple-gpu-performance-using-counter-statistics)
changes overlap, so its durations must not be treated as clean throughput.

Installed Instruments templates were checked with `xcrun xctrace list templates`.
The actual Game Performance template was available and tested; its exported GPU
ownership and counters proved inadequate for the desired attribution on this
Metal 4 stack. More available tables does not mean usable measurements.

## Runs and evidence quality

All directories below are under `out/runs/`; each contains game verification,
replay hash, build identity, pinned driver identity, exact argv, logs and summary.
Requested refresh was 120 Hz, scale 1, SMAA, async submission, on AC power.
Physical display refresh is not independently verified. No MoltenVK comparison.

| Run | Purpose | Evidence status |
| --- | --- | --- |
| `20261111T221651Z-amazon-metal-cpu-720p-83fad3` | 15 s Metal System Trace + Time Profiler | Invalid: duplicate numeric scale argument; trace finalization exceeded original 90 s save limit, killed with exit -9; export failed. Do not use as GPU evidence. |
| `20261111T222217Z-amazon-attribution-720p-491aa4` | CPU scopes/inventory and 5 s sample | Duplicate scale argument rejected some settings; scopes and presentation timing never enabled. CPU stack sample exists and is qualified evidence only. |
| `20261111T222352Z-amazon-game-performance-720p-bcd211` | 8 s Game Performance | Trace saved, but duplicate scale argument invalidates requested-setting proof. Superseded by corrected run. |
| `20261111T222641Z-amazon-attribution-720p-02371a` | Corrected CPU scopes/inventory + 5 s sample | Runtime settings accepted; 60 CPU frames, 59 complete draw-inventory frames; summary excludes clean-benchmark use because full attribution is enabled. |
| `20261111T222905Z-amazon-game-performance-720p-5959d6` | Corrected 8 s Game Performance | Trace exit 0, 1200 contiguous intervals, 1512 draws/frame, no draw failures. Export has CPU samples but no attributable GPU intervals; only RT Unit Active counter, uniformly zero. |
| `20261111T223427Z-amazon-metal-720p-4466a3` | Focused 8 s Metal System Trace | Trace exit 0; usable process ownership and GPU frame groups; 1200 contiguous intervals at 1512 draws/frame without draw failures. |

The first three attempts were followed by the user's requested tree-flag
disablement. Corrected/replacement captures then used the disabled setting.
The duplicated `native_x_renderer_resolution_scale` was introduced by these new
profiles: `scale=1` already makes the launcher emit that numeric flag. Removing
the redundant cvar fixed CLI parsing. The runner now rejects CLI parse errors
and trace-finalization failures instead of accepting interval rows alone.
Save allowance is 300 seconds for these traces; game timeout remains 120 seconds.

## Draw inventory: actual work, not inferred pixel counts

Source: corrected CPU run `diagnostics/draw-inventory.csv`. Frames 5500–5558
have exactly 1512 rows each: 89208 draws over 59 complete frames. Frame 5559 has
1489 rows, an unflushed tail at hard exit; it is excluded from inventory averages.
The CPU-stage CSV has all 60 frames 5500–5559. The run's ordinary interval
capture has 1200 contiguous rows and no failed/compiling/undrawn draws.

| Recorded property | Count |
| --- | ---: |
| All host targets' recorded sample count | 1 |
| Null pixel shader draws/frame | 130 |
| Null PS with VS `8C1081E2BC698C9D` | 118/frame |
| Draws with alpha coverage flag | 496/frame |
| Texture/resource scope calls | 6675/frame |
| Binding preparation calls | 1512/frame |
| Resolve calls | 17/frame |

Target dimensions include 1280×720, 1024×1024 shadows, and 320×180 surfaces.
The most common shader pair is VS `8A449D0796A656D7` / PS `6E6F06115807B602`
at 452 draws/frame; the next pairs have 286, 266 and 160 draws/frame. These are
draw-frequency counts, not rankings of GPU cost. Shader dumps remain with the run.
The inventory corroborates conditional null-PS optimization for the cited VS,
but contradicts the claim of 1652 depth-only draws per 1512-draw frame.

Reproducible aggregates are in corrected CPU run `diagnostics/analysis.json`.
Per-scope CPU clock subtraction is heavily perturbing at this frequency; some
exclusive CPU values exceed corresponding exclusive wall values. Do not sum
those entries into an absolute frame budget or combine them across threads.
Call counts, thread identities, raw scopes and independent stack sampling are
retained so an attractive number is not mistaken for a clean measurement.

## CPU and presentation

The CPU stacks identify real work in `DrawPath::DrawInternal`, shader texture
specialization lookup, Diligent binding/draw preparation and KosmicKrisp/AGX Metal
command encoding. They also show renderer queue idle/yield periods and guest
gate waits. The earlier qualified 5-second sample has 1324/1332 observations of
NativeXSubmit in its worker condition wait; this is a stack observation ratio,
not precise CPU utilization or frame-time savings.

The corrected CPU run's complete aligned 600-present window reports about
0.105 ms acquire including throttle, 0.082 ms flush, 0.0025 ms queue-present
handoff and 0.0275 ms stale release per present. Nested rows must not be added.
Async submission means recorder-side submit scopes measure enqueue/handoff;
they are not worker driver-call durations. These data do not support another
generic submit worker as the next target.

The corrected Game Performance export has 2404 on-CPU sample rows and 17621 GPU
interval rows, but the latter lack cosmicR process ownership/frame assignment.
Its 2812801 counter rows all describe zero RT Unit Active. No ALU, bandwidth,
occupancy, foliage or per-pass GPU conclusion is derived from that counter.
The raw trace and export remain available; parser script:
`out/amazon-profile-analysis-20261111.py`. It resolves dictionary references,
unions overlapping GPU spans, and keeps device-wide counters separate.

## GPU findings

The focused Metal System Trace succeeded where Game Performance did not.
The export has 216942 GPU interval rows, including 198105 associated with
cosmicR PID 43357. Overlapping active intervals are unioned; trimming 0.5 seconds
from each end leaves the central 7.494-second target GPU interval window.

| Measurement | Observed |
| --- | ---: |
| cosmicR GPU-active union / inspected wall interval | **35.33%** |
| All-process GPU-active union / same wall interval | 38.29% |
| Fragment-channel active union / same wall interval | **23.14%** |
| Vertex-channel active union / same wall interval | 8.15% |
| Compute-channel active union / same wall interval | 4.05% |
| Interior nonzero Metal frame groups | 571 |
| Mean GPU-active union per interior Metal frame group | **4.604 ms** |
| Median / p95 GPU-active union per group | 4.566 / 5.314 ms |
| Mean captured guest present interval, diagnostic | **13.167 ms** |

Channels may overlap and must not be summed as serial stages. Metal frame groups
are not explicitly joined to guest CSV frame IDs. The present intervals are
diagnostic, not a new clean benchmark or a gain against the earlier 13.084 ms run.
The independent event-sweep check is retained in `gpu-independent-check.json`;
the main reference-resolving union analysis is `profile-analysis.json`.

This directly contradicts a claim that this particular 720p Amazon workload
keeps the M3 Pro continuously occupied shading pixels. The substantial GPU idle
gaps point toward CPU production/encoding, synchronization or pacing constraints.
They do not prove that every gap can be removed, that the difference between
4.604 and 13.167 ms is CPU time, or that 120 FPS is guaranteed. The old 80.92%
native-1440p fragment figure must not be substituted for this measurement.

Per-shader GPU durations, ALU utilization, bandwidth saturation, occupancy,
and exact pass cost are still unmeasured. The focused export has no usable
application encoder or application-interval rows. No per-foliage-pass cost or
arithmetic ceiling is fabricated from channel time. The trace can still be
opened in Instruments for its complete scheduling timeline.

## Tree flag and validation

User requested disabling the documented tree-bug flag after the three initial
passes. `native_x_renderer_early_z_with_alpha=false` is now the renderer default,
the ordinary launcher argument, and the packaged runtime configuration. This
preserves the existing restriction on early depth writes when alpha controls
coverage. The experimental flag remains available for an explicit diagnostic.
Corrected packaged configs record false. No performance gain or fine visual
acceptance is claimed from this correctness setting.

Imported-source patch: `patches/nativex-alpha-early-z-default-off-20261111.patch`,
hash recorded in `external/nativex/provenance.json`. Root launcher and packager
changes are separate. `cmake --build out/build/mac-arm64-release --target
cosmic_destruct -j 6` passed. Launcher/package shell syntax and all 34 runner
tests passed, including failed-trace rejection and runtime CLI-error rejection.

## Optimization decision

The follow-up [CPU candidate audit](amazon-cpu-candidates-20261111.md) ranks
specific source changes and identifies the instrumentation flush defect that
contaminates the full-scope sample. Use that audit for candidate selection.

The data justify investigating repeated per-draw preparation and resource/binding
reuse, with exact shader-specialization lookup as a specific CPU candidate.
Unleashed's batching/dirty-state design is relevant to this work. It is not
evidence that the queue alone accounts for the whole frame or that a 1 ms gain
is available. Do not repeat already unsuccessful cache bundles merely because
a function appears in a sample; isolate the remaining cost and lifecycle first.
The GPU trace raises CPU preparation and scheduling above a generic fragment
shader rewrite in priority for this 720p workload. Any implementation still
needs one matched 120 Hz A/B with cooldown and the normal ≥1 ms acceptance policy.
