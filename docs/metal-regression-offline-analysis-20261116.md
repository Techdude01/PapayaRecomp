# Offline analysis of the Metal CPU/frame-time regression

## Finding

The approximately 2.4 ms heavy-gameplay slowdown is real in the saved logs and
already exists in the newer control with both new switches disabled. It is
spread across draw, clear, resolve and time outside the executor. Workload
counts are nearly identical. The logs do not establish the exact cause, and
they do not support a 260–370 FPS GPU-capacity claim.

This investigation launched no game and modified no renderer or SDK source.
Calculations and verbatim selected records are saved under
out/offline-metal-regression-20261116/; analyze.py regenerates comparison.json.

## Compared runs and matching rules

- Saved baseline f02576: out/runs/20261115T195047Z-metal-resolve-verification-f02576.
- New control 92a761: out/runs/20261116T013347Z-metal-resolve-verification-92a761.
- New candidate 9665d3: out/runs/20261116T013916Z-metal-resolve-verification-9665d3.

All have the same trace SHA256, game SHA256 and saved runtime TOML hash,
120 Hz guest mode, nominal 1x scale and AC power. CLI overrides differ: census
and deferred clears off in control, on in candidate. Those settings are not
fully represented by the runtime TOML hash alone.

Actual phase PNG sizes: baseline 3024x1898; both new runs 2560x1410. PNG window
dimensions are not proof of exact GPU attachment dimensions, but presentation
configuration is not fully matched. Driver name/pin alone is not a measurement
of native Metal work.

The application hash changes in all three runs. librexruntime changes between
baseline and new control and stays the same for control/candidate. This is a
confound, not proof the runtime caused the regression: a changed library hash
does not identify a hot-path source change, and current SDK changes include
non-hot-path code. libxenos and libvulkan hashes are unchanged. Current CMake
flags are Release/-O3; archived flags for each binary are not available.

## Final 100 complete gameplay frames

| Metric | f02576 | 92a761 | 9665d3 |
|---|---:|---:|---:|
| Frame IDs | 8180–8279 | 7460–7559 | 7580–7679 |
| Interval ms | 10.2267 | 12.6668 | 12.6159 |
| Reciprocal-mean guest FPS | 97.78 | 78.95 | 79.27 |
| Draw CPU ms | 4.5387 | 5.2956 | 5.3637 |
| Clear CPU ms | 1.9154 | 2.2888 | 2.1482 |
| Resolve CPU ms | 1.1967 | 1.5874 | 1.6565 |
| Outside executor ms | 2.4521 | 3.3212 | 3.2747 |
| Executor GPU elapsed ms | 7.5528 | 9.8564 | 9.6745 |
| Draws/frame | 286.80 | 286.36 | 286.74 |
| Primitives/frame | 96,579.60 | 96,514.52 | 96,577.40 |
| Resolves/frame | 16 | 16 | 16 |
| RectClear calls/frame | 8 | 8 | 8 |
| Clear commands/frame | 8 | 8 | 8 |
| EDRAM words touched/frame | 17,670,400 | 17,670,400 | 17,670,400 |
| Full guest hash bytes/frame | 9,981,337.60 | 9,951,600.64 | 9,978,880.00 |
| Synchronous flushes/frame | 0 | 0 | 0 |

Parents include child times; GPU spans overlap CPU. Candidate minus baseline
interval is +2.3892 ms, spread approximately +0.8250 Draw, +0.2328 Clear,
+0.4598 Resolve, +0.8226 outside, with other scopes accounting for the remainder.
No increase in scene draw/geometry work explains those differences.

## It is not only a final-window artifact or ongoing accumulation

Define heavy onset as the first 25 consecutive completed frames with at least
230 draws each. Onsets are 4567, 4604 and 4606 respectively. Use onset+41..140:

| Metric | f02576 | 92a761 | 9665d3 |
|---|---:|---:|---:|
| Draws/frame | 288.50 | 288.59 | 288.57 |
| Interval ms | 10.290 | 12.581 | 13.171 |
| Draw CPU ms | 4.538 | 5.282 | 5.505 |
| Clear CPU ms | 1.931 | 2.401 | 2.323 |
| Resolve CPU ms | 1.212 | 1.488 | 1.646 |
| Outside ms | 2.456 | 3.218 | 3.496 |
| Executor GPU elapsed ms | 7.608 | 3.280 | 3.147 |

The slowdown is visible near heavy-scene entry. Over each run's last four
100-frame blocks, intervals fluctuate with workload rather than monotonically
grow: baseline 9.91/10.29/10.12/10.23 ms; control
13.00/12.19/12.74/12.67 ms; candidate 12.90/12.22/12.96/12.62 ms.
This evidence does not suggest a fresh unbounded CPU accumulation in that tail.

## Why the previous GPU/FPS claims were misleading

All-complete-frame means include many title/menu frames. Baseline has more
gameplay frames before replay completion (8160 presents versus 7440/7560),
so those distributions do not represent the same gameplay mixture.

The ~5.16/3.71/3.79 ms GPU figures are whole-replay means, while ~98/79/79 FPS
are heavy-tail figures. Using one to explain the other mixes phases. The
new-run GPU elapsed span itself changes from ~3.2 ms near entry to ~9.7 ms at
the tail while the CPU interval is already ~12–13 ms in both windows.
Elapsed command-buffer duration is not isolated GPU active time, excludes
separate presentation work, and cannot establish a hardware FPS ceiling.

Direct full-replay means after five initial presents are 89.91, 82.53 and
82.34 guest FPS, not the quoted 104.17/98.02/97.65. An alternative selection
could produce other numbers, but its frame set must be supplied explicitly.

## What the new features actually establish

Control versus candidate tail improvement is 0.0509 ms (~0.4%), with mixed
scope changes and two feature switches changing together. That is not evidence
of a meaningful optimization gain. Eight RectClear calls persist, and the
EDRAM work count is identical. It does not prove no full clear ever merged,
but it shows the dominant repeated rectangle work was not removed.

Current-source inspection found gaps in GPU evidence collection:

1. SnapshotFrames and DrainCompletedSubmissions have no production exporter
   callers; only tests drain/snapshot. No census artifact was saved in these runs.
2. Draw census calls use frame ID 0 while executor BeginFrame/EndFrame use
   timing_frame and submission records use batch_id. Those are not a reliable
   common frame identity. BeginFrame can also be called per BeginTiling rather
   than once per complete guest frame. Source is current, not an archived proof
   of every run's exact compiled code.
3. Several resolve/clear/crop encoder creation paths need complete census audit;
   labeling a subset cannot establish total pass cost.
4. Current runner starts CPU/Metal tracing only after intervals.csv has 32 rows.
   These native Metal runs have frame-timing.jsonl and no intervals.csv, so
   merely enabling profile trace settings will not capture the desired scene.

These gaps make another uninstrumented run unhelpful for attribution.

## Ranked next work

1. Diagnose shared new-build/runtime or execution-environment slowdown using a
   heavy-scene thread profile. No old runtime binary/source snapshot is present
   in these run directories, so an exact runtime source bisection cannot be
   reconstructed from hashes alone. Do not roll back arbitrary SDK work.
2. EDRAM updates remain ~3.33 ms aggregate across parent scopes, versus 3.00 ms
   before. Preserve scalar equivalence but investigate bulk known-word updates,
   row/tile handling and memory traffic. This is real baseline overhead, not a
   newly increased word count or evidence of leaking history.
3. Identify Draw setup/encoding and outside-executor stacks. "Outside" is a
   residual elapsed interval, not proof of guest spinning or active CPU time.
4. Fix census identity/export before deciding on GPU pass work. Candidate census
   overhead is not the sole cause because the disabled control is also slow.

## One combined diagnostic run, after capture prerequisites

Do not spend separate runs collecting each missing item. Prepare one bounded
hidden runner profile with the existing trace and fixed actual drawable/render
dimensions. Preserve the existing candidate settings explicitly; do not change
renderer behavior to make timing look better.

Required prerequisites before launch:

- Export bounded census and completion records using immutable submission,
  guest-frame/present and reset identity; retain diagnostics after process exit.
- Trigger capture from frame-timing.jsonl heavy-scene progress for native Metal,
  not intervals.csv. Wait for warmed stable >=230-draw gameplay, then capture
  approximately eight seconds using Metal System Trace plus Time Profiler if
  supported. Record a precise frame/time range and trace attach/save status.
- Runner must not stop on the current 100-present replay tail before the sample
  interval finishes. Keep an overall finite timeout and current owned PID cleanup.
- Archive per-thread stacks (guest/capture/render/UI), labeled GPU encoders,
  presentation submissions/display events, clock/thermal or scheduling evidence
  if available, actual dimensions/MSAA, build identities and phase captures.
- If Metal tracing lacks permission, retain the CPU sample and census from the
  same run and mark only missing GPU attribution unavailable. Do not auto-launch
  a second run. Do not label traced timings a clean performance benchmark.

The offline evidence supports this targeted capture plan. It cannot assign the
regression to one exact function or prove a GPU optimization win yet.
