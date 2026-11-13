# FSR candidate Metal trace — 2026-11-10

One authorized hidden run: `20261110T133524Z-level-fsr-metal-720to1440-c9c090`.
The game stopped after 89.78 seconds, within the requested 120-second limit.
The 8-second Metal System Trace completed successfully (xctrace exit 0); trace
saving finished after the game had exited. No renderer/driver defaults changed.

## Findings

Target process: cosmicR PID 50323. Analysis trims 0.5 seconds from both edges
of the exported target GPU interval range, leaving a 7.364-second window.
Overlapping intervals are unioned, never blindly summed.

| Metric | Observed |
| --- | ---: |
| Target GPU busy / analysis window | 88.04% |
| All-process GPU busy / same window | 88.86% |
| Interior Metal frame groups | 586 |
| Mean target GPU active union / group | 10.931 ms |
| Median target GPU active union / group | 10.676 ms |
| p95 target GPU active union / group | 12.201 ms |
| Mean fragment-channel active union / group | 6.881 ms |
| Mean compute-channel active union / group | 3.496 ms |
| Mean vertex-channel active union / group | 0.559 ms |
| Mean fragment-associated encoder IDs / group | 63.54 |
| Mean compute-associated encoder IDs / group | 4.47 |

Channels can overlap; channel durations must not be added as serial stages.
Metal frame-group IDs are not matched to NativeX CSV frame IDs. These are
GPU activity measurements, not a clean frame-time/FPS benchmark.

655 recorded application intervals of Wait for Next Drawable average 4.185 ms
(median 4.386, p95 9.030). These waits can overlap GPU execution and are not added
to GPU activity. Their presence does not independently establish refresh
throttling versus resource/backpressure waits.

## Attribution limit

Despite enabling the existing temporal debug-group labels, the export contains
zero `temporal_` labels and zero application-encoder rows. Object-label, GPU,
application-event and application-interval tables were exported and checked.
Therefore this capture cannot identify exact FSR-dispatch, object-motion,
geometry-mask, copy or individual postprocess GPU durations. Compute includes
FSR and any other compute work; fragment includes scene, motion/mask and later
raster passes. Neither bucket is attributed exclusively to FSR or its masks.
Encoder counts identify GPU encoder IDs, not one shader dispatch or guest draw.

This is consistent with the preceding CPU diagnostic: the explicitly measured
temporal recording scopes total only about 0.332 ms/frame, while substantial
GPU work remains. FSR is inserted before guest postprocessing: reducing the
main scene to 720p does not reduce every pass after the upscale to 1440p.
The trace supports investigating GPU compute and fragment/pass costs, but it
does not prove which specific shader or attachment transition is responsible.
A validated encoder/pass mapping is needed before choosing a GPU-stage fix.

## Capture and artifacts

Pinned driver, async on, reserve 256 MB, FSR performance 1280x720 to 2560x1440,
frame generation off. Profile requests 120 Hz. The interval CSV contains 1200
contiguous frames, 6060–7259, 347–351 draws/frame, no failed/compiling draws and
no drawn mismatches. Its mean 12.524 ms is perturbed diagnostic evidence only.
The runner's `valid_capture=false` reflects enabled attribution, not a failed
trace: manifest status is captured and trace returncode is zero.

Artifacts within the run directory:

- `metal.trace`, `metal-trace-command.log`: saved trace and exact command/result.
- `metal-toc.xml`, `metal-data.xml`: exports used for analysis.
- `analyze-metal.py`, `metal-analysis.json`: reproducible interval unions,
  channel groups and distributions; no timestamp/GPU numbers fabricated.
- Manifest, build identity, settings, logs and CPU attribution CSVs.

## Runner change

`level-fsr-metal-720to1440` is the named 8-second trace profile, with a 100-second
game timeout. Once capture is complete and the trace recording window has had
time to finish, the runner stops its receipt-owned game before waiting for
Instruments to save. It records `game_stopped_at` separately from final runner
completion. The bounded trace-save wait does not extend the game's lifetime.
Existing managed lifecycle regression now exercises a pending trace and checks
that game stop occurs before trace wait. All 27 tooling tests pass.
