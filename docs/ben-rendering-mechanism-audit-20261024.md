# Ben rendering mechanism audit — 2026-10-24

The rendering defect remains unresolved. No root-cause rendering fix or human
visual acceptance is claimed. This pass preserves the existing rendering
behavior and adds only an opt-in gradient measurement and an offline skinning
comparison. The rejected clear-color swap was not restored.

## New GPU-versus-reference skinning measurement

Run from the repository root:

```sh
python3 bugs/003-ben-face-rendering/audit_skinning.py
```

The script reads the retained 1× session `1792806506022043`, frames 8680 and
8690, and performs independent conventional linear blend skinning using the
captured big-endian VB/palette and native-endian c8–c11 constants. Palette
matrices are column-major. It preserves the four original weight/index lane
pairings and does not normalize the weights. It validates all 22,914 index
multiplicities, repeated GPU positions, shader identity and finite positions
before comparing 4,704 unique referenced vertices per frame.

`bugs/003-ben-face-rendering/skinning-audit-20261024.json` includes the exact
input filenames/hashes and numerical results:

| frame | maximum absolute X/Y/Z NDC difference against (x,−y,z) |
|---|---|
| 8680 | 7.38e−8 / 2.03e−7 / 2.56e−7 |
| 8690 | 5.51e−8 / 1.47e−7 / 2.97e−7 |

The 79 candidate lid-UV vertices and 130 vertices dominated by eye bones 8/13
also agree; their maximum Z errors are below 1.85e−7. The reference uses
float32 rounding but does not require bit-identical dot-product summation.
Per-axis affine fits are reported separately because the host NDC constants
were not serialized. The direct comparison above does not fit its parameters.

This weakens a general ARM64/SPIR-V head-position skinning precision defect:
the observed reference error is orders of magnitude smaller than the reported
eye/candidate-skin depth differences. This measures the head VS
`4197798218650D43`, including its eye-bone vertices; it is **not** a GPU test of
the separate eye VS `7FF3708774FB5864`, normal/tangent outputs, or prepass VS.
Nor does it establish that the overlapping skin triangles are visible lids.

## Sampling path and new measurement

The head PS performs its tf2/tf14/tf0 fetches before its predicated work. For
ordinary computed-LOD 2D fetches, the translator computes coarse X/Y
derivatives and supplies them to an explicit Grad sample. Changing coarse
derivatives to fine derivatives has no established causal justification.
Triangle-edge helper invocations alone do not demonstrate a derivative fault;
Vulkan requires sufficient helper invocations for derivative calculation.
See the [Vulkan shader specification](https://docs.vulkan.org/spec/latest/chapters/shaders.html).

Opt-in translator revision 10, selected only in the existing
`local-candidate-output` diagnostic mode, now stores the exact tf0/tf14
gradient IDs passed to sampling. The original variant reused existing
derivatives; this is not a guarantee about every revision-10 build. The later
primitive-2061 build adds fine derivatives and `InterpolateAtOffset`; see the
[2026-10-26 audit](ben-quad-partner-audit-20261026.md). In the existing 76-byte triple record, tf0's output payload
holds tf0 gradients, tf2's output payload holds tf14 gradients, and tf14's
payload continues to hold RT0 shader output. Gradient component order is
`dUdx,dVdx,dUdy,dVdy`. The transport layout is unchanged; the translator cache
key distinguishes revision 10 from previous instrumentation.

`analyze_gradients.py` validates tf0/tf14 invocation/XY pairing, flags
nonfinite gradients, and summarizes logical texel footprints. Its log2-rho
is an isotropic estimate, **not** measured hardware mip selection, anisotropic
taps, or a visual correctness test. Host-scaled tf14 dimensions need separate
confirmation before interpreting its physical texel footprint.

The bounded hidden/muted 2× attempt was job
`5876535387ad4a61906ec560ef9b9d3b`, diagnostic session
`1792860006318045`, app log `cosmic_destruct_878.log`. 2× was chosen specifically
to measure derivatives in the configuration implicated by the retained report.
The exact historical input schedule was used. Frame 8680 reported
`not_selected`, draw 71, PS `DC1AE59BDC405EAF`: there were no eligible Ben
draws and **no gradient measurements**. The job-scoped frame-8695 readback is
a title screen; it was inspected only to identify scene selection failure.
No face/body/eye appearance assessment was performed.

The run completed normally (`capture_complete`, child 0). The wrapper restored
the pre-run plugin/config, removed the gate, certified descendant retirement,
and the bridge returned idle. The inner runner's own cleanup field remained
false; its result is not substituted for the wrapper's separate retirement
record. Artifacts and receipts are under
`out/face-gradient-audit-20261024/20261024T164005Z-local-candidate-output/`.

## Corrections to inherited conclusions

- The 555 eye-behind-skin observations are one geometric sample per overlap
  polygon, calculated from the head output. They are not actual depth-test
  failures from the separate eye draw. Eyelids covering eyes during a blink
  is not by itself erroneous; a valid fix must preserve that occlusion.
- The historical 100% BC1 comparison is an **order-free block multiset** test
  on one older texture capture. It does not prove block addressing, current
  2× image contents or runtime filter footprints. The atlas contains green
  jacket texels; whole-atlas `G−R ≤ −39 everywhere` is not established.
- Historical mip-3 tests targeted tf0, but also changed filtering/anisotropy
  or differed in pose. The later LOD-0 test substituted only the head tf0
  fetch, including a diagnostic RGB output `(U,V,diffuse.G)`. These are not
  controlled proof that mip selection is the root cause of the reported
  high-resolution diagonals. The user's symptom report remains authoritative.
- The deferred PS reconstructs position from depth and projective coordinates;
  clean tangent-space tf4 texels alone cannot validate its sampled G-buffer
  normals, depth, resolve mapping or lighting. No correction to that guest
  arithmetic is justified by this pass.

## Existing overrides requiring separate treatment

These were already present when this investigation began and were preserved:

1. `EyeballDrawScope` identifies draws by `index_count == 882` **or** either
   eye shader hash. It overrides guest polygon offset with constant −0.001
   and slope −1 in both host and interlock paths. The retained frame trace
   includes 882-index draws using other shader pairs, and eye VS draws in
   1024×1024 shadow passes. This is broader than the visible eye color draw.
   The constant term is subsequently scaled by about 2²⁴; it is not an
   innocuous sub-ULP adjustment. Vulkan bias uses constant × representation
   increment plus slope × depth slope; see the
   [rasterization specification](https://docs.vulkan.org/spec/latest/chapters/primsrast.html).
2. `GetSamplerParameters` changes guest point mip filtering to linear whenever
   either resolution scale exceeds 1. It affects all applicable samplers,
   rather than correcting a demonstrated tf0 fetch error.

Neither override establishes a compatible fix for the original defect. They
must be identified explicitly in any future baseline, rather than silently
presented as authentic guest depth/filter state. The rejected clear-color
swap must remain excluded.

## Verification and remaining discriminator

- `rexgpu-xenos` and the Release translator harness built successfully.
- The six modules emitted for this historical check passed `spirv-val --target-env vulkan1.2
  --scalar-block-layout`; normal/reset-normal modules were byte-identical.
- Those six variants contained three `OpDPdxCoarse` and three `OpDPdyCoarse`
  operations. This does not cover later revision-10 variants: the 2061 module
  adds derivative/interpolation operations and reportedly fails validation
  because its `PrimitiveId` input lacks a permitting capability.
- The focused fragment diagnostic suite passed 10/10; shader modification
  key tests passed 12 assertions. Both Python utilities compile, and the
  skinning utility ran against both original GPU captures.

The next required mechanism measurement is still the actual tf0/tf14
gradients and sampled values from an eligible Ben draw, followed by the exact
eye-draw post-VS/depth state and surviving writes. The attempted capture did
not reach that seam. No new default renderer fix has been applied, and no
assertion that the nose/body/eyes are fixed follows from these tests.

## Gradient replay at frame 6000 — 2026-10-24

- Job `6a082cf1b54a4dadbf40e64c388c8b10`, run
  `20261024T180549Z-replay6000-gradients`, 2×, elapsed 359.2 s. The earlier
  128-draw-limited attempt (`20261024T175232Z`) took 416.9 s; the 1× baseline is
  about 185 s. 2× was chosen for the reported mip 0–1 high-resolution regime.
  The user reports the artifact also occurs at 1×, so 2× is not required to
  reproduce it and future face diagnostic loops default to 1×.
- The run reached the lower-strip head draw 374 (VS
  `4197798218650D43`, PS `79A3448304FA0D22`, 22,914 indices) and captured
  4,104 records / 1,368 invocation triples. The ROI is x 1230–1246, y 62–85
  local (final y 830–853): the chin/jaw/neck, **not** the nose.
- Correction, 2026-10-26: the exactly `±UV` gradients cannot be dismissed as
  stale/uninitialized `face_stage_samples_[20/21]`: these variables start at
  zero, which would log zero. The reported parity pattern supports an
  effective zero derivative partner in instrumented rendering. The unfiltered
  `analyze_gradients.py` log2-rho (p50 7.52/9.54) and anisotropy (p90 ~1e32)
  cannot establish normal-rendering LOD behavior; see the
  [quad-partner audit](ben-quad-partner-audit-20261026.md).
- Strict filter (both derivative halves match adjacent-pixel UV deltas within
  2%): 183 tf0 rows. tf0 median footprint ≈4.27 texels/pixel (p90 5.83, max
  7.66), anisotropy median 3.21:1 (p90 5.55:1). The derivatives are real, not
  a logging artifact.
- tf14: the UV at the head fragment is (0.487, 0.578), i.e. full-screen v, not
  local-strip v (0.044); clean rows show ≈0.5 texel/pixel and isotropy. This
  does not support a strip-offset deferred-lighting lookup for this draw.
- Hunch: high-detail tf0 sampling with a coarse, anisotropic footprint under
  the guest's linear/point-mip/aniso-off sampler produces iso-LOD contour
  banding (diagonal on curved surfaces) and can pull neighboring green atlas
  content at the compressed nose seam. The guest explicitly requests aniso
  off/point mip, so the port-specific question is whether Vulkan's
  aniso-off/point-mip LOD selection matches Xenos. The nose ROI and selected
  LOD are not yet measured.
- The current 2× path also forces linear mip filtering (the existing
  `GetSamplerParameters` override). Any 2× visual capture made with that
  override is not a pure point-mip contour test; confirm which build produced
  the 2× capture before using it as evidence.
- Next: 1× ROI rebuild (lower-strip offset 384, nose ROI at 1× coordinates),
  record selected LOD/mip per fragment, then a gated tf0-only point-vs-linear
  mip A/B with the user as sole visual judge. No default renderer change.

## Producer-to-consumer replay audit — 2026-10-25

Job `1527014d826e47fc8244c8485c2c0b1a` replayed the saved Ben route at 1×.
Diagnostic session `1792894826529417` captured the actual final lower-strip
head draw 537 (`VS 4197798218650D43`, `PS 79A3448304FA0D22`): 25,506 records,
including 2,592 fragment records, with no overflow. Draw ordinals vary between
replays; shader identity plus the lower-strip state is the stable selector.

The same frame's resource path is:

- G-buffer head draw 27: `VS 41B062C33EE4A804`, `PS ED58716070696DA4`,
  1280×720 viewport, 1× host sample, guest color format `8_8_8_8`, depth
  register `0x2D0`. The PS samples tf4 and encodes its lighting normal output.
- Deferred resolve draw 280: `VS 2FD14D3D03C603F3`,
  `PS 3CC2A52F0A5CB063`, 1280×720 viewport. The copy following it resolves
  `0x0DE20000`, length `0x398000` (3,768,320 bytes), pitch 1280, height 720,
  format 6 (`8_8_8_8`), endian 2 (`k8in32`), unscaled.
- Final lower-strip head draw 537 uses a 1280×336 viewport/scissor in the
  1280×1024 host surface. Its tf14 coordinates map local fragment `(613,20)` to
  normalized `(0.47950965, 0.56210309)`, or texel-space `(613.772, 404.714)`.

The old CPU-side tf14 dump remains all-zero because this texture is GPU-produced.
I enabled the existing resolve readback seam for only the frame-6000 destination
`0x0DE20000`; the saved raw data is
`out/face-stage-20261020/resolve-probe/resolve_001_0x0DE20000.raw`. Decoding its
tiled `8_8_8_8` / `k8in32` bytes and guest BGR swizzle gives texel `(613,404)` as
`(252,201,140,0)`. The captured tf14 sample at `(613,20)` is
`(0.98823529,0.78823531,0.54901963,0)`, agreeing with that texel to less than
`3.0e-8` per channel. Across the 3×4 bounded ROI, 29 valid tf14 fragment samples
all matched their nearest source texel; maximum absolute channel error was
`2.95e-8`.

This establishes correct point sampling and screen-space address mapping for
this measured head fragment region. The region corresponds to the previously
closed hairline candidate, not a user-confirmed hatch or nose crack, so this
does not diagnose the visible artifact. Xenia's fetch translator likewise
separates computed LOD/gradients from register LOD/gradients, and its Xenos
documentation describes EDRAM resolves as format/endian/sample-aware copies.
The single-mip point fetch measured here has no mip ambiguity.

No rendering discrepancy or correction is established. The strongest remaining
mechanism candidate is the G-buffer normal path: skinned normal/tangent outputs,
their interpolation into PS `ED58716070696DA4`, tf4 normal mapping, and the
normal/depth reconstruction in deferred PS `3CC2A52F0A5CB063`. The exact missing
measurement is a same-frame capture of those G-buffer fragment interpolants and
tf4 result, plus deferred tf11 depth/tf13 normal inputs and PS output at matched
head-covered samples. Existing records capture final-head tf0/tf2/tf14 and
positions, but not those G-buffer varyings or deferred inputs. Until that
correlation exists, A (normal/tangent), B (G-buffer encoding/reconstruction),
and C (sample/depth behavior) remain open; no fix is justified.

The snapshot selector now accepts an explicit draw ordinal, while preserving
the default shader selector. The runner's opt-in `--resolve-probe` gate restores
all launch files and limits the frame-6000 dump to the tf14 destination. These
are diagnostic-only changes; guest commands and rendering behavior are
unchanged.

## G-buffer/deferred attachment chronology — 2026-10-25

The replay runner's staged plugin originally pointed at the stale top-level
`librexgpu-xenos.dylib`; that first attempt did not update the snapshot file and
is excluded. The runner now stages the rebuilt Release artifact. A verified
1× frame-6000 replay, job `dae8ff13c6114c10b02e8953bdf76dda`, selected G-buffer
draw 29 by shader identity (`41B062C33EE4A804` / `ED58716070696DA4`). The
3×4 attachment ROI was `(612,402)`–`(614,405)`; both host sample records were
captured, with sample 0 and sample 1 mapping to the same host sample because
the guest run is 1×.

The initial RT0 chronology is from replay job
`adfa9dcd38494f18abf0c235d611b67e`, stored as
`out/face-stage-20261020/resolve-probe/gbuffer-rt0-snapshot-job-adfa9dcd38494f18abf0c235d611b67e.bin`.
For its RT0/depth pair, each of the 24 sample records had the same
before/after values at draw 29: color `(0.88627452, 0.43921569, 0.81176472,
0.02745098)` and depth `0.981428444`. This unchanged value is not proof of no
fragment write. It remained unchanged through draw 248. That capture's ordinal
249 reported no color attachment and treated its zero payload as unavailable;
the next valid RT0 state was `(0.25098041, 0.26666668, 0.40784314, 0)` at the
center sample. This attribution was provisional and is superseded by the
targeted provenance follow-up below, which shows the actual deferred draw 249
has RT0 bound and identifies the resolve clear that wrote this value.

A separate before/after capture attributed to deferred draw 250 (job
`f18ddd0d693f4d9092a569ddd452ac54`, stored as
`out/face-stage-20261020/resolve-probe/deferred-first-draw-snapshot-job-f18ddd0d693f4d9092a569ddd452ac54.bin`)
found that color value already present before the draw and unchanged after it.
The older numbering did not resolve which GPU operation had written the
value. Later deferred draw 270 changed all 24 color sample records to
`(0.47058824, 0.42352942, 0.45098040, 0.08235294)` at the center; depth stayed
`0.981428444`. The RT0 trace reached draw 280 before its 768-boundary capacity
overflowed.

The diagnostic can now request an individual guest color target. A second 1×
run (`c34e8522e07d4096a456c618946a8c17`) selected color target 1 at the same
G-buffer draw and ROI. That target was not bound there (`color_image=0`,
`color_format=UINT32_MAX`, capture flags depth-only); the shader disassembly
writes `oC0`. This identifies RT0 as this shader's output target. It does not
prove whether draw 29's RT0 value was newly written or identical to its
previous contents.

The single-mip tf14 source test remains independently valid for its measured
hairline ROI: 29/29 shader samples exactly matched decoded source texels. The
attachment chronology demonstrates later deferred draws change RT0 at this
ROI and that tf14 sampling is correct at the previously measured hairline
location. It does not establish that either ROI contains the user-reported
hatch or that deferred lighting introduced the visible artifact. No behavioral
mismatch against Xenos/Xenia and no rendering correction are established.

The remaining decisive discriminator is a same-invocation capture of the
G-buffer PS inputs (interpolated normal/tangent and tf4 result) and its `oC0`
output at confirmed head-covered samples, paired with the deferred PS's tf11
depth, tf13 normal, and output at those same coordinates. Current per-sample
snapshots see attachment state, not fragment outputs; an unchanged RT0 cannot
distinguish a missing/culled fragment from an identical write. Existing final
head diagnostics and resolve readback do not expose those G-buffer/deferred
shader operands. The exact remaining attachment-timeline gap is the clear/load
or write between draw 248 and the first valid deferred RT0 snapshot at draw
250; a pre-render-pass attachment snapshot plus clear/load-op metadata would
separate it. The target-1 capture confirms that selecting RT1 cannot fill the
G-buffer shader-input gap for this draw.

### Attachment provenance follow-up — frame-6000 replay `24327c54cee44c34a6315ba850b9ac7a`

I added a frame-6000 trace at the Vulkan dynamic-rendering attachment assembly
point, before pending clears are consumed, and at `Resolve` after decoding the
guest copy/clear registers. The trace records image and view handles, target
format, render-pass key/framebuffer, layout/access state, load/store ops, clear
values, and resolve source/destination/range. This is diagnostic-only.

This replay corrects the earlier draw-249 provenance interpretation. The
deferred draw 249 had RT0 bound: image `0x785F34F480`, view `0x78613EC600`,
format enum 0 (`8_8_8_8`), color-attachment layout, `LOAD`/`STORE`, with the same
framebuffer and image identity on the subsequent deferred pass. All 24 sample
records in the 3×4 ROI (two duplicated sample records per pixel for this 1×
guest capture) were `(0.250980407, 0.266666681, 0.407843143, 0)` before and
after draw 249; depth remained `0.974552870`. Thus the earlier “draw 249 has no
color attachment” statement came from a different/misaligned boundary
interpretation and should not be used as color evidence for this replay.

There was no RT0 image/view switch or render-pass load clear at the consuming
pass: at its begin `loadOp=LOAD` (`0`) and `storeOp=STORE` (`0`); color layout
was `2` (`COLOR_ATTACHMENT_OPTIMAL`), prior color access was `0x180`
(attachment read/write), and the render-pass key was `0xC` (one color target
plus depth). A second targeted replay (`3852ba3656a14fcaadf9b957697236a6`)
closed the gap before this pass. The resolve-clear trace reports target slot 1
as image `0x75B2CDDB80`, key `0x00008000`; this is the same image subsequently
bound as RT0. Its resolve clear is a partial host clear: rectangle `(0,0,
1280,720)`, zero ownership transfers, `promote=false` because the image is
2048 pixels high. The Vulkan path therefore performs the clear through
`CmdVkClearAttachments` in the transfer render pass before guest draw 249. The
resolve registers select color source 0/sample 0, set `color_clear=1`, use
`RB_COLOR_CLEAR=0x00684440`, and resolve to guest memory at `0x0E550000`
(length `0x398000`); the later depth-only resolve targets `0x0E1B8000`.

The observed pre-deferred RT0 value exactly matches that clear register's
8-bit channels: low-to-high bytes `40 44 68 00` become
`(64/255,68/255,104/255,0)` = `(0.250980392,0.266666667,0.407843137,0)`;
the attachment snapshot reads `(0.250980407,0.266666681,0.407843143,0)`.
Thus the earlier G-buffer value was replaced by the guest-requested resolve
clear, not by an attachment switch, load-op clear, or an untracked deferred
shader write. The Xenos resolve contract includes its clear operation over
the guest resolve rectangle; Xenia's `GetResolveInfo` independently applies
the guest resolve rectangle/scissor/alignment rules and sample selection
before backend execution ([Xenia `draw_util.cc`](https://github.com/xenia-project/xenia/blob/master/src/xenia/gpu/draw_util.cc)).

After that clear, the first later RT0 value transition in the saved 3×4 ROI
occurs after deferred draw 267: all 24 records change to `(0.921568632, 0.741176486,
0.533333361, 0)`, with depth unchanged. Deferred draw 269 changes all 24 again
to `(1, 0.933333337, 0.584313750, 0.007843138)`, again with depth unchanged.
Both draws use VS `2FD14D3D03C603F3` / PS `3CC2A52F0A5CB063`, and their RT0
attachment remains the same image/view with load/store. Therefore the observed
change is introduced by later deferred draw output, not by an attachment
switch, render-pass load clear, or the draw-247 resolve. The measurement does
not yet prove those deferred outputs are incorrect or that the ROI contains
the user-reported hatch.

The capture path verifies attachment identity and stored values, but its
fragment gate is still hard-coded to the final-head PS hash `79A3448304FA0D22`;
the deferred records log `hash_match=false`. To continue the producer-to-
consumer audit, the exact missing measurement is same-sample G-buffer PS
interpolants/tf4/oC0 and deferred PS tf11/tf13/output for the same ROI, with
the diagnostic selection keyed to the requested shader rather than the
final-head hash. No behavioral mismatch against Xenos/Xenia is established,
and no rendering correction is justified.

### Shader-targeted G-buffer/deferred captures — 2026-10-25

**Superseded attachment evidence:** the later single-sample snapshot audit
below invalidates version-1 attachment payloads when `host_sample_count=1`.
The fragment SSBO records remain measurements, but the stored attachment
values in this section require recapture with the corrected sampler type.

The fragment diagnostic now selects G-buffer and deferred pixel shaders by
stable hash. The replay runner also skips head-only vertex capture for these
targets. A Release build and frame-6000 1× replay produced a valid,
non-overflowed G-buffer readback: draw 29, PS `ED58716070696DA4`, 726 records.
The attachment ROI was `(612,402)`–`(614,405)`, with four active guest PS
interpolator registers recorded without assigning unsupported semantic labels.

At `(612,402)`, two G-buffer invocations were recorded, so there are
overlapping fragment candidates. Invocation 100: fragment Z `0.959365`, tf4
UV `(0.4352284,0.2151962)`, tf4 sample `(0.5350490,0.5708333,1,0)`, and PS
output `(0.1390638,0.4841163,0.1543517,0.0980392)`. Its interpolators r0–r3
are `(-0.6378831,-0.1035352,-0.7593309,0)`,
`(0.4352256,0.2151933,0,0)`, `(0.6483619,0.4516208,-0.6071067,0)`, and
`(0.3999522,-0.8841933,-0.2323046,0)`. Invocation 172: Z `0.958382`, tf4
UV `(0.5189698,0.2817301)`, sample `(0.579,0.558,1,0)`, and PS output
`(0.1186613,0.4971164,0.8233767,0.0980392)`. Its interpolators r0–r3 are
`(-0.7778093,0.0430149,0.5585613,0)`, `(0.518967,0.281727,0,0)`,
`(-0.2632991,0.8471518,-0.4509565,0)`, and
`(-0.5025756,-0.5094079,-0.6424353,0)`. The distinct attributes and depths
establish multiple surface candidates at the pixel; they do not establish an
interpolation error.

For the same replay and draw, the pre/post snapshot used the same RT0/depth
image. Across the 3×4 ROI (24 records counting both host sample slots), color,
depth, and stencil delta counts were all zero. At `(612,402)`, RT0 remained
`(0.92156863,0.43137255,0.76078433,0.02745098)` and depth remained
`0.9812714`. These stored values differ from both shader outputs. Draw state
has viewport/scissor `1280×720`, color mask `0xF`, depth test/write enabled
with LessEqual, and source-only blending. This is not yet evidence of an
incorrect G-buffer write: shader-storage capture precedes final fixed-function
coverage/depth/stencil completion, and unchanged storage cannot show whether
an invocation failed late testing, was masked, or did not map to the captured
attachment sample.

A separate frame-6000 1× deferred replay captured PS `3CC2A52F0A5CB063` at
draw 274. At `(612,402)`, texture coordinate `(0.4785178,0.5590295)` maps to
texel center `(612.503,402.501)` in the 1280×720 source. tf11 depth is
`0.9830623`; tf13 normal is `(0.0901961,0.6078432,0.7686275,0.7098039)`;
the captured PS output is `(0,0,0,0)`. The coordinate-to-texel mapping is
consistent. However, the depth differs from the draw-29 snapshot, and the
captures came from separate replays, so this is not yet a same-run
producer/consumer chain. Resource identity/subresource, resolve provenance,
and writes between those points still need correlation.

Xenia's fragment translator models per-sample coverage after sample mask,
early/late depth/stencil, and alpha-to-coverage separately from deferred
depth/stencil writes. That is the relevant output-merger behavior for this
ambiguity ([Xenia `spirv_shader_translator.h`](https://github.com/xenia-project/xenia/blob/master/src/xenia/gpu/spirv_shader_translator.h)).
Xenia's resolve path derives the guest resolve rectangle with pixel-center
rules and handles source/sample selection
([Xenia `draw_util.cc`](https://github.com/xenia-project/xenia/blob/master/src/xenia/gpu/draw_util.cc)).
These references specify mechanisms to compare; they do not establish a
cosmicR mismatch.

No normal/tangent, G-buffer encoding, deferred reconstruction, or resolve
discrepancy is established, so no rendering correction is justified. The
specific missing discriminator is same-replay per-invocation coverage/survival
for draw 29, together with image/subresource/resolve provenance connecting
its surviving output to tf11/tf13. Eye-depth clipping remains separate.

### Same-replay G-buffer-to-deferred resource audit — 2026-10-25

The single-sample snapshot contract was corrected and used in one authentic
frame-6000 1× replay (`beaf0792bad04a438721b190192f6f79`, session
`1792936268824828`). The 3×4 attachment ROI is `(612,402)`–`(614,405)`.
Although the snapshot reports two logical sample slots, its boundary records
state `host_sample_count=1`, `sample_map=0,0`; both slots therefore duplicate
physical sample 0 and are not two independent MSAA samples. The snapshot file
reached its 768-boundary cap later in the frame, but the G-buffer and deferred
boundaries discussed here were captured before that cap.

At `(612,402)`, the selected G-buffer head draw is ordinal 29 (VS
`41B062C33EE4A804`, PS `ED58716070696DA4`). Its pre-draw RT0/depth are
`(0.49019608,0.49019608,0.49019608,0)` and `1.0`. Post-draw values are
`(0.34117648,0.33333334,0.94117647,0.09803922)` and depth
`0.958612144`. Fragment invocation 254 at that coordinate records Z
`0.958612`, tf4 UV `(0.525304,0.313848)`, tf4 sample approximately
`(0.523284,0.510049,1,0)`, and shader output
`(0.34011370,0.33180910,0.94288623,0.09803922)`. Quantizing that output to
RGBA8 UNORM yields bytes `(87,85,240,25)`, exactly the stored snapshot values.
The same invocation's output normal, decoded from [0,1] to [-1,1], has length
approximately 1.0 before attachment quantization. Another overlapping
invocation exists at this pixel; the surviving depth equals the closer
invocation's Z, so do not infer unique ownership from location alone.

The same frame records successful guest resolves at ordinal 248:

| Input | Producer attachment | Guest resolve destination | Deferred binding | Sample at `(612,402)` |
| --- | --- | --- | --- | --- |
| Normal | G-buffer color image `0x74C3D0D040`, guest target format 0 (`8_8_8_8`) | `0x0E550000`, length `0x398000` | tf13: key base `0xE550`, guest format 6 (`k_8_8_8_8`), 1280×720, one mip; Vulkan image `0x74C4660F00`, view `0x74C46649C0`, host format 37 (`R8G8B8A8_UNORM`) | `(0.34117648,0.33333334,0.94117647,0.09803922)` |
| Depth | G-buffer depth image `0x74C3D0EBC0` | `0x0E1B8000`, length `0x398000` | tf11: key base `0xE1B8`, guest format 22 (`k_24_8`), 1280×720, one mip; Vulkan image `0x74C4661040`, view `0x74C4664900`, host format 100 (`R32_SFLOAT`) | `0.958612144` |

The source attachment images and sampled images are distinct Vulkan images, as
expected for EDRAM-to-memory resolves. Their guest addresses agree exactly:
`0xE550 << 12 = 0x0E550000` and `0xE1B8 << 12 = 0x0E1B8000`. The deferred PS
draw 268 coordinate is `(0.47851613,0.55902904)`, mapping to texel position
`(612.5006,402.5009)` in the 1280×720 single-mip resources. It samples tf13
and tf11 values exactly equal to the post-G-buffer attachment values above.
Thus the per-sample producer value, resolve destination identity, format
conversion, consumer coordinates, and sampled result all agree numerically.

Deferred draw 268's PS output at the same coordinate is
`(0.13911363,0.09819781,0.02618605,~0)`. Its captured RT0 blend control is
`0x01010101` (one plus one), and the value before the draw is the guest clear
`(0.25098041,0.26666668,0.40784314,0)`. Adding the PS output and converting to
RGBA8 UNORM predicts bytes `(99,93,111)`, which are exactly the stored result
`(0.38823530,0.36470589,0.43529412)`; depth remains `0.958612144`. This checks
the deferred output-merger path at the sampled point as well as the input
chain.

Xenia's Xenos model describes resolves as guest GPU copy draws, preserves
sample selection, derives a depth destination format from the depth target,
and treats color conversion separately; see [Xenia's resolve implementation](https://github.com/xenia-project/xenia/blob/master/src/xenia/gpu/draw_util.cc)
and [Xenos EDRAM/resolve semantics](https://github.com/xenia-project/xenia/blob/master/src/xenia/gpu/xenos.h).
For this 1× frame, selection of sample 0 and the observed RGBA8/depth values
match those semantics. Xenia's SPIR-V translator also keeps guest texture LOD,
gradient, and fetch instructions as distinct modes; here each resolved input
has exactly one mip, and the captured coordinate lands on its expected texel
center ([Xenia shader translator](https://github.com/xenia-project/xenia/blob/master/src/xenia/gpu/shader_translator.cc)).

**Result:** this measured producer-to-consumer chain shows no normal/depth
resolve, image-identity, coordinate, UNORM, sampling, or additive-blend
discrepancy. The shader output decodes to a unit-length vector before UNORM
quantization, and deferred lighting consumes the encoded value intact. This
does not independently validate the vertex-to-fragment tangent-basis transform
or recompute the deferred position/lighting ALU result: that requires the
target PS constant vectors (including c0–c2/c27/c140–c142/c254/c255) and a
numerical Xenia/Xenos reference for this invocation. The capture also does not
identify the user-visible hatch/nose seam, so it does not exclude a different
triangle, normal/tangent, or later-lighting issue elsewhere. No rendering fix
was made; eye-depth clipping remains separate.

### Single-sample snapshot audit — 2026-10-25

The apparent missing depth writes at `(612,402)` exposed a diagnostic
contract violation before a rendering discrepancy was established. The draw-29
boundary logs report `host_samples=1`, `sample_map=0,0`, depth format 0
(`D24S8`), and the same depth image before/after. `CreateRenderTarget` creates
that image with `VK_SAMPLE_COUNT_1_BIT`. However, all three version-1 compute
snapshot modules declared `texture2DMS`/`utexture2DMS` (`OpTypeImage.MS=1`)
and used a `Sample` image operand. Vulkan requires `MS=0` for a single-sample
image, regardless of sample index zero
([Vulkan SPIR-V environment, VUID-RuntimeSpirv-samples-08726](https://docs.vulkan.org/spec/latest/appendices/spirvenv.html)).
The old single-sample attachment payload is consequently not valid Vulkan
evidence. In particular, the numerical comparison of recorded fragment Z
`0.959365`/`0.958382` against snapshot depth `0.9812714`, and the claimed
zero pre/post attachment deltas, must be withdrawn pending corrected capture.
The compute canary only proves dispatch execution; it does not validate an
incompatible image read.

The diagnostic now binds compiled single-sample modules (`MS=0`, `Lod=0`
fetches) for actual single-sample images and retains the original multisample
modules (`MS=1`, `Sample` fetches) for multisample images. The serialized
format is version 2 to distinguish corrected captures. Its two logical output
slots still both map to real sample 0 for a single-sample image: the 3×4 ROI
contains 12 independent attachment samples, duplicated into 24 records. These
are not two independent MSAA samples. No guest render-target configuration or
draw behavior is changed.

The focused regression checks the actual compiled snapshot modules for the
correct `OpTypeImage.MS` and `OpImageFetch` operands in both variants. All
three new single-sample modules also passed `spirv-val` for Vulkan 1.1. The
next measurement is the same bounded draw-29 replay using version 2 snapshots;
only if directly comparable fragment/store depths still disagree should
coverage, final depth replacement, and late write survival instrumentation be
expanded. Resolve-clear command attribution remains supported by the traced
guest clear operation, but the old single-sample pixel match is not independent

### Corrected draw-29 depth result — frame-6000 replay `e2c72acc8034452cbfa7a8e8b3f927d7`

The bounded version-2 snapshot completed for the same draw and 3×4 ROI. The
header reports version 2; draw 29's before/after boundaries are present with
`host_samples=1`, `sample_map=0,0`, identical RT0/depth image identities, and
matching draw state. The two output slots duplicate one physical sample and
are not two independent MSAA observations.

At `(612,402)`, pre-draw color is
`(0.49019608,0.49019608,0.49019608,0)` and depth is `1.0`. Post-draw color is
`(0.30980393,0.47058824,0.96078432,0.09803922)` and depth is `0.958335340`.
The PS capture records invocation 116 at Z `0.959413` and invocation 184 at Z
`0.958335`. Invocation 184's output is
`(0.30844527,0.46979290,0.96086258,0.09803922)`. Quantizing to the normalized
8-bit RT format gives exactly the stored color `(79,120,245,25)/255`; its
fragment Z matches stored depth to less than `4e-7`. Invocation 184 therefore
contributes to this attachment sample and writes its depth. The previous
zero-delta result was caused by the invalid version-1 snapshot read.

The register values decode to stencil disabled, Z test/write enabled, and
LessEqual (`RB_DEPTHCONTROL=0xC8700236`). Polygon-offset front/back/parallel
enable bits are all clear in `PA_SU_SC_MODE_CNTL=0x00018000`. At this draw and
coordinate, captured fragment Z and attachment depth are demonstrably in the
same `[0,1]` range, with no observable depth-bias delta. The individual
pass/fail status of invocation 116 is still unknown; final sample state cannot
show whether it passed before a nearer fragment replaced it. That status is
not needed to explain the previously reported zero-delta result.

The depth/write discrepancy is closed as a diagnostic-contract issue, not a
renderer discrepancy. Use version-2 attachment values in the producer/consumer
audit and correlate source image/subresource and resolve provenance before
comparing them with deferred tf11/tf13. No graphics behavior change was made.
