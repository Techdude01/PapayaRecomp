# Amazon ARM64 queue-wait A/B — 2026-11-11

**REJECT.** `native_x_renderer_arm64_spin_hint=true` was 0.6516 ms slower
on mean interval in the requested single matched pair. The default remains
false. No additional pair or other candidate was run.

| Metric | A: OS yield, flag false | B: hardware hint, flag true |
| --- | ---: | ---: |
| Mean interval | 12.5286 ms | 13.1802 ms |
| Median | 12.3880 ms | 13.3987 ms |
| p95 | 17.3088 ms | 17.2863 ms |
| p99 | 22.3058 ms | 20.1184 ms |
| Captured frames | 1800 contiguous | 1800 contiguous |
| Draws/frame | 1512 | 1512 |
| Failed/compiling/undrawn draws | 0 | 0 |

The tail improvement does not overturn the mean/median regression or satisfy
the ≥1 ms gain acceptance policy. This result does not identify why the altered
wait policy is slower; no new profiling or spin-limit tuning was performed.

## Reproduction and validity

```sh
cmake --build out/build/mac-arm64-release --target cosmic_destruct -j 6
tools/run-game run amazon-spin-control
tools/run-game run amazon-spin-hint
tools/run-game compare out/runs/20261111T234445Z-amazon-spin-control-15ae14 out/runs/20261111T234625Z-amazon-spin-hint-245afb
```

The managed comparison reports no validity issues and exactly one changed cvar.
Both arms use the same verified package inputs, driver, configuration, game and
replay hashes. The managed cooldown was enforced. Both are on AC power, 720p
internal rendering into actual 2560×1378 output, SMAA, async submission,
attribution/tracing/sampling off and tree early-Z flag false. The effective
queue-wait flags are confirmed by `[NXR_QUEUE_WAIT_POLICY]` in each run's log.
No ordering, spin limits, signal gates or guest logic changed.

Independent `system_profiler SPDisplaysDataType -json` captures before and after
show the main G274QPF E2 at 2560×1440 @ 120.00 Hz and the internal screen at
1512×982 @ 120.00 Hz. These records are retained separately; the runner's own
`display_refresh_verified=false` field was not retrospectively rewritten.

Artifacts:

- Control: `out/runs/20261111T234445Z-amazon-spin-control-15ae14/`.
- Candidate: `out/runs/20261111T234625Z-amazon-spin-hint-245afb/`.
- Combined verdict, gross pixel checks, frame hashes and display-mode evidence:
  `out/amazon-spin-wait-20261111/result.json`.
- Reproducible evaluation: `out/amazon-spin-wait-20261111/evaluate.py`.
- Each run retains `frame.ppm` and converted `frame.png`, 2560×1378. Both are
  approximately 4.53% black pixels and 0% near-solid-magenta pixels; neither is
  a gross black/pink presentation failure. Fine visual verdict remains human.

The current runner comparison was used because the legacy `bench-verdict`
expects `cosmic-frame-audit.csv`/`result.json` from the retired runner format.
No synthetic benchmark files were substituted for the managed artifacts.

## Supporting changes

Added named control/candidate profiles, per-run end-window frame retention,
effective flag confirmation and candidate registration in the managed comparator.
The only NativeX source change is a one-time startup log, present in both arms;
patch and hash are recorded in `external/nativex/provenance.json`.
The game build and all 35 runner tests passed, including flag confirmation,
comparison isolation and capture-path ownership.

Next candidate from the CPU audit: gate debug-only register metadata lookup
behind enabled debug logging. It was not implemented or benchmarked here.
