# Ben sampling and gradient audit — 2026-10-24

## Captures

Both runs replayed the saved Ben route at 1× and captured guest frame 6000.
They selected the target head pixel shader `79A3448304FA0D22` and used
translator diagnostic revision 10, which retains the exact gradients passed
to the `tf0` and `tf14` texture samples, plus the per-fragment sampled values
and shader output.

- Default sampler run: job `cd0ee3e56c8b4e6d9cc9d860aca94cbb`, target head
  draw 532. The diagnostic read back 1,129 fragment records in the nose ROI.
  Raw log:
  `out/face-gradient-audit-20261024/20261024T182529Z-replay6000-1x-nose-baseline/status-log-append.log`.
- `tf0` mip-filter-linear diagnostic: job
  `cc402f5a3f6c41b58eaa147f0f2a05d8`, target head draw 105. It read back
  1,172 fragment records. The log confirms the targeted `tf0` filter override
  was applied. Raw log:
  `out/face-gradient-audit-20261024/20261024T183258Z-replay6000-1x-nose-linear/status-log-append.log`.

Both runs completed their guest PPM captures. The filter diagnostic is not a
pixel-matched A/B: draw order, fragment coverage, UVs and depth differ between
the two captures. The user remains the visual correctness judge.

## Measurements

**2026-10-26 qualification:** these are instrumented-run measurements, not
established normal-rendering footprints. The offline re-tally reports a
parity-exact `±UV` signature in 648/1,172 rows of draw 105 and 0/1,129 rows
of draw 532. Later component-wise mode-20 testing found marker samples with
storage diagnostics disabled in a frame-6000 capture and in a synthetic 2×
carrier using the captured translated shader; see the
[follow-up](ben-quad-partner-followup-20261026.md). This does not retroactively
validate the logged gradients or LOD estimates as normal-rendering values:
the marker predicate, sample population, scale, and render setup differ. Use
these historical measurements only as evidence from their diagnostic runs,
not as a normal-rendering footprint claim.

For the default run, the offline gradient summary found 1,129 paired finite
`tf0`/`tf14` gradients. The `tf0` isotropic logical-texel footprint estimate
had `log2(rho)` p50 6.80 and p90 8.02. These are estimates from the gradient
payload, **not** measured Vulkan mip selections or anisotropic taps. The very
large anisotropy estimates are numerically ill-conditioned for near-zero
minor axes and should not be read literally. The linear-filter run's `tf0`
estimate was similar (p50 6.87, p90 7.93), as expected: changing the mip
filter mode does not change the retained shader gradients.

The default nose ROI contains 1,129 fragment records at only 305 distinct
integer `xy` coordinates; each coordinate has 2–10 records. At a shared
coordinate, the median range among records is 0.189 in `tf0` UV, 0.241 in
sampled `tf0` RGB distance, 0.179 in final RGB distance, and 0.000139 in depth.
Thus, treating every neighboring log record as a neighboring pixel would be
wrong. The coordinate collisions are consistent with multiple fragments or
overlapping geometry at that screen location, but this capture has no
primitive ID and does not establish their exact cause.

## Assessment of the sampling hypothesis

The probe proves the translated shader supplied finite gradients and produced
real per-fragment samples in the instrumented nose ROI. It also shows
multiple recorded values at the same screen coordinates. Its footprint
estimates do not establish minification in normal rendering; the diagnostic
variant may perturb the derivative path.

It does **not** prove that the gradients are wrong, that Vulkan chose the
wrong mip, that a particular texel sample created a visible diagonal, or that
the raw fragment values correspond to the final depth-winning surface. We
cannot approve or disprove the sampling hypothesis with this evidence. The
`tf0` filter run is not a controlled visual comparison, and no rendering fix
is justified.

## Evidence limit and next discriminator

The current diagnostic record contains screen coordinate, depth, UV,
gradient, sampled `tf0`/`tf2`/`tf14`, and shader output. It omits primitive
identity and depth-test/color-write survival. The repeated coordinates make
cross-pixel derivative comparisons ambiguous because candidate pairs may
belong to different overlapping fragments.

To go further, capture primitive identity (or otherwise associate each
fragment with its indexed triangle) and depth/color-write survival for the
same draw, then compare same-triangle neighbors across a visible diagonal.
That can distinguish a UV/attribute discontinuity from a gradient/sample
change and from an output change after sampling. Until that seam is measured,
the sampling hypothesis remains plausible but unverified.

## Fragment ownership blocker follow-up — 2026-10-24

No new fragment capture was made in this follow-up. Inspection of the active
runtime path shows why merely adding fields to the existing fragment SSBO would
not resolve ownership: frame 6000 uses `target_path=host`, so the translated
fragment shader's SSBO records describe shader invocations, while Vulkan's
fixed-function depth/stencil and color-write path determines attachment
ownership. A logged invocation may be rejected or later overwritten; the record
alone does not establish ordering or survival. The draw uses
Xenos 2× MSAA at 1× output scale, so a pixel-level result also needs per-sample
ownership.

The current render-target images have `SAMPLED` plus color-attachment or
depth/stencil-attachment usage, but no transfer-source usage. The current
snapshot request header is only a parser/contract; there is no runtime
consumer. Therefore the precise missing measurement is a per-sample snapshot
of the host color and depth attachments immediately after the target draw and
after later writes to those attachments. It must be taken at a render-pass
boundary (or by an equivalent supported Vulkan diagnostic mechanism), with
barriers/layout tracking, and must not infer survival from fragment-shader
logging. A compute snapshot using the existing sampled attachment views is a
viable narrow seam; it should capture raw per-sample color/depth for a small
ROI. Pair this with the target draw's index buffer and post-host-clip vertex
output to reconstruct triangle identity and interpolate/check the matching
recorded UVs. Direct `PrimitiveId` instrumentation is unsuitable here because
MoltenVK reports `geometryShader` unsupported, and Vulkan's SPIR-V
`PrimitiveId` fragment input requires a Geometry, Tessellation, or Mesh
capability.

Xenia's Vulkan implementation provides a mechanism-level comparison, not a
diagnosis of this artifact: its host render-target path relies on Vulkan's
attachment tests; its FSI path manually updates per-sample coverage and depth /
stencil state in the fragment shader. The local runtime is explicitly using
the host path. This supports the survival distinction above and does not
justify porting FSI behavior or changing sampling. No first pipeline stage of
the visible discontinuity has yet been measured, the hatching/nose-seam
relationship is unknown, and mip 3 may still only mask the cause. The eye issue
remains a separate occlusion investigation.

### Smallest next measurement

At the existing 1× replay pose, instrument one ROI that straddles a known
diagonal or nose seam. At the target draw boundary, record each MSAA sample's
color and depth; snapshot the same ROI after each later draw touching those
attachments. In a separate targeted dump, associate the shader-invocation
records with the captured indexed triangles and post-vertex positions. The
ownership comparison then tells whether a candidate invocation passed the
actual attachment test, wrote color, and remained visible or was overwritten.
Only after that comparison should gradients, samples, G-buffer data, and final
shading be ranked as the first discontinuous stage.
