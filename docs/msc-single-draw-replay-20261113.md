# Phase 2C Step 2: offline single-draw replay

**Passed for one authentic untextured Ben 10 draw.** NativeX Vulkan replay
exactly reproduces the captured game draw. Apple's MSC pixel shader produces
identical RGBA8 destination pixels and RGBA32Float outputs before blending.
Separate geometry coverage controls also match exactly.

This establishes execution and numerical equivalence for the captured inputs.
It does not establish faster code, tighter device assembly, general shader
equivalence, or correctness of textured face rendering.

## Captured workload

- Managed run: `out/runs/20261113T142008Z-msc-draw-fixture-afd6ab/`.
- Profile: `msc-draw-fixture`; hidden, 1×, 1280×720, 120 Hz, 180-second timeout.
- Actual captured frame: 685; VS `35FAF0853F95B7A0`, PS `D5CD35B374188805`.
- Four vertices, triangle strip, one RGBA8 render target, one sample,
  original blend factors, winding/culling, viewport and scissor.
- No depth/stencil test, no texture accesses, no generated pixel-position input.
- Driver: KosmicKrisp `1bf320f5e9a72f5bd0ed4e311979feba1f5d8f5a`,
  SHA-256 `12fd99ce3ed46c6d6a3233e274ae7d74ef5440358c34d0e446fa26a8b37e0f17`.
- Hardware: Apple M3 Pro.

The selected draw is a fullscreen black/alpha operation. Its measured output
before blending is `(0, 0, 0, 0.02352941408753395)`. This is a deliberately small
first replay fixture: it exercises original shader execution and blending, but
does not stress texture gradients, spatially varying color, or face materials.
It is a real game draw, not a fabricated triangle or replacement game shader.

## Matched inputs and checks

The default-off `native_x_renderer_offline_draw_dir` diagnostic records the
original target immediately before and after the draw, packed pixel constants,
system constants, actual pixel SPIR-V and guest microcode. Vertex instrumentation
uses the SDK's existing diagnostic storage ABI to record final clip positions and
the first four varyings. Actual GPU index order is preserved when expanding these
outputs into a common vertex stream.

Both offline backends use passthrough vertex shaders with those same post-VS
outputs. Thus this comparison isolates the pixel stage; it does not compare
the two guest vertex translators. Vulkan uses the same Diligent backend as
NativeX, with the pinned KosmicKrisp driver. Metal uses the unchanged upstream
macXenos converter and argument-buffer builder. MSC expects `user(texcoordN)`
varyings; those names are used by the Metal passthrough shader.

ReXGlue's DXBC frontend compiles the captured microcode with matching pixel
interpolator/centroid and dynamic-register settings. The frontend maps the
pixel-relevant system fields between the SPIR-V and DXBC layouts: alpha-test
flags/reference, gamma flags, depth format, alpha-to-mask and color exponent
bias. Other system fields are unused by this untextured pixel shader. Regenerated
NativeX SPIR-V is byte-identical to the actual captured variant. DXIL and MSC
repeated conversions remain byte-identical.

The SDK declares shared-memory, bool/loop and fetch buffers even for this shader.
The replay rejects a shader that references those variables in a function before
binding unused placeholders. It does not synthesize missing required resources.

Readback terminates a render pass and changes attachment states. The capture
explicitly invalidates NativeX's attachment cache and rebinds the original target
before the actual draw. Early attempts exposed this requirement. No-effect draws
are excluded: the diagnostic waits for measurable destination changes.

## Results

| Check | Result |
| --- | --- |
| Captured game target vs Vulkan replay | 0 differing pixels/channels |
| Vulkan vs MSC, original RGBA8 target/blending | 0 differing pixels/channels |
| Actual destination changes from the captured draw | 921,600 pixels; 3,625,803 channels |
| Maximum actual destination change | 6 / 255 |
| Coverage control | 921,600 covered pixels; 0 differences |
| RGBA32Float shader outputs before blending | 0 differing channels; maximum absolute error 0 |
| Nonfinite float values | 0 |

Coverage controls use separate constant-white fragment shaders and preserve the
captured geometry/raster state. They measure raster coverage, independently of
the original fragment color and blending. RGBA32Float runs retain the original
guest pixel shaders while disabling blending and target quantization. They expose
final shader outputs, not every internal ALU register.

DXBC is 5,876 bytes, DXIL 3,724 bytes, and MSC metallib 7,312 bytes. These are
artifact identities, not performance measurements. The MSC fragment function is
`xe_1_9c97c35ca6ec2fc7`.

## Reproduce and inspect

```sh
cmake -S . -B out/build/mac-arm64-release -DCOSMICR_MSC_SPIKE=ON
cmake --build out/build/mac-arm64-release --target cosmic_destruct msc_fixture msc_replay_vulkan -j 6
cmake -S tools/msc-spike -B out/msc-spike/build -DCMAKE_BUILD_TYPE=Release
cmake --build out/msc-spike/build --target msc_convert msc_replay_metal -j 4
tools/run-game plan msc-draw-fixture
tools/run-game run msc-draw-fixture
python3 tools/msc-spike/compare.py out/runs/<new-run>/diagnostics
```

The compiler dependencies and revisions are those in
[Step 1](msc-offline-spike-20261113.md). Game verification is part of the managed
runner. GPU replay requires Metal device access. All proprietary/derived fixture
data remains ignored under the run's `diagnostics/` directory.

That directory retains `comparison.json`, `comparison-provenance.json`, six
backend execution logs, raw RGBA8/float outputs, coverage controls, captured
post-VS records, initial/reference targets, compiler options and shader binaries.
Provenance includes the capture manifest, executable/source hashes, driver hash
and exact commands. `compare.py --analyze-only` rechecks the retained outputs.

The source changes to ignored NativeX and the SDK are preserved separately in
`patches/nativex-offline-draw-capture-20261113.patch` and
`patches/rexglue-offline-draw-capture-20261113.patch`. These contain this task's
changes only, on top of the existing local Phase 2B diagnostic changes. Reverse
application checks pass against the working trees. No existing local changes
were reset or included in these patches.

Verification: 39 runner tests and 6 comparator tests pass; all offline targets
build; root/NativeX/SDK whitespace checks pass. Comparator regressions reject
blank draws, coverage mismatches, nonfinite outputs and incomplete float data.

## Remaining scope

This step is complete for the untextured pixel-stage fixture. Texture/sampler
capture, nonuniform/perspective-sensitive cases, a matched guest vertex-stage
comparison, and native assembly/timing remain unverified. The original textured
Step 1 shader `6E6F06115807B602` has not been replayed. Rendering defaults and
performance acceptance are unchanged; Phase 2B remains closed.
