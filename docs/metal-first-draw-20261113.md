# Native Metal first authentic live draw — narrow pass

Milestone 3 is **incomplete**: one live draw and one following resolve execute;
no Present or complete Metal frame exists yet.

Final evidence: `out/runs/20261113T185914Z-metal-guest-startup-f66590/`
(`draw-comparison.json`, `draw-6/`, `draw-validation/`, source identity/deltas,
exact launch command). Default-Vulkan regression:
`out/runs/20261113T185733Z-vulkan-default-regression-cc7f7e/`.

## The draw (sequence 6)

Inspected from live register records, not fixtures:

- VS `0xDD9E5F946265C0F0`: `vfetch` of position (float3), UV (float2), color
  (8_8_8_8) from fetch slot 95 (inline `DrawVerticesUP`, 96 bytes, stride 24).
- PS `0x7ABDFEFBCADB4BF9`: `tfetch2D tf0` × interpolated color → `oC0`.
- Auto-index 4-vertex triangle strip; viewport/scissor 1280×720; RGBA8 1×
  target (`0x0F018000` surface); no depth/stencil, alpha test or MRT; blend
  `0x10001` (ONE/ZERO, disabled); color mask 0xF; cull back, face CW.
- Fetch 0: tiled RGBA8 1280×720 at `0x0EC80000` (the startup resolve), endian 0
  in the fetch, swizzle `0x60A` (BGRA), repeat clamp, point filter, base-map mip.

## Implementation

- `src/native_metal_shader.{h,cpp}`: current guest microcode → ReXGlue
  `DxbcShaderTranslator` (bindless, no ROV) → milestone-1 dxilconv → MSC.
  Modifications follow SDK `PipelineCache::GetCurrent*ShaderModification`
  (interpolator mask from VS∩PS, centroid pattern, early-Z hint rule). Rejects
  param-gen, user clip planes, point size/vertex kill, memexport, identity
  mismatch. No diagnostic instrumentation (milestone-1's vertex shadow UAV) is in
  the production path. DXBC/DXIL/metallib/disassembly retained per draw.
- `src/native_metal_draw.{h,mm}`: binds current state with MSC's 25-slot root
  ABI copied from pinned macXenos `metal_binding_layout.h`; float constants packed
  per SDK; system constants per SDK `UpdateSystemConstantValues` for this draw
  class; viewport from `GetHostViewportInfo`. Shared memory is a synchronous
  512 MB guest-physical snapshot with captured inline vertex copies applied
  (the same guest bytes NativeX copies into its command). Texture: the executor's
  retained resolve output for the fetch address/size/endian, swizzled per SDK
  `GuestToHostSwizzle`; the unreachable signed view binds a typed null texture as
  SDK `kNullTexture2DArray`. Sampler from fetch + binding overrides; lod bias via
  `IRDescriptorTableSetSampler`.
- `src/native_metal_guest.mm`: applies each command's register record, retains
  resolved textures, and generalizes color resolves to the SDK contract seen next
  (non-MSAA source, endian 0 or 2, sample select or average, optional clears).
  A never-written draw target is filled with magenta as a diagnostic sentinel so
  zero-coverage is detectable; it is not guest output.
- `tools/package-app` bundles the two already-built pinned converter dylibs
  only when the executable links them.

### Winding — compiler vs binding vs rendering

First live attempts: compiled and executed with **zero destination effect**
(rendering difference, not a compiler or binding error). In-run coverage probes
(diagnostic only) using the actual guest VS: cull-none 921,600 pixels;
SDK D3D winding + cull-back 0; reversed winding 921,600. Metal's y-up NDC to
y-down framebuffer reverses orientation just as Vulkan's negative viewport does
(NativeX `docs/pink-first-draw-culling-fix-20261111.md`). Front face is now
`face ? CCW : CW`. Test proves the opposite guest face is culled.

## Execution-proven results

- Live draw: GPU completed; 921,600 of 921,600 destination pixels changed from
  sentinel `ff00ffff` to `00000000`.
- RGB byte-identical to NativeX Vulkan's `after_draw_1` frame-0 capture
  (`out/runs/20261111T190739Z-startup-pink-first-draw-f6eaf5/`). Vulkan PPM is
  RGB-only; alpha is unverified against Vulkan.
- Next command (resolve of the drawn 1× target to `0x0F018000`, endian 0, no
  swap) completes; RGB identical to Vulkan `resolve_destination_0F018000`.
- Runtime inputs are uniformly black, so they cannot prove sampling/swizzle.
  `native_metal_draw_test` reruns the authentic VS/PS/registers/inline vertices
  against a distinct-texel resolved texture: 921,600/921,600 pixels exactly equal
  the BGRA-swizzled texels (point sampling, color multiply by 1.0). It also
  verifies opposite-face culling and explicit failure for depth state, missing
  resolve, endian mismatch and shader identity mismatch.

## Next blocker

Sequence 8: `Command::Type::kPresent` (type 7), front buffer `0x0F017000`
fetch (dword 3 `0xC14`, swizzle `0x60A`), k_8_8_8_8 endian 0 — present/compose to the lifecycle
backend's CAMetalLayer is not implemented. Note the Present fetch base
(`0x0F017000`) differs by one page from the resolve packet base
(`0x0F018000`), the same header/packet offset seen for depth; binding policy for
that must be established, not guessed.

## Validation

Root CMake build; `native_metal_draw_test`, `native_metal_guest_test`,
`native_metal_color_test`, `native_metal_backend_test` pass; 73 Python tests pass.
Managed nonbenchmark Vulkan regression: 60 contiguous rows, 286–287 draws/frame,
zero failed/mismatched, valid capture.

## Unverified assumptions

- Only this draw class: non-indexed auto-index strip, single RGBA8 1× target, no
  depth/stencil, blend disabled, fetch-0 2D RGBA8 resolved texture. Everything
  else fails explicitly.
- Guest-memory snapshot per draw is correct only because execution is
  synchronous; it is a correctness device, not a performance design.
- Signed views, gamma, exp_adjust, anisotropy, mip chains, guest (non-resolved)
  textures, index buffers and MSAA draws are unimplemented.
- System constants omit point/ROV/clip-plane fields (rejected by guards).
- Alpha output matches only Metal-internal expectations; fine fidelity needs
  human visual acceptance on a complete frame.
