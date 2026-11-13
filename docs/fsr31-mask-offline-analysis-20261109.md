# FSR mask analysis — 2026-11-09

Offline inspection only: existing log snapshot and local NativeX/FidelityFX
sources; no new game run, renderer edits or default changes. The existing
visible session was left under user control.

## What the latest run proves

Run: `20261109T133441Z-replay-fsr-720to1440-dff00e`. A snapshot and computed
counts are saved under that run's `diagnostics/` as
`motion-analysis-snapshot.log` and `motion-analysis.json`.

The five 600-frame intervals ending at 3600–6000 contain:

| Observation | Count / interpretation |
| --- | --- |
| FSR applications | 3000 |
| Whole-view resets | 0 |
| Full-screen reactive scissor applications | 2999 |
| New-object rejections | 6062 draws, 2.02/frame |
| Ambiguous-match rejections | 9730 draws, 3.24/frame |
| Persistent unsupported/shader/pipeline rejections | None logged in these intervals |
| Valid motion replay | About 13–14 draws/application; interval maximum up to 17 |

Successful dispatch logs explicitly show 1280x720 color/depth/motion and
2560x1440 output. This is not native 1440p rendering. The user's visual
observation remains their assessment, not a measured native-reference match.

The representative ambiguous draw uses VS `C5907AEE944A623B` and PS
`ED58716070696DA4`, key `7BB8BD058E43C5F6`. Representative new-object draws use
VS `41B062C33EE4A804` with the same PS. Each shader/key is only the first example
for its reason in an interval, not a complete per-shader attribution. They have
scissor `0,0,1280,720`, sufficient to fill the whole input mask.

## Why zero resets is not sufficient

NativeX writes mask value 1 for rejected scissors. In the inspected SDK source,
`PrepareReactivity` combines the input reactive mask into `fShadingChange`.
`UpdateAccumulation` multiplies prior accumulation toward zero using that
value. With a full mask of 1, its returned current accumulation is zero; storing
an increment for the next frame does not help while the mask stays 1 each frame.
`ComputeBaseAccumulationWeight` uses that returned accumulation as history
weight, so `Accumulate` normally selects the current upsampled color when its
upsampled weight is positive.

Therefore the source-level prediction is effectively suppressed accumulated
color across the scene, despite `dispatch.reset=false`. This is stronger than
merely a small reduction in history trust. Zero reset counters alone must not
be presented as successful temporal accumulation. GPU mask contents and the
executing precompiled shader's internal accumulation were not read back; this
is a traced source mechanism, not a GPU-output measurement.

Sources inspected:

- `src/draw.cpp`: Match, rejection recording, KeepMotionDraw and DrawObjectMotion.
- `src/motion.cpp`: address/mesh key lookup and one-to-one exact matching.
- `src/upscaler.cpp`: DrawReactiveMask and Apply history policy.
- `src/fsr.cpp`: R8 mask resource mapping and dispatch.reactive.
- SDK `ffx_fsr3upscaler_prepare_reactivity.h`: PrepareReactivity / UpdateAccumulation.
- SDK `ffx_fsr3upscaler_accumulate.h`: ComputeBaseAccumulationWeight / Accumulate.

NativeX paths are relative to `external/nativex/NativeXRenderer`; SDK headers
are under `external/nativex/FidelityFX-SDK/sdk/include/FidelityFX/gpu/fsr3upscaler`.
The source-build CMake points to that SDK; generated shader headers are consumed
from `thirdparty/ffx_src/generated`. Their runtime internal values were not sampled.

## Matching findings and limits

The history key includes the vertex shader hash, first vertex-fetch address,
index base address, vertex count and index type. It identifies a buffer-backed
mesh invocation, not a stable guest object. Changing/ring-buffer addresses can
cause a persistent object to appear new; same-key instances with changing
non-shared pose constants can become ambiguous. These are mechanisms established
by source inspection, not confirmed explanations for the two sampled shaders:
component addresses and pose comparisons were not logged.

Returning to nearest-constant guessing would restore potentially incorrect
motion. Removing addresses from the key alone would merge unrelated draws.
Content hashes cannot identify animated geometry by themselves either.

## Recommended next implementation

Replace full-scissor rejection with current-geometry mask coverage, beginning
with the ordinary depth-writing shaders responsible for new/ambiguous matches.
A current-position-only mask does not require guessing a previous pose. Reuse
current geometry/viewport/cull state and test against the scene depth without
writing depth; preserve valid object motion and original guest draws.

The existing motion-replay plumbing provides much of the state snapshot, but
it is not safe to assume its pointers freeze vertex/index contents. The mask
must preserve the data version consumed by the original draw, fetch/bool/float
constants, resource lifetimes, depth bias and sample compatibility. Vertex
textures, pixel-written depth, stencil and coverage/discard need explicit
support or a reported conservative fallback. Depth equality alone does not
reproduce every original coverage rule. This is an auxiliary mask pass, not a
replacement guest draw or a new depth prepass.

Priorities:

1. Geometry coverage for the sampled ordinary shader paths; keep unresolved
   special cases visible rather than pretending exact masks.
2. Minimal per-draw identity diagnostics to distinguish address rotation from
   same-mesh pose ambiguity before changing matching policy.
3. Extend execution-audit reporting to flag sustained full-screen reactive masks,
   alongside all-reset captures. Full-screen masks can suppress accumulation
   without incrementing reset counts.

Do not tune FSR weights or benchmark this as a completed temporal-quality fix
until mask coverage and actual accumulation are established. The menu still
lacks an accepted camera estimate and is a separate unresolved path; its emblem
was not identified by this analysis.
