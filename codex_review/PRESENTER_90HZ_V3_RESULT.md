# Presenter skip at 90 Hz using the existing v3 baseline

2026-10-28. The user requested testing the earlier presenter fix above the
60 Hz pacing limit, and reusing a single saved baseline instead of rerunning
controls for every experiment. Only one additional run was launched.

## Reference and comparison

| | Saved baseline | New comparison |
| --- | --- | --- |
| Job | `ba344372be864e8fbbe3d4a8c09defc0` | `9287081bb652422bbda770aee2635979` |
| Presenter skipping | ON | OFF |
| Input | v3 | Same v3 |
| Guest video mode | 90 Hz | 90 Hz |
| Measured frames | 4000–4499 | 4000–4499 |
| Verification frame | 4500 only | 4500 only |

Both used native 1× guest rendering, hidden/muted execution, async submits,
hoisting and C5 ON, and periodic captures OFF. Executable/runtime/plugin
identity was unchanged and checked against the retained tuple; the plugin
hash also matches each original per-run receipt. Per-run older receipts lack
runtime/executable hashes, so the baseline manifest explicitly documents when
those checksums were preserved rather than inventing a contemporaneous receipt.

## Results

| Metric | Skip ON baseline | Skip OFF |
| --- | ---: | ---: |
| Guest swaps/s, reciprocal of mean interval | **74.49** | 70.32 |
| Swap mean ms | **13.424** | 14.221 |
| Swap p95 / p99 ms | 22.359 / 23.131 | 22.639 / 30.613 |
| GPU frame mean ms | **13.363** | 13.801 |
| GPU frame p95 / p99 ms | 18.224 / 19.522 | 19.708 / 22.235 |
| CPU wall mean ms | 8.098 | 9.108 |
| Nominal single-90-Hz-vblank interval bin | 79.2% | 75.4% |
| Actual presenter paints per guest publish, sampled interval | **1.000** | 1.523 |
| Draws/frame | 545.242 | **583.410** |
| Successful resolves/frame | 17 | 17 |
| Main passes/frame | 47.636 | 49.082 |
| Hoist fallbacks/frame | 1.084 | 1.948 |

The raw throughput is about 5.9% higher with skipping ON, and its GPU mean is
0.438 ms lower. **This does not establish a 5.9% presenter speedup:** the OFF
run has about 7% more draws, and corresponding draw counts differ in 262 of
500 rows. Draw-count variation and other workload differences can explain
part or all of the measured change. This is also one short window per setting,
not a repeated noise characterization. Timing rows were contiguous in both.

The mechanism remains demonstrated: fewer actual presenter submissions per
publish with skipping enabled. No renderer behavior was changed for this test.
The result supports further interest in the fix at 90 Hz, but does not resolve
the matched-scene acceptance gap or justify default promotion on its own.

Only the two frame-4500 images were used for numerical comparison. They differ
at 871,035 of 921,600 pixels, with mean absolute channel difference 6.445 on a
0–255 scale. No animated ROI exemption was applied. No face/body/eye judgment
or general visual acceptance follows from that comparison.

Both runs reached frame 4500, reported outer and nested cleanup true, and
stopped before consuming the full 7490-poll v3 trace. They are bounded prefix
runs, not completed input replays. The bridge was idle afterward, and the
saved launch configuration still specifies 90 Hz.

## Reusable baseline policy and evidence

The user preference is now recorded with the preserved baseline:
[v3-90hz-4500 baseline](../out/perf-baselines/v3-90hz-4500/README.md).
It retains the build tuple, CSV, config, original receipts and verification
image. Reuse it as the standing reference without silently rerunning controls
or extending to ABBA.

Check settings and workload for later comparisons. After a build or scene
change, this baseline can still serve as historical reference; identify that
limitation rather than labeling it a matched same-build A/B. A baseline file
does not eliminate run-to-run variation or make different workloads equal.

New comparison evidence:
[comparison.json](../out/presenter-90hz-v3-20261028/comparison.json) and
[skip-off artifacts](../out/presenter-90hz-v3-20261028/skip-off/).

Exact new-run command:

```sh
uv run --no-project ../cosmicR-gpu-runner/tools/replay-ben \
  --fps-audit --fps-audit-start 4000 --fps-audit-end 4499 \
  --capture-frame 4500 --refresh-rate 90 --scissor-render-area \
  --env MVK_CONFIG_SYNCHRONOUS_QUEUE_SUBMITS=0 --duration 240
```

Omitting `--present-skip-unchanged` writes an explicit false value to the saved
audit TOML; the prior baseline's TOML records true. No baseline was rerun.
