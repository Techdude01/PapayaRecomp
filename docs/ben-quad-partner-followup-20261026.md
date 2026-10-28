# Quad-partner follow-up: component marker without storage diagnostics

## Latest result

The positive reproduction is now one coarse derivative pair with no texture
samples. Zeroing the coordinate offset, removing Float32 modes, and bypassing
unit scale leave the exact marker maps unchanged. The routing matrix localizes
marker sensitivity to the derivative input expression: computed inputs preserve
the anomaly, raw inputs eliminate it, independently of the comparison-coordinate
source. The exact-bit operand capture now measures the marked samples directly:
on every marked sample one axis of the coarse derivative equals `±UV` with both
components matching exactly, i.e. the gradient was differenced against a
zero-valued quad partner, and the CC/RC split corresponds to a single `OpFAdd`
in front of the derivative with bit-identical operand values. The captured head
shader feeds that same post-add form into the `Grad` operand of two texture
fetches, so the corrupted gradient selects mip levels. Coverage and alpha stay
identical. No visible-pixel link, Xenos-semantics confirmation or renderer fix is
yet established. See [exact-bit operand capture](#exact-bit-operand-capture) and
[derivative versus comparison routing](#derivative-versus-comparison-routing).

## Updated reading

The earlier frame-6000 full-vector A/B is a valid observation for its specific
marker and capture pair: the diagnostics-off 1× capture showed 0/9,717
marker-shaped changed samples, while revision 11 showed 7,532/9,776. The later
component-wise mode-20 capture is positive with fragment storage diagnostics
off: 174/544 jacket samples have R or G set. Thus, the earlier A/B does not
establish that fragment instrumentation is necessary for the signature. The
storage-diagnostics-on component run was higher (371/544), so these captures
also do not show that storage diagnostics have no effect. Neither comparison
establishes what causes the gameplay appearance.

The actual translated-shader synthetic carrier reproduces the component
signature at 2× and remains at zero in tested 1× cases. This supports the
presence of a sample-count-dependent signature in the synthetic configuration;
it does not attribute a driver mechanism or establish a visual cause.

## Component-mode game capture

The game runs use 1× output resolution (1280×720) and two physical host
MSAA samples per pixel in the captured attachment. In the synthetic tables,
1× and 2× refer to MSAA sample count, not output resolution scale.

The component-wise mode-20 capture used plugin SHA-256
`16ea5911dd57183030cec5f8fbf6b2832848ec39717cc2b29fbd1bb52a111914` for both
`component-off` and `component-on`. The off receipt has
`marker_diagnostics=false`; the on receipt has it enabled. Both target frame
6000 and PS `79A3448304FA0D22`; both snapshots are valid, frame-matched ABI 2
readbacks with four boundaries and no overflow. The upper-strip draws (292,
293) made no changes. The lower-strip draws below changed every jacket host
sample, and all changed RGB values had the exact marker encoding.

| Capture | Lower draw | Full ROI: any R/G | Jacket ROI: any R/G |
| --- | ---: | ---: | ---: |
| Component mode 20, diagnostics off | 570 | 5,634/10,300 (54.7%) | 174/544 (32.0%) |
| Component mode 20, diagnostics on | 575 | 7,847/10,097 (77.7%) | 371/544 (68.2%) |

“Any R/G” is `R + G − both`. The snapshot does not serialize the runtime
uniform value, so the component-off receipt and marker gate identify the
selected experiment; the snapshot alone establishes changed content matching
the marker shape, not runtime branch identity. The on/off captures have
different draw ordinals and invocation inputs; the rate difference is not a
same-sample causal estimate. In particular, the off positive rules out the
strong claim that storage diagnostics are required for any component marker
samples in this capture, while the higher on rate leaves open a diagnostic
effect on rate.

## Translated shader reproduction

Worker run `out/quad-partner-isolation-20261026/translated/results-worker/20261026T181857.641634Z/summary.json`
completed all 24 cases. It used the captured target fragment module and exact
captured UBO slices with synthetic geometry and fixture textures; the run
metadata explicitly says this is not gameplay. The component marker runs in
mode 20 with fragment SSBO diagnostic counters disabled. Marker pixels are
covered samples with the marker RGB encoding; `marked` counts the encoded
samples with either R or G set. The readback retained per-sample values for 2×,
so these are sample counts rather than resolved-pixel estimates.

| Shader variant | Samples | Depth pattern | Marked / covered samples |
| --- | ---: | --- | ---: |
| early | 1× | none | 0 / 1,356 |
| early | 1× | quad-fail | 0 / 1,016 |
| early | 2× | none | 165 / 2,709 (6.1%) |
| early | 2× | quad-fail | 1,401 / 2,031 (69.0%) |

The same 2× mode-20 counts occurred in the `late`, `center`, and
`static-marker` variants: 165/2,709 for `none`, 169/2,707 for `single-fail`,
and 1,401/2,031 for `quad-fail`. The `late` SPIR-V differs from the source by
removing only `OpExecutionMode EarlyFragmentTests`; the `center` SPIR-V removes
only the `Centroid` decoration from the fragment input (the carrier's
location-5 output remains centroid-qualified). The static-marker variant also
reports the same 2× counts. These controls show that those individual changes
did not remove the observed result in this synthetic test. They do not
identify the driver mechanism. The probe's `sample_shading` is disabled.

For all tested 1× mode-20 cases, `marked` was zero. The no-depth and quad-fail
figures therefore make the 2× dependence visible, but the small set of
synthetic raster configurations does not establish general MSAA behavior or
Xenos helper-lane semantics. A separate earlier simple-triangle matrix had no
derivative markers; that fixture did not use the captured translated shader
structure, so its negative result is compatible with this later reproduction.

## Capture context and limits

The synthetic readback proves that this translated shader can produce the
component signature in the tested 2× configuration without fragment storage
diagnostic writes. It does not prove that the guest's frame-6000 draw had the
same sample coverage, helper invocations, fixed-function state, or marker
uniform, and it does not connect the marker to the visible hatching. The
earlier stored gradient/LOD summaries remain diagnostic-variant measurements;
they are not evidence for normal-rendering mip choice.

## Bounded reduction

Worker job `3ab77eace8664e54a8c2e8bf88ba5c37` ran the fixed reducer through
`replay-ben --quad-partner-marker --standalone-matrix --translated-fixture
--translated-reduce --plugin-source <worker-probe-plugin.dylib>`. The game
launch used 1× output resolution, diagnostics off, and the existing hidden,
muted worker lifecycle. The standalone fixture explicitly tested 1 and 2 MSAA
samples. The replay completed with exit 0 and `capture_complete`; bridge
cleanup and launch-file/plugin restoration were verified, and the worker
returned idle. Route receipt: `cosmicR-gpu-runner/.gpu-bridge/route-runs/9c6619097a174feaa4ee4a8e9f773a0a/`.

The bounded run completed in 13.12 seconds at the requested 30-step limit
(the tool emitted candidate steps through 33 before stopping). It reduced
29,660 bytes to 27,356 bytes. The final module passed Vulkan 1.2 scalar-layout
validation and a fresh four-case check. Every per-sample RGBA byte matched the
archived original output in mode 20 / 2 samples / quad-fail, mode 20 / 1 sample
/ quad-fail, mode 20 / 2 samples / no depth failures, and mode 0 / 2 samples /
quad-fail. The marker counts remain 1,401/2,031, 0/1,016, and 165/2,709 in the
three marker cases; normal mode retains 2,031 non-marker colour samples.

The reduction primarily removes debug metadata and the loop control structure:
the retained body runs once through a constant-true branch for these fixed
inputs. Coordinate arithmetic, loads and stores remain unchanged in count.
This does not establish that dynamic loops are irrelevant in gameplay. The
reduced shader still contains three coarse derivative pairs and eight
explicit-LOD texture samples. This is a smaller witness, not a minimal shader
or an identified cause. Exact output checks protect the observed marker
pattern and normal output in these four configurations; they do not prove
unchanged internal UV/gradient operands for every candidate or establish
Xenos semantics. The next reduction should target the unrelated sample and
register chains while preserving these controls, then test the remaining
structure in the small synthetic shader.

Evidence: `out/quad-partner-isolation-20261026/translated/results-reduce/20261026T184506.837018Z-b216f8a2/`.
`manifest.json` records tool commands, archived inputs, runtime ICD/library
hashes, and validation; `final-predicate/predicate.json` records all four
checks and readback hashes. The reduced SPIR-V SHA-256 is
`13fe0101838397cb14e1a15da4b5f21e74796ea701572100ea895d1db1f31ad3`.

## Derivative-site and scalar-write isolation

Worker job `e72971f93e26448db369b9cd4b152b25`, recorded in
`out/quad-partner-isolation-20261026/replay-sites.log`,
ran 35 cases using the frozen original module. Three variants replaced the
TF2 coarse derivative pair, the TF14 pair, or both with a copy of the existing
zero vector. All other SPIR-V words were unchanged; the TF0 pair remained
intact. A fourth variant preserved the TF2 scalar in a Function float instead
of writing it into guest r1.z, and redirected its later z consumer to that
local. TF0's coordinate and gradient instruction IDs and operands were
preserved. All modules passed Vulkan 1.2 scalar-layout validation.

Every mode-20 per-sample RGBA byte matched the baseline across all six
sample-count/depth conditions for all four variants. The 2-sample marker counts
remain 165/2,709 (none), 169/2,707 (single-fail), and 1,401/2,031 (quad-fail);
all 1-sample cases remain zero. The normal-mode 2-sample quad-fail output also
matched exactly for TF2-zero and the separate-scalar variant. TF14-zero and
the combined zero-gradient variant changed normal output, after changing TF14 gradient inputs, which can affect
filtering and LOD; those colour differences were recorded rather
than treated as failed executions.

These results show that the earlier two derivative pairs and the TF2 r1.z
vector write are not necessary for this fixture's marker pattern. They do
not rule out other texture/register structure, establish identical generated
Metal, or attribute gameplay hatching. The next reduction retains TF0's
marker dataflow while removing ordinary colour and alpha dependencies.

Evidence: `out/quad-partner-isolation-20261026/translated/results-site-matrix/20261026T185839Z-ba29668b/summary.json`.
All 35 cases passed execution, coverage and readback-format checks in 3.671
seconds. The replay completed with exit 0 and `capture_complete`; cleanup
and launch-file/plugin restoration were verified, and the worker returned idle.
Route receipt: `cosmicR-gpu-runner/.gpu-bridge/route-runs/8d84e72877fa41df9ff440b23134e5e9/`.
The source module, transformed variants, UBOs, probe and readback
shader are archived alongside logs and per-sample bytes. Scalar-write
transformation details are in `translated/head-tf2-scalar-z-transform.json`.

## One-pair reproduction without texture sampling

Worker job `38f6771f8deb4ef1b31d96b65de1e766` tested the original module and
three reductions across the six mode-20 sample/depth configurations. Freezing
mode 20 and setting the final marker alpha to one allowed further reduction.
The key transformation redirects intermediate output reads/writes to a
Function-local vector while retaining the final real output store. Optimizing
that module removed ordinary colour/alpha dependencies and all image samples.

The resulting 6,528-byte module has one coarse X/Y derivative pair, zero
image-sample instructions, five loads and one output store. It retains the
TF0 interpolator coordinate, fetch-constant-derived texel offset and gradient
scale, the component marker, and the output conversion. Its SHA-256 is
`d18dcf2761e1aa2285be9a8a397dd3323a0668337af86e4ad927c5aecd8067c5`.
It passes Vulkan 1.2 scalar-layout validation.

All six per-sample RGBA readbacks from this candidate exactly match the
original: 1-sample cases have zero marked samples; 2-sample cases retain
165/2,709 (none), 169/2,707 (single-fail), and 1,401/2,031 (quad-fail). The
other two alpha-one candidates also retain the marker pattern. Thus texture
sampling, the ordinary guest colour calculation, and the register-array
write chain are not required to reproduce this signature in the synthetic
fixture. This does not establish which remaining shader or raster condition
causes it, nor whether it causes gameplay hatching.

All 24 GPU cases returned exit 0 with valid centre-coverage and readback
format checks. The worker script then failed while building its summary:
transform metadata had been archived under a different filename. Saved raw
bytes and per-case logs are intact. The reporting error is recorded separately
from the GPU measurements. `summary-recovered.json` and `recovery.py`
reconstruct the summary offline: all 24 launcher results and centre checks
pass, baseline RGBA matches the six frozen readbacks, and each candidate
matches baseline RGB, alpha and full RGBA in all six cases. No GPU rerun was
used for recovery. The runner filename bug is fixed for future runs.

Evidence: `out/quad-partner-isolation-20261026/translated/results-minimal-matrix/20261026T190845Z-dc989370/`.
The archived `minimal_matrix.py` preserves the executed runner, including its
reporting error. Transformation details are in the three
`head-marker-alpha-one*-transform.json` source records and the archived
metadata. The next comparison is between this small positive shader/host
configuration and the earlier small negative probe, changing one remaining
condition at a time.

The replay completed with exit 0 and `capture_complete`; bridge cleanup and
launch-file/plugin restoration were verified, and the worker returned idle.
Route receipt: `cosmicR-gpu-runner/.gpu-bridge/route-runs/112dd0088a8d47bbb77037654749608a/`.

GPT-6.1 Terra's independent read-only review recommends first perturbing the
positive minimal module: zero only the coordinate-offset numerator, preserving
its uniform loads, division/addition topology, marker, carrier and host. Check
all six complete per-sample maps, then restore the offset as a control. The
older negative probe differs in texture sampling, alpha, UV vertex values,
interface and dataflow, so changing it first is a less direct comparison. If
the offset test has no effect, test Float32 modes and UV vertex values
independently. A negative result does not exclude compiler sensitivity or
interactions.

The marker does not directly observe partner values. Exact component equality
is consistent with an effective zero partner under subtraction and rounding
assumptions; it is not proof of a helper-lane failure. Terra's offline coverage
check also found no marked pixels in the baseline 2-sample/no-depth case with
both samples covered throughout a 3×3 neighborhood. A weaker criterion using
at least one covered sample per pixel admitted 43 marked pixels and must not
be described as fully covered MSAA interior. These are coverage observations,
not host-cause or gameplay-visual conclusions.

## Offset-numerator test

The small positive module was tested against a zero-offset variant and an
inverse-restored control in 18 cases. Only two operand words changed: the
numerators of the X/Y offset divisions switched from the existing
`0.00146484375` constant to the existing float zero. The uniform loads,
divisions, additions, derivative pair and marker instructions stayed intact.
The restored binary is byte-identical to the baseline. All three modules
passed Vulkan 1.2 scalar-layout validation.

All 18 cases passed. Zero and restored outputs each matched baseline RGBA and
coverage maps exactly in all six configurations, with zero differing samples.
The 1-sample controls remain unmarked; 2-sample counts remain 165/2,709,
169/2,707 and 1,401/2,031 for none/single-fail/quad-fail respectively.
Thus the nonzero offset is not required for this fixture's marker pattern.
This does not rule out the surrounding arithmetic, compiler sensitivity or
interactions. The next narrow test independently removes the Float32
SignedZeroInfNanPreserve mode, RoundingModeRTE, then both on the same positive
module. Capabilities and the remaining shader/host stay intact. Removing a
mode leaves the applicable default; any effect shows declaration/compiler
sensitivity rather than a confirmed hardware cause. An unchanged result
would still leave interactions with offset arithmetic open.

Evidence: `out/quad-partner-isolation-20261026/translated/results-offset-matrix/20261026T192151Z-9d13a27f/summary.json`.
The bundle archives all three modules, the exact two-word transformation,
builder, runner, fixture dependencies and per-sample bytes. Worker job `31c7b3fdd44240fd831ae3a43c61fcc1` completed with exit 0 and
`capture_complete`; cleanup and launch-file/plugin restoration were verified,
and the worker returned idle. Route receipt:
`cosmicR-gpu-runner/.gpu-bridge/route-runs/b7bc4b46ab3545e68595ebd7c0a01a1f/`.
The source module
SHA is `d18dcf2761e1aa2285be9a8a397dd3323a0668337af86e4ad927c5aecd8067c5`;
zero-offset SHA is `fbe98ce9878a53d170426f6b2229d3fe38298744139eb07853973bac29ffdc17`.

## Float32 execution-mode test

Three variants of the positive minimal module removed only the Float32
SignedZeroInfNanPreserve execution mode, only RoundingModeRTE, or both.
Capabilities and every other instruction remained unchanged. The same host
feature checks, geometry, uniforms and per-sample readback were retained.
The builder records the exact deleted instruction words; all four modules
passed Vulkan 1.2 scalar-layout validation.

All 24 cases passed. Each of the three variants matched baseline RGBA and
coverage exactly in all six sample/depth configurations, with zero differing
samples. Baseline also matched its frozen readbacks. The 1-sample cases stay
unmarked and the 2-sample cases retain 165/2,709, 169/2,707 and 1,401/2,031
marks for none/single-fail/quad-fail. Therefore neither removed execution-mode
declaration is required for the exact marker pattern in this fixture.
Removing a declaration requests applicable default behaviour; it does not
prove opposite precision was used or rule out compilation effects from the
retained capabilities, arithmetic or other inputs.

Evidence: `out/quad-partner-isolation-20261026/translated/results-float-modes-matrix/20261026T192727Z-70695841/summary.json`.
The bundle archives modules, builder, exact transformation metadata, runner
and dependencies, fixture inputs and per-sample data.
Worker job `3cba8fa5ceb04ee48945436e6e6cb210` completed with exit 0 and
`capture_complete`; cleanup and launch-file/plugin restoration were verified.
Route receipt: `cosmicR-gpu-runner/.gpu-bridge/route-runs/b6e7655fcd84471e982aa86cb9c4d182/`. Every case also checks
host device/features/sample-shading context against its baseline.

A review of the older negative probe found that its resolved-pixel CPU marker
classifier counts any nonzero R/G byte, so mixed MSAA values were not silently
excluded by an exact-255 rule. However, those negative component cases used
resolved output, not the current per-sample readback. Their zero SSBO counters
are not independent evidence because those variants do not write records.
Separate storage-writing variants measured zero matches under different
conditions. An exact positive/negative comparator should use the same
per-sample host before attributing differences to a particular input or
shader expression.

## Direct-UV shader on the same host

A small GLSL shader takes the same vec4 input at location 1, computes coarse
X/Y derivatives of its raw xy components, and applies the same finite/nonzero
component predicate and RGBA marker encoding. It has no texture or storage
operations. Both its default SPIR-V and a variant with the positive shader's
Float32 capabilities/modes were tested alongside the positive minimal shader.
The exact frozen carrier vertex shader, UV values, host, uniforms, depth
patterns, attachments and per-sample readback were retained.

All 18 cases passed. Both direct shaders produced zero marked samples in all
six configurations. Every coverage map matched the positive baseline exactly,
and alpha matched; all 1-sample RGBA maps matched. At 2 samples, the changed
RGB sample counts were exactly the baseline marker counts: 165, 169 and 1,401
for none/single-fail/quad-fail. Thus a shader-path difference remains even
with the same carrier and host. This does not yet locate it in numerical
derivative computation versus marker evaluation, output conversion or
compilation. The direct shader's derivative-finiteness guard is logically
redundant for equality against finite UV but may change generated code.

Evidence: `out/quad-partner-isolation-20261026/translated/results-direct-marker-matrix/20261026T193110Z-3b93e1f7/summary.json`.
`direct-marker.frag`, its CMake build target, both modules and mode-insertion
metadata are archived with the fixture and per-sample data. Terra independently
checked the coverage and map comparisons. Worker job
`fc447d073d3642f48a133299e7bfe1a5` completed with exit 0 and
`capture_complete`; cleanup and launch-file/plugin restoration were verified.
Route receipt: `cosmicR-gpu-runner/.gpu-bridge/route-runs/cdff7fede2dd4019a74ab8f388a012fd/`.

The next exact change uses the positive zero-offset module: bypass the zero
additions by changing only the two UV-vector operands to existing raw
interpolator extracts. Independently bypass its gradient and UV scale
multiplications together (captured scale is 1), then test both changes.
Preserve the derivative pair, marker, output conversion and host. A matched
operand-capture diagnostic may still be needed to distinguish arithmetic from
predicate/output or compiler effects.

## Computed versus raw coordinate path

Starting from the positive zero-offset module, one variant changed only the
two operands of the UV vector construction: `%491/%493` (addition results)
were replaced by `%488/%489` (existing raw interpolator extracts). Derivative,
scale, marker and output instructions were retained. A second variant changed
only the three gradient/UV VectorTimesScalar instructions into CopyObjects;
the captured fetch bias is zero, so the scale is 1. A third applied both
changes. Each inverse edit restores the original baseline bytes. All four
modules passed Vulkan 1.2 scalar-layout validation.

All 24 cases passed with identical per-sample coverage. Raw UV eliminated all
markers in all six cases; at 2 samples the marked counts fell from
165/169/1,401 to 0/0/0. The combined variant had the same zero result. Unit
scale alone retained the exact baseline RGBA map in every case. The raw-UV
variant differs from baseline in only operand words 1188 and 1189.

This isolates marker-output sensitivity to the shared UV expression/dataflow
in this fixture. It does not establish whether the numerical gradients,
comparison coordinate, predicate/output, or changed compilation explains the
map, and it is not a renderer fix. The raw-vector substitution changes both
the derivative input and the marker comparison coordinate; these must be
separated before attributing the effect to derivative computation.

The next narrow matrix keeps the computed coordinate in one route and raw UV
in the other: raw derivative input with computed comparison coordinate, then
the reciprocal, alongside the existing computed/computed and raw/raw corners.
Keep the same scale, marker, output and host. If numerical evidence is needed,
a dedicated integer attachment can preserve exact UV/gradient float bits,
but its marker map must first match the uninstrumented counterpart; added
outputs can perturb code generation and invocation mapping.

Evidence: `out/quad-partner-isolation-20261026/translated/results-expression-matrix/20261026T193445Z-8bdccd1e/summary.json`.
`head-marker-expression-transform.json` records exact edits, inverse checks,
validation and captured scale. Terra independently checked the two changed
operand words, all six unit-scale byte comparisons, coverage and marker counts.
Worker job `9d0b796391674ee0aee0b05c1332be29` completed with exit 0 and
`capture_complete`; cleanup and launch-file/plugin restoration were verified,
and the worker returned idle. Route receipt:
`cosmicR-gpu-runner/.gpu-bridge/route-runs/7803c2e84d854cb48293587600222bda/`.

## Derivative versus comparison routing

A shared raw vec2 construction was inserted into all four corners of the
routing matrix. CC uses computed coordinates for both derivatives and marker
comparison; RC uses raw derivatives/computed comparison; CR computed
derivatives/raw comparison; RR raw/raw. The original zero-offset module was
also retained as an independent baseline. Every variant reverses exactly to
the baseline and passes Vulkan 1.2 scalar-layout validation.

All 30 cases passed. CC and CR match baseline RGBA exactly in all six cases.
RC and RR have zero markers in all cases. Every per-sample coverage and alpha
map is unchanged; all 1-sample RGBA maps are identical. There are no nonbinary
marker channels or nonclear uncovered samples.

| Derivative source | Comparison source | 2-sample marks: none / single-fail / quad-fail |
| --- | --- | --- |
| Computed | Computed | 165 / 169 / 1,401 |
| Raw | Computed | 0 / 0 / 0 |
| Computed | Raw | 165 / 169 / 1,401 |
| Raw | Raw | 0 / 0 / 0 |

Thus the marker map follows which expression feeds the coarse derivative
instructions in this compiled fixture; changing only the comparison source
has no effect. Terra independently audited the binaries and readbacks:
relative to CC, CR changes comparator operand word 1216, RC changes derivative
operand words 1198 and 1202, and RR changes those three. CC itself changes only
the added raw construction and module bound relative to original baseline.
This is not yet proof of numerical gradient divergence, equal executed
inputs in all quad lanes, a compiler fault, Xenos behaviour or a renderer fix.

Next preserve marker attachment 0 and export exact float bits for raw and
computed UV plus X/Y derivatives through integer diagnostic attachments.
Require each diagnostic variant's per-sample marker and coverage maps to
match its uninstrumented counterpart before interpreting values. Compare the
same covered sample positions and retain the invocation-mapping and
instrumentation caveats; matching a marker alone does not prove every
internal value is unchanged.

Evidence: `out/quad-partner-isolation-20261026/translated/results-routing-matrix/20261026T194200Z-8ff917e5/summary.json`.
The bundle includes all five modules, builder, exact route metadata, fixture
inputs, runner and per-sample data. All 30 cases completed in 2.09 seconds.
Worker job `3ff60dc6ead04912a2129f6316502b58` completed with exit 0 and
`capture_complete`; cleanup and launch-file/plugin restoration were verified,
and the worker returned idle. Route receipt:
`cosmicR-gpu-runner/.gpu-bridge/route-runs/867841485a0340918018db912cecc622/`.

## Exact-bit operand capture

Worker job `d7cf730f14a3418fbb5910159cfff080` ran the prepared operand
capture: 36 cases in 2.786 seconds with `status=complete` and
`numeric_interpretation_allowed=true`. Each route was run three times — the
frozen reference probe with the uninstrumented module, the operand probe with
the same uninstrumented module (host-only control), and the operand probe with
the instrumented module — so the instrumentation itself is bracketed on both
sides. The instrumented modules add a uint MRT: location 1 carries raw UV and
the marker comparison UV, location 2 carries the scaled coarse X/Y derivative.
Both were built by pushing the existing scaled derivative values into new
`Output` variables; no instruction that computes the marker or its operands
was altered.

All 36 cases returned exit 0 with valid format and centre-coverage checks. For
every case the instrumented per-sample marker map **and** coverage map are
byte-identical to the uninstrumented reference, so the added attachments did
not perturb the marker. Marker counts are unchanged from the routing matrix:

| Route | 1× none / single / quad | 2× none / single / quad |
| --- | --- | --- |
| CC (computed derivative input) | 0/1,356, 0/1,355, 0/1,016 | 165/2,709, 169/2,707, 1,401/2,031 |
| RC (raw derivative input) | 0/1,356, 0/1,355, 0/1,016 | 0/2,709, 0/2,707, 0/2,031 |

### What the bits show

- **UV is bit-identical everywhere.** Raw UV and the marker comparison UV never
  differ in any of the 36 captures (`raw_comparison_uv_bits_differ=0`). The
  zero-offset module makes them the same value, so the CC/RC split is not an
  arithmetic difference.
- **The gradients differ only at marked samples.** Comparing the CC and RC
  captures sample-by-sample, 1× has **zero** gradient-bit differences. At 2×
  the number of differing samples is exactly the CC marker count: 165, 169 and
  1,401 for none/single-fail/quad-fail. Every differing sample is a marked one,
  and no marked sample has an equal gradient pair.
- **The marker is fully explained by one predicate.** Recomputing
  `(dx == ±uv) or (dy == ±uv)` from the captured floats reproduces the marker
  in every covered sample of every case, with zero mismatches and zero
  non-finite operands.
- **Marked samples carry an exact vector equality, not a coincidental
  component match.** On the 2×/none case the 165 marked samples split into
  `dx = +uv` 42, `dx = -uv` 40, `dy = +uv` 38, `dy = -uv` 24, `dx = dy = -uv`
  11 and `dx = +uv, dy = -uv` 10. In each case both components of the axis
  vector equal both components of UV with the sign flipped or preserved, e.g.
  `0x3dd270d9, 0x3dd0d45d` against `0xbdd270d9, 0xbdd0d45d`.

An exact full-vector `±uv` cannot arise from rounding in a smooth interpolant.
It is what a difference against a **zero-valued partner lane** produces, and
the sign follows the quad partner's position. This is the measurement earlier
sections could only infer from marker shape. It is still an inference from the
result value: no partner lane is read directly, and the fixture cannot show
which physical lane contributed.

### Why CC and RC differ at all

The two modules feed `OpDPdxCoarse`/`OpDPdyCoarse` values that are numerically
identical. Their only structural difference is that CC's operand passes through
`OpFAdd`: CC uses `%491/%493 = (%488 + %490, %489 + %492)` with
`%490 = 0 / %482`, while RC uses `%1069 = (%488, %489)` directly. At 1× the
compiler emits effectively identical gradient computation for both, so the
results match bit-for-bit. At 2× the add changes how the driver lowers the
derivative, and only then does the zero-partner value reach the result. That is
a code-generation-path difference, not a value difference, and it is consistent
with the earlier observation that removing the offset entirely changed nothing.

### Relevance to the head shader

The captured target module `head.spv` computes `OpDPdxCoarse %517` and
`OpDPdyCoarse %518` on `%516 = (OpCompositeConstruct %491 %493)` — the same
post-add coordinate form that the fixture shows is fragile. Those results are
scaled by the fetch-constant LOD bias (`%519/%520`) and consumed as the explicit
`Grad` operand of two `OpImageSampleExplicitLod` instructions
(`%531` and `%536`). A gradient of `±uv` instead of the true plane gradient is
routinely 25–50× too large on the captured samples, which shifts the selected
mip by several levels for those fragments. The game's captured attachment has
two host samples per pixel, matching the 2× case where the effect appears.

None of this establishes the visible hatching. It shows a measured, sample-
count-dependent gradient corruption at quad-edge samples in the real target
shader's own dataflow, with the corrupted values feeding texture LOD selection.
Gameplay correspondence, the visible-pixel link, Xenos-semantics confirmation
and a renderer fix all remain open.

### Limits

- One fixture, one host GPU, one MoltenVK/Vulkan build; no other driver was
  compared.
- The marker and coverage maps match, which is necessary but not sufficient to
  prove every internal value is unchanged.
- Sample readback slots do not establish one shader invocation per sample, and
  helper invocations that write nothing are invisible to this capture.
- `±uv` is consistent with a zero partner and, for a smooth interpolant, has no
  arithmetic alternative; it is not a direct read of the partner lane.

Evidence: `out/quad-partner-isolation-20261026/translated/results-operand-matrix/20261026T203618Z-19310875/summary.json`.
The bundle archives both instrumented modules (`4c0bb95f…`, `f6ac4914…`), the
uninstrumented route modules, the transformation metadata, builder, both probe
sources, the readback shader, the frozen reference summary and per-sample
marker, coverage, UV and gradient bytes. The replay completed with exit 0 and
`capture_complete`; bridge cleanup and launch-file/plugin restoration were
verified, and the worker returned idle. Route receipt:
`cosmicR-gpu-runner/.gpu-bridge/route-runs/7e58dcbc20564aa0875cbe2d856b6902/`.

The next narrow test is derivative granularity: on the same computed operand,
substitute `OpDPdx`/`OpDPdy` (fine) and then `OpFwidth` for the coarse pair, and
check whether the zero-partner samples survive. A clean fine result would name
the coarse lowering as the seam; an unchanged result would leave the helper-lane
interpolant itself as the remaining explanation. Either outcome must keep the
marker/coverage match requirement before any numeric reading.

Result: granularity is not the lever; fine and default were byte-identical to
coarse. See [derivative-granularity test](#derivative-granularity-test).

## Derivative-granularity test

The single coarse X/Y derivative pair of the positive minimal module was
retargeted to `OpDPdxFine`/`OpDPdyFine` and, separately, to `OpDPdx`/`OpDPdy`
(default granularity). Only the two opcode words changed in each build; the
inverse edit restores the source bytes exactly, and all three modules pass
Vulkan 1.2 scalar-layout validation. The positive baseline matched its frozen
reference in all six configurations before any comparison was read.

All 18 cases passed. Both variants produced **byte-identical** per-sample RGBA,
coverage and alpha maps to the baseline in every configuration: zero differing
samples, and the 2× marker counts stay 165, 169 and 1,401. Requesting fine or
default granularity therefore does not change how this host lowers the
derivative.

This eliminates granularity as the lever. The host treats coarse, fine and
default as the same computation here, so switching the translator to `nFine`
would not remove the zero-partner gradient. The remaining explanation is the
lane-differencing path itself, i.e. that a derivative of a value which is not a
direct interpolant read is computed from per-lane values whose helper-lane
interpolants are zero. Note that the direct-interpolant route (RC) produces the
correct smooth gradient in the same lanes at the same time, so the host does
have a valid gradient available for that case; it simply does not use it once
arithmetic sits between the interpolant and the derivative.

Evidence: `out/quad-partner-isolation-20261026/translated/results-granularity-matrix/20261026T204252Z-5aa80b36/summary.json`.
The bundle archives the baseline, both variants, the transformation metadata,
the builder, the runner, the fixture inputs and per-sample bytes. Worker job
`06a3b2d6247b49978d605b4b256847d9` completed with exit 0 and
`capture_complete`; cleanup and launch-file/plugin restoration were verified.
Route receipt: `cosmicR-gpu-runner/.gpu-bridge/route-runs/71426b15864d4a869cdb2dbbbf65b695/`.

Two candidate directions remain, and they are not equivalent:

1. **Hoist the derivative through uniform affine arithmetic.** In the fixture
   this is the RC transform, and it is bit-identical to the baseline in every
   sample except the corrupted ones, where it returns the smooth gradient. It
   is only valid when the intervening coefficients are uniform across the quad;
   a general guest expression is not covered, so a translator change would need
   to detect the affine case and refuse otherwise.
2. **Change the host sample count.** At 1× the CC and RC gradients are
   bit-identical, i.e. no corruption occurs at all; at 2× it appears. The game's
   captured attachment has two host samples per pixel. Testing a 1× host is
   cheap but changes the guest's requested multi-sampling, so it is a
   diagnostic, not automatically a fix.

Neither has been tested in gameplay, and the visible-pixel link is still open.

## Evidence paths

- Translated matrix and per-case logs: `out/quad-partner-isolation-20261026/translated/results-worker/20261026T181857.641634Z/`
- Follow-up matrix with early, late, center, and static-marker variants:
  `out/quad-partner-isolation-20261026/translated/results-worker/20261026T182428.902103Z/summary.json`
- Exact translated input manifest and selected mode: `out/quad-partner-isolation-20261026/translated/input/manifest.json` and `capture.json`
- No-storage game capture and snapshot: `out/quad-partner-isolation-20261026/isolation/component-off/`
- Earlier full-vector A/B and static conclusions:
  `docs/ben-quad-partner-experiment-20261026.md` and `docs/ben-quad-partner-audit-20261026.md`
