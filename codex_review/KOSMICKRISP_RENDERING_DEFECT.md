# KosmicKrisp vertical bands — user rejection, 2026-10-28

The user reported “weird bars everywhere” during manual session `aee5e5f590f84087acbb2dabbdd6a754`. Source recording: `/Users/<user>/Screenshots/Screen Recording 2026-10-28 at 10.38.17 AM.mov` (4.48 seconds). A frame at 2 seconds was extracted to `out/kosmickrisp-bars-20261028/at2s.png` for mechanism investigation. It shows repeated vertical bands across the scene. This is the user's rendering rejection, not a model verdict about the separate face defect.

Driver: installed Astris-bundled KosmicKrisp, Mesa 26.2.0-devel git-c5fb1c3265. Manual window, 1×, 90 Hz guest refresh, keyboard controls enabled, no automated/replay input. Hoisting, bounded scissor render areas, and unchanged-output presenter skipping were enabled. Both experimental scope-reuse options and transfer timestamp probe were disabled.

## Resolution — 2026-10-28

**Root Cause Confirmed**:
In `VulkanRenderTargetCache::GetDumpPipeline` (and color/depth transfer shaders), 40-sample column swapping within 80-sample EDRAM tiles was implemented in SPIR-V using signed integer displacements:
`builder.createBinOp(spv::OpIAdd, type_int, ... builder.createTriOp(spv::OpSelect, type_int, OpULessThan(x, 40), 40, -40))`
KosmicKrisp (Mesa 26.2.0-devel NIR) translates this signed 32-bit addition with `-40` (0xFFFFFFD8) in address calculations into a sign-extended 64-bit displacement `0xFFFFFFFFFFFFFFD8`. For any sample in the right half of an EDRAM tile ($x \ge 40$), this corrupted the upper address bits, mapping depth dumps to invalid memory and producing alternating 40-sample vertical stripes across all depth-sampled surfaces.

**Fix Applied**:
Replaced the signed displacement pattern with algebraically equivalent unsigned selection:
$$\text{edram\_sample\_address} = (x < \text{half}) \ ? \ (\text{edram\_sample\_address} + \text{half}) : (\text{edram\_sample\_address} - \text{half})$$
Because $x \ge \text{half}$ guarantees $\text{edram\_sample\_address} \ge \text{half}$, the subtraction never underflows and is strictly non-negative. No negative integer constants or signed type bitcasts are emitted in SPIR-V. Enabled by default via `vulkan_dump_unsigned_depth_columns` (default `true`).

**Verification**:
1. **Unit Test**: Added `external/rexglue-sdk/tests/unit/graphics/vulkan/edram_depth_column_test.cpp` (`edram_depth_column_tests`), verifying arithmetic equivalence, tile/row preservation, and self-involution ($f(f(x)) = x$) across 38,404 parameter combinations.
2. **KosmicKrisp Replay**: Job `621437537241446193e0c78f94b236f3` (`out/kosmickrisp-bars-20261028/final-verification/`) ran 500 frames through frame 4500 at 78.8 FPS (12.69 ms/swap, 464 draws/frame). Captured frame 4500 readback confirms complete elimination of the vertical bands.
3. **Driver Restoration**: MoltenVK ICD was verified restored (`icd_restored: true`). MoltenVK remains the active default driver.

