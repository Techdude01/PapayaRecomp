# Priority 6 Specification: Direct Xenos Microcode to Native Metal MSL

- **Status:** In Progress (Architecture & Implementation Spec — Stage 0 Bring-Up)
- **Target Branch / Worktree:** `feat/priority-6-direct-msl` (branched from `main` at `09ca532`)
- **Primary Targets:** `cosmic_destruct` (*Ben 10: Cosmic Destruction*), `vilgax_attacks` (*Ben 10: Alien Force: Vilgax Attacks*, beta), and `Papaya.app`

---

## 1. Context & Problem Statement

### 1.1 Current 3-Layer Translation Pipeline (`Xenos -> DXBC -> DXIL -> Metal AIR`)

Today, guest Xbox 360 Xenos shaders in `cosmicR` / `Papaya` traverse three separate IR/compiler layers before reaching Apple GPU machine code (`src/native_metal_shader.cpp`, `cmake/metal-live.cmake`):

1. **Xenos Microcode -> DXBC SM5.1 (`rex::gpu::DXBCShaderTranslator`)**:
   - `GetAnalyzed()` calls `Shader::AnalyzeUcode()` (rejecting `GetMemExportEMWritten()`).
   - `TranslateStage()` configures `DXBCShaderTranslator` (`bindless_resources_used = true`, `edram_rov_used = false`, `gamma_render_target_as_unorm8 = true`, `msaa_2x_supported = true`) and emits a checksummed DXBC container (`dxbc.cpp`, `DXBCChecksum.cpp`, ~7,800 LOC total across `dxbc*.cpp`).
2. **DXBC -> DXIL (`xe::gpu::metal::DxbcToDxilConverter`, `libdxilconv.dylib`)**:
   - `dxbc_to_dxil_converter.cc` must instantiate a **fresh `IDxbcConverter`** per conversion via `DxcCreateInstance(kClsidDxbcConverter)` (`-skip-container-parts`) because reusing an `IDxbcConverter` leaks internal state and corrupts subsequent DXIL blobs.
3. **DXIL -> Metal AIR `.metallib` (`xe::gpu::metal::MetalShaderConverter`, `libmetalirconverter.dylib`)**:
   - `metal_shader_converter.cc` runs `IRObjectCreateFromDXIL` + `IRCompilerAllocCompileAndLink` against a global 25-slot `IRRootSignature` (`IRGPUFamilyApple9`, `IRCompatibilityFlagForceTextureArray | IRCompatibilityFlagVertexPositionInfToNan`), extracting single-function `.metallib` blobs cached on disk as `<16-hex-dxbc-hash>.vertex.metallib` / `<16-hex-dxbc-hash>.pixel.metallib` under `~/Library/Caches/Papaya/metal_shaders/`, alongside `shader_recipes.bin` and `pso_cache.metallib`.

### 1.2 Per-Draw Binding, Ring, and Residency Overhead (`src/native_metal_draw.mm`)

Because Metal Shader Converter targets Direct3D 12 root signatures and bindless descriptor heaps, every guest draw in `ExecuteDraw` and `ExecuteStencilDraw` (`src/native_metal_draw.mm`) pays fixed CPU, memory-bandwidth, and shader indirection taxes:

- **25-Slot Indirect Root ABI (`enum Slot`, `kSlotCount == 25`, `src/native_metal_draw.mm:50-51`)**:
  - `kSrv0..kSrv3, kSrv10` (`0..4`), `kUav0..kUav3` (`5..8`), `kSampler0` (`9`), `kSystem` (`10`), `kFloatVertex` (`11`), `kBoolLoop` (`12`), `kFetchVertex` (`13`), `kIndicesVertex` (`14`), unused Hull/Domain slots `kFloatHull..kIndicesDomain` (`15..20` bound to `s_null_buf`), `kFloatPixel` (`21`), `kFetchPixel` (`22`), `kIndicesPixel` (`23`), and `kFunctionConstants` (`24` -> `s_null_buf`).
- **11-Slice 256B-Aligned Constant Ring Allocation (`use_constant_ring`, `src/native_metal_draw.mm:3163-3278`)**:
  - Each deferred draw allocates 11 separate 256-byte-aligned slices from `SubmissionBatch::constants`: `sys`, `vfb`, `pfb`, `bool_loop` (160 B), `fetches` (768 B), `pind`, `vind`, `views` (`IRDescriptorTableEntry[]`), `samplers` (`IRDescriptorTableEntry[]`), `table` (`3 * IRDescriptorTableEntry`), and `root` (`25 * uint64_t`).
  - Even trivial draws consume **>= ~2.8 KiB** of 256B-padded ring memory plus CPU work in `ConstantsRootPacking` and `DescriptorRootAssembly`.
- **Double Descriptor Indirection (`vind`/`pind` -> `IRDescriptorTableEntry` -> resource)**:
  - Each unique texture fetch allocates **2** `IRDescriptorTableEntry` entries in `views` (an unsigned view plus a signed `null_texture` placeholder) and writes `bindless_descriptor_index -> slot` into `vind`/`pind` (`src/native_metal_draw.mm:2871-2966`).
- **Forced `MTLTextureType2DArray` Wrapper Views (`IRCompatibilityFlagForceTextureArray`)**:
  - Every 2D guest texture must be wrapped in a `MTLTextureType2DArray` texture view cached in `s_texture_views[4096]` (`src/native_metal_draw.mm:283, 2760-2762`), inflating view creation and residency tracking.
- **Manual Residency & Runtime Draw Wrappers (`src/native_metal_draw.mm:3489-3612, 3722-3880, 4170-4282`)**:
  - Both `ExecuteDraw` and `ExecuteStencilDraw` bind `kIRArgumentBufferBindPoint`, `kIRDescriptorHeapBindPoint`, and `kIRSamplerHeapBindPoint`.
  - Because argument-buffer descriptor heaps bypass Metal's automatic resource residency tracking, both draw paths must issue explicit `[enc useResources:...]` / `[enc useResource:...]` calls (`DeclaredResidency`) covering `draw_shared`, `cslice.buffer`, `null_buffer`, `null_texture`, every base `MTLTexture`, and every `MTLTextureType2DArray` view.
  - Vertex buffers are always pulled via `ld_raw` (`fetches[slot].address = vertex_ring_offsets[slot] / 4`) and submitted through `IRRuntimeDrawPrimitives` / `IRRuntimeDrawIndexedPrimitives`.
- **Packaging & Toolchain Coupling (`cmake/metal-live.cmake`, `tools/package-papaya`, `tools/package-app`)**:
  - Builds and app bundles must carry `libdxilconv.dylib`, `libmetalirconverter.dylib`, DXC/DirectX-Headers includes, and `out/research/macXenos` wrapper sources.
- **Shader Efficiency Ceiling**:
  - MSC emits defensive `float32` SM3 arithmetic scaffolding (e.g., `0 * x = +0` / NaN-preserving `min`/`max` guards) and cannot emit native Apple Silicon `half` (`fp16`) ALU or direct `[[stage_in]]` vertex fetch.

### 1.3 Why Priority 6 Is Separate from Priorities 3 and 5

In 1440p heavy gameplay, frame time is GPU-bound (`~8–14 ms` GPU envelope across ~396 draws/frame), while `draw` CPU cost is smaller (`~1.4 ms/frame`). Priorities 3 and 5 attack immediate GPU pass/bandwidth/shader cost directly; Priority 6 is the medium-term architectural overhaul that eliminates the 3-layer translator, cuts per-draw binding/indirection overhead, and unlocks native MSL optimization (`set*Bytes`, direct resource tables, selective `[[stage_in]]`, and `half` precision) while simplifying `Papaya.app` distribution.

---

## 2. Target Architecture

### 2.1 Reusable Xenos Ucode Frontend (`external/rexglue-sdk`)

The Xenos microcode decoder and static analyzer in `external/rexglue-sdk/src/gpu/xenos/pipeline/shader/` are already decoupled from DXBC and SPIR-V:

- **`rex::gpu::Shader` (`shader.h`, `translator.cpp`)**:
  - `AnalyzeUcode()` unpacks 96-bit control-flow pairs (`UnpackControlFlowInstructions`), computes `label_addresses_`, `cf_pair_index_bound_`, `vertex_bindings_` (grouped by `fetch_constant`, `stride_words`, `ParsedVertexFetchInstruction`), `texture_bindings_`, `constant_register_map_` (`float_bitmap[4]`, `loop_bitmap`, `bool_bitmap[8]`, `vertex_fetch_bitmap[3]`, `float_dynamic_addressing`, `GetPackedFloatConstantIndex()`), `register_static_address_bound_`, `uses_register_dynamic_addressing_`, `writes_interpolators_`, `writes_color_targets_`, `writes_depth_`, `kills_pixels_`, `writes_point_size_edge_flag_kill_vertex_`, `memexport_*`, `GetInterpolatorInputMask()`, and `IsImplicitEarlyZWriteAllowed()`.
- **Parsed Instruction Types**:
  - Control flow: `ParsedExecInstruction` (unconditional / bool-conditional / predicated, `is_end`, `sequence`), `ParsedLoopStartInstruction`, `ParsedLoopEndInstruction`, `ParsedCallInstruction`, `ParsedReturnInstruction`, `ParsedJumpInstruction`, `ParsedAllocInstruction`.
  - Fetches: `ParsedVertexFetchInstruction` (already resolves `vfetch_full` -> `vfetch_mini` inheritance), `ParsedTextureFetchInstruction` (dimension, filters, LOD/gradient flags, `offset_x/y/z`, `GetNonZeroResultComponents()`).
  - ALU: `ParsedALUInstruction` (paired vector + scalar ops, `InstructionResult`, `InstructionOperand`, `SwizzleSource`, `GetMemExportStreamConstant()`).
- **`rex::gpu::ShaderTranslator`**:
  - Abstract visitor driving `TranslateAnalyzedShader()` (`ProcessLabel`, `ProcessExec*`, `ProcessLoop*`, `ProcessCall/Return/Jump/Alloc`, `ProcessVertexFetchInstruction`, `ProcessTextureFetchInstruction`, `ProcessALUInstruction`).
- **Existing Reference Translators**: `DXBCShaderTranslator` (~7,800 LOC) and `SPIRVShaderTranslator` (~10,700 LOC) serve as the authoritative behavioral reference for Xenos ISA edge cases.

### 2.2 New Translator & Compilation Pipeline

Implement `MSLShaderTranslator : public rex::gpu::ShaderTranslator` (with corresponding `MSLShader : public rex::gpu::Shader`) emitting clean Metal Shading Language 3.x source strings directly from analyzed Xenos microcode.

- **Why Direct MSL Source (Not AIR or SPIR-V)**:
  - Apple's AIR bitcode format is private and unstable across macOS releases.
  - Generating SPIR-V first reintroduces an extra IR lowering layer without solving Metal-specific bindings (`lod_bias`, `k8in32` pulling, `set*Bytes`).
  - `[MTLDevice newLibraryWithSource:options:error:]` is already battle-tested in `src/native_metal_color_ops.mm`, `src/native_metal_depth_resolve.mm`, `src/native_metal_guest.mm`, and `src/native_metal_backend.mm`.
- **Pure-C++ / Objective-C++ Boundary (`src/native_metal_shader.h` vs `src/native_metal_draw.mm`)**:
  - `native_metal_shader.cpp` remains pure C++ (`.cpp`). `TranslatedPair` stores backend-neutral metadata (`ConstantRegisterMap`, backend-neutral `TextureBinding` / `SamplerBinding` structs, `interpolators`, `pixel_writes_depth`, `pixel_early_z_safe`, `bool is_msl`) plus either `vertex_metallib`/`pixel_metallib` (MSC path) or `std::string vertex_msl`/`pixel_msl` (Direct MSL path).
  - Compilation of MSL source to `id<MTLLibrary>` / `id<MTLFunction>` via `[device newLibraryWithSource:options:error:]` lives in `src/native_metal_draw.mm` (mirroring `Function()` for `.metallib` blobs), keyed by `(device, XXH3(msl_source), stage)`.
- **Cache Isolation & Warmup**:
  - Include a backend discriminator + `kMslTranslatorVersion` in `ShaderKey` (`native_metal_shader.cpp`), `PipelineKey` (`native_metal_draw.mm`), and `recipes::Pipeline` (`native_metal_recipes.h`) so toggling `direct_msl_shaders` during A/B runs never collides in memory or on disk.
  - Use a separate `MTLBinaryArchive` file (`pso_cache_msl.metallib`) and cache prefix (`msl-v<ver>-*`) under `ResolveShaderCacheDir()` (`~/Library/Caches/Papaya/metal_shaders/`), keeping MSC caches (`pso_cache.metallib`, `psc-v1-*.manifest`) untouched while both paths coexist.
  - Warm up known shaders during startup via `shader_recipes.bin` (`ReplayShaderPair`, `PretranslatePixelShader`) so runtime cache misses stay near zero.

### 2.3 Target Direct Metal Binding Layout

Replace the 25-slot `IRRootSignature`, 11-slice constant ring, `vind`/`pind`, and argument-buffer heaps with flat native Metal bindings in both `ExecuteDraw` and `ExecuteStencilDraw`:

| Resource Class | Vertex Stage Binding | Fragment Stage Binding | Submission Mechanism |
|---|---|---|---|
| Compact `MSLSystemConstants` (`flags`, `ndc_scale/offset`, `ucp[6]`, `point_*`, `color_exp_bias[4]`, `alpha_*`, `textures_resolution_scaled`, per-sampler `lod_bias[16]`) | `[[buffer(0)]]` | `[[buffer(0)]]` | `setVertexBytes` / `setFragmentBytes` (`<= 4096 B`) |
| Bool & Loop constants (`bool_loop`, 160 B) | `[[buffer(1)]]` | `[[buffer(1)]]` | `setVertexBytes` / `setFragmentBytes` (`160 B`) |
| Packed Float constants (`vfb` / `pfb`, `<= 256 * 16 = 4096 B`) | `[[buffer(2)]]` | `[[buffer(2)]]` | `setVertexBytes` / `setFragmentBytes` (`<= 4096 B`; optional ring slice if profiling shows large inline copies hurt) |
| Vertex Fetch constants + ring base offsets (`fetches`, `<= 768 B` or packed active slots) | `[[buffer(3)]]` | — | `setVertexBytes` (when using raw pulling) |
| Shared Vertex Ring Buffer (`draw_shared` / `s_null_buf`) | `[[buffer(4)]]` | — | `[enc setVertexBuffer:offset:atIndex:4]` (or `[[stage_in]]` attributes in Stage 2) |
| Guest Textures (compacted active bindings `0..N-1`, max 32; native `MTLTextureType2D` / `1D` / `3D` / `Cube`) | `[[texture(0..31)]]` | `[[texture(0..31)]]` | `setVertexTexture:atIndex:` / `setFragmentTexture:atIndex:` |
| Guest Samplers (deduplicated/compacted active bindings `0..M-1`, Metal hard limit **16 per stage**) | `[[sampler(0..15)]]` | `[[sampler(0..15)]]` | `setVertexSamplerState:atIndex:` / `setFragmentSamplerState:atIndex:` |

Key architectural wins of this layout:
- **Zero `IRDescriptorTableEntry` heaps (`views`, `samplers`, `table`, `root`, `vind`, `pind`)**.
- **Zero `useResource:` / `useResources:` residency lists for bound textures/constants**: `setVertexTexture:` / `setFragmentTexture:` and `set*Bytes` use Metal's native residency & hazard tracking automatically.
- **Compact `MSLSystemConstants`**: Drops all unused `edram_rov_*` fields from `DXBCShaderTranslator::SystemConstants` and indexes `lod_bias[sampler_idx]` per compacted sampler binding (preserving per-sampler `clamp_neg_lod` behavior).
- **No forced `MTLTextureType2DArray` views (Stage 1)**: 2D textures bind directly as `texture2d<float>` (only creating a `MTLTextureType2D` swizzled view when guest swizzle differs from host pixel format).
- **Direct Metal draw calls**: `[enc drawPrimitives:...]` and `[enc drawIndexedPrimitives:...]` replace `IRRuntimeDrawPrimitives` / `IRRuntimeDrawIndexedPrimitives` in both `ExecuteDraw` and `ExecuteStencilDraw`.

---

## 3. Compatibility & Correctness Matrix

Every Xenos hardware semantic below must match DXBC/MSC output on pixel captures before a stage is accepted.

| Xenos Feature / Semantic | Complexity / Hazard | Direct MSL Strategy | Stage |
|---|---|---|---|
| **Vertex Fetch (`vfetch`) Endianness (`k8in32`, `k8in16`, `k16in32`) & `vfetch_mini`** | `MTLVertexDescriptor` (`[[stage_in]]`) is strictly little-endian and cannot byteswap arbitrary `float32`/`float16`/`10_11_11` streams; `vfetch_mini` inherits `vfetch_full`'s computed index and supports `stride == 0` / `is_index_rounded` / `exp_adjust` / `kNoZero`. | **Default / Fallback:** Raw `device const uint32_t*` vertex pulling in MSL (`[[buffer(4)]]`), sharing one clean endian-swap + format-unpack helper across all formats and `vfetch_mini`. **Fast Path (Stage 2):** Bind eligible `MTLVertexDescriptor` `[[stage_in]]` streams (with vertex layout keyed in `PipelineKey` and careful interaction with `XXH3` upload dedup) when no `vfetch_mini`/dynamic indexing/unsupported format is present. | Stage 0 (raw pulling), Stage 2 (`[[stage_in]]` fast path) |
| **Vertex Position Transform & Index Offsets (`ndc_scale/offset`, `XY/ZDividedByW`, `WNotReciprocal`, `vertex_index_offset/min/max`)** | Xenos applies viewport NDC scale/offset, pre-divided XY/Z flags, `1/W` vs `W`, and vertex index clamping/offset (`VGT_INDX_OFFSET`, `VGT_MIN/MAX_VTX_INDX`); Metal `[[vertex_id]]` replaces `IRRuntimeDraw*` base-vertex plumbing. | Compute `xe_vertex_index` from `[[vertex_id]]` + `sys.vertex_index_offset` / `min` / `max` matching `DXBCShaderTranslator`, and apply `ndc_scale` / `ndc_offset` + `kSysFlag*DividedByW` / `WNotReciprocal` in the VS epilogue. | Stage 0 |
| **Control Flow (`exec`, `jmp`, `call`/`ret`, `loop`/`endloop`, `@p0`, `a0`/`aL`)** | Xenos supports unstructured forward/backward `jmp`, `call`/`ret` return stack, nested `loop` with `aL`, per-instruction predication `@p0`, and `HasRegisterDynamicAddressing()`. | Emit **straight-line MSL** when a shader contains only sequential `exec` blocks (`!has_jumps && !has_loops && !has_calls`). When non-linear CF is present, emit `uint pc = 0; while (true) { switch (pc) { ... } }` with explicit loop/return stacks matching `DXBCShaderTranslator`. | Stage 0 |
| **Interpolators, Centroid, & `PsParamGen` (`VPOS`, `[[front_facing]]`, `[[point_coord]]`)** | `SQ_INTERPOLATOR_CNTL` selects centroid per interpolator (`interpolators_centroid`); `PsParamGen` injects screen position, front-facing sign, or point sprite UV into `param_gen_interpolator` (`native_metal_shader.cpp:456-465`). | Emit matching `[[user(locN)]]` struct fields with `[[centroid_perspective]]` when set; synthesize `PsParamGen` from `[[position]]`, `[[front_facing]]`, and `[[point_coord]]` when `param_gen_enable` is set. | Stage 0 |
| **User Clip/Cull Planes, Vertex Kill, & Point Size (`[[clip_distance]]`, `[[point_size]]`)** | `user_clip_plane_count` / `user_clip_plane_cull` / `vertex_kill_and` / `output_point_size` are active in `native_metal_shader.cpp:445-450`. Metal has `[[clip_distance]]` but no `SV_CullDistance`. | Emit `float clip_dist[6] [[clip_distance]]` for clip planes; emulate cull-only planes and `vertex_kill_and` (producing NaN position when all vertices culled / vertex killed); emit `float point_size [[point_size]]` clamped by `point_vertex_diameter_min/max` / `point_constant_diameter` when `output_point_size` is set. | Stage 0 |
| **Pixel Kill (`kill`) & Quad Derivatives** | Calling `discard_fragment()` mid-shader on Apple Silicon breaks implicit `dfdx`/`dfdy` derivatives for sibling lanes in a 2x2 quad. | Track `bool killed = false;` across ALU/fetch instructions; emit `if (killed) discard_fragment();` only at fragment export (or immediately if static analysis proves no derivative ops follow). | Stage 0 |
| **Sampler `lod_bias` & Resolution-Scaled Texture Offsets** | `MTLSamplerDescriptor` has no `lodBias` property (`native_metal_draw.mm:2899`); resolved textures scaled by `render_scale` (`1.5x`, `2x`, `3x`) require scaled texel offsets (`sys.textures_resolution_scaled`, `SetShaderResolutionScale`). | Pass per-sampler `float lod_bias[16]` in `MSLSystemConstants` and emit `.sample(samp, uv, bias(sys.lod_bias[s]))` (omitting `bias(...)` on `.gather()` and explicit `level(...)`); scale `tfetch` integer offsets when `(sys.textures_resolution_scaled & (1u << fetch_slot)) != 0`. | Stage 0 |
| **Texture Dimensions (`2D`, `1D`, `3D`/`2DArray`, `Cube`)** | `native_metal_draw.mm` currently covers 2D non-stacked textures; Xenos `tfetch3D` selects 3D vs 2D-array dynamically via fetch word 5, and `tfetchCube` uses Xenos cube-face coordinate mapping. | Support `tfetch2D` in Stage 0–1; add `tfetch1D`, `tfetchCube`, and `tfetch3D` (2DArray vs 3D) in Stage 3 using `SPIRVShaderTranslator` / `DXBCShaderTranslator` math as reference. | Stage 0 (`2D`), Stage 3 (`1D`/`3D`/`Cube`) |
| **`TextureSign` & `exp_adjust`** | `kUnsigned`, `kSigned`, `kUnsignedBiased`, `kGamma` per-channel signs and exponent adjustments affect decoded sample values. | Start with `signs == 0` / `exp_adjust == 0` parity (matching current `native_metal_draw.mm` coverage); generate per-channel sign/bias/PWL-gamma/ldexp helpers keyed in shader modification bits for Stage 3. | Stage 0 (current subset), Stage 3 (full) |
| **Color Export, Exp Bias, Alpha Test, Alpha-to-Mask, PWL Gamma, & Depth24** | `color_exp_bias[4]`, `kSysFlagConvertColor0ToGamma`, `RB_COLORCONTROL` alpha-test, `alpha_to_mask` (`[[sample_mask]]`), `kSysFlagDepthFloat24` (`D24FS8`), and `oC0..oC3` write masks. | Apply `color_exp_bias[i]`, exact Xenos PWL gamma encode, alpha-test comparison, `alpha_to_mask` coverage (`[[sample_mask]]`), and `float24` depth conversion in fragment epilogue; support `drop_fragment` and `[[early_fragment_tests]]` when `depth_stencil_mode == kEarlyHint`. | Stage 0 |
| **ALU Precision & SM3 Quirks (`0 * inf = +0`, NaN `min`/`max`)** | Xenos shaders may rely on SM3 `0 * x = +0` (even for `NaN`/`Inf`) and non-NaN-propagating `min`/`max`; naive `half` (`fp16`) can overflow or lose precision on geometry/depth/UV math. | Keep `float` (`fp32`) by default with helper `xe_mul`/`xe_mad`/`xe_min`/`xe_max` matching SM3 semantics in Stage 0–1; introduce selective `half4` lowering only for bounded color-export / saturate / PWL-gamma paths behind Stage 2 verification. | Stage 0–1 (`fp32`), Stage 2 (selective `half4`) |
| **Texture Gradients & Info (`setTexLOD`, `setGradientH/V`, `getWeights`, `getCompTexLOD`, `getGradients`)** | Less common in *Cosmic Destruction*, used in broader Xbox 360 titles. | Emit explicit `gradient2d(...)` / `level(...)` / fractional-weight MSL equivalents in Stage 3. | Stage 3 |
| **Xenos `memexport` (`eA`, `eM0..eM4`)** | Currently rejected at `src/native_metal_shader.cpp:275`. Needed for general titles using GPU skinning or particle writeback. | Out of scope for Stages 0–2; Stage 3+ can bind a `device uint32_t*` UAV buffer + atomic/packed write helpers matching `dxbc_translator_memexport.cpp`. | Stage 3 (optional) / Deferred |
| **Shader Warmup & Compilation Latency** | *Cosmic Destruction* averages ~22 unique `(vh, ph)` pairs per frame (`unique_shaders`), while *Vilgax Attacks* and general 360 titles have broader shader permutations. | Keep synchronous `newLibraryWithSource:` off the critical frame path via `pso_cache_msl.metallib` (`MTLBinaryArchive`) and `shader_recipes.bin` startup pre-translation. | Stage 0–3 |

---

## 4. Staged Rollout Plan

**Strategy: Incremental Hybrid Behind Runtime Toggle.**
Introduce `native_metal.direct_msl_shaders` (default `false` during bring-up, defined in `src/native_metal_settings.h` during Stages 0–2 and wired through the 8-file settings chain in `docs/NATIVE-METAL-MAP.md` if exposed as user-facing) while keeping the existing DXBC->DXIL->MSC path intact for matched A/B validation until Stage 3 parity is proven.

### Stage 0 — `MSLShaderTranslator` Core & Minimal Direct Metal Draw Bring-Up
- **Scope:**
  - Add `MSLShader`, `MSLShaderTranslator : rex::gpu::ShaderTranslator`, and `MSLSystemConstants` reusing `Shader::AnalyzeUcode()` and `Parsed*Instruction`.
  - Support VS/PS ALU (`fp32` + SM3 helpers), `tfetch2D` (with `lod_bias` and resolution-scaled offsets), `vfetch` via raw `device const uint32_t*` pulling (`k8in32` + `vfetch_mini` included), straight-line CF + `switch(pc)` fallback, `PsParamGen`, centroid, clip/cull/point-size, deferred `discard_fragment()`, `color_exp_bias`, alpha-test, `alpha_to_mask`, PWL gamma, and `D24FS8` depth export.
  - Keep `TranslatedPair` pure C++ (`vertex_msl`/`pixel_msl` + backend-neutral binding structs), isolate `ShaderKey`/`PipelineKey` by backend + `kMslTranslatorVersion`, compile via `[device newLibraryWithSource:]` in `native_metal_draw.mm`, and add a minimal `if (shaders.is_msl)` direct-binding branch (`[[buffer(0..4)]]`, `[[texture]]`, `[[sampler]]`, direct `[enc draw*]`) in both `ExecuteDraw` and `ExecuteStencilDraw`.
  - Add dedicated `msl_shader_translator_test` unit tests covering ucode -> MSL translation and Metal shader compilation (`newLibraryWithSource:`).
- **Acceptance Gate:**
  - `msl_shader_translator_test` passes (including Metal compiler validation on emitted MSL).
  - Zero translation/compilation errors across *Cosmic Destruction* shader recipes and `native-metal-*-test` fixtures.
  - Pixel-equivalent framebuffer captures against MSC baseline on *Cosmic Destruction* title screen and steady gameplay (`capture_frame_path` / PPM diff).

### Stage 1 — Full Direct Binding Optimization & Warmup Integration
- **Scope:**
  - Optimize the direct MSL path in `ExecuteDraw` and `ExecuteStencilDraw`: inline `setVertexBytes`/`setFragmentBytes` (zero constant-ring slices on the direct path), native `MTLTextureType2D` views (dropping forced `MTLTextureType2DArray` wrapper views when `direct_msl_shaders=true`), and zero explicit `useResource:` texture residency loops.
  - Wire separate `pso_cache_msl.metallib` (`MTLBinaryArchive`) and `shader_recipes.bin` warmup (`ReplayShaderPair`, `PretranslatePixelShader`) for the MSL backend.
- **Acceptance Gate:**
  - `tools/metal-ab` run comparing Stage 1 (`direct_msl_shaders=true`) vs baseline (`direct_msl_shaders=false`) demonstrates measurable drops in `CPU draw`, `ConstantsRootPacking`, `DescriptorRootAssembly`, `ResourceResidencyBind`, and `MetalStateDrawEncoding`, with `heavy_mean` / `gpu_env` <= baseline and clean `gameplay-later.png` visual check.

### Stage 2 — `[[stage_in]]` Vertex Fast Path & Selective `half` ALU
- **Scope:**
  - Add `[[stage_in]]` `MTLVertexDescriptor` generation for eligible vertex streams (native-endian or `k8in32` `uchar4`), keying vertex layout into `PipelineKey` and preserving raw pulling as automatic fallback for `k_10_11_11`/`k_11_11_10`/`vfetch_mini`/mixed-width/unsupported strides.
  - Enable safe `half4` lowering for bounded color-export / saturate / PWL-gamma fragment paths.
- **Acceptance Gate:**
  - `tools/metal-ab` shows neutral or improved `gpu_env` / `union/f` / `heavy_mean` on *Cosmic Destruction* and *Vilgax Attacks* with zero visual regressions in captured frames and `.gputrace` inspection.

### Stage 3 — Full Xenos Parity & Converter Dylib Retirement
- **Scope:**
  - Implement `tfetch1D`/`3D`/`Cube`, full `TextureSign` / `exp_adjust`, `getGradients` / `getWeights` / `setTexLOD`, and (if needed for target titles) `memexport`.
  - Verify 0% MSC fallback across full playthroughs of *Cosmic Destruction* and *Vilgax Attacks*.
  - Remove `libdxilconv.dylib`, `libmetalirconverter.dylib`, `dxbc*.cpp` `target_sources` entries, `dxbc*.h` includes from `native_metal_shader.h`, and `out/research/macXenos` shader-converter wiring from `cmake/metal-live.cmake`, `tools/package-papaya`, and `tools/package-app`.
- **Acceptance Gate:**
  - Full playthrough verification on *Cosmic Destruction* and *Vilgax Attacks*, clean `Papaya.app` bundle build without converter dylibs, and passing `tools/metal-ab` + test suite.

---

## 5. Verification Plan & Non-Goals

### 5.1 Verification Harness
- **A/B Performance & Visual Gate (`tools/metal-ab`):**
  - Run `./tools/run-game run metal-native-1440p-standalone` (with `direct_msl_shaders=false` vs `true`) and compare via `./tools/metal-ab latest prev`:
    - `heavy_mean`, `heavy_med / FPS`, `gpu_env / union/f`, `draw_cpu`, `enc@5200`, and `vis` (`gameplay-later.png` / `gameplay-final.png`).
- **Automated Tests & Captures:**
  - Run existing Native Metal backend/shader tests (`native_metal_draw_test`, `native_metal_texture_replay_test`, `native_metal_scene_coverage_test`, `product_settings_test`, etc.) plus dedicated `msl_shader_translator_test` unit tests (covering `vfetch` `k8in32`/`vfetch_mini`, CF `switch(pc)`, deferred `discard_fragment()`, `PsParamGen`, `lod_bias`, and PWL gamma).
  - Inspect `.gputrace` shader ISA/occupancy in Xcode Metal Debugger on Stage 1 and Stage 2 milestones to verify elimination of indirect descriptor loads and expected `fp16` register pressure improvements.

### 5.2 Explicit Non-Goals
- **No guest logic rewrites or fake rendering:** Per project boundaries (`AGENTS.md`), `MSLShaderTranslator` must faithfully translate guest Xenos microcode without game-specific shader hacks, stubbed draws, or skipped stages.
- **No `memexport` in initial bring-up (Stages 0–2):** `memexport` stays explicitly rejected until Stage 3, matching current `native_metal_shader.cpp:275` behavior.
- **No AIR bitcode emission:** Target MSL source + `[MTLDevice newLibraryWithSource:]` + `MTLBinaryArchive` exclusively.
