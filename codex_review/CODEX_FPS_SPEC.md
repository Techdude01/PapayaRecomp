# Suggested FPS measurement amendments

Optional companion to
[CODEX_FPS_SPEC.md](../out/fps-next-20261027/CODEX_FPS_SPEC.md).
See [scope](README.md). Historical baseline claims and line numbers are dated;
timestamps and async-submit support now exist in the inspected code.

## Verify the experiment before spending replay time

1. Give every experiment a unique directory/run ID. Never overwrite prior
   `hoist-1x-a1.*` or `c5-on-hoist-1x-a1.*` artifacts. Save exact commands,
   generated TOML, receipts, results, logs, CSVs, captures and their hashes.
2. Specify all material cvars explicitly, including OFF values. Compare the
   intended arm, generated configuration, startup effective values, and runtime
   activity. Treat a contradiction as an invalid comparison, not an anomaly
   to explain from frame time.
3. Before launch, verify same loaded executable/runtime/plugin hashes, resolution,
   diagnostics, cache policy, input trace and intended scene in both arms.
   Do not stage binaries or change source during another worker's experiment.
4. Dry-run the actual commands first. For Option A, A must explicitly request
   hoist OFF and B ON. For C5, both request hoist ON and differ only in C5.
   Do not use labels generated from the arm letter as proof of effective state.
5. Respect the requested run count. A/B can screen a large effect; small effects
   need repeats beyond observed control variation. ABBA reduces some order
   effects but cannot repair mismatched scenes. Honor cancellation and skipping
   decisions; do not leave an unrequested second pair queued.

## Workload identity

Use draws/resolves and guest scene/camera/state as matching evidence. Historical
1256 and later 1262 counts are different workload versions, not universal
constants. Other current files show 1270 and 1258 draws; explain diagnostic
draws separately if they cause the difference. Compare per-frame distributions,
not just equal averages. Pass count is an optimization outcome and is expected
to change when hoisting succeeds; do not require identical pass counts.

The human poll-based input trace diverges at slower rates. `input_replay_complete`
only proves replay completion. Until a matched 1440p scene exists, label it
unvalidated for comparative performance. Do not change guest delta time, skip
work, or force branches to manufacture comparability. Evaluate existing
deterministic capture/replay capabilities before proposing new harness work.

## Timing and headroom

- Validate 1,000 contiguous frames in 10000–10999, no duplicates or gaps, query
  frame IDs/lag, and timestamp validity/coverage. Missing values remain missing,
  rather than becoming zero or being silently dropped from a supposedly full
  window. Inspect query exhaustion and capture-induced flushes.
- Explain `gpu_submit_ms` versus `gpu_frame_ms`: sum of submission durations,
  first-to-last span, or another definition. Neither is CPU `vkQueueSubmit`
  duration. Gaps, queue contention, presentation and pacing can affect spans.
  Timestamp/swap agreement alone does not prove all useful GPU work is timed.
- Report GPU mean/p50/p95/p99/max and fraction exceeding 16.67 ms, along with
  CPU wall, pre-wall waits, swap intervals and one/two/three-vblank bins.
  State the nominal 60 Hz binning assumption; host paint frequency is separate.
- Near refresh saturation, GPU execution and tail reduction can be useful even
  if guest swap mean stays near 16.67 ms. Do not claim headroom from a shorter
  fence wait alone, or add overlapping timers as if they were disjoint work.
- Compare runs with identical instrumentation. Heavy provenance captures belong
  in a separate matched correctness pass if they measurably perturb timing.
  Record cache/thermal policy; long cooldowns are a policy choice, not evidence
  that workloads or thermal states match.

## Captures and reporting

Capture 10200, 10500, 10800 and 11001 when useful, saving job/frame/config/hash
identity. Avoid shared `/tmp/frame_*.ppm` names without per-job provenance.
Check image dimensions, full payload length and scale before numerical diffs.
For each capture report whole-image differences and differences outside a
documented animated region. An ROI is an explained exception, not permission
to hide a new regression there. Derive any scale-2 mapping explicitly.

Numerical equality describes sampled output only. Do not claim face acceptance
or general visual correctness from it; the user judges face/body/eye fixes.
Use 1× by default for face mechanisms and do not start visual verdict loops.

Require outer and nested cleanup verification, replay completion, retained
artifacts, and an explicit valid/invalid/diagnostic verdict for each arm. Record
the exact next unresolved contract. No default promotion follows automatically
from a promising average, a simulator test, or a single matching screenshot.
