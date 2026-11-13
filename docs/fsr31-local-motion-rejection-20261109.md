# FSR local motion rejection — offline correction, 2026-11-09

The visible candidate run `20261109T041137Z-replay-fsr-720to1440-4a9763`
was stopped on request. The user reported unchanged visuals. The archived log
shows 600 applications and 600 object-triggered history resets in every gameplay
window ending at frame 4200, 4800, 5400 and 6000, despite an accepted camera.
The reset branch also suppressed all object-motion replay. This was a policy
failure in the previous safety patch, not evidence that vectors were repaired.

This correction has been built and host-tested only. No game was launched.

## Correction

For FSR, uncertain object matches and unsupported/unready motion replays now
record the draw's input-resolution scissor as conservative reactive coverage.
A zero-cleared R8_UNORM texture is filled with one in those regions, transitioned
to shader-read state and passed through the actual FSR API `dispatch.reactive`
input. The Vulkan resource format mapping includes R8_UNORM, and the optional
mask is checked for input dimensions and format before dispatch.

A represented object rejection no longer requests a whole-view reset or prevents
other objects' valid motion replay. Frame gaps, resource/view changes, missing
camera estimates and large/nonprojectable camera reprojections still reset.
Other upscalers keep conservative whole-view rejection because equivalent mask
support has not been wired for them.

Rectangles are clipped to the temporal input dimensions. Contained rectangles
are discarded, and overflow beyond 64 regions expands a conservative union
rectangle. The mask is cleared on every application and CPU regions are cleared
at frame end. Guest draws, guest synchronization and original depth output are
preserved; there is no extra guest-geometry/depth prepass.

## Limits and next inspection

Scissors are bounds, not exact visible object coverage. A rejected full-screen
scissor can make the entire input reactive. The mask reduces temporal history
weight; it does not guarantee complete per-pixel history rejection, reconstruct
previous geometry or supply missing object vectors. This is a conservative
fallback and a diagnostic step, not a completed vector implementation.

The preceding runtime log did not distinguish rejection reasons, so the exact
shader/draw responsible cannot be established offline from that log. The next
run will report:

- `NXR_MOTION_REJECTION`: reason, draw count, representative history key,
  vertex/pixel shader hashes and scissor. Reasons separate new objects,
  ambiguous/reused matches, vertex textures, stencil, pixel depth, and
  unavailable motion shaders/pipelines. Counts cover the preceding logging
  interval; the representative draw is its first rejection for that reason.
- `NXR_TEMPORAL_REACTIVE`: applications with masks, applications containing a
  full-screen scissor, and rendered rectangle count. `full_scissor` is not an
  exact pixel coverage measurement or union-of-rectangles area.
- Existing `NXR_TEMPORAL_HISTORY` and object-motion counters: verify that
  accumulation and supported motion replay actually occur.

Sparse menu camera estimates can still be rejected. The reported emblem's draw
has not been identified, so no improvement to it is claimed. A future visual
verdict belongs to the user; no performance acceptance is claimed.

## Offline validation

Supported game data verified. `cosmic_destruct`, `native_motion_history_test`
and `native_fsr_contract_test` build. Host tests cover mixed ambiguous and valid
object histories, one-to-one matching, local rejection preserving continuous
scene history while retaining gap/view resets, rectangle clipping, containment,
bounded conservative overflow and per-frame clearing. Existing FSR ABI/sizing/
view lifecycle checks and all 27 tooling tests pass.

Patch: `patches/nativex-fsr-local-motion-rejection-20261109.patch`. Incremental
base snapshot: `out/fsr-local-history-base`; provenance and patch SHA recorded
in `external/nativex/provenance.json`. Shader/pipeline creation, GPU mask content,
FSR mask consumption and visual behavior remain unverified at runtime.
