# Ben derivative quad-partner audit — 2026-10-26

## Status and provenance

**Experiment follow-up:** the [marker experiment](ben-quad-partner-experiment-20261026.md)
measured 0/9,717 marked surviving samples without fragment diagnostics and
7,532/9,776 (77.0%) with gradient-only diagnostics in the same local ROI.
This is an observation from that specific full-vector 1× capture pair. The
later [component-wise follow-up](ben-quad-partner-followup-20261026.md)
found a positive component-wise mode-20 jacket marker with storage diagnostics
disabled (174/544; 371/544 with diagnostics enabled), then reproduced it in a
synthetic 2× carrier using the captured translated shader (165/2,709 samples
with no failed lanes; 1,401/2,031 with quad-fail). Thus, the earlier A/B does
not establish a general instrumentation cause. The visible hatching and
behavior in actual gameplay remain open. The observations below preserve the
pre-experiment audit and its provenance.

Instrumented captures show a systematic signature consistent with an effective
zero derivative partner. Whether normal rendering produces it, and whether it
causes the reported hatching, remain unknown. No renderer fix is justified yet.

The counts, parity analysis, shader-history comparison, and experiment proposal
below were supplied by the user's offline audit. They were not re-tallied or
replayed in this documentation update. The supplied
`/private/tmp/cosmicr-static-audit/head-diag.metal` was inspected directly:
it declares interpolator 1 as `interpolant<float4, interpolation::perspective>`,
executes device atomics before loading register 1 through
`interpolate_at_center()`, and contains `dfdx`/`dfdy` diagnostic operations.
This corroborates code-generation perturbation, not its runtime effect.
The bundle also contains `head-diag.spv` and `jacket-session.log`; these are
temporary evidence paths, not durable repository artifacts.

## Observations and limits

| Oct 24 run | Scale | Draw | Rows with at least one axis equal to ±UV |
| --- | --- | --- | --- |
| 180549Z | 2× | 374 | 508 / 1,368 (37%) |
| 183258Z | 1× | 105 | 648 / 1,172 (55%) |
| 182529Z | 1× | 532 | 0 / 1,129 (0%) |

The reported parity is exact: horizontal `−UV` occurs only at even x and
`+UV` at odd x, with the same relationship for vertical derivatives and y.
That supports an effective zero-valued partner in derivative evaluation.
It does not identify the host condition responsible. The earlier explanation
of stale/uninitialized gradient slots is withdrawn: those variables start
at zero, which would log zero rather than `−UV`.

The tiny guest head PS `79A3448304FA0D22` samples raw register-1 xy for tf0
in its first unpredicated block. Guest control flow there is uniform. The
jacket capture, session `1792985630171679`, diagnostic version 10, reportedly
adds `InterpolateAtOffset` on interpolator 1. The resulting pull-model input
changes how register 1 is obtained. The Oct 24 captures reportedly had no
`InterpolateAtOffset` yet show the same signature, so pull-model interpolation
alone cannot explain all observations. The common pre-load atomics and
depth-failed helper partners are untested candidates. The diagnostic gate
latches at startup; disabling capture for individual frames does not establish
use of the normal shader variant.

Primitive 2061 remains the strongest reported lead because it connects a
derivative through mip choice and sampled color to a stored pixel on an
affected surface. It is still an instrumented chain. Draw 532's zero rate
versus draws 105 and 374's high rates is unexplained.

## Corrections to inherited conclusions

- “Revision 10 adds no derivative operations” and “all variants pass
  spirv-val” apply only to the historically tested modules. The later 2061
  build adds fine derivatives and `InterpolateAtOffset`; the offline audit
  reports validation failure for `PrimitiveId` without a permitting capability.
  Validation was not rerun for this documentation update.
- Coarse and fine results are not independent evidence on this Metal path:
  both reportedly lower to the same `dfdx`/`dfdy` operations.
- The simple MoltenVK derivative probe closes only its tested configuration.
  It did not test pull-model interpolation, early fragment tests,
  depth-failed quad partners, or the translated shader's structure.
- The reported mip-4 majorities, 850/933 and 726/959, may be contaminated by
  this signature. Preserve texel-decode findings; treat normal-rendering LOD
  conclusions as unproven. The cited numbered sections were not located in
  the current docs tree, so these counts are retained here as reported evidence.
- “Non-diagnostic” does not mean pristine: the head shader reportedly retains
  hash-gated debug code, including a uniform-selected output override and
  LOD-0 resample. Record the relevant uniforms as zero for a baseline.
- The region compiled into the dumped 2061 shader, x 598–615 and y 12–30,
  excludes (640,62). Confirm from capture configuration whether the region
  filter was disabled; do not assume that provenance question is resolved.
- Jacket, tf4, deferred-replay, and perspective-probe results still require
  their own artifact-backed write-ups. This audit does not fabricate them.
- Existing closures for skinning, UV interpolation, tf4, deferred arithmetic,
  and resolves are unaffected by this derivative-specific reopening.

## Original experiment proposal

This section preserves the proposal. Implementation, validation and runtime
status are tracked in the [experiment record](ben-quad-partner-experiment-20261026.md).

Use the same shader binary for normal output and a new `face_stage_mode`
marker output. Retain tf0's actual gradient operands and coordinate in locals;
add no derivative operations, `InterpolateAtOffset`, atomics, or storage-buffer
writes for this marker. Select the output only at the final color selection:
R marks the horizontal signature, G the vertical signature, and B coverage.

Define each axis test using the complete two-component gradient vector,
compared with `+UV` or `−UV` in the same coordinate units. Exclude the
degenerate zero-coordinate/zero-gradient case. Document the exact comparison
and any tolerance before measuring; do not substitute a one-component test.

Before running, generate before/after head SPIR-V and Metal and require
`spirv-val` to pass. Check that interpolation, derivative operands, sampling,
and control flow before final output selection are preserved. Retaining locals
and selecting an extra output can change optimization and register lifetimes;
do not promise that a textual diff will contain only the final selection.
Confirm modes 0 and marker mode use the identical binary within each run.

Run one 1× replay with diagnostics disabled, switching to the marker at frame
6000 only. Read per-sample attachment snapshots immediately after the head and
jacket draws. Keep draw identity, relevant uniforms, shader/build hashes,
coverage, sample handling, and attachment state in the evidence packet.
Compare marked shares separately per draw, not individual pixels across poses.
Explicitly distinguish output resolution from MSAA sample count.

Repeat with diagnostics enabled as a positive control. Compare marker rates
with logged signature rates over matching regions and populations; invocation
logs and surviving attachment samples have different denominators, so raw
percentages need not agree without accounting for depth rejection/overwrites.

The original full-vector comparison did show zero markers without diagnostics
and a high rate with revision 11. The later component-wise mode-20 capture was
positive without storage diagnostics, and the translated synthetic carrier was
positive at 2×. The full-vector result therefore does not establish that
instrumentation is necessary for the signature in general. Both predicates
remain configuration-specific; neither explains or closes the visible
hatching. A marker without storage diagnostics establishes the signature in
that marker binary and setup, while correlation with hatching and the marker's
own perturbation still need assessment. See the
[follow-up evidence](ben-quad-partner-followup-20261026.md).

## Renderer-fix threshold

Require the marker without diagnostics, demonstrated correspondence with the
hatching, and a standalone Metal/Vulkan reproduction isolating a specific host
condition. Confirm Xenos semantics require valid interpolated values for the
relevant quad partners. A fix must restore valid partner values, preserve guest
sampling behavior, and have a focused regression test. Only the user can give
visual acceptance. No implementation or runtime experiment was performed as
part of this documentation update.
