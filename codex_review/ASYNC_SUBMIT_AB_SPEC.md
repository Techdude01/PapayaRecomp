# Async-submit follow-up notes

Optional companion to
[ASYNC_SUBMIT_AB_SPEC.md](../out/fps-next-20261027/ASYNC_SUBMIT_AB_SPEC.md).
See [scope](README.md). The async comparison is historical; do not rerun it
just because this review exists.

For later C5, hoist, or presenter comparisons:

- Keep async submits ON in both arms and retain effective
  `MVK_CONFIG_SYNCHRONOUS_QUEUE_SUBMITS=0` evidence. A passed environment map
  describes the request; startup configuration establishes what the runtime
  observed. Check the existing environment precedence before blaming a cvar.
- Freeze and record both runtime and GPU plugin, not only the plugin hash.
- Archive generated TOML and command flags with a unique experiment ID.
  C++ defaults, helper defaults, explicit TOML, environment and command flags
  can disagree. Verify the effective result before interpreting a speed change.
- Treat the old 1256-draw figure as its historical baseline. Validate scene
  equivalence against the current control rather than accepting 1262 or any
  other count unconditionally.
- Async submits can move CPU work/waits and change queue contention. Report
  CPU queue lock/submit time separately from GPU timestamps and swap cadence.

The full experiment validation checklist is in
[CODEX_FPS_SPEC.md](CODEX_FPS_SPEC.md); the proposed next GPU work is in
[GPU_PASSES_SPEC.md](GPU_PASSES_SPEC.md).
