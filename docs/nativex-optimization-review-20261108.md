# NativeX optimization opportunities — review brief (Level 3) — 2026-11-08

Runtime entry point: [RUNNING.md](RUNNING.md). Dated commands below are historical reproduction
records; routine runner work uses named `tools/run-game` profiles and isolated `out/runs/` captures.

> **Level 3** — deep review: read the code paths named here, judge whether each proposal is correct
> and worth doing, and rank them. Level 1 is a spelling/diagnostic result; Level 2 is a local change
> with an obvious shape. Anything here needs a decision about where the cost should move.
>
> This document is a **diagnostic record**, not a benchmark. Nothing below justifies accepting a
> change on its own: per AGENTS.md, a change is accepted only on one matched A/B with cooldown at
> 120 Hz showing at least 1 ms of gain (0.5 ms flagged for review).

Companion: `docs/nativex-thread-budget-20261107.md` (the earlier frame-budget capture). Same method,
same caveats. This one adds the texture-view cache change, the input-replay harness, and the
present-path question.

---

## 1. Method and what the numbers mean

- Renderer: NativeX + Diligent → volk → KosmicKrisp → Metal, 1× (1280×720 guest rendered
  into 2560×1440 output), trees fix on
  (`--native_x_renderer_early_z_with_alpha=false`, launch-app hardcodes `true`).
- Instrumentation: NativeX's own attribution
  (`--native_x_renderer_attribution_start=0 --..._end=2147483647`,
  `attribution_thread_cpu=true`, `attribution_gpu=true`).
- Scenes reached by **recorded controller input** (§6), not by hand.
- **Use `exclusive_thread_cpu_ms`.** `wall_ms` on this machine is inflated by spin-then-sleep waits
  (`commands.cpp` `consumed_cv_`). The exceptions are `gate_wait`, `present_submit` and
  `consumer_idle`, where wall and CPU agree closely.

Discard or distrust: frames from the replay's first seconds (cold caches), and any run with the
draw-inventory or GPU-query capture armed — both were measured to cost real frame time (§4).

## 2. Current frame, heavy section (893 draws/frame)

Ten heaviest frames of the last full run, thread CPU, exclusive:

| Stage | ms/frame | Share | Calls/frame | Notes |
| --- | ---: | ---: | ---: | --- |
| `execute_draw` | **3.55** | 31% | 893 | ~4 µs per draw, glue included |
| `gate_wait` | **2.23** | 19% | 4 | game thread blocked on the renderer |
| `present_submit` | **1.39** | 12% | 1 | one opaque scope — see §3.1 |
| `draw_resources` | **0.78** | 7% | 4,068 | texture views + samplers (§3.2) |
| `prep_bindings` | **0.73** | 6% | 893 | binding-set lookup + hash |
| `draw_constants` | 0.37 | 3% | 3,364 | system/float constant upload |
| `prep_state` | 0.25 | 2% | 893 | render targets, pipeline Ready |
| `draw_bind` / `draw_setup` | 0.23 / 0.22 | 4% | 1,610 / 1,739 | |
| `miss_gen` | 0.20 | 2% | 1,590 | view-cache generation misses |
| `upload_ahead` | 0.17 | 1% | 1,116 | |
| `capture_body` / `capture_mutex` | 0.17 / 0.11 | 2% | 916 | instrumentation only, §4 |
| remainder (prep_shader, prep_prims, prep_constants, apply_record, draw_submit, execute_resolve) | ~0.8 | 7% | | |
| **renderer thread total** | **11.47** | | | |

By thread: renderer **8.96 ms**, game thread **2.23 ms** (nearly all `gate_wait`), capture thread
0.28 ms.

Budget: 180 Hz = 5.556 ms/refresh, 120 Hz = 8.333 ms.

**Correction (see `nativex-stack-alternatives-20261108.md`):** 11.47 ms is not a frame interval — it
sums three threads whose costs overlap. The renderer thread alone is 8.96 ms; the game thread's
2.23 ms is `gate_wait`, i.e. it is *blocked*, so it is not additional work and it does not add to the
critical path unless it becomes the limiter. Do not derive a "3 ms needed" figure from this sum.
Real frame intervals and the renderer/GPU critical path have to be measured; that is what §9
baseline run does.

## 3. The three real targets

### 3.1 `present_submit` — 1.39 ms, one opaque scope

Chosen by the user as the next refinement. `Device::Present` covers mode selection, the frame-fence
signal, the swapchain present and the frames-in-flight wait; AA/gamma/copy/overlay happen
*outside* it, so they cannot explain its cost. Diligent's `SwapChainVkImpl::Present` does the
transitions, a command flush, `vkQueuePresent`, frame finishing and stale-resource release;
acquisition is deferred to the next back-buffer request. The nested fence wait already has its own
scope, so the exclusive figure excludes it.

**Do this first:** split it into `mode select / signal / flush / queue_present / finish frame`.
Then decide:

- If it is mostly **a driver wait**, it is pacing, and the question becomes whether the renderer can
  record the next frame while that wait runs. A separate present thread is one answer; it is not
  free — Diligent shares one immediate context, so a second thread needs an ownership/sync design.
- If it is mostly **CPU** (transitions, flush, finish-frame), reduce the transitions rather than
  moving them.

### 3.2 `draw_resources` + `prep_bindings` — 1.51 ms combined (~1.69 µs/draw)

`draw_resources` is the per-fetch-constant texture view/sampler lookup (`textures.cpp`); it makes
4,068 calls per frame for 893 draws (about 4.5 texture bindings per draw).

Already done this session (measured, not yet A/B-verified): the view cache (`Kept<ViewFound>`)
could not reuse across draws because

1. `GuestTextures::RequestTextures` bumps `generation_` on **every** draw
   (`guest_textures.cpp`, `UpdateTextureBindingsImpl`), and `CanReuse` compared that generation, so
   every within-frame reuse was refused; and
2. `Textures::Sync` never bumped its own `generation_`, so after any guest bump every lookup was a
   *hard* miss rather than a re-check.

After dropping the guest-generation guard on the resolved path and comparing fetch contents once per
generation: `hit_resolve` 450/frame, `hit_guest` 22, `miss_gen` 1,590 → 0.20 ms, `draw_resources`
1.26 → **0.78 ms**.

**What the reviewer should scrutinise:** is it safe to stop watching the guest generation for
resolved textures? The argument is that the guest cache only recomputes bindings at frame
boundaries (`BeginFrame`) and otherwise resets them to the same views, so the boundary is already a
new text generation end-to-end. Prove or refute that by reading the SDK's `TextureCache`
lifecycle, not just the subclass.

Remaining 1,590 misses per frame: these are draws whose fetch contents genuinely differ from the
kept entry (e.g. per-draw register overrides, `DrawPath::Draw`'s `ScopedRegisters`). Candidate ideas
for review:

- Key the kept entry per (draw-shape) rather than per fetch constant slot, so draws differing only
  in overridden registers share an entry.
- Hoist the sampler lookup: 701 `Textures::Sampler` calls per frame, keyed by a 9-word memcmp in a
  128-entry direct-mapped table. A smaller key (the fields that actually change) would lower cost
  and collision rate.
- `prep_bindings` (0.73 ms, 893 calls = 0.8 µs/draw): `PipelineCache::FindSet` already dedupes by
  object-vector hash. Review whether the hash input can be computed from state already known at
  command-capture time, so it is not recomputed on the renderer thread.

### 3.3 `execute_draw` — 3.55 ms for 893 draws

With `draw_resources` and `prep_bindings` carved out, ~2.0 ms is per-draw glue: `draw_constants`
0.37, `draw_bind` 0.23, `draw_setup` 0.22, `apply_record` 0.15, `draw_submit` 0.16, and the rest of
the draw body.

The user's ordering on this: **memoize before parallelizing.** Build a `PreparedDraw` from the
register snapshot (pure), then the mutable part (pipeline cache misses, retention) separately. Only
then consider running draws in parallel, because parallelizing sloppy per-draw work multiplies
contention rather than removing it.

Explicitly **not** on the table: a depth prepass (it changes the draw list), skipping unsupported
draws, or any change to which draws are issued.

## 4. Instrumentation is expensive — trust it accordingly

Measured on the same hidden, offscreen run:

| Capture configuration | Swap rate |
| --- | --- |
| no attribution capture | 70–74 swaps/s |
| full capture, per-command `fmt::format` details | ~61 |
| full capture, details built only for clears/resolves/tiling | **72–73** |

So the per-command formatting in `attribution::Work` / `Execute()` / the draw path cost ~3 ms/frame
on its own; it is now lazy. Two remaining costs to keep in mind:

- The draw inventory (`draw-inventory.csv`) was grown to log every frame in this session and reached
  **338 MB** in one run. With `flush()` per row it visibly cost frames; the flush is removed. Treat
  any run with it armed as unpaced.
- The GPU duration queries produced **zero rows** in the last run (`gpu-segments.csv` empty), so the
  GPU side of this frame is unmeasured. That is a gap, not a zero: find out why before quoting any
  CPU-vs-GPU split.
- `attribution::Scope` already has an atomic enabled guard in its constructor, so the "compile the
  scopes out" idea is largely moot; the remaining question is the disabled-path cost of the
  guard itself, which the §9 baseline will show as the difference between a capture-off run and the
  known swap-rate band.

## 5. What cannot be validated this way

Draw-list diffing was attempted to prove the view-cache change does not alter rendering. **It cannot
work:** the guest is non-deterministic — two runs of the *same* binary emit different vertex counts
at the same draw index (972 vs 324 in the same scene), and the per-draw overrides make the stored
fetch constants differ between draws. Any reviewer relying on "identical draw list" would be testing
the harness, not the renderer.

Valid substitutes:

- `tools/bench-verdict` for gross visual health and timing.
- Per-scope exclusive CPU before/after on matched frames.
- The user's own visual verdict for anything finer than a gross break (AGENTS.md: the human decides
  looks-correct).

## 6. Harness (so the reviewer can reproduce a scene)

`tools/launch-app` now supports:

- `RECORD_INPUT=1` — record user 0 controller state; finish with `touch out/nxr-diag/input.trace.stop`
  (needs the window focused).
- `REPLAY_INPUT=1` — replay the trace; the trace must end released.
- `VISIBLE=1` — Game Mode, real window, sound; replays by default. This is the only mode whose swap
  rate is comparable to a hand-played run.
- default (no `VISIBLE`) — hidden for automation: `LAUNCH_MODE=process` (a foreground process, not a
  background app: a background app loses QoS and FPS) plus `--hidden_window=true`, an SDK cvar added
  this session that shows the window entirely off every display. A *never-shown* window is throttled
  to ~88 swaps/s; offscreen-but-shown paces normally.
- `tools/trim-input-trace <in> <out> <cap_s>` — cap a trace and end it released.
- `tools/watch-replay [timeout]` — watch the app log and touch the capture marker when the replay
  ends.

The current trace: the recorded route, then — 3 s after the last real input — **five A presses
0.5 s apart**, then released. Standing rule from the user: traces cap at ~90 s and carry no
"nothing happens" tail; the ending must be the default action.

## 7. Ranked proposal list for review

| # | Proposal | Est. gain (renderer) | Risk | Needs |
| --- | --- | --- | --- | --- |
| 1 | Ship the view-cache fix (guest-generation guard dropped, fetch compared once per generation) | ~0.2 ms measured on `draw_resources` (1.26 → 0.78) | Medium — the lifecycle argument in §3.2 must be verified against the SDK's `TextureCache` | one clean A/B |
| 2 | Sub-split `present_submit` into mode/signal/flush/present/finish, then judge threading | up to ~1.4 ms, unproven | Medium — shared immediate context needs an ownership design | the sub-split first |
| 3 | Memoize the pure part of draw prep into a `PreparedDraw`; treat pipeline misses separately | ~0.5–1.0 ms | Medium — must not change the draw list | design review |
| 4 | Reduce remaining view-cache misses (per-shape keys, cheaper sampler key) | ~0.1–0.3 ms | Low–medium | measurement |
| 5 | `FindSet` hash from capture-time state | ~0.2 ms | Low | measurement |
| 6 | Remove any residual disabled-path attribution cost | ~0–0.1 ms | Low | §9 baseline, only if it shows up |
| 7 | Split attribution out of the renderer build entirely (it measured ~3.5 ms/frame on) | n/a — measurement path | Low | §8: every attribution number in §2 is inflated by this |

Not proposed: depth prepass, draw skipping, a JIT/interpreter, or anything that alters which guest
draws are issued.

Against the §8 baseline (~9.7 ms, 1.3–2.4 ms over 120 Hz): items 3–6 together are ~1 ms and would
not reach 120 Hz on their own; item 2 is the only one whose ceiling exceeds the gap, and it is also
the least proven. Item 7 does not save runtime time, but it decides whether any of the others is
being measured accurately.

## 8. Baseline, first clean numbers (2026-11-08, run 093)

Windowed, AC power, `REFRESH=180`, attribution **off**, 1× (1280×720 into 2560×1378), SMAA,
IMMEDIATE present. Taken from the renderer's own 600-frame periodic log — the interval window never
closed (the run was closed by hand while still in the scene), so `out/nxr-baseline/` is empty and
these are 600-frame averages, not per-frame percentiles.

| Frames | Draws/frame | Interval average | Max |
| --- | ---: | ---: | ---: |
| 5400 | ~800 | 10.01 ms | 16.00 |
| 6000 | ~800 | 9.82 ms | 13.94 |
| 6600 | ~800 | 9.91 ms | 16.30 |
| 7200 | 801 | 9.71 ms | 14.20 |
| 7800 | 804 | 9.64 ms | 15.58 |
| 8400 | 799 | 10.73 ms | 24.71 |

The heavy section runs at **~9.6–10.7 ms**: about **1.3–2.4 ms over 120 Hz** (8.33) and roughly
**2× the 180 Hz refresh** (5.56). Tail maxima of 14–25 ms are hitches, not a uniform cost.

What this changes in the review above:

1. The §2 attribution numbers come from a run **~3.5 ms/frame slower** than this baseline (13.33 ms
   with attribution on versus ~9.7 ms with it off today). Per-scope *shares* remain usable; absolute
   per-scope milliseconds are inflated, and no predicted saving may be subtracted from 9.7 ms
   without a capture-off A/B.
2. The gap to 120 Hz (~1.3–2.4 ms) is smaller than every item in the proposal table except moving
   `present_submit` (1.39 ms, measured under attribution) off the renderer's thread.
3. GPU cost is still unknown: this device reports `DurationQueries` unsupported (KosmicKrisp has no
   `timestampComputeAndGraphics`), so there is no GPU timing at all. A 9.7 ms interval with ~9 ms of
   renderer-thread CPU is consistent with the renderer blocking on submits, i.e. possibly GPU-bound.
   Any plan that assumes the renderer thread is the whole critical path is unproven.

## 9. Baseline harness (set up)

The clean baseline is a **windowed** run on AC power with attribution off:

```
BASELINE=1 BASELINE_INTERVAL_FRAMES=600 BASELINE_INTERVAL_LEAD=0 \
  REPLAY_INPUT=1 FULLSCREEN=false REFRESH=180 tools/launch-app
tools/watch-replay 60 &
tools/baseline-summary        # out/nxr-baseline/intervals.csv
```

- **`BASELINE_INTERVAL_LEAD=0` and wait for the trace to end.** The trace ends about 7 s after the
  last real input, so everything in that tail is still the scene. The earlier guess of 3650 frames
  put the window behind frames already presented (run 092: window 3158, run already past it) and
  captured nothing. A window that would open in the past now clamps to the current frame and logs
  `[NXR_BENCH_WINDOW] ... was already presented`: if that line appears, the run's window is too
  short, not the scene too light.
- Interval rows flush every 32 frames, so closing the window mid-run keeps what was measured.
- **`REFRESH` must be a number, and 180 matches the display.** The guest paces off what
  `VdQueryVideoMode` reports (`video_mode_refresh_rate`, SDK default **60**), so leaving it unset
  caps the guest at 60 Hz. Run 090 was launched with `REFRESH=` and paced at 60 (17–21 ms
  intervals on every scene); `launch-app` now refuses an empty value. The display itself stayed at
  180 Hz, and the window swapchain was IMMEDIATE, so neither was the cap.
- `launch-app` refuses a `BASELINE=1` run on battery (`ALLOW_BATTERY=1` overrides). On battery the
  same build measured 19–27 ms/frame where on power it measured 13.3: the machine, not the change.
- `out/nxr-baseline/` keeps the baseline's interval CSV; `out/nxr-diag/` stays scratch.

Runs discarded while setting this up, and what each proves was mis-measured:

| Run | Problem | Symptom |
| --- | --- | --- |
| 087 | window opened after the marker | idle tail, 12–33 ms |
| 088–089 | with `REFRESH=120` | 60 Hz mode, 19–27 ms |
| 089b (battery) | GPU capped on battery | 22–27 ms |
| 090 | `REFRESH=` (SDK default 60) | 17–21 ms on every scene, heavy and light alike |

None of their numbers are evidence either way. An interval that is nearly the same in the light and
heavy scenes is a cap being measured, not work.

For reference, the 13:37 run (windowed, AC, attribution on, 893 draws) logged
`frame interval 13.33 ms average` at frame 1200 and the heavy section from swap ~3628. Run 093
(attribution off) logs ~9.7 ms on the same scene, so attribution itself costs ~3.5 ms/frame: never
quote an attribution run's interval as performance.

## 10. Reproduction commands

```
# hidden diagnostic run at the recorded scene (attribution on; perturbed, not a benchmark)
REPLAY_INPUT=1 FULLSCREEN=false tools/launch-app
tools/watch-replay 60 &

# clean baseline (windowed, AC, attribution off) -- see section 9
BASELINE=1 BASELINE_INTERVAL_FRAMES=600 BASELINE_INTERVAL_LEAD=0 \
  REPLAY_INPUT=1 FULLSCREEN=false REFRESH=180 tools/launch-app
tools/watch-replay 60 &
tools/baseline-summary

# visible run (Game Mode, sound, replay by default)
VISIBLE=1 tools/launch-app

# readable profile for the heaviest frames (thread CPU, exclusive)
python3 - <<'PY'
import csv, collections
rows = list(csv.DictReader(open('out/nxr-diag/cpu-stages.csv')))
draws = collections.Counter()
for r in rows:
    if r['stage'] == 'execute_draw':
        draws[int(r['frame'])] += int(r['calls'])
heavy = set(sorted(draws, key=lambda f: -draws[f])[:10])
agg, n = collections.defaultdict(float), len(heavy)
for r in rows:
    if int(r['frame']) in heavy:
        agg[r['stage']] += float(r['exclusive_thread_cpu_ms'])
for k, v in sorted(agg.items(), key=lambda kv: -kv[1]):
    if v / n >= 0.05:
        print(f'{k:16s} {v/n:6.2f} ms')
PY
```

Raw capture of the run this document describes: `out/nxr-diag/cpu-stages.csv` (scratch: `launch-app`
empties it on every launch). Reproduce before trusting any figure here.
