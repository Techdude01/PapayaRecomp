# Native Metal tiled color resolve / partial clears — narrow pass

**Continuation:** the first live draw now executes; see
[Metal first draw](metal-first-draw-20261113.md). The section below is historical.

Milestone 3 is **incomplete**. Final actual guest evidence:
`out/runs/20261113T182152Z-metal-guest-startup-8f235e/`.
Starting evidence: `out/runs/20261113T181231Z-metal-guest-startup-1e08ff/`.
ReXGlue remains `a716bdca44ef8210d930bc8f091fef2229ef9f00`; NativeX remains
`978391770e0e5664a7bc87e61d91ba4025a38b1a`, with prior local work preserved.

## Inspected contract

NativeX `renderer.cpp::ExecuteResolve`, `ResolveClears`, `ClearColorRect` and
`ClearDepthStencilRect`; `blit.cpp::kColorMsaaBody`, `FillColor` and
`FillDepthStencil`; ReXGlue `draw_util::GetResolveInfo` and the SDK's tiled
address/endian utilities establish this narrow slice:

- Guest flags `0x300`: color source 0; no fragment mask, therefore average both
  2× MSAA samples. NativeX's shader sums the samples and divides by sample count.
- RGBA8 source, fetch format 6, `dest_info=0x01000302`: zero exponent bias,
  swap R/B, 8-in-32 endian, non-array destination. Packet base `0x0ec80000`,
  pitch 1280, height 720. Writes reuse SDK `GetTiledOffset2D` / `GpuSwap`.
- First source band `[0,0,1280,384)`, destination point `(0,0)`; second source
  band `[0,384,1280,720)`, destination point `(0,384)`. Same destination base.
- After each resolve: clear the copied **source** rectangle to guest RGBA zero,
  depth 1, stencil 0 (captured `RB_DEPTH_CLEAR`). Color writes all four channels;
  depth/stencil writes both aspects. No writes outside the rectangle.
- NativeX's rectangular fills use always-pass depth, stencil replacement with
  0xff mask, no culling, and scissor. The active NativeX host attachments and
  fill pipelines are single-sampled, so general guest MSAA fidelity is not an
  oracle guarantee. Sample preservation is checked directly on native MSAA.

## Implementation

`src/native_metal_color_ops.{h,mm}` reads one sample or explicitly averages all
native samples, swaps R/B and quantizes RGBA8. Rectangular clears draw a utility
triangle with LOAD/STORE attachment actions and exact scissor; they are not
full-attachment clears. Depth/stencil write enables are independent. Guest
resolve code validates the narrow packet, completes readback and guest writes,
then performs the copied-rectangle clears and waits for native completion.

Both bands and EndTiling completed in the actual guest. First destination band:
491,520 texels / 1,966,080 bytes. Second: 430,080 texels / 1,720,320 bytes. All
packed/stored bytes are zero, matching the guest's initialized black source.
Run-owned full post-clear reads for both samples show black color and depth/
stencil `0xffffff00`. These uniform runtime inputs do **not** independently
prove untouched-region preservation; distinct-sample sentinel tests do.

`color-comparison.json` and `color-validation/` retain the comparisons:

- Native sample colors `(16,32,64,128)` and `(48,64,96,160)` produce averaged,
  R/B-swapped packed word `0x90203050`, byte-identical to the actual NativeX
  Vulkan MSAA resolve shader.
- A 4×3 rectangle in an 8×8 target changes only selected pixels in both native
  samples; original distinct sample colors and depths survive everywhere else.
- Native post-clear color/depth/stencil outputs match NativeX's actual Vulkan
  rectangular-fill outputs, applied independently to each extracted sample.
  Five compared artifacts are byte-identical, 256 bytes each. This is explicitly
  a per-sample fill comparison, not a claim that NativeX has MSAA fill pipelines.
- Stencil-only and depth-only native clear tests preserve the other aspect.
- Executor destination test verifies packed R/B-swapped, endian-converted tiled
  bytes and unchanged sentinel memory outside the selected destination band.

No new Vulkan oracle correction was needed. The prior depth endpoint correction
remains separately documented in `metal-depth-resolve-20261113.md`.

## Next blocker

Sequence 6 is the first authentic guest draw. It fails explicitly at **live guest
VS/PS compilation and resource binding**. Original big-endian guest shader bytes
are retained as `blocked-vertex.ucode.be` / `blocked-pixel.ucode.be`; register
records and target state are in `guest-commands.jsonl`. They are evidence, not
rendered replacements. Zero authentic draws and zero complete Metal frames are
proven. No success is claimed from the resolves or utility clear triangles.

## Validation / commands

```sh
cmake -S . -B out/build/mac-arm64-release
cmake --build out/build/mac-arm64-release --target cosmic_destruct native_metal_color_test native_metal_guest_test native_metal_backend_test native_color_vulkan_oracle -j 6
out/build/mac-arm64-release/native_metal_color_test out/milestone3-color/<new-color-test-directory>
out/build/mac-arm64-release/native_metal_guest_test out/milestone3-color/<new-guest-test-directory>
out/build/mac-arm64-release/native_metal_backend_test
VK_ICD_FILENAMES="$PWD/out/build/mac-arm64-release/vulkan/kosmickrisp_icd.json" out/build/mac-arm64-release/native_color_vulkan_oracle out/milestone3-color/<new-oracle-directory>
python3 -m unittest discover -s tools/tests
tools/run-game run metal-guest-startup
tools/run-game run vulkan-default-regression
```

Root-CMake build, native color/depth/executor/lifecycle tests and 73 Python tests
passed. Managed nonbenchmark default-Vulkan regression:
`out/runs/20261113T182157Z-vulkan-default-regression-600377/`: 60 contiguous
intervals, 285–286 draws/frame, zero failed/compiling/drawn-mismatch counts,
valid capture, KosmicKrisp identity verified. Timings are not performance evidence.
Source snapshots/deltas, build identities, exact launch commands, logs, packed
outputs and test artifacts remain run-owned.

## Limits / assumptions

Only the observed RGBA8, 2×, non-array, zero-bias, 8-in-32 color resolve with
post-clears is accepted. General mip/array/format conversion, alternate fragment
masks, clipped or negative rectangles, PM4 rectangle reconstruction, EDRAM alias
coherency and packed-mip addressing remain unsupported or unverified. Color
quantization tie boundaries beyond tested exact-byte averages are unverified.
Direct partial ClearF remains fail-closed; resolve-owned partial clears are
implemented. Source MSAA sample positions for real guest shading are unverified.
The existing SDK Vulkan synchronization backend still initializes; native work
and physical writes complete synchronously before returning to the guest.
Vulkan default, accepted AA/vertex settings, FSR policy and PPC logic are
unchanged. No commits, uploads, dependency changes or old-project edits.
Fine fidelity still requires human visual acceptance.
