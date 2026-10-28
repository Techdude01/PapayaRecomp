# Diagnostic SPIR-V validation (2026-10-22)

Scope: first-pass offline declaration validation. No GPU execution, game run,
shader writes, or recording feature was exercised in that pass.

## Isolated build setup and declaration validation

The existing `/tmp/rexglue-faceprobe-20261022` tree was inspected before use;
it was retained, not deleted or recreated. Its CMake cache used Ninja, tests and
Vulkan were enabled, Tracy/perf counters disabled, and local dependency caches
were available. The current modified/untracked SDK sources were mirrored into
its `src` tree; build products were isolated under that tree. CPM reused the
existing shared read-only package cache at `/Users/<user>/.cache/CPM`.

Configure command:

```sh
cmake -S /tmp/rexglue-faceprobe-20261022/src \
  -B /tmp/rexglue-faceprobe-20261022/build -G Ninja \
  -DREXGLUE_BUILD_TESTS=ON -DREXGLUE_USE_VULKAN=ON \
  -DREXGLUE_ENABLE_TRACY=OFF -DREXGLUE_ENABLE_PERF_COUNTERS=OFF
```

Original focused build/test commands:

```sh
cmake --build /tmp/rexglue-faceprobe-20261022/build \
  --target rexgpu-xenos spirv_modification_tests spirv_declaration_harness --parallel 8
/tmp/rexglue-faceprobe-20261022/src/out/mac-arm64/spirv_modification_tests
```

The dedicated harness compiles existing translator sources because the
production shared library intentionally hides translator APIs. It accepts the
same raw host-endian ucode format emitted by `Shader::DumpUcode` and explicitly
uses little endian for this macOS artifact. Harness-only definitions supply
the uninitialized `dump_shaders` cvar and D3D sample-position constants; no
production hooks/exports were added. Input
`out/face-lod0-ab-20261021/shaders/shader_79A3448304FA0D22.ucode.bin.frag` is
192 bytes, consistent with its adjacent disassembly and `Shader::DumpUcode`
writing native bytes directly.

For declaration-only validation, before the write implementation was added,
the harness sequence was normal, diagnostic revision 3, normal-again. It used
`spirv-val --target-env vulkan1.2 --scalar-block-layout` for each module and
`cmp` on the normal pair. All passed; normal modules were byte-identical. That
revision's ABI had descriptor set 0/binding 2, records beginning at byte 16,
stride 60, and record offsets `0,4,8,12,16,20,24,28,32,40,56`. Reset bugs in
the prior probe state had been corrected. The revision-3 declaration was a
validated intermediate; the paired-write ABI below supersedes it.

The first harness attempt linked to hidden translator APIs and failed; the
final harness compiles translator sources directly. A malformed harness stub
for `dump_shaders` also failed once and was corrected to return the expected
static empty `std::string`. The system-constant uniform layout requires the
repository's scalar-block-layout Vulkan feature, so validation without that
flag fails for the pre-existing ABI; it is not used as the diagnostic-buffer
validation result. The broad `unit_tests` target is intentionally outside the
focused checks (an earlier attempt hit unrelated Catch2 `__int128` formatting
errors).

## Paired tf14 diagnostic writes (ABI revision 4)

Scope: offline translation/validation of bounded paired GPU record writes for
pixel shader ucode hash `0x79A3448304FA0D22`. No GPU execution or game run was
performed. The shader path observes the actual sampled result and coordinates
at translation-time after the normal 3D/stacked-vs-2D result selection; it adds
no fetch or guest-visible shader result change. Only fetch slot 14 is recorded.

The storage ABI is revision 4. `VulkanDiagnosticStorageBuffer::Header` is
24 bytes: `count`, `overflow`, `capacity`, `valid`, `recording_enabled`, and
`abi_version`, all `uint32_t` at offsets 0, 4, 8, 12, 16, and 20. The record
runtime array begins at offset 24 and retains the 60-byte stride and member
offsets documented above. `Clear()` sets capacity, ABI version 4, and disables
recording. `ReadCompleted()` rejects a missing valid marker, capacity mismatch,
or ABI-version mismatch, clamps an anomalous count before copying, and reports
overflow. `SetRecordingEnabled()` is host-controlled and must only be called
between completed submissions; actual frame activation is deferred to the next
host-selection/readback slice.

With recording enabled, shader code atomically reserves a count slot, checks
the reservation against the host capacity before any record access, writes the
payload (hash low/high, fetch slot 14, pixel stage marker 2, integer fragment
coordinates, UV float bits, the selected sampled RGBA float bits, unknown frame
and draw ids as `UINT32_MAX`), and writes the per-record validity word last.
Out-of-capacity reservations atomically set overflow. Counter wrap can cause a
bounded slot to be reused after 2^32 reservations, but cannot form an out-of-
range record pointer because every record access remains dominated by the
capacity comparison; overflow remains set. Reset only with no GPU work in
flight. Host consumption remains legal only after GPU completion/invalidation;
this work does not implement the next slice's frame selection or readback.

Diagnostic shader-cache revision is 4; normal remains 0. The disabled module
has no diagnostic storage declaration or write path and is byte-identical
before and after diagnostic translation in the normal/diagnostic/normal
harness sequence.

Changed source locations are:
- `include/rex/graphics/vulkan/diagnostic_storage_buffer.h`: ABI revision 4,
  default-off gate, reset/version validation and host control.
- `include/rex/graphics/pipeline/shader/spirv_translator.h` and
  `src/graphics/pipeline/shader/spirv_translator.cpp`: shared record layout,
  set-0/binding-2 declaration with 24-byte header, and conditional FragCoord
  input for this shader only.
- `src/graphics/pipeline/shader/spirv_translator_fetch.cpp`: paired tf14 sample
  writes, atomic bounded reservation, overflow and validity handling.
- `src/graphics/vulkan/pipeline_cache.cpp`: diagnostic-only cache revision 4.
- `tests/unit/graphics/vulkan/spirv_modification_test.cpp`: verify revision 4
  remains distinguishable in the packed shader modification/cache key.

Validation used the isolated `/tmp/rexglue-faceprobe-20261022` SDK build and
existing ucode artifact `out/face-lod0-ab-20261021/shaders/shader_79A3448304FA0D22.ucode.bin.frag` (192 bytes, little-endian host-native bytes, as
verified above). Commands:

```sh
cmake --build /tmp/rexglue-faceprobe-20261022/build \
  --target rexgpu-xenos spirv_modification_tests spirv_declaration_harness --parallel 8
/tmp/rexglue-faceprobe-20261022/src/out/mac-arm64/spirv_modification_tests
/tmp/rexglue-faceprobe-20261022/src/out/mac-arm64/spirv_declaration_harness \
  "$PWD/out/face-lod0-ab-20261021/shaders/shader_79A3448304FA0D22.ucode.bin.frag" \
  /tmp/rexglue-faceprobe-20261022/build/normal.spv \
  /tmp/rexglue-faceprobe-20261022/build/diagnostic.spv \
  /tmp/rexglue-faceprobe-20261022/build/normal-again.spv
for variant in normal diagnostic normal-again; do
  spirv-val --target-env vulkan1.2 --scalar-block-layout \
    "/tmp/rexglue-faceprobe-20261022/build/$variant.spv"
done
cmp /tmp/rexglue-faceprobe-20261022/build/normal.spv \
    /tmp/rexglue-faceprobe-20261022/build/normal-again.spv
spirv-dis /tmp/rexglue-faceprobe-20261022/build/diagnostic.spv \
  -o /tmp/rexglue-faceprobe-20261022/build/diagnostic.spvasm
```

Results: isolated `rexgpu-xenos`, focused harness, and modification test built;
modification test passed (4 assertions / 1 case); all three SPIR-V variants
passed Vulkan 1.2 validation with scalar block layout; normal modules were byte
identical. Diagnostic disassembly shows header offsets 0..20, records at 24,
`OpAtomicIAdd`, a capacity `OpULessThan` branch enclosing all record pointer
accesses/stores, and `OpAtomicExchange` for overflow. No GPU/game run, device
execution, host frame activation, or record readback was performed. Reset the
buffer only after outstanding work completes, keep recording disabled until a
selected capture frame, and do not interpret captures without ABI version 4.

No shared SDK build output was overwritten; only the isolated build tree was
used. No commit was made, and pre-existing staged/root/submodule state was
preserved.
