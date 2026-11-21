# Running and benchmarking cosmicR

Use **`tools/run-game`** for routine play, replay, diagnosis and candidate runs. It uses the
existing app packager/launcher; it does not introduce another renderer or change gameplay.
Historical commands in dated research notes describe past experiments, not today's runner API.

## Start here

`tools/run-game run launcher` opens the pre-launch settings UI. It remains open
without a timer and starts no guest until Play verifies the selected game files.
Play, Video and Game Files share the product settings store. Existing direct-play
and managed diagnostic profiles bypass this UI explicitly. Normal app launches
also open settings; the user verified startup and game entry. Offline startup
contract tests and all three ImGui pages pass.

The current accepted baseline enables AA scratch reuse and vertex batching,
keeps descriptor filtering and tree early-Z off, and reserves 1536 MB of device
memory. Current `amazon-next-*` performance profiles use a user-requested 180 FPS
guest cap. The older 120 Hz profiles and experiment descriptions below retain
their historical purposes. Always inspect `tools/run-game plan <profile>` for
the actual resolved configuration. See [the accepted combination](aa-vertex-combo-20261112.md).

```sh
tools/run-game list
tools/run-game plan present-720p       # read-only: show resolved settings
tools/run-game run present-720p        # bounded hidden presentation diagnosis
tools/run-game summary latest
```

Build first when source changed:

```sh
cmake --build out/build/mac-arm64-release --target cosmic_destruct -j 6
```

Python 3.11+ is required; there are no Python dependencies. Existing tools use the system Python
entry point. If needed, run `uv run --no-project --python 3.11 tools/run-game list`.

## Profiles

Default driver selection is pinned by `tools/kosmickrisp-pin.json` and verified
by `tools/driver_pin.py`. Managed runs cannot inherit an older driver override;
they record the pin and verify the packaged hash and runtime revision. See
[the current Metal 4 candidate and new-level commands](nativex-memory-reserve-candidate-20261108.md).

For the current ~350-draw section use `level-1440p` and
`level-memory-1440p` (256 versus 512 MB device-local reserve, both async on).
`level-async-control-1440p` is the separate async-off control. The older ~799-draw
profiles remain historical scene profiles. Fence pooling targets the old Mesa
driver and is blocked with the current pin.

`level-metal-1440p` is a hidden diagnostic on the pinned Metal 4 driver,
native 1440p, async on, reserve 256 MB. After replay completion and at least
32 captured rows it attaches one eight-second Metal System Trace to the owned
game PID. It keeps `metal.trace`, the exact command and tracer status in the
run directory, waits for tracing to finish, and stops only its own game process.
The capture is 1800 frames with a 180-second timeout. Traced timings are not
clean benchmark evidence. Instruments recording permissions are required.

`level-fsr-720to1440` is the prepared FSR 3.1 Performance execution audit.
It requires actual 1280×720 to 2560×1440 dispatch/application evidence and
rejects fallback. It is diagnostic, with frame generation off. See
[repair status and remaining input-validation work](fsr31-720to1440-repair-20261109.md).
Runtime launch is pending the user's instruction to resume after requesting a stop.

The source of truth is `tools/run-profiles.toml`. A profile fixes refresh, resolution, visibility,
input mode, capture size, timer and experimental switches. Review `plan` before running a profile
whose name you do not recognize. Do not recreate profiles with environment variables or add
one-off `EXTRA_ARGS` to routine runner commands.

| Profile | Purpose | Input | Lifetime |
| --- | --- | --- | --- |
| `play` | Visible live play, fullscreen, requested 180 Hz | Controller | Unlimited; close the window yourself |
| `replay` | Visible recorded route for human inspection, requested 180 Hz | Recorded trace | Unlimited; close the window yourself |
| `baseline-720p` | Clean control, requested 120 Hz | Recorded trace | 600 captured frames; 120 s capture timeout |
| `present-720p` | Presentation phase timing, full attribution off | Recorded trace | 1200 captured frames; 120 s capture timeout |
| `submit-sample-720p` | One five-second CPU-stack sample of the owned process during the heavy scene; full attribution off | Recorded trace | 1800 captured frames; 120 s capture timeout |
| `acquire-720p` | Baseline plus 1000 us acquire wait | Recorded trace | 600 captured frames; 120 s capture timeout |
| `retire-720p` | Baseline plus retirement every four presents | Recorded trace | 600 captured frames; 120 s capture timeout |
| `commit-before-clear-720p` | Baseline plus SRV commit before pending clears | Recorded trace | 600 captured frames; 120 s capture timeout |
| `async-submit-720p` | Baseline plus FIFO driver submit/present worker and isolated command pools | Recorded trace | 600 captured frames; 120 s capture timeout |

The async candidate requires a matched rebuild for both arms. See
[ownership, limitations and handoff](nativex-async-submission-candidate-20261108.md).

The original 720p profiles described here used 1× / 1280×720 and SMAA. Current
defaults use FXAA, and native 1440p profiles explicitly select scale 2. Hidden profiles request a
2560×1440 window; macOS previously supplied **2560×1378** client output. The summary records actual
dimensions. These are the established 720p scene profiles, not the separate 1080p FSR 3.1 → 1440p
performance target. Add a verified FSR profile separately rather than silently changing this baseline.

Both previous shader/sampler cache experiments are explicitly off. Full attribution is explicitly
off, including presentation diagnosis, which uses only presentation boundary timings.
The existing alpha-coverage setting is pinned false consistently with the heavy-scene baseline.

Presentation aggregates cover fixed 600-present windows from launch. The summary aligns them
with renderer frame counters and the interval capture; `presentation_windows` labels partial
overlaps and `presentation_phases` contains only complete windows inside the captured scene.
Do not take the first two raw phase blocks from a log: those describe startup. A 1200-frame
capture generally contains one complete aligned 600-present aggregate, plus partial windows.
The same `present-720p` profile now includes nested flush/queue-submit timing. Parent rows include
their children; do not sum them. See `nativex-present-candidates-20261108.md` for interpretation.

`submit-sample-720p` uses the same diagnostic plus macOS `/usr/bin/sample` for five seconds at a
1 ms sampling interval. Sampling starts after at least 32 interval rows exist in the settled scene.
The PID comes from this run's launch receipt. Output is `cpu-sample.txt`, with the command/result
in the manifest and `cpu-sample-command.log`. The runner bounds and reaps the sampling process.
If attach permission is denied, report that failure; do not retry with an unrecorded tool or sudo.
The resulting frame intervals are diagnostic only. Stack counts are not GPU duration or a precise
CPU-time breakdown. Inspect the NativeXRenderer thread and preserve unresolved symbols as unknown.

## Inputs and prerequisites

### Amazon CPU/GPU profiling

For the isolated queue-wait benchmark, use `amazon-spin-control` followed by
`amazon-spin-hint`. Both use 720p internal rendering, requested 120 Hz, SMAA,
async submission and 1800 settled Amazon frames, with attribution off and the
tree flag off. Their only cvar difference is
`native_x_renderer_arm64_spin_hint=false|true`. Each retains `frame.ppm` inside
its own run. `[NXR_QUEUE_WAIT_POLICY]` confirms the effective flag at startup;
the managed comparison rejects a missing/wrong confirmation. Verify display
mode separately and retain gross visual checks before interpreting the result.

Per the later November 11 user decision, reuse saved control
`20261111T234445Z-amazon-spin-control-15ae14` for candidate-only trials until the
baseline actually changes. `amazon-register-debug` runs the default-off
`gpu_lazy_register_debug` candidate enabled, while leaving the wait hint and
tree flag off. Its recorded source/build delta and separate historical
comparison are documented in [the result](amazon-register-debug-20261111.md).
The strict same-build comparator remains strict; saved-A comparisons must retain
and explain expected build differences rather than rewrite old identities.

`amazon-metal-cpu-720p` replays the Amazon route at an explicit 1280×720
internal resolution, requested 120 Hz, SMAA and async submission. After replay
and settling it records one 15-second Metal System Trace with the additional
Time Profiler instrument. The trace and exact command stay inside its run.
It captures 1800 interval rows with a 120-second game timeout. Instruments
saving may finish after the owned game is stopped. This is diagnostic only.
The two Amazon Instruments profiles allow up to 300 seconds for trace saving;
the game still has its separate 120-second bound. Trace-save failure and runtime
CLI parsing errors invalidate the diagnostic and are retained in its artifacts.

`amazon-game-performance-720p` uses an eight-second Game Performance template
capture, which includes CPU samples and GPU hardware counters on the installed
Xcode. It otherwise retains the same route, render scale and driver. Counter
availability must be checked in the saved tables rather than assumed.
The November 11 capture exposed only a zero RT counter and unattributed GPU
intervals in that template. `amazon-metal-720p` is the focused eight-second
Metal System Trace fallback, without extra instruments; it retains the same
bounded save and guest lifetimes and supplied usable process GPU attribution.
See [the profiling report](amazon-profiler-20261111.md) for actual evidence and
limits. Do not infer counter or shader visibility from a template name.

`amazon-attribution-720p` uses the same route/rendering configuration and adds
a five-second CPU stack sample, presentation phase timing, and full CPU scopes
plus draw/shader inventory for renderer frames 5500–5559. The fixed range must
be checked against replay progression and actual draw counts after each run.
Its 1200-row interval capture is diagnostic; the inventory and CPU clock scopes
perturb execution. GPU duration queries and per-draw labels remain off. Keeping
this separate from the external trace avoids inventory overhead contaminating
the principal CPU/GPU scheduling capture. Both profiles retain hidden timers
and normal cooldown, game verification and driver identity checks.

```sh
tools/run-game plan amazon-metal-cpu-720p
tools/run-game run amazon-metal-cpu-720p
tools/run-game plan amazon-attribution-720p
tools/run-game run amazon-attribution-720p
tools/run-game plan amazon-game-performance-720p
tools/run-game run amazon-game-performance-720p
```

The actual output dimensions must come from the logs, not the profile name or
requested window size. These profiles investigate the existing 720p baseline;
they do not enable FSR or change the render resolution to 1080p.

- Build: `out/build/mac-arm64-release/`. Packaging happens automatically, using that exact bundle.
- Game: ignored `game/`; `tools/verify-game` runs before launch.
- Replay: `out/run-inputs/heavy-scene/input.trace`, configured in the profile defaults. The initial
  seed is a preserved copy of the established `out/nxr-diag/input.trace`, with origin/hash recorded
  beside it in `provenance.json`. The old trace remains untouched. Each run makes another private
  copy and hashes it. To select another route, use `--trace PATH` on both `plan` and `run`.
- Optional explicit paths: `--game-data PATH`, `--build-dir PATH`. Arbitrary cvar overrides are not
  part of this interface; add a reviewed named profile instead.
- Hidden captures require AC power. The runner records power state at both ends, enforces a
  cooldown between managed hidden runs, refuses a concurrent game, and never terminates an
  existing game to start a new one.

The route must finish with released controls while still in the heavy scene. Capture begins
**30 frames after replay completion**. It cannot retroactively measure frames before a marker.
The summary rejects incomplete captures, light/idle scenes (outside 750–950 draws), skipped or
failed draws, full attribution, driver fallback, and missing 120 Hz guest pacing evidence.
This draw range is a contract for the current route; change the route and profile deliberately.

## Output layout

Every launch creates a unique directory; nothing in a previous run is cleared or overwritten:

```text
out/runs/<UTC>-<profile>-<unique-id>/
  manifest.json          profile, input/game/build/driver hashes, status, power, timestamps
  profile-args.json      exact additional arguments, preserving empty values
  build-identity.json    verified build files copied into the bundle before signing
  launch.json            actual complete argv, executable and owned PID (hidden runs)
  launcher.log           packager and launcher output
  process.log            hidden guest stdout/stderr
  cpu-sample.txt         optional bounded stack sample (submit-sample-720p only)
  input.trace            immutable copy of this run's replay
  runtime-config.toml    packaged configuration used by this run
  verify-game.txt        game-file verification
  intervals.csv          frame intervals and workload counters
  logs/                  this run's app log, including rotations
  diagnostics/           this run's completion marker
  summary.json           captured metrics and validity checks
```

Interactive profiles save launch metadata but do not promise capture files or copied runtime logs;
the app remains running until you close it. `latest.json` points to the last launch. Keep the
printed run directories for comparisons; do not use `latest` to identify both arms later.

After hidden runs, the runner removes abandoned runs that have been inactive for
two hours. It checks completed runs at most once per day and keeps their images
for one day and GPU dumps, packed writes, and logs for seven days. Completed run
manifests, saved summaries, replay inputs, and pinned baselines are retained.
Use `tools/storage-gc --artifacts-only` to preview and add `--apply` to clean up
without launching the game. For a one-time cleanup that ignores artifact age,
add `--backfill`. Pass `--keep-run RUN_ID` for any additional run you want to
keep during that backfill.

Native Metal profiles with GPU census and frame timing enabled can be checked
with `tools/metal-present-audit out/runs/<run-id>`. Add
`--frames-out <new-file.jsonl>` to save the joined guest and drawable timeline.
The audit reports callbacks still pending at the end of the capture and GPU
command-buffer envelope union, which includes gaps inside command buffers.

Hidden runs arm their own marker from their **unique copied trace path**, capture, then stop only
their own receipt PID. Timeout/early exit produces a failed run with retained artifacts. No manual
`watch-replay`, marker touching, background `&`, log-number guessing, or broad `pkill` is needed.

## Candidate workflow

Read `docs/nativex-present-candidates-20261108.md` for the mechanism and diagnostic decision gate.
If the target phase is too small to matter, stop after diagnosis. Otherwise:

```sh
tools/run-game run baseline-720p
tools/run-game run acquire-720p          # OR retire-720p, selected from diagnosis
tools/run-game compare out/runs/<control-id> out/runs/<candidate-id>
```

The runner waits out the remaining 30 s cooldown before the next managed hidden launch. Comparison
requires complete clean benchmark captures, the same verified build/runtime/driver/input/game/config,
matching actual dimensions and present mode, comparable draws, and exactly one registered candidate.
It prints `INVALID`, `REJECT` (<0.5 ms), `REVIEW` (0.5–1 ms), or `TIMING_THRESHOLD_MET` (≥1 ms).
The last result is **not automatic acceptance**: actual display refresh must still be verified
at 120 Hz and screenshots retained for the user's visual verdict. Guest swap pacing is not proof
of physical display refresh. No screenshots or GPU timing are fabricated by this runner.

For new runs, packaging verifies every copied executable/runtime file against its build input
**before codesigning**, and records those hashes plus entitlements, Info.plist and the packaging
recipe. Comparison uses this build identity. Signed bundle-file hashes are also retained for audit;
mutable bundle resources and re-signing can change them without changing the build inputs. Both
arms must have the new record to use this comparison. Old runs retain their original strict raw
hash check; mismatched old artifacts are not retrospectively declared identical from today's files.

## Legacy tools and maintenance

- `tools/launch-app`: low-level app integration and legacy environment interface. The managed runner
  reuses it, supplies structured arguments, disables its broad legacy process cleanup, and records
  a launch receipt. Use it directly only for interactive input recording or an explicitly documented
  exceptional experiment.
- `tools/watch-replay`: legacy manual watcher. Managed runs do not need it.
- `tools/baseline-summary`: quick reader for historical interval CSVs. Managed runs use `summary`.
- Dated notes and `out/nxr-ab*` are historical evidence. They are not current capture destinations.
- Leave existing old captures in place. This change does not migrate or delete them.

Validate profile/runner changes without starting the game:

```sh
uv run --no-project python -m unittest discover -s tools/tests -p 'test_*.py' -v
bash -n tools/launch-app
bash -n tools/package-app
tools/run-game list
tools/run-game plan baseline-720p
```

Tests use synthetic CSV/log fixtures and never launch the game. Live lifecycle, platform packaging
and performance still require a real run; passing these checks does not prove guest progression.

`level-fsr-cost-720to1440` records focused temporal CPU stages (GPU durations only
when supported); `level-fsr-metal-720to1440` takes one labeled 8-second Metal
System Trace. Both are hidden diagnostics with a 100-second game timeout.
Trace saving can continue after the receipt-owned game is stopped; the manifest
records `game_stopped_at` separately. Attribution directory value `{diagnostics}`
in a named profile resolves to that run's own diagnostics directory before launch.
