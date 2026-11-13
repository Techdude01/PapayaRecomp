# FSR motion and history analysis — 2026-11-09 UTC

Subsequent implementation: [motion-history safety changes](fsr31-motion-safety-fixes-20261109.md).
The findings below describe the pre-fix source. Some gaps are now guarded by
history rejection; missing previous geometry and reactive masks remain open.

Scope: read-only inspection of rendering code and the already completed FSR
diagnostic. No game launches, test execution, or rendering changes in this pass.
The user's emblem crop reports a visual problem; its exact frame/pass is unknown.
The analysis identifies mechanisms and gaps, not a proven cause for that crop.

## Basic vector convention is consistent

FSR's local SDK (`ffx_fsr3upscaler_callbacks_glsl.h::LoadInputMotionVector`)
scales vectors by `motionVectorScale / renderSize`. Its preparation pass adds
the result to current UV to find previous UV. NativeX supplies previous-minus-
current motion in input pixels and `motionVectorScale={1,1}`. That agrees.

For an object moving right by ten input pixels, motion X should be -10. At
1280-wide input, FSR gets -10/1280 in UV; this is twenty output pixels at 2×
upscale. Setting the scale to 2 or flipping the sign would be wrong for those
units. There is no established global sign or factor-of-two bug.

The camera motion shader removes current viewport jitter before reconstructing
the point. With identity reprojection it yields zero motion even as jitter
changes. Object motion uses unjittered clip-position differences; jitter is
applied via the raster viewport. FSR's jittered-vector cancellation flag is not
enabled. These choices are internally consistent; blindly adding previous-frame
jitter or enabling cancellation would risk subtracting jitter twice.

## Highest-priority gap: inferred camera motion is accepted too easily

`CameraVote::Result` accepts any nonempty candidate list and returns the largest
group. It imposes no minimum count, majority, independent-object requirement,
or rejection on large motion. `DrawPath::TakeCameraVote` directly uses that result
as the camera winner. Repeated identical matrix pairs count as additional votes.

Consequently, several draws of one rotating object can supply the global motion
for the entire image. A majority of draw calls is not necessarily a set of
independently static world objects. The resulting fullscreen camera vectors can
be wrong outside that object, even though voting reports perfect agreement.

Existing runtime evidence: the menu portion had three offers/three winning votes
per application; gameplay later had approximately 50 offers/34 winning votes.
The logs compare against **zero view-hook reference matrices**. Their reported
zero-pixel difference is not validation. The sparse menu vote makes this a strong
suspect for menu/emblem trouble, but the crop is not mapped to those draws.

Relevant code: `camera_vote.cpp::Offer/Result`, `draw.h::TakeCameraVote`,
`upscaler.cpp::Upscaler::Apply`, and `renderer.cpp::UpscaleScene`.

## Object history is heuristic, with concrete ambiguity

`ObjectMotion::Match` keys history by shader, vertex/index addresses, vertex count
and index-buffer type. Multiple objects sharing that key are selected by exact
or nearest vertex-constant values. Previous entries are not consumed or matched
one-to-one, so two current instances can select the same previous instance.
There is no maximum acceptable matching distance.

Changing an instance's pose, crossing another instance or recycling a guest
buffer address can therefore produce an incorrect previous transform rather than
a clean history rejection. This is a source-level possibility; no instance-level
misassociation has yet been measured in the reported emblem.

## Previous constants are available; previous geometry is not

The motion shader patch runs the original vertex shader twice, substituting old
versus current float constants. It does not substitute previous vertex/index
contents, previous bool/loop constants, or previous fetch descriptors. Motion
replay retains the current index-buffer handle and current guest-memory mirror.

This can reconstruct skinning/rigid motion driven by tracked float constants,
but cannot generally reconstruct prior positions for CPU-rewritten/deformed
vertex streams. With unchanged constants such a draw can even be classified as
unchanged. Dynamic geometry history and address reuse need an explicit contract.

Relevant code: `draw.cpp::KeepMotionDraw/DrawObjectMotion`,
`spirv_patch.cpp::MakeMotionVertexShader`, `motion.cpp::ObjectMotion::Match`.

## Motion coverage is intentionally incomplete

Only jittered scene draws that write depth enter object matching/replay. Vertex
shaders using texture bindings are excluded from replay. Missing/unready motion
shaders or pipelines also leave the fullscreen camera vector in place. The
motion pixel shader does not replay the original pixel shader's opacity/discard;
depth-equal testing limits coverage but is not proof of identical coverage for
all materials. Previous viewport origin/size is not retained either.

Transparent layers, animated texture content and supported-but-unmatched geometry
can thus retain camera-only motion if they occur inside FSR's color input. The
dispatch supplies no reactive/transparency-composition masks. Those masks are
optional in the API, but their absence leaves these exclusions without explicit
history-rejection guidance.

The settled log's approximately 17 motion draws do not prove a coverage fraction
of 17/349: many guest draws are post-processing, static, or outside the selected
view. Per-draw eligibility and coverage need to be distinguished.

## Scene identity and history reset are not explicit enough

The automatic view begins at the first suitable perspective/depth-writing draw
and ends at the first matching resolve caller and output dimensions. Color is
updated as output-sized RT0 draws occur, while depth can remain the most recent
bound depth target. These rules do not independently prove correct scene/UI
separation or matching color/depth provenance.

History resets on frame discontinuity, resource resizing or missing usable
reprojection. There is no explicit scene-ID/view-ID or camera-cut reset. Switching
between same-sized view sources can retain history if frame continuity and some
vote remain. A menu emblem or overlay might also legitimately belong inside the
scene; it must be mapped before deciding to move it after the upscaler.

Camera near/far/FOV can remain defaults in auto-view mode because they are
derived from the hook matrix, while reprojection uses the independent vote.
The depth normalization uses the last jittered viewport's depth range, so mixed
depth ranges would need checking. Neither issue has been measured in the crop.

## Recommended implementation order, without new runs

1. Establish camera/view provenance and confidence independently from moving
   object votes. Record why a candidate is accepted or rejected; a raw vote-count
   threshold alone does not solve correlated votes from one object.
2. Define stable object history and reject ambiguous/reused matches. Represent
   previous geometry explicitly where supported; otherwise classify the draw as
   lacking valid temporal motion rather than pretending it is camera-only static.
3. Define unsupported material/opacity coverage and reactive handling. Map the
   emblem to its draw/texture/resolve before proposing a UI-specific exclusion.
4. Reset history on actual scene/view changes and camera cuts; align camera
   metadata and depth provenance with the chosen color input.

Future host-only checks can cover identity/static jitter, known X/Y translations,
two-instance ambiguous matches, dynamic-vertex history and same-size view changes.
They are proposed, not executed in this pass. Future GPU captures should inspect
color/depth/vector provenance and vector coverage before adjusting temporal
accumulation weights. No motion-vector fix or fine visual acceptance is claimed.
