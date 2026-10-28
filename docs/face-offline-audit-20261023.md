# Ben face offline data audit — 2026-10-23

This read-only audit analyzes existing captures only. It does not assess whether
the face looks fixed; the user is the sole visual acceptance authority. No game
launch, new capture, or rendering behavior change was made.

## Paired fragment input/output analysis

Input: `out/face-stage-20261023-bounded-runs/20261023T231543Z-local-candidate-output/diagnostic-status.log`
(SHA-256 `b0553eb86264035b6d821fcb98c0912131e055d30e89c2cbde36b3494e935e43`),
frame 8680 / draw 111 / PS `79A3448304FA0D22`. Reproduction:

```sh
python3 out/face-offline-audit-20261023/analyze.py > out/face-offline-audit-20261023/paired-sample-summary.json
```

The parser joined records only by `(draw, invocation)` and verified matching
coordinates within each triple. It found 25,041 fetch records (8,347 each for
tf0/tf2/tf14), 8,347 shader-output records, and 8,347 complete tuples with no
missing fields, duplicates, or sample/output XY mismatches. Coordinates cover
local ROI x=1255–1298, y=32–82. There are 2,071 distinct XYs; 2,058 have multiple
invocations at that same XY, so invocation counts are not unique pixel counts.

Mean sampled RGB: tf0 `(0.6101, 0.4759, 0.4146)`; tf14 `(0.2993, 0.3011,
0.4170)`. tf2 is captured as scalar `r`, mean `0.1206`. Mean shader output RGB
is `(0.1844, 0.1443, 0.1731)`, with mean G−R `−0.0401` and median G−R
`−0.0296`. Across invocations, 178 outputs have G>R, 1,623 have G>B, and 23
have G greater than both. Normalized green excess `G/(R+G+B)−1/3` has mean
`−0.0525`, median `−0.0494`, and maximum `0.2390`; mean channel brightness is
`0.1673`. The 23 green-dominant invocations average brightness `0.0568`, versus
`0.1676` for the remaining invocations. Maximum normalized green excess is
`0.2390` at local `(1295,43)` with RGB `(0.1326, 0.2811, 0.0775)` and brightness
`0.1637`. The most positive mean G−R at any repeated XY is only `0.00035` at
local `(1276,80)` across five invocations.

Output G−R correlates with sampled tf14 G−R (Pearson `0.8796`), tf0 G−R
(`0.4508`), and tf2.r (`0.3300`). Treat this as descriptive association; tf14
modulation is expected in the guest shader. The captured PS computes tf0×tf14,
conditionally adds tf14.a×tf2.r, then fog/constants; the predicate value and
full constants are absent from these records. tf14 alpha is zero in 8,329/8,347
records and nonzero in 18, but that alone does not tell whether its conditional
addend executed. These shader outputs precede final framebuffer tests,
blending, resolve, display transfer, and presentation, so the counts do not
settle the user's visible green-nose report.

## Five evidence checks

| Check | Existing evidence/result | Missing evidence / interpretation |
|---|---|---|
| Hue contributors | The exact invocation tuples above establish sampled values and shader output. tf0/tf2 UVs are identical in all 8,347 tuples; tf14 UV differs in all 8,347. | No per-stage arithmetic values, PS predicate/constants, post-shader framebuffer color, gamma/resolve result, or human visual verdict. Do not assign the visible hue to a texture from these associations. |
| Final writer | `out/face-stage-20261023-bounded-runs/20261024T000433Z-local-overwrite-census/DIAGNOSTIC-RESULT.md` reports later invocation counts: draws 111/112/113/115/117 = 2,226/1,297/1,338/8,548/4,435, before the lower-strip resolve. Census status-log SHA-256: `d62f567e5a38f863b4c506640f1ce1dfa3218e980b0c4bfd40594366c83e4f11`. | The draw-state log has depth and depth writes enabled (`depth_control=C8700536`). Later draws have alpha test enabled, compare greater (`color_control=8700000C`); face draw alpha test is disabled (`87000004`). Alpha reference, per-fragment alpha/depth result, blend state, and destination before/after are absent. Invocation is not proof of surviving write. |
| Geometry | Older saved draw91 analysis reports finite inputs, prepass/color offline VS clip-position and UV max deltas 0, and valid index range 0–4968 for 4,970 vertices. Shared-edge UV mismatch is zero through 10,592 shared edges (`out/face-stage-20261020/uv-edge-continuity.json`, SHA-256 `a8e149d9b4d49206b8ef347aca771eab68c32f1a8e28c7cafaeab1e13077578c`). | These are offline results from another saved snapshot, not draw111's actual GPU post-VS outputs. This environment lacks NumPy, so this pass did not rerun the saved evaluator or compute winding/degeneracy/normal metrics. No current-pose GPU post-VS stream is present. |
| Mip/sample path | Prior analysis found mip0/mip1 guest-to-staging blocks preserved under endian16 decode and a coherent atlas; captured sampler descriptors and fixed-UV mip comparison are documented in `out/face-stage-20261020/FINDINGS.md`. | The 8,347 records store sampled UV/RGBA but no derivatives, selected LOD, mip weights, filter taps, or BC1 address/block ID. They cannot establish which mip/footprint produced each value or reproduce runtime per-address conversion. |
| Diagonal alignment | Shared-edge UV continuity evidence weakens widespread mesh UV decode corruption for the older snapshot. | No primitive ID, barycentrics, sample/coverage mask, or per-pixel triangle mapping in current records; no exact diagonal-to-triangle/BC1-boundary measurement is possible. Later fragment entries are from a separate session and cannot be joined by draw ordinal to the paired shader samples. |

## Next discriminator

Prioritize same-frame target color/depth evidence at the mapped ROI: for the face
draw and five later candidates, preserve invocation identity, post-discard and
alpha-test result, depth pass/write result, blend state, primitive association
if available, and destination color before/after each draw through resolve.
That determines whether the currently red-dominant shader outputs survive and
which later pass changes them. Separately, extend target shader records with
real non-helper UV gradients/effective LOD and sampled block coordinates; do not
use helper-invocation side effects as derivative records. Any visual conclusion
remains for the user.
