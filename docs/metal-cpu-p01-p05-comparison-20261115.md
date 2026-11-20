# P01–P05 saved-control comparison

Verdict: a substantial CPU improvement is visible, but gameplay remains slow.
This is a saved diagnostic comparison, not a fully matched performance or visual
acceptance gate. No game was launched for this analysis and no defaults changed.

## Inputs and workload alignment

- Control: `out/runs/20261115T144011Z-metal-title-hold-check-a766ab`.
- Candidate: `out/runs/20261115T154652Z-metal-title-hold-check-ff9ea1`.
- Replay SHA-256 matches:
  `acf46fa627ee231dd0f76bc6f9bc1f32d1145a1fc114019dbd97d0921d18f325`.
- Recorded settings match except the per-run diagnostic output directory:
  Native Metal, 1×, 120 Hz, same time-clock replay and 110-second timer.
  Runtime/GPU library hashes match; the executable hash changes as expected.
- First ten consecutive frames with at least 230 draws start at control frame
  **4299** and candidate frame **4396**. This identifies the heavy-workload
  transition, rather than aligning raw frame numbers.
- Compare control's final 100 frames **4340–4439** with candidate **4437–4536**:
  both are transition-relative offsets +41 through +140. Mean draw counts are
  **283.94 versus 283.86**. This is a strong workload proxy, not proof of identical
  geometry: the control lacks per-frame primitive/texture identity counters.
- Separately report candidate's final 100 frames **5060–5159** to check persistence.

## Gameplay comparison (mean milliseconds unless specified)

| Metric | Control final 100 | Candidate aligned 100 | Candidate final 100 |
|---|---:|---:|---:|
| Present interval | 57.108 | 45.345 | 46.159 |
| Guest Present FPS (1000 / mean interval) | 17.51 | 22.05 | 21.66 |
| Draws/frame | 283.94 | 283.86 | 286.41 |
| Draw CPU, inclusive | 50.766 | 39.169 | 39.781 |
| Legacy texture scope, inclusive/overlapping | 23.284 | 14.366 | 14.640 |
| Texture lookup/verification scope* | unavailable | 14.140 | 14.389 |
| Texture decode | unavailable | 9.793 | 9.982 |
| Index decode/conversion | unavailable | 0.063 | 0.064 |
| Metal state/draw encoding sub-scope | unavailable | 0.124 | 0.127 |
| Descriptor/sampler preparation sub-scope | unavailable | 0.062 | 0.053 |
| Constants/root packing | unavailable | 0.143 | 0.147 |
| Vertex copy | unavailable | 0.228 | 0.235 |
| Shader scope, inclusive | 0.347 | 0.343 | 0.352 |
| Signature tracking (outside Draw) | unavailable | 0.072 | 0.076 |
| GPU completion wait | 0.002 | 0.002 | 0.002 |
| GPU execution, executor buffers | 9.804 | 9.387 | 10.546 |

Aligned interval improves **11.763 ms (20.6%)**, or about **26% more guest FPS**.
Candidate's final window remains 10.950 ms faster than the control window, with
0.87% more draws. This explains why it still feels slow: roughly 22 FPS remains
far from 30–60 FPS despite a meaningful improvement. Broad whole-run averages
are misleading because the candidate completes many more gameplay frames.

## Important instrumentation defects

Do not sum the texture rows or treat them as independent hash/decode/upload costs.
In the reviewed source:

- `GuestTexture` has an outer `TextureUpload` scope around the whole function
  (`src/native_metal_draw.mm:236`), and `replaceRegion` adds another scope with
  the **same** metric (`:382`). The logged value double-counts nested upload time
  and includes hashing, decoding and other work. It is not pure GPU upload CPU.
- `load_texture_fetch` wraps everything in `TextureLookupVerification` (`:815`),
  including GuestTexture/decode/upload; hashing adds that **same** metric again
  (`:318`). Its 14.1 ms cannot be interpreted as 14.1 ms of hashing.
- Decode's 9.8–10.0 ms has its own scope and is already inside both broad texture
  scopes. Missing independent hash/upload metrics prevent exact attribution.
- The 0.12 ms encoding scope is only the code inside its boundaries, not the
  remaining unmeasured Draw cost. At least ~24 ms remains after subtracting the
  broad texture scope and the other non-overlapping named children; the exact
  residual cannot be inferred from these overlapping counters. Do not label all
  of it Metal driver encoding, allocations, or ownership lookup without evidence.

Fix metric nesting/names before making another optimization attribution claim.
Retain one broad texture-parent metric and distinct hash/decode/upload children.

## P01–P05 candidate counters

| Per-frame mean | Aligned 100 | Final 100 |
|---|---:|---:|
| Guest texture cache hits | 339.88 | 343.93 |
| Same-batch verification hits (subset of hits) | 220.32 | 224.04 |
| Full-content hash calls | 122.55 | 122.89 |
| Hashed bytes | 21,650,350 | 21,665,915 |
| Decoded bytes | 11,409,644 | 11,567,104 |
| Uploaded bytes | 11,409,644 | 11,567,104 |
| R8 decode/upload calls | 0 | 0 |
| New Metal allocations (instrumented sites) | 0.03 | 0 |
| Index bytes decoded | 552,449 | 557,871 |
| Index conversion bytes | 1,894 | 2,426 |
| Scratch capacity growth | 0 | 0 |
| Shader hits / misses | 283.86 / 0 | 286.41 / 0 |

What worked: instrumented index/buffer allocation churn is effectively removed,
shader steady-state work is small, and the texture parent scope is substantially
lower. The R8 optimization is not exercised in these windows; do not credit it
with the measured gain. Counters cover their instrumented sites, not every Metal
or host heap allocation in the process.

What remains: **~20.7 MiB is still hashed and ~11.0 MiB decoded/uploaded every
frame**. The last record has three decode calls. The recurring byte total equals
one 1024×1024 plus two 1280×720 four-byte images exactly. This suggests full-size
shadow/depth/render resources falling through a guest-memory conversion path;
it does not identify the three addresses/formats or establish their producer.
Record those identities and the reason for rejecting an available GPU producer
before changing resource ownership. Dynamic resources genuinely changing every
frame must not be frozen to obtain a cache hit.

Ownership intervals in the final window range **806–975**, decreasing from 975
to 806. Maximum reported interval high-water across the run is **1,804**. The
counter is reset with each frame, so its per-frame high-water is not a persistent
process-lifetime watermark. This run shows no monotonic interval accumulation;
it cannot prove all long-running lifetime behavior.

## Runtime and visual evidence limits

Candidate records 5,160 completed presents, has a replay-complete marker, executor
success, no unsupported contract and no unmet requirements. Control stopped at
4,440 presents without a replay marker. Candidate manifest says `captured`, but
**summary.valid_capture is false**: the configured timing target is still 10,000
presents. Report replay completion separately from the unmet timing/capture gate.

The available candidate PNGs are `diagnostics/present-8/window.png` and
`diagnostics/present-18/window-positive.png`. The latter has a positive-present
receipt but the inspected image is black. These early-window captures do not
prove a menu background or playable-scene rendering failure, nor do they verify
the menu fix or winding fidelity. No title/gameplay-specific PNG was retained
in this run. User's prior menu acceptance stands; new visual acceptance cannot
be inferred from this run's captured status or draw totals.

## Next work, in order

1. Repair overlapping texture metrics and add bounded per-texture hash/decode/
   upload identities, producer/rejection reason and changed-byte/generation
   information. Keep frame-level records compact.
2. Explain the three recurring full-image conversions. Reuse actual GPU-resolved
   textures when their contract matches; otherwise preserve correct dynamic
   conversion. Do not replace real updates with immutable cache entries.
3. Attribute the remaining Draw CPU via scopes around the uncovered setup code
   or a single focused CPU sample, rather than optimizing the already-tiny index
   and encoding counters again.
4. Fix the run target/timer mismatch and retain title/gameplay captures in the
   next authorized verification. No additional run was started here.

Performance result is promising and exceeds the 1 ms threshold observationally;
full acceptance remains limited by workload-proxy matching, the incomplete saved
control, invalid_capture status and absent scene-specific visual evidence.
