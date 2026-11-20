# Phase 2C: offline Metal Shader Converter spike

Step 2 now executes a separate authentic untextured draw through both backends:
[single-draw replay results](msc-single-draw-replay-20261113.md). Pixels, coverage
and floating-point outputs match exactly for that fixture. The textured fixture
described below remains conversion-only.

The captured Ben 10 pixel shader `6E6F06115807B602` compiles through
DXBC → DXIL → Apple MSC → metallib. The resulting library loads on an
Apple M3 Pro and exports fragment function `xe_1_651c16a3111542f1`.
Repeated DXIL and metallib conversions are byte-identical.

**Step 1 result: conversion feasibility established; tighter native Metal assembly and
numerical equivalence for this textured shader remain unverified.** Cross-format file sizes do not measure
native instruction count, register pressure, occupancy, or GPU time. No game was
launched during Step 1 and no shipping rendering path or default was changed.

## Fixture and provenance

The local source is
`out/cosmic-compat-probe/build/shaderdump/shader_6E6F06115807B602.ucode.bin.frag`.
It contains 96 bytes of host-endian shader words. The tool reconstructs the
guest-endian words for NativeX's XXH3 shader identity and requires the expected
hash before compiling. The source dump is read-only; the working copy and all
derived shader artifacts remain under ignored `out/msc-spike/`.

The DXBC frontend is **ReXGlue's existing DxbcShaderTranslator**, compiled only
into the offline target. This does not use macXenos's newer microcode-to-DXBC
frontend. The back half uses the unchanged macXenos `DxbcToDxilConverter` and
`MetalShaderConverter` implementations, including their root-signature layout,
fresh DXIL converter per call, compatibility flags and entry-point naming.
The standalone build reuses the pinned upstream MSC/dxilconv CMake recipe.

Pins:

| Component | Revision |
| --- | --- |
| macXenos | `ba46014b86c4184d55a3d7da626ba855e4f4c80d` |
| DXC / dxilconv | `664855f893862e9b01ec25891ce1eed3eca1cde5` |
| Apple MSC package | `2bbd3665b0143c1f18043ddd9a20de77ba65e834` |
| ReXGlue base revision | `a716bdca44ef8210d930bc8f091fef2229ef9f00` |

The SDK working tree contains pre-existing local changes. The local
`provenance.json` records actual shader source and loaded compiler library SHA-256
hashes; a Git revision alone is not the complete build identity. Upstream
BSD notices remain in the sources. Apple's package retains its own license;
this experiment does not authorize redistribution of its library or game shaders.

## Measured artifacts

| Artifact | Bytes | SHA-256 |
| --- | ---: | --- |
| DXBC | 10,360 | `3d05e14fde610b07b45f0f38878dbdc24ab810fc8310f1c00c2c3b9987b799a9` |
| DXIL container | 7,372 | `8d87247e0e77cfbf1a8ee046b5aae7d3f7c03871401de32d04ad063c077cd5c3` |
| MSC metallib | 12,164 | `eb9d7f91c137487f177f193699d1cdeb4e31137206d4c91cfbfc28a82af55bd9` |
| Current NativeX-prepared SPIR-V | 15,536 | `339e6e063fc8f111ac357b2ba903a5ed71b58af1ad8362e2b47801f27262e11d` |

The SPIR-V uses NativeX's Vulkan 1.2 features, 1× scaling and captured
modification `0x800000000007`. It validates with scalar block layout enabled.
The older captured binary at
`out/nativex-current-profile-20261105/baseline/ps_6e6f06115807b602_800000000007.spv`
is preserved separately in the comparison: it differs from today's regenerated
shader. This is not a matched historical compiler-performance comparison.

DXBC uses bindless resources, host render targets rather than ROV, the SDK's
default pixel modification and default false fuzzy-alpha epsilon. The DXIL
option is `-skip-container-parts`. MSC uses the upstream bindless root signature,
ForceTextureArray, BoundsCheck and VertexPositionInfToNan flags; position
invariance is disabled. Backend modification numbers and resource ABIs are
different and must not be treated as interchangeable.

## Intermediate inspection

`shader.dxil.ll` is disassembled with the exact LLVM libraries used by dxilconv.
`shader.spvasm` is the current NativeX-prepared SPIR-V disassembly.

For the guest arithmetic below, `M(a,b)` denotes the guest multiply operation,
including zero-multiply handling. These are symbolic intermediate values read
from the generated IR, **not measured numerical outputs**.

| Guest operation | DXIL SSA evidence | SPIR-V SSA evidence |
| --- | --- | --- |
| `r0.xyz = M(sample.xyz, r1.xyz) - c41.xyz` | `%194`–`%228`: scalar multiplies, zero guards, adds | `%395`–`%403`: vector multiply, zero guard, add |
| `r2.y = M(sample.a, c102.w)` | `%232`–`%241`: multiply and zero guard | `%413`–`%418` |
| scalar / `r0.w = M(c41.w, old_r2.x)` | `%245`–`%256` | `%425`–`%430` |
| `oC0.a = M(r2.y, r1.w)` | `%257`–`%264` | `%443`–`%448` |
| `oC0.rgb = M(r0.w, r0.xyz) + c41.xyz` | `%265`–`%294` | `%459`–`%466` |

Both representations retain two static gradient-sampling call sites for texture
handling; that is not a count of executed texture fetches. The SPIR-V includes
31 `OpFMul` and 17 `OpFAdd` instructions, with vector operations counted once.
DXIL uses scalar operations and `dx.op` intrinsics. Comparing these counts
directly would conflate vectorization, legalization, backend boilerplate and
compiler optimization. The arithmetic mapping does not prove MSC preserved
the values after conversion.

## Checks and remaining blocker

- Conversion succeeds twice with byte-identical DXIL and metallib output.
- Generated SPIR-V passes `spirv-val --target-env vulkan1.2 --scalar-block-layout`.
- Metal accepts the metallib on the M3 Pro and reports a fragment function.
- The extractor checks shader identity and rejects a different shader fixture.
- A second independent extraction/conversion produces identical microcode,
  disassembly, DXBC, raw/prepared SPIR-V, DXIL and metallib artifacts.
- All sources, compiler libraries, artifact sizes, hashes and effective options
  are recorded under `out/msc-spike/fixture-verified/`.

Xcode's `metal` command reports a missing Metal Toolchain, and `metal-objdump`
is unavailable. This run has no matched KosmicKrisp native assembly, device ISA,
register-pressure report or timing comparison. Loading a library is not the same
as compiling and executing a render pipeline.

Numerical comparison requires specified transformed inputs, constant buffers,
texture/sampler state and matching shader specialization on both APIs. The shader
dump alone does not contain these draw inputs. A subsequent offline draw test
must capture those values, map the two resource ABIs, and compare intermediate
outputs, coverage and destination writes before making correctness or speed
claims. No visual or performance acceptance is implied by this spike.

## Reproduce

See [the offline tool instructions](../tools/msc-spike/README.md).
The machine-readable report and provenance are local ignored artifacts:
`out/msc-spike/fixture-verified/report.json` and `provenance.json`.
