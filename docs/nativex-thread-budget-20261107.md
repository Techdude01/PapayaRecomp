# NativeX frame budget at 1× — 2026-11-07

Two captures of NativeX's own attribution (`native_x_renderer_attribution_thread_cpu=true`),
both armed by the replay-complete marker, both at 1× (1280×720 rendered into 2560×1440):

- **arm A** — an earlier save, 731 draws/frame, frames 56981–57100.
  Raw: `out/nxr-ab/armA_earlyz_on_{cpu-stages,intervals}.csv` (87 MB, 7 KB).
- **arm B** — the boss-fight save, 791 draws/frame, frames 8405–8524.
  Raw: `out/nxr-diag/` — scratch, `tools/launch-app` empties it on every launch.

Diagnostic. It explains the cost; it is not a benchmark and cannot justify accepting a change.

## Wall time is the wrong column

`consumer_idle` reads **4.66 ms of wall** per frame while the renderer thread spends only
**0.15 ms of CPU** in it: the command queue spins 1024 times then sleeps on a condition variable
(`commands.cpp:161-180`). Busy-waiting inflates every wall number on this machine. Use
`exclusive_thread_cpu_ms`. The one exception is `gate_wait` and the two `submit` scopes, where wall
and CPU agree and wall is the meaningful figure.

## The frame, by thread (thread CPU, ms/frame)

| Stage | arm A (731 draws) | arm B (791 draws) |
| --- | ---: | ---: |
| renderer `execute_draw` | 2.40 | **2.69** |
| renderer `present_submit` | 1.33 | **1.41** |
| game `gate_wait` | 2.72 | **2.83** |
| renderer `consumer_idle` | 0.15 | 0.15 |
| **frame interval (median)** | **11.10 ms** | **11.10 ms** |

Per draw: 3.3 µs in arm A, 3.4 µs in arm B. `execute_draw` bears most of the difference: 60 more draws
cost ~0.29 ms, which is 4.8 µs per added draw, not 3.4.

## The 90 fps is cost, not a cap

Arm B, 120 consecutive frames: median 11.099 ms, stdev 1.032 (0.430 with the 6 hitches above 12.5 ms
removed), min 9.905, max 17.181. **No frame reaches the 8.333 ms a 120 Hz cap would impose.** Arm A
is the same median (11.097) with a tighter tail (stdev 0.393, max 12.356). The two scenes draw a
nearly identical frame; the extra 60 draws in B are ~0.3 ms, and nothing else changed.

## Where the renderer thread's CPU goes

Not where an earlier note claimed. `docs/component-replacement-audit.md` said publishing each
command from the game's thread was the cost; publishing is nearly free
(`draw_resources` 0.45, `draw_constants` 0.34, `draw_bind` 0.23, `draw_setup` 0.21,
`draw_submit` 0.14, `apply_record` 0.15 ms — thread CPU, arm B).

**The cost is in `ExecuteDraw`'s own body.** A static read of `renderer.cpp:919-1066` shows the
likely mechanism: `FlushGrouped()` and `FlushAllDeferredResolves()` at every draw (line 921-922),
followed by the full pipeline of texture request, vertex fetch, memory copy, `FillSystemConstants`,
specialization key, pipeline lookup and `CommitShaderResources` — roughly 2.5 attribution scopes per
command, each closing a Diligent render scope.

## Wall below CPU in `execute_draw` — unresolved

In arm B, `execute_draw` has **1.28 ms of wall but 4.39 ms of CPU** for the same 791 calls. That is
the only stage where wall is far *below* CPU; everywhere else CPU/wall is 0.5-0.6. CPU time that
exceeds wall time means the thread was running while the wall clock for that scope was not
accumulating, which cannot happen for a scope that brackets the whole body. Either the parent scope
is closed and reopened mid-draw, or the counter is being fed from more than one place.

I could not resolve it from the CSV. It needs a change in the attribution code to print wall and CPU
around each of the two stages separately, which is a code change and has not been made. **Treat
`execute_draw`'s self time as needing pinning before any optimisation is targeted at it.**

## Consequences

1. Renderer-thread CPU, exclusive, sums to **9.23 ms** of an 11.1 ms frame in arm B; `gate_wait`
   (2.83 ms) is the game's thread blocked on it, not extra work. Note 5.55 µs of renderer CPU per
   command across all commands, against the 3.4 µs that `execute_draw`'s self time reports — the
   other ~2.1 µs is the scope and dispatch work outside it.
2. `present_submit` at 1.41 ms for **one call per frame** is disproportionate to 791 draws costing
   2.69 ms. It is the single biggest per-call cost in the frame after `gate_wait`.
3. Pixel cost (resolution, AA) does not appear in these numbers; the limiter is per-command work.

## Unresolved

- Roughly 2.1 µs per command of renderer CPU falls outside `execute_draw`'s self time.
- The wall/CPU inversion above.
- `gate_wait` counts 4.7 waits per frame for 791 draws. The wait is on the whole frame's queue, so
  4.7 is plausible for a few frame boundaries; unexamined.
