# Native 1440p Metal trace results — 2026-11-16

## Outcome and provenance

One requested saved-input replay was launched with `tools/run-game run metal-native-1440p-gpu-trace`: fixed scale 2, 180 Hz cap, unchanged MSAA/guest logic, bounded hidden run, normal GPU fast path. The runner attached one eight-second Metal System Trace plus its existing bounded CPU sampler at heavy gameplay (start frame 6359, owned PID 18966). No replacement game run was launched.

Run: `out/runs/20261116T133032Z-metal-native-1440p-gpu-trace-684226`.

The recording initially FAILED to save because the data volume filled. Instruments returned 17 and the runner could not publish summary.json. The original manifest remains failed; do not cite valid_capture=true for this run. The original raw .ktrace survived. After removing superseded task-created test scratch, it was imported successfully into `recovered-metal.trace`, then exported to `gpu-intervals.xml`. `trace-recovery.json` records raw capture hash/size, original failure, owned PID and recovery provenance. The recovered bundle/export and final offline evidence are preserved. The task-owned raw temporary was removed only after recovery, restoring disk headroom. No saved benchmark controls were deleted.

All three phase PNGs were retained: title/menu, gameplay-first and gameplay-later (capture exit 0). A positive window receipt also exists. These confirm evidence capture, not a new human fine-fidelity verdict. Tracing, CPU sampling, disk pressure and an observed Metal HUD blit make these timings diagnostic, not clean performance evidence.

## Measured GPU stage costs

The exported trace contains 459 executor buffers, 456 presentation buffers and 30,421 top-level Active intervals for PID 18966 over an observed 8.457-second window. Filter: state=Active, event-depth=0, exact owned PID. Window-edge buffers can be partial.

Each number below is summed Active time for that label/channel divided by 459 observed executor buffers. It is an approximate stage cost per executor buffer, not exclusive wall time per frame. Group labels identify attachment dimensions and sample counts, not individual game effects or shaders.

| Pass group | Hardware stage | Active ms / executor buffer |
| --- | --- | ---: |
| Draw 2560x1440, 2 samples | Fragment | 2.929 |
| Draw 2560x1440, 1 sample | Fragment | 2.526 |
| Color resolve 2560x1440, single-sample | Compute | 1.312 |
| Draw 640x360 | Fragment | 0.644 |
| Depth resolve 2048x2048 | Compute | 0.621 |
| Clear 2560x1440, 2 samples | Fragment | 0.570 |
| Display scale/gamma | Fragment | 0.528 |
| Combined depth 2560x1440 / color 2560x768 resolve | Compute | 0.526 |
| Clear 2560x1440, 1 sample | Fragment | 0.375 |
| Depth resolve 2560x1440, 1 sample | Compute | 0.277 |
| Color resolve 2560x672, 2 samples | Compute | 0.184 |
| Color resolve 640x360 | Compute | 0.183 |

Two large draw groups alone contribute about 5.455 ms of Fragment Active time per observed executor buffer. That is the largest measured area, followed by the full-resolution color resolve. Clear work remains measurable (~0.945 ms Fragment Active across the two full-size clear groups). Display scale/gamma is smaller than those main targets.

Whole-channel unions: Fragment 3586.559 ms, Compute 1424.214 ms, Vertex 225.627 ms. Union across all three channels is 4835.795 ms, versus their sum 5236.399 ms: the stages overlap. Normalized channel unions are ~7.814 ms Fragment, 3.103 ms Compute and 0.492 ms Vertex per executor buffer; their non-additive all-channel union is ~10.535 ms. These are observed Active intervals, not PMU utilization/bandwidth counters. The small `libMTLHud_BlitToDrawable` group contributes ~0.043 ms Fragment per executor buffer and is instrumentation-related.

The compute export contains named color/depth resolves, including guest-memory scatter and retained sampling output. The largest color group has 1849 intervals (~4.03 per executor buffer); the smaller 640x360 color group has 3202 (~6.98). Interval splitting/combining means these counts are not an exact API call count. A combined depth/color label cannot be split into separate costs from this table. No separately named transfer/blit GPU stage was identified; this does not establish zero transfer cost.

Shader depth-write/discard/early-depth-test contributions are NOT attributed by this trace. The current translator preserves `pixel_writes_depth` and guest alpha-test behavior, but these are not joined to timed encoder identities here. No fill-rate-versus-bandwidth diagnosis, speculative alpha/depth modification or MSAA reduction is justified from these aggregate labels.

## Timing summary repair

`tools/metal-timing-summary` now reads gpu-census.jsonl and emits `gpu_submission_streams.executor` and `.presentation` separately:

- Executor records are selected by original guest frame IDs from the selected CPU window, not their ring-reclaim observation row.
- Presentation records are selected by timestamp overlap with that executor window. Presentation and guest ID namespaces are never equated.
- Each stream reports buffer count, mean/summed envelope, geometric union, completion spacing and adjacent overlap counts. Missing census/timestamps and one-buffer spacing are explicit.
- `--tail N` selects the final eligible intervals. Historical GPU fields remain compatible and retain their old meanings. Completion cadence is not displayed FPS; geometric envelope union is not hardware busy time.

The corrected tool reproduces the previous bcb29f executor-only spacing of 6.342 ms, rather than the erroneous mixed-stream 3.613 ms.

For this diagnostic run's final 100 guest intervals (after the profiling capture), interval mean is 11.731 ms. Available matching executor records (99) have a 27.753 ms mean buffer envelope and 11.896 ms completion spacing; all 98 adjacent pairs overlap. Presentation buffers in the same timestamp window have 1.327 ms mean envelopes and 11.874 ms spacing. The long envelope versus shorter cadence remains consistent with pipelining. These perturbed post-trace rows are not a clean benchmark or a direct match to the earlier traced window.

## Optimization priorities supported by this trace

1. First identify the shaders, render state and overdraw inside the two full-size draw groups. Their Fragment stage cost dominates. Preserve authentic depth writes, discard/alpha tests, guest order and MSAA. Narrow to an exact expensive pass before proposing an early-Z or shader change.
2. Optimize full-size color resolves: about 1.31 ms Compute Active per executor buffer in the largest group, with additional depth/partial/small resolves. Investigate redundant work/packing/layout and fusion only where producer/consumer ordering and required guest-RAM scatter remain correct. Do not simply skip writebacks or unsupported draws.
3. Audit remaining full-size explicit clears (~0.94 ms Fragment Active) for legitimate load-action/deferred-clear opportunities, preserving partial rectangles, aliasing and aspect lifetime. Existing coalescing already handles some clears.
4. Lower priority: display composition (~0.53 ms Fragment Active) and vertex-stage work. Their measured totals are smaller.

No game rendering optimization was applied in this task. Next changes should pass the offline native-1x/2x gate before a same-resolution saved-baseline verification; trace timings must stay separate from clean A/B acceptance.

## Verification and artifacts

- Timing summary tests: 3 pass (overlap, stream separation, legacy capture filtering). Combined timing Python suites: 4 pass. Runner tests: 58 pass. `git diff --check` clean.
- Run plan: `out/native-cpu-gpu-review-20261116/trace-plan.json`.
- Exact recording/import/export commands and exit information: original run manifest, metal-trace-command.log, trace-recovery.json, and logs in `out/native-cpu-gpu-review-20261116/`.
- Durable trace: run `recovered-metal.trace`; raw GPU table: `gpu-intervals.xml`; stage groups: `gpu-attribution.json`; corrected CPU/census tail: `corrected-tail-summary.json`.
- Reproduction parser: `out/native-cpu-gpu-review-20261116/analyze_gpu_intervals.py`.
