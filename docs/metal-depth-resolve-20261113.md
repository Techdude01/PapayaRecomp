# Native Metal startup depth resolve — narrow pass, milestone 3 incomplete

**Continuation:** both color bands and their partial clears now pass narrowly;
see [Metal color resolve](metal-color-resolve-20261113.md) for final evidence and
the next live-shader blocker. The historical depth milestone follows.

## Established contract

Starting point: `out/runs/20261113T175918Z-metal-guest-startup-fc9fae/`.
Source inspection: ReXGlue `a716bdca44ef8210d930bc8f091fef2229ef9f00`,
NativeX `978391770e0e5664a7bc87e61d91ba4025a38b1a`, with existing local changes
preserved. Complete working deltas and source copies are retained with runs.

- NativeX `CaptureResolve` receives the actual call and packet scan. It now
  retains `RB_COPY_DEST_BASE` and `RB_COPY_DEST_PITCH` explicitly instead of
  deriving writes from the texture header.
- Actual first depth call: flags `0x14`, D24S8 at EDRAM base 768, 2× MSAA,
  1280×384 source band, no explicit source rectangle/destination point/mip/slice.
  NativeX's fragment mask selects sample 0 (`countr_zero(1)`). This is not the
  same encoding as PM4 `RB_COPY_CONTROL.copy_sample_select`.
- Actual destination packet: base `0x0e8e8000`, pitch 1280, height 720,
  `RB_COPY_DEST_INFO=0x302`: endian 2 (8-in-32), non-array. Fetch format 22
  (`k_24_8`), header base `0x0e8e7000`. The page difference is observed;
  its cause is **unverified**. Packet base, not header base, governs writes.
- ReXGlue `draw_util::GetResolveInfo` uses tiled 2D addressing for depth,
  overrides destination format to match depth, and disables depth exponent
  bias/channel swap. SDK `texture_util::GetTiledOffset2D` and `xenos::GpuSwap`
  are reused directly for this narrow origin-zero destination.
- NativeX `kDepthStencilPackedBody` packs stencil in bits 0–7, UNORM24 depth
  in bits 8–31. Its host packed texture is RGBA8, low byte first. Ordinary
  NativeX resolves retain R32Float host textures; **they do not write guest RAM**.
  Therefore packed linear-byte equivalence and SDK-addressed physical writes
  are distinct checks, not a claim that ordinary NativeX writes these bytes.

## Implementation and measured checks

`src/native_metal_depth_resolve.{h,mm}` reads exactly one native MSAA depth and
stencil sample through a compute encoder, packs UNORM24, and waits for GPU
completion. `GuestExecutor` requires an already-initialized source, validates
this specific sample-0 contract, then writes and read-verifies actual guest
physical bytes synchronously before the hook returns. No sample averaging,
fixture inputs or forced success are used. Other resolve contracts fail closed.

Boundary testing caught a real endpoint bug in the existing NativeX packing
shader: float32 `16777215 + 0.5` rounds to 16777216 at depth 1.0. Splitting that
integer into RGBA8 produced wrong bytes. Both packers now saturate the converted
integer to `0xffffff` before splitting. Original guest/PPC behavior is unchanged.
The previous Vulkan oracle outputs are retained, not presented as passing.

Final native guest evidence:
`out/runs/20261113T181231Z-metal-guest-startup-1e08ff/`.

- BeginTiling and color/depth/stencil clear completed.
- Depth resolve completed: 491,520 packed words, all `0xffffff00`,
  1,966,080 bytes. No stencil loss at the depth-1 endpoint.
- Byte-identical to the corrected NativeX Vulkan packing shader on the same
  1280×384 clear input. Vulkan oracle has a single-sampled source because the
  active NativeX path discards guest MSAA; native sample identity is tested
  separately with genuinely distinct samples, not inferred from equal clears.
- Tests render native sample 0 at 0.25 and sample 1 at 0.75 with stencil 0x5a;
  reads return `0x4000005a` and `0xc000005a`. An average or wrong sample fails.
- Six boundary inputs (0, 1, 0.5, one UNORM24 unit, 0.25, next float below 1)
  match the existing Vulkan shader exactly after endpoint correction.
- Destination tests verify tiled 8-in-32 bytes and sentinel preservation outside
  addressed texels. Runtime callback read-verifies every written four-byte word.
  `.writes` records exact physical addresses and stored bytes.

## Next demonstrated blocker

Sequence 3: color resolve flags `0x300`, first band rectangle
`(0,0,1280,384)`, 2× MSAA, destination `0x0ec80000`, swap-R/B bit set,
followed by partial color and depth/stencil clears. This requires color sample
resolve, destination retention and partial-clear encoders; it is not implemented.
The run fails explicitly there. **No guest VS/PS draw or full Metal frame is
proven.** Fine fidelity still requires human acceptance.

## Regression / reproduce

All compiled targets use root CMake:

```sh
cmake -S . -B out/build/mac-arm64-release
cmake --build out/build/mac-arm64-release --target cosmic_destruct native_metal_guest_test native_depth_vulkan_oracle native_metal_backend_test -j 6
out/build/mac-arm64-release/native_metal_guest_test out/milestone3-depth/<new-contract-directory>
out/build/mac-arm64-release/native_metal_backend_test
VK_ICD_FILENAMES="$PWD/out/build/mac-arm64-release/vulkan/kosmickrisp_icd.json" out/build/mac-arm64-release/native_depth_vulkan_oracle out/milestone3-depth/<new-oracle-directory>
python3 -m unittest discover -s tools/tests
tools/run-game run metal-guest-startup
tools/run-game run vulkan-default-regression
```

Native tests and lifecycle tests pass; 73 Python tests pass. Managed
nonbenchmark default-Vulkan regression:
`out/runs/20261113T181236Z-vulkan-default-regression-3b6846/`:
60 contiguous frames 7367–7426, 286–287 draws/frame, zero mismatches, failed or
compiling draws; pinned KosmicKrisp confirmed. Timings are not benchmark evidence.
Accepted AA/vertex defaults and FSR 3.1 policy remain unchanged.

Run-owned comparison/source/build/command/log artifacts are retained. No commits,
uploads, dependency revisions or old-project edits.

## Remaining assumptions / limits

Only the observed origin-zero, non-array, sample-0, 2× D24S8 contract is accepted.
General PM4 rectangle reconstruction, packed-mip addressing, depth float24,
MSAA EDRAM aliasing, sample position equivalence for real depth draws, nonendpoint
guest depth writes, partial resolves and asynchronous resource lifetime are not
verified. Metal still uses ReXGlue's Vulkan-initialized command processor for
synchronization. Existing signal gate remains; native completion and physical
writes finish before capture returns. No general cache invalidation scheme or
Vulkan-free runtime is claimed.
