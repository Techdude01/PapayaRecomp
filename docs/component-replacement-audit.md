# Component replacement audit — 2026-11-07

Re-audit of `docs/rendering-stack.md`'s replacement candidates against one
measured session (log 010, 14:58–15:01, 1× native_x, KosmicKrisp, 2560×1440
output, 180 Hz cap). Single run, no cooldown: diagnostic, not benchmark
evidence. It is enough to rank candidates by cost model; it is not enough to
accept a replacement.

## What the session measured

Linear fit over 29 renderer snapshots, `renderer CPU` vs `draw calls`:

```
renderer CPU = 1.68 ms fixed + 5.24 us/draw     (r = 0.88 against frame interval)
```

GPU side, same 29 samples: **0.000 ms mean wait, 0.07 ms max**. The GPU is
never the constraint. Every frame is bounded by CPU work on the game's thread.

Renderer CPU and the command processor's own timing agree to within 0.1 ms at
every sample (e.g. frame 12000: 8.77 ms vs 9.08 ms), so essentially all of the
per-draw cost is inside the command processor's execution, not in the guest
recompilation around it.

## Correction to the earlier table

`docs/rendering-stack.md` named "`sdk_draw.cpp` plus stream binding" as the
per-draw cost site. That is wrong on both counts:

- `sdk_draw.cpp` is **6 lines**: it includes the SDK's draw utilities with
  cvar forwarding. There is no submission logic there.
- The stream-rebinding signal came from `SWAP`-normalized counts in run 008.
  With the renderer's own per-frame numbers, the dominant term is simply
  **draw-call count** (1,324 draws at frame 12000 vs 256 at frame 6600), not
  binds per draw. Draws per frame scale almost linearly with cost.

## Topology (this is what the replacement choice depends on)

```
game's thread  ── guest draw ──▶ Enter/Leave  (native_x_renderer.cpp:192/230)
   │                                  │
   │                                  ├─ tracker → renderer::OnEnter/OnLeave
   │                                  └─ Publish  ◀── 5.2 us/draw is paid HERE
   │
   │  (blocked at WaitIdle before the command processor signals the game)
   ▼
renderer thread ── Execute ──▶ Diligent command buffer ──▶ Vulkan ──▶ KosmicKrisp ──▶ Metal
```

`CommandQueue::Start(threaded, …)` (commands.h:120) runs commands on the
renderer's own thread. The game's thread still pays per-command serialization
to publish them, and then waits at the signal gate. So a faster GPU backend
cannot remove the 5.2 µs/draw, because it is paid before any backend is
touched.

## Candidates, re-ranked

| # | Candidate | Feasible? | Cost of the 5.2 µs/draw | Verdict |
| --- | --- | --- | --- | --- |
| 1 | **Reduce draws the guest issues** | No — guest logic | — | Preserve PPC logic (AGENTS.md). Batch only where the guest itself batched. |
| 2 | **Cut per-draw publish cost** | Possibly, small patch area | **Directly** | Only candidate that attacks the measured term. Needs profiling *inside* `Enter`/`Publish` first. |
| 3 | **Telemetry hooks** (this session) | Done — made opt-in | Directly, on the same thread | Removing them is free and unblocks honest measurement. No A/B yet. |
| 4 | **Diligent → direct Metal** | Not available (closed), would need an RHI | **Nothing** | Cost is upstream of the backend. Would also delete a working Vulkan→Metal path. |
| 5 | **Replace NativeXRenderer wholesale** | 15.8k lines; all game offsets in the seam | Unknown | Rewrites the layer whose cost we have not yet localized. Not justified. |
| 6 | **Scalers** | Already pluggable | Nothing | Not in the cost breakdown. |
| 7 | **ReXGlue Xenos renderer** | Already bypassed | Nothing | No effect on this path. |

## Why the earlier "replace the RHI" instinct does not survive

Diligent Metal is interface-only ("available for commercial clients", zero
`.cpp`/`.mm`). Replacing it means writing a Metal RHI, and then the same
per-draw serialization is still paid on the game's thread before Metal is
called. The only thing gained is removing KosmicKrisp's translation, which
would show up in GPU time — and GPU wait is already ~0.

## Next experiment (not run)

Profile inside the publish path, at 1×, on a frame with ~1,300 draws:

1. `native_x_renderer_attribution_thread_cpu=true` splits wall/exclusive CPU
   per scope (`draw_bind`, `draw_submit`, `apply_record`, …).
2. Compare a 1,300-draw frame against a 250-draw frame to get the marginal
   cost per scope.
3. Only then decide whether candidate 2 is a small change in `Enter`/`Publish`
   or requires restructuring the queue.

Any claim afterwards still needs a matched 120 Hz A/B: accept >= 1 ms, flag
>= 0.5 ms.
