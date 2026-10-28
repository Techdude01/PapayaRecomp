# Option C: retain compatible color bindings across depth-only draws

2026-10-28. Implemented and exercised a default-OFF candidate:
`render_target_retain_color_on_depth_only`.
It reduces observed main pass count substantially, but the measured FPS
difference is small and workload-confounded. **No FPS gain or human QA
acceptance is declared.**

## Mechanism and final change

The pinned SDK has a previous optimization in
`src/graphics/pipeline/render_target/cache.cpp` that discards accumulated
color bindings whenever a draw is depth-only (“Pillar 6 TBDR pruning”).
Depth-only → color-enabled draws consequently change the render-pass key,
framebuffer identity and declared pipeline formats even when the old color
targets could remain bound with their write masks disabled.

The candidate retains those already-known compatible bindings when doing so
can preserve an active Vulkan rendering scope. It does not invent a future
attachment set or ignore differences between arbitrary framebuffers.

Final guards:

- Existing accumulated bindings must still be valid.
- Active rendering must be ordinary dynamic rendering, not a transfer scope.
- No pipeline barrier may already be pending, nor any pending clear on the
  current attachments.
- The render-target update must have no ownership transfers to perform.
- A new target in a slot, a replaced target, incompatible pitch/sample count,
  or duplicate target alias still rejects accumulation.
- The original render-area containment check and real barrier/pass-ending
  behavior remain in place.

The existing pipeline creation path uses the retained render-pass key and
real target formats. Actual normalized color write masks remain zero on
depth-only draws. The patch does not merge incompatible Vulkan attachment
declarations, drop draw commands, remove copies, or change guest branches.

The backend eligibility hook defaults false; Vulkan explicitly opts in under
the active-scope guards. Cold passes keep the existing pruning policy.

The new production compatibility helper is extracted from the existing cache
decision loop. Its regression tests call that exact helper with actual
RenderTarget objects and keys; they do not duplicate the algorithm in a
separate simulator.

## Verification

The regression first failed the new depth-only retention invariant while
preserving the old pruning decision. After the fix, both test cases passed:
**10 assertions**, covering retained identities and replacement, pitch,
sample-count, new-slot and duplicate-alias rejection. The existing four
render-area tests also passed. All **10 Python CSV parser tests** passed,
including ingestion of the appended retention counter.

Builds used the existing CMake projects and `rexgpu-xenos` target. No manual
C++ compilation, commits, resets or old-cosmic imports. The installed GPU
plugin passed strict codesign verification. The runtime and executable remain
the baseline versions; the candidate plugin differs, as recorded in the
build manifests. Existing unrelated source edits were preserved.

## Runtime experiments

The user requested reuse of the saved single baseline; it was **not rerun**.
All rows below use v3, 90 Hz guest video mode, native scale 1, hidden/muted,
async submits, hoisting, C5 and presenter skipping ON. Periodic captures were
OFF. Timing window: 4000–4499. Sole QA/reference image: frame 4500.

| | Saved baseline | Initial broad retention | Final active-scope retention |
| --- | --- | --- | --- |
| Job | `ba344372be864e8fbbe3d4a8c09defc0` | `8b649ee05bc448e39bdfab150995dffe` | `1f23ad6c46ec420a9d9749f2de871965` |
| Guest swaps/s from mean interval | 74.49 | 73.90 | 75.39 |
| Swap mean ms | 13.424 | 13.532 | 13.264 |
| GPU mean ms | 13.363 | 13.487 | 13.229 |
| GPU p95 ms | 18.224 | 18.189 | 17.905 |
| Draws/frame | 545.242 | 553.032 | 528.060 |
| Main passes/frame | 47.636 | 30.828 | **30.984** |
| Framebuffer-change rejections/frame | 26.426 | 8.988 | **8.990** |
| Color-growth rejections/frame | 9.720 | 1.000 | **1.000** |
| Retained depth-only draws/frame | Not instrumented | 8.810* | 8.528 |

*The initial diagnostic counter counted zero-color-write draws with depth and
color bindings present. The final counter additionally requires rasterization
and an enabled depth/stencil test, matching the production definition of a
depth-only draw.

Broad retention reduced pass count but showed no raw FPS improvement. The
final variant limits retention to active-scope opportunities and avoids
deliberately carrying extra color attachments into cold passes.

The final run has approximately **35% fewer main passes** and **66% fewer
framebuffer-change rejections** than the saved reference. Its raw guest rate
is only about **1.2% higher**, while it also has about **3.2% fewer draws**.
Both workload variation and build differences matter; this is a historical
baseline comparison, not a matched same-build A/B or a proven 1.2% speedup.
The 90 Hz setting is not a guarantee that this heavier interval reaches 90 FPS.

Both candidate runs recorded 500 contiguous timing rows, reached the requested
frame and passed outer/nested cleanup. Both are bounded prefixes of the
7490-poll trace; full input replay was not completed. The bridge was idle
afterward and the saved launch configuration retains 90 Hz.

No image differences were used to assess FPS or declare graphics correct.
Only the requested frame 4500 was retained as the QA reference; human gameplay
QA remains outstanding, as requested by the user.

## State and reproduction

The final candidate is staged, with **default OFF** and existing ordinary
launch configuration restored. Enable it explicitly with
`--retain-color-on-depth-only` in the Ben replay runner. A manual QA session
must use live controls and the equivalent TOML setting; replay mode is not a
live-control QA session.

Exact candidate timing command:

```sh
uv run --no-project ../cosmicR-gpu-runner/tools/replay-ben \
  --fps-audit --fps-audit-start 4000 --fps-audit-end 4499 \
  --capture-frame 4500 --refresh-rate 90 --scissor-render-area \
  --present-skip-unchanged --retain-color-on-depth-only \
  --env MVK_CONFIG_SYNCHRONOUS_QUEUE_SUBMITS=0 --duration 240
```

Evidence and backups:
[out/attachment-retention-20261028](../out/attachment-retention-20261028/).
It contains both candidate receipts, configs, CSVs, logs, frame-4500 captures,
summaries, build manifests and the final source-file hashes. The initial broad
candidate binary is retained separately; the final variant is the installed
one. The unchanged reference remains in
[the saved baseline](../out/perf-baselines/v3-90hz-4500/README.md).

### Next unresolved performance contract

Fewer render passes are demonstrated, but useful GPU headroom has not been
established. Keep this candidate experimental pending human QA and stronger
equivalent-workload evidence. Further Option D or transfer work must identify
actual live contents and required conversions; these experiments do not
authorize discarding attachment data or eliminating ownership transfers.
