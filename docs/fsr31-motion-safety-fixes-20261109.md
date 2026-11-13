# FSR motion-history safety changes — 2026-11-09 UTC

Follow-up: the first visible run reset every gameplay frame. The whole-view
object rejection described below is superseded for FSR by
[local reactive coverage](fsr31-local-motion-rejection-20261109.md). This document
records the earlier patch and its original validation status.

Status: source changes and host checks complete; no game launch or visual
acceptance. These changes reject unreliable history rather than claiming to
have recovered missing previous geometry or exact scene/UI semantics.

## Changes

### Camera confidence

The camera estimator now counts distinct draw-history keys, not just raw draws.
Duplicate offers from one key do not add confidence or weight to the mean.
A key proposing conflicting cameras loses its support. A candidate needs eight
raw votes, three distinct sources, and two-thirds of the distinct source count.
The winner is selected by distinct support, so one repeatedly drawn moving mesh
cannot outweigh several independent anchors solely through duplicate votes.
Nonfinite transforms are rejected. Nonprojectable samples are not treated as
zero displacement in motion comparisons.

Draw-history keys are still proxies, not independently verified physical objects
or a guest camera hook. Correlated moving objects can still bias an inferred
camera; this is a confidence guard, not proof of camera identity. Sparse menu
views can now reset temporal history every frame instead of inventing a camera.

Motion draws are retained until the complete view's accepted camera is known.
The old partial-vote shortcut could discard motion before the winner changed.

### Object matching and unsupported motion

A previous draw can be consumed only once. A shared-key mesh requires one unique
exact match in non-camera constants; nearest-constant guesses are removed. A sole
prior instance can still supply changed pose constants. Ambiguous/reused matches
invalidate the view's temporal history for that frame.

Known moving draws requiring vertex textures, original pixel depth output, or
stencil provenance are not assigned unsupported replay motion. Missing/unready
motion shaders or pipelines also mark history unreliable. In these cases FSR
resets accumulation, rather than silently using camera-only vectors as if valid.
The original guest draws remain intact.

This is deliberately conservative and can reduce temporal smoothing or add
motion-pipeline preparation work. It needs runtime inspection and later matched
performance measurement; it is not accepted as a speed optimization.

### View continuity and camera metadata

History now tracks the selected guest color/depth surface descriptions and depth
range. Frame gaps, identity changes, rejected object motion, absent camera motion
and large/nonprojectable reprojections cause resets. A quarter-image displacement
limit is a conservative camera-jump heuristic; it is not an explicit guest cut
event and may reset during legitimate fast motion.

Auto views now pass their detected projection to FSR's near/far/FOV extraction.
That matrix supplies metadata only; it is not promoted into a trusted global
camera-motion anchor. Correct draw/scene selection remains an independent issue.

### Observability

`[NXR_CAMERA_CONFIDENCE]` reports acceptance, distinct support and object-history
validity. `[NXR_TEMPORAL_HISTORY]` reports applications, resets and causes over
the normal frame-statistics window. Repeated resets no longer generate a dispatch
log on every frame.

New manifests for `level-fsr-720to1440` require this telemetry. A capture in which
all observed applications reset history is rejected as an execution audit of
temporal accumulation, even if the FSR API returned success. Historical manifests
without the new requirement retain their original interpretation. Partial reset
counts remain visible and do not constitute fine visual acceptance.

## Validation

The new host regression first failed against the pre-change camera estimator
because three correlated offers established a camera. After the changes:

- `native_motion_history_test` passes: sparse/repeated camera votes, independent
  support winning over duplicates, nonfinite input, ambiguous instances,
  one-to-one consumption, exact static-instance matching, view/frame changes,
  uncertain object history and large/behind-camera jumps.
- `native_fsr_contract_test` passes: mixed SDK/native character ABI, exact
  720-to-1440 sizing, temporal discovery lifecycle and projection metadata units.
- `cosmic_destruct` builds; supported game files verified.
- All 27 tooling tests pass, including the all-reset-history rejection.

Only host checks ran. No new hidden or visible game session was started.

## Remaining limitations

Previous vertex/index contents, bool/fetch inputs and animated pixel content are
not reconstructed by this patch. Some moving geometry with unchanged tracked
constants can therefore remain undetected. Reactive/transparency masks are not
implemented. Surface identity cannot distinguish every semantic view reusing the
same resources. The emblem's exact draw has not been mapped, and no UI layer is
excluded based on a guess. Basic vector sign, input-pixel units and jitter
conventions were left intact.

The next visible inspection must check both the reported artifact and reset/
confidence telemetry. If the artifact persists with valid history, map its
color/depth/motion provenance before changing accumulation weights or excluding it.
