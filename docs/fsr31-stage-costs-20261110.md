# FSR temporal stage costs — 2026-11-10

One hidden diagnostic completed and its owned game process was stopped. Launch
to runner cleanup was 87.58 seconds, within the requested 120-second limit.
No second run or driver change was performed.

Run: `20261110T130512Z-level-fsr-cost-720to1440-ee6b96`.
Profile: `level-fsr-cost-720to1440`; 100-second timeout, pinned KosmicKrisp,
120 Hz requested, async enabled, reserve 256 MB, FSR performance 720-to-1440,
frame generation disabled. The named profile resolves its attribution directory
inside that run's diagnostics directory. Attribution is limited to temporal
stages at renderer frames 6000–6599; normal profiles keep attribution disabled.

## Measured CPU recording cost

Every stage has 600 complete frame records. Wall time and thread CPU time are
reported separately in `diagnostics/temporal-stage-summary.json`.

| Stage | Wall ms/frame | Thread CPU ms/frame |
| --- | ---: | ---: |
| FSR dispatch recording | 0.1984 | 0.1958 |
| Rejected geometry masks, ~4.97 calls/frame | 0.0589 | 0.0560 |
| Camera motion pass recording | 0.0236 | 0.0230 |
| Object-motion replay recording | 0.0177 | 0.0173 |
| Reactive-mask composition | 0.0138 | 0.0135 |
| Depth copy recording | 0.0135 | 0.0132 |
| Upscaled output copy recording | 0.0064 | 0.0061 |

The measured scopes total about 0.332 ms of renderer-thread wall time/frame.
This is not total renderer CPU work, worker-thread driver submission work or
GPU execution time. Camera scope covers constants upload and camera-motion
pass recording, not all preceding camera estimation/algebra. The geometry scope
includes eligibility/pipeline preparation and recording. These scopes do not
explain an approximately 12 ms frame through CPU recording overhead alone.

## GPU measurement unavailable

At initialization, the pinned driver reports unsupported timestamps. Attribution
explicitly logs `GPU duration queries unavailable`; the GPU CSV has no measured
stage rows. No GPU stage durations are inferred from CPU values or explicit
fence-wait counters. A Metal trace is required to separate FSR compute, motion
rasterization, masks and attachment transitions on this driver. GPU labeling
hooks are present but this profile leaves labels off; it did not capture a trace.

The normal capture contains 1200 contiguous rows, frames 5689–6888, about 349
draws/frame, zero failed/compiling draws or drawn mismatches. Its mean 14.137 ms
is diagnostic only. `valid_capture=false` is the runner's clean-capture gate for
attribution being enabled, not a missing stage CSV or a claim of clean A/B
performance. No gain/regression is established by this run.

## Recorded changes and validation

The opt-in attribution system now recognizes seven temporal CPU stages and
matching non-nested GPU work segments. A temporal-only switch suppresses the
ordinary per-draw inventory, shader dumps and non-temporal scope clocks/queries.
Stage queries are only issued when the device advertises support; no timers are
compiled out or fabricated. Recording-stage CPU scopes remain available without
GPU timestamps. The named diagnostic uses a per-run directory placeholder that
the runner resolves before writing arguments and manifest settings.

Game files verified; game and motion/FSR host targets built and passed. All 27
tooling tests passed. Incremental imported-source patch and provenance:
`patches/nativex-fsr-stage-timing-20261110.patch` and
`external/nativex/provenance.json`. Root runner/profile edits are separate.
