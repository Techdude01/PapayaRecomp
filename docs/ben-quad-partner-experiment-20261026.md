# Quad-partner marker experiment — 2026-10-26

**Interpretation update:** the follow-up at
[`ben-quad-partner-followup-20261026.md`](ben-quad-partner-followup-20261026.md)
found a positive component-wise mode-20 jacket marker with storage diagnostics
disabled (174/544 samples), and reproduced the signature in a synthetic 2× run
of the captured translated shader. The original full-vector off/on measurements
below remain valid for that predicate and capture pair, but do not support a
broad conclusion that fragment instrumentation is necessary for the signature.

This implements the experiment in the [quad-partner audit](ben-quad-partner-audit-20261026.md).
The goal is to distinguish the diagnostic signature from a derivative defect
that survives without fragment storage instrumentation. This is an experiment,
not a renderer fix or visual acceptance.

## Implementation

The target is PS `79A3448304FA0D22`, used by the head/jacket evidence. Mode 19
of the existing `face_stage_mode` uniform emits R for an exact horizontal
full-vector `Grad == ±UV` match, G for the vertical match, and B for coverage,
preserving guest alpha. The retained UV is scaled by the same LOD-bias factor
as the actual tf0 Grad operands. Zero-coordinate vectors and non-finite UVs
are excluded; ordered comparisons also reject non-finite gradients. No
tolerance or new derivative operation is used. The normal and marker outputs
are selected by the uniform in the same shader binary.

The startup-latched host file
`out/face-stage-20261020/quad-partner-marker.txt` containing `frame=6000`
selects mode 19 at frame 6000 only. Other frames use mode 0, LOD override 0.
The runner removes the legacy face-stage gate during the experiment and
restores it afterward.

The normal variant has no fragment diagnostic storage writes/atomics or
pull-model interpolation. A new diagnostic revision 11 retains the existing
entry atomics and gradient logging, but excludes revision 10's fine-derivative,
pull-interpolation and PrimitiveId probes. Thus revision 11 is a valid,
gradient-only positive-control candidate, not an exact recreation of the
historical 2061 binary. If its signature is absent, the positive control has
not validated the marker.

Snapshot target `quad-partner` records before/after pairs for every matching
draw, rather than stopping after the first match. Captures use a 96×96 local
attachment ROI at (584,0), with two logical sample slots; actual host sample
indices determine independent sample counts. Readback uses compute outside
the guest shader. These snapshots insert render-pass boundaries and therefore
remain another potential perturbation; a positive result establishes behavior
in this marker/snapshot configuration, not a byte-pristine renderer.

## Static verification

Artifacts, scripts and detailed comparison results are under
`out/quad-partner-experiment-20261026/`. `before/` preserves modules generated
from the pre-change translator; `after/` holds the marker modules, disassembly
and standalone SPIRV-Cross Metal conversions. `static-audit.md` records rerun
commands. Runtime-generated SPIR-V is dumped separately under `runtime/`.

- Normal and gradient-only modules pass
  `spirv-val --target-env vulkan1.2 --scalar-block-layout`.
- All six coarse derivative operand dependency trees and all eight image
  sampling dependency trees match before/after, including resources,
  coordinates, LOD/Grad values and control flow. Added retention work uses
  function-local values; marker comparisons and output selection are in the
  epilogue.
  The comparison resolves loads to pointer identity, not reaching stores or
  aliases; it is structural evidence, not a proof of mutable-memory or runtime
  equivalence. Source inspection found no changes to guest-register/input
  stores on this path.
- A previously unconditional, unused fine-derivative pair is now gated to
  legacy revision 10. The marker normal module has three coarse X/Y pairs,
  no fine operations, atomics, pull-interpolation operations or PrimitiveId.
  Therefore “only final selection differs” is too literal: local retention
  work and removal of unused legacy probes also change the module.
- Normal and reset-normal emitted binaries are byte-identical. Marker mode
  itself is a uniform choice, not a shader modification/cache-key choice.
- Standalone Metal conversions corroborate the derivative/sample structure;
  they do not reproduce all MoltenVK pipeline/resource options or prove
  identical register allocation.
- The focused diagnostic suite passes 12 cases / 31,697 assertions; shader
  modification-key tests pass 14 assertions. An inherited ROI assertion was
  corrected to include the already-present right derivative partner column.

## Runtime record

Pilot job `bb113a9043d1406da0e1d100d2a14378` completed frame 6000 at 1× in
202.567 seconds with fragment diagnostics disabled and mode 19 logged. It
produced no new serialized attachment snapshot and is excluded from rates.
The first selector included unrelated scene shader hashes, exhausted the
16-MiB snapshot allocation's 28-boundary capacity, then cleared the capture
latch on a failed later boundary. The latch now accumulates success and the
selector is restricted to PS `79A3448304FA0D22`. Pilot artifacts remain under
`pilot/` and the original runner job/receipt paths.

The final runs used the same signed plugin SHA-256
`9b4eb83411468339042fd7edc372090cc55f75840bbe7c9d7569235689c0c228`.

| Fragment storage diagnostics | Job | Lower-strip draw | Newly written marker samples | Either R or G set |
| --- | --- | --- | --- | --- |
| Off | `87507d48da30406d859e15ceb094e0fa` | 465 | 9,717 | 0 / 9,717 (0%) |
| On, revision 11 | `bcbc56059c56498f99f1cff468e424a5` | 634 | 9,776 | 7,532 / 9,776 (77.0%) |

These are unique host attachment samples in the same 96×96 local ROI, not
invocation-log rows or independent resolved pixels. Host sample count was 2
at 1× output resolution. In the on run, R was set on 5,580 samples, G on
5,242, and both on 3,290. All changed RGB samples had the exact marker
encoding, and there were no unchanged marker-shaped samples with ambiguous
ownership. Upper-strip draws 290 (off) and 296 (on) made no writes in this
ROI and provide no derivative evidence here.

The smaller jacket/logging ROI gives the sharper control comparison:

| Local attachment ROI | Diagnostics off | Diagnostics on |
| --- | --- | --- |
| x 628–644, y 61–76 | 0 / 544 marked stored samples (0%) | 351 / 544 (64.5%) |

The on run's corresponding valid, nonoverflow diagnostic readback contains
545 tf0 invocations, of which 352 (64.6%) have an exact full-vector `±UV`
signature on at least one axis. Horizontal and vertical sign/parity mismatches
are both zero. The marker and logging shares agree closely despite their
different populations; there is one additional logged invocation. No particular
depth-rejection/overwrite explanation for that extra invocation is asserted.
This log comparison explicitly uses coordinate scale 1; the appended log does
not independently record a numerical LOD-bias scale. The shader marker itself
uses the actual scale and does not depend on that offline assumption.

The original nose ROI, x 598–615 and y 12–30, has 593 stored samples with
diagnostics off (none marked) but no new samples in the on run. That smaller
ROI does not provide a positive-control nose/head-surface comparison; pose
drift must not be turned into a zero-marker claim for an uncovered region.
Per-region outputs are `off-on-marker-rates.csv/json`; log pairing and parity
details are in `on-logged-signature.json`.

Both final runs saved four boundaries, overflow false and compute canary
`C0DEC0DE`; bridge results were `capture_complete`, exit 0, with verified
descendant cleanup and all launch-file/plugin restoration checks true. Elapsed
times were 184.143 seconds off and 215.740 seconds on. The inner runner still
reported its known permission-limited cleanup uncertainty; the bridge's
independent cleanup receipt is the retirement evidence.

The normal runtime head module (modification `00048000002000FF`) and control
module (`005C8000002000FF`, revision 11) both pass SPIR-V validation. Both
retain early fragment tests. The former has no atomics, fine derivatives or
pull interpolation; the latter retains fragment logging/entry atomics without
fine derivatives, pull interpolation or PrimitiveId.

The local bundle contains `off/` and `on/` snapshots, receipts and bridge
results, `on/fragment-status.log`, the exact signed `marker-plugin.dylib`,
runtime modules, and marker-rate CSV/JSON. Original launch receipts are in
the runner's `.gpu-bridge/route-runs/8597a2166d5a456fa904c7323ff1fb3b/` (off)
and `ecdd686d54af47e5a6b54e0d7d1825ba/` (on).

## Conclusion and limits

In this original full-vector mode-19 comparison, marker-shaped writes were
absent in the diagnostics-off 1× capture and frequent in the revision-11
capture. That difference is specific to these two captures, target region, and
full-vector predicate. Later component-wise mode-20 testing produced a
positive jacket marker with storage diagnostics disabled (174/544), with a
higher rate when diagnostics were enabled (371/544). A synthetic 2× carrier
using the captured translated shader also produced the marker with storage
diagnostics disabled. Consequently, the old A/B does not establish that
fragment instrumentation caused the signature in general. It also does not
isolate entry atomics from the other diagnostic inputs, storage work and
control flow.

The independent synthetic result does not establish that the signature
occurred in normal gameplay or explain the visible hatching. Historical
instrumented LOD statistics remain unsuitable evidence for normal-rendering
mip choice. See the follow-up note for exact sample counts, variant controls,
and limits.

Historical instrumented LOD statistics are unsuitable evidence for normal
rendering and must not justify a derivative/mip renderer fix. The original
visible hatching remains unresolved. These are one off/on pair with replay
pose drift, a marker-extended shader and snapshot render-pass boundaries;
they do not establish absence in every untouched-rendering configuration.
The measured scope is PS `79A3448304FA0D22` and this ROI, not every shader
that may render jacket geometry. No visual fix or visual acceptance is claimed.

## Reproduction and interpretation

From `../cosmicR-gpu-runner`, with the updated plugin built
and signed:

```sh
./tools/replay-ben --quad-partner-marker --ownership-snapshot \
  --plugin-source ./external/rexglue-sdk/out/mac-arm64/librexgpu-xenos.dylib
./tools/replay-ben --quad-partner-marker --marker-diagnostics --ownership-snapshot \
  --plugin-source ./external/rexglue-sdk/out/mac-arm64/librexgpu-xenos.dylib
```

The runner checks bridge idleness, verifies/stages the selected signed plugin,
records source/staged SHA-256 and active gates, archives fresh snapshots and
new status-log bytes, and restores launch files/plugin. Check both the bridge
cleanup receipt and restoration receipt; the inner runner's cleanup field is
not a substitute for the bridge's descendant-retirement check.

`tools/analyze_snapshot_marker.py` pairs boundaries and deduplicates logical
slots mapping to one host sample. It counts changed RGB samples ending in the
exact marker encoding; unchanged marker-shaped values are ambiguous ownership,
not assumed writes by the current draw. Logged invocations and surviving
attachment samples have different populations. A raw match of their percentages
is not an acceptance requirement without accounting for rejection/overwrite.

No correspondence with visible hatching, host cause, required Xenos semantics,
or renderer fix is established by static checks or marker counts alone. The
user remains the visual acceptance authority.
