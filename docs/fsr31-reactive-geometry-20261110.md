# FSR rejected-object geometry coverage — 2026-11-10

Implemented and built offline. No new hidden/visible game run, GPU readback,
performance measurement or visual acceptance.

## Problem and change

The preceding candidate filled the whole reactive mask for roughly five
unmatched/ambiguous object draws per frame because their scissors covered the
whole scene. Full-mask value 1 suppresses temporal accumulation in the inspected
FSR source even when the API reset flag stays false.

Supported rejected draws now issue one auxiliary coverage draw immediately
after their original guest draw. It uses the same current host vertex shader,
vertex/index memory version, system/bool/fetch inputs, packed float constants,
viewport/scissor, culling and depth bias. No guessed previous pose is needed.
The utility pixel shader writes 1 to an input-sized R8_UNORM mask. It tests depth
equal, writes no depth, and does not replace or alter the original guest draw.

Immediate recording is deliberate: deferring pointers until upscale would not
freeze reused guest buffers or converted indices. Current float constants are
mapped into the mask pipeline's own dynamic buffer. The original shared buffers
and geometry remain current between the original draw and its mask command.
Target/viewport/resource caches are invalidated for the following guest draw.

The geometry mask is cleared once per presentation frame, associated with its
depth texture, and only returned for that frame and depth surface. FSR copies
this coverage into its reactive input, then overlays any conservative fallback
scissors. Without geometry coverage it starts from zero. A mismatched input
size/format fails explicitly rather than silently treating missing coverage as
valid. Frame gaps/view changes/camera failures retain whole-view reset behavior.

## Supported cases and fallbacks

The initial geometry path supports ordinary single-sample depth-writing draws
with no vertex texture reads, stencil test, pixel-written depth, or known
alpha/discard coverage changes. It uses the already translated current VS and
does not depend on a motion VS or a previous object match. This directly targets
the persistent new/ambiguous-match rejection classes in the prior log.

Other cases retain the existing scissor fallback. Failed/unready mask shaders,
pipelines or allocations also fall back; the original guest draw has already
executed and is never skipped for a mask failure. Mixing a second depth surface
into the same frame's geometry mask is refused. Fallbacks may still cover the
whole scene; their frequency is not established without a run.

Auxiliary geometry is disabled while a guest occlusion query is open. Otherwise
it would add samples to a guest-visible result and violate rendering semantics.
Existing NativeX entry checks reject memexport shaders before the mask path;
this patch does not add shader memory-export replay.

Geometry coverage is still conservative: mask pixels can remain set if later
geometry occludes the rejected object. There is no claim of exact final-visible
coverage, repaired previous geometry, or complete transparent/HUD motion.
Extra attachment switches and coverage draws may cost CPU/GPU time. This is a
correctness candidate, not an accepted optimization.

## Offline checks and next inspection

Game files verified. `cosmic_destruct`, `native_motion_history_test` and
`native_fsr_contract_test` built. Host tests passed, including compilation of the
actual utility fragment shader; eligibility/fallback rules; unchanged original
draw state; preserved raster state with depth writes disabled; and rejection of
auxiliary draws inside guest occlusion queries. All 27 runner/tooling tests pass.
GPU pipeline creation and raster coverage remain unverified.

Existing rejection logs remain, with additions:

- `NXR_REACTIVE_GEOMETRY`: auxiliary draw and fallback draw counts per interval.
- `NXR_REACTIVE_GEOMETRY_FALLBACK`: counts by reason, including pipeline readiness,
  special coverage/depth behavior, depth surface changes and guest queries.
- `NXR_TEMPORAL_REACTIVE`: adds `geometry_frames`; `full_scissor` continues to
  identify full-screen fallback scissors, not measured geometry-mask pixel area.

The next authorized inspection should check geometry draws versus fallbacks,
full-scissor frequency, actual mask coverage and temporal history. A zero reset
counter alone still does not establish accumulation or visual correctness.

Patch: `patches/nativex-fsr-reactive-geometry-20261110.patch`; incremental base
snapshot `out/fsr-geometry-mask-base`; hash and base revision recorded in
`external/nativex/provenance.json`. Root host tests and CMake dependency update
are separate from the imported-source patch. Do not reapply to the current tree.
