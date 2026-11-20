# CPU optimization and native-1440p GPU timing audit — 2026-11-16

CPU shader borrowing helped a specific hot scope. Overall performance gains are modest and the 1440p FPS improvement did not reproduce in the latest same-build run. The reported 24–26 ms GPU number is a command-buffer execution envelope overlapping other buffers, not steady-state milliseconds per frame. No source/config changes or new game launches were made for this analysis.

## Comparison and provenance

All five saved runs report valid_capture=true and use the same input trace SHA-256 `acf46fa627ee231dd0f76bc6f9bc1f32d1145a1fc114019dbd97d0921d18f325`. The 1440p profile arguments (excluding artifact paths) match. Candidates 4f8827, bead58 and fc7144 use the identical application binary SHA-256 `877eaf5d0a6a67aea50a73f8c89e2fbf11eb24d0cf976077e8e71bc71237995b`; runtime libraries match. 1x and 2x are separate workloads. These are saved-baseline comparisons, not a new controlled pair. User already accepted the latest 1440p visuals; this audit does not override that judgment.

Rows below use the final 100 complete, non-first frame intervals. Aggregate FPS is 1000 / mean interval, not mean(instantaneous FPS).

| Run | Scale | Interval ms | Guest FPS | Draw CPU ms | Bind CPU ms | Shader parent ms | GPU wait CPU ms | GPU envelope ms |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| 91a0df | 1 | 6.790 | 147.27 | 3.129 | 0.429 | 0.352 | 0.002 | 3.262 |
| fc7144 | 1 | 6.418 | 155.80 | 3.116 | 0.766 | 0.115 | 0.001 | 3.464 |
| 424b71 | 2 | 10.846 | 92.20 | 3.213 | 0.437 | 0.372 | 3.944 | 25.154 |
| 4f8827 | 2 | 10.232 | 97.73 | 3.024 | 0.756 | 0.116 | 4.077 | 24.279 |
| bead58 | 2 | 10.886 | 91.86 | 3.025 | 0.750 | 0.119 | 4.708 | 26.425 |

At 720p, tail interval improved 0.372 ms (5.5%), or 147.27 -> 155.80 guest presents/s. At 1440p the first candidate improved 0.613 ms, but the repeat is 10.886 ms / 91.86 FPS against baseline 10.846 ms / 92.20 FPS. No consistent >=1 ms acceptance-threshold improvement is established. Draw/primitive tail workload proxies closely match (~286.6–286.7 draws / ~96.6k primitives), but equal draw counts do not prove identical pixels or an exact deterministic scene state. Full-run durations/present counts differ and should not be treated as matched workload totals.

Heavy-scene alignment used the first 30 consecutive frames with >=230 draws; transitions are recorded in the JSON. A transition-relative +41..+140 window is also recorded. It does not consistently improve: 1x 6.839 -> 9.072 ms, 2x 9.625 -> 10.720 ms (repeat 9.225). Those windows may include warmup/scene effects; they further limit any blanket speedup claim. No additional runs were launched to resolve variability.

## CPU attribution

- C02 is an observed success: shader parent 0.352 -> 0.115 ms at 1x, 0.372 -> 0.116 ms at 2x; lookup/copy child ~0.237–0.251 -> ~0.014–0.015 ms. Do not sum parent and child savings. Borrowed-hit counters match draw counts.
- C03 does not demonstrate a net binding-cost improvement: residency/binding rose 0.429 -> 0.766 ms at 1x and 0.437 -> 0.756 ms at 2x; repeat 0.750 ms. Many calls are skipped, but fewer driver calls are not proof of lower CPU cost. Current `SubmissionBatch::DeclaredResidency::IsCovered` linearly scans up to 128 entries, and `Record` scans again on misses/escalations. This is a source-backed candidate for the regression, not isolated causal proof. A focused C03 toggle/lookup test is needed before blaming residency exclusively.
- Entire draw parent at 1x barely changed: 3.129 -> 3.116 ms, only 0.013 ms saved. Most of the 0.372 ms interval change is the outside-executor bucket, 2.951 -> 2.608 ms, which is elapsed unclassified guest/dispatch/pacing time, not proven active CPU saved by shader changes. At 2x the draw parent reduction (~0.189 ms) repeats, while GPU waits vary (3.94 baseline, 4.08 first candidate, 4.71 repeat).
- Recurring texture decode/upload and fallback sync remain zero. Texture hash remains ~0.64–0.65 ms. Preserve conservative verification until write observation is proved.

## Why GPU envelope exceeds frame interval

Apple defines GPUStartTime and GPUEndTime as host timestamps at the beginning and completion of command-buffer execution: [Apple documentation](https://developer.apple.com/documentation/metal/mtlcommandbuffer/gpustarttime). Our `timing::Frame::Gpu` sums end-start, and asynchronous buffers are charged when the three-slot ring is reclaimed by `SubmissionBatch::Prepare`, rather than to their original guest frame. The census independently retains original submission/frame IDs and raw timestamps. Most tail rows contain one completed executor buffer: this is not simply summing 16 resolve passes.

The raw census proves overlap:

| Run | Mean executor buffer envelope ms | Adjacent overlapping pairs | Completion spacing ms | Sum of 100 envelopes ms | Union of envelopes ms |
| --- | ---: | ---: | ---: | ---: | ---: |
| 424b71 | 25.184 | 99/99 | 10.968 | 2518.4 | 1108.6 |
| 4f8827 | 24.245 | 99/99 | 10.305 | 2424.5 | 1044.2 |
| bead58 | 26.437 | 99/99 | 10.984 | 2643.7 | 1112.8 |
| fc7144 | 3.467 | 2/99 | 6.516 | 346.7 | 342.8 |

For example, candidate executor frame 9978 starts at 532965632915625 ns and ends at 532965656943750 ns (24.028 ms). Frame 9979 starts at 532965641839000 ns, 15.105 ms BEFORE the preceding buffer ends. Thus two real command-buffer spans overlap; 24 ms residence/execution envelope is compatible with new frame completions roughly every 10 ms. A three-slot in-flight ring permits that pipeline. Summing overlapping envelopes double-counts elapsed wall time across submissions. This does not invalidate Metal timestamps.

The union is an elapsed envelope measure, NOT hardware GPU busy time; envelopes can contain internal bubbles or cross-stage overlap. Executor timing also excludes drawable submissions on the UI thread. There is no evidence here of 25 ms of exclusive work per displayed frame, 7x GPU load, or a 40 FPS ceiling. Conversely 1/25 ms is not a throughput estimate. Real 1440p backpressure is visible in ~4–4.7 ms CPU GPU-wait time and ~10–11 ms completion spacing; its individual render/compute/transfer causes cannot be resolved by the current per-frame aggregate. Encoder labels/counts alone are not GPU durations.

## Outside-executor instrumentation is not exact yet

In all 100 candidate tail frames, inter-command + post-present gaps EXCEED outside_executor_ms. Mean excess is 0.0529 ms in 4f8827, 0.0605 ms in bead58, and 0.0605 ms in fc7144. `max(0, outside_total - total_gaps)` hides this signed imbalance, making zero residual inevitable for those rows. Therefore “100% attributed, zero timing leakage” is not supported.

In current WriteTiming, the serialization timer starts AFTER JSON construction/dump and timing_buffer append. It mostly measures optional flushing, not serialization. A command-evidence scope also remains alive across WriteTiming resetting frame_timing, so frame-boundary ownership needs review. These are concrete seams to fix before using residual changes as optimization proof. Retain signed over-accounting and measure serialization around the actual construction/dump; test interval ownership explicitly.

## Next targets

1. Keep verified zero-copy shader borrowing. Isolate residency dedup overhead; replace repeated linear scans with a bounded exact lookup or conservatively bypass expensive tracking while retaining profitable PSO/DSS equality checks. Compare the binding scope and whole draw cost, not skip counts alone.
2. Repair timing labels/ownership: call the old GPU quantity `executor_command_buffer_envelope_ms`; preserve submission IDs/timestamps and report completion cadence/overlap separately. Keep historical fields/schema versioning rather than silently changing their meaning. Fix signed gap balance and real serialization measurement.
3. For GPU cost cuts, use a Metal System Trace or supported encoder timestamps to separate draw attachments, depth/color resolves, and drawable presentation, retaining 2x/MSAA and positive display evidence. Do not select an MSAA reduction or claim bandwidth/fill dominance from this aggregate.

Raw calculations and workload windows: `out/native-cpu-gpu-review-20261116/comparison.json`. All original artifacts remain unchanged.
