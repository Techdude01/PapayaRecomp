# Offline MSC shader spike

This experiment builds two isolated tools: ReXGlue DXBC / NativeX SPIR-V fixture
extraction and macXenos DXBC → DXIL → Apple MSC conversion. Nothing is linked
into the game. Requires macOS arm64, the existing SDK dependencies, Python,
SPIRV-Tools and the local captured shader named below. No proprietary fixtures
are included in the repository.

Initialize the pinned research checkout's required submodules:

```sh
git -C out/research/macXenos submodule update --init --depth 1 third_party/DirectXShaderCompiler third_party/metal-shader-converter third_party/DirectX-Headers third_party/fmt third_party/xxhash
cmake -S . -B out/build/mac-arm64-release -DCOSMICR_MSC_SPIKE=ON
cmake --build out/build/mac-arm64-release --target msc_fixture -j 4
cmake -S tools/msc-spike -B out/msc-spike/build -DCMAKE_BUILD_TYPE=Release
cmake --build out/msc-spike/build --target msc_convert msc_dxil_dis msc_library_check -j 4
```

The converter's first build compiles the pinned DXC fork with upstream's bounded
two-job recipe. Only offline tools are built. Use a **new** fixture directory:

```sh
out/build/mac-arm64-release/msc_fixture out/cosmic-compat-probe/build/shaderdump/shader_6E6F06115807B602.ucode.bin.frag out/msc-spike/fixture-verified
out/msc-spike/build/msc_convert out/msc-spike/fixture-verified > out/msc-spike/fixture-verified/conversion.log 2>&1
out/msc-spike/build/msc_library_check out/msc-spike/fixture-verified/shader.metallib > out/msc-spike/fixture-verified/metal-library.log 2>&1
python3 tools/msc-spike/inspect.py out/msc-spike/fixture-verified --guest-source out/cosmic-compat-probe/build/shaderdump/shader_6E6F06115807B602.ucode.bin.frag --captured-spirv out/nativex-current-profile-20261105/baseline/ps_6e6f06115807b602_800000000007.spv
```

The Metal check needs GPU-device access; the other tools are CPU-only. The
converter fails if repeated conversions produce different bytes. The inspection
tool validates container bounds, extracts DXIL bitcode, disassembles intermediates
and records source/library hashes. It reports numerical values and GPU assembly
as unverified. It does not compare cross-format sizes as an optimization verdict.

To remove the optional target from the ordinary build configuration afterward:

```sh
cmake -S . -B out/build/mac-arm64-release -DCOSMICR_MSC_SPIKE=OFF
```

Results and limitations: [Phase 2C findings](../../docs/msc-offline-spike-20261113.md).

## Step 2: real single-draw replay

The default-off NativeX capture records an actual untextured draw, packed pixel
constants, target contents and GPU post-VS outputs. It requires the scoped
NativeX/SDK patches listed in the [replay findings](../../docs/msc-single-draw-replay-20261113.md).

```sh
cmake --build out/build/mac-arm64-release --target cosmic_destruct msc_fixture msc_replay_vulkan -j 6
cmake -S tools/msc-spike -B out/msc-spike/build -DCMAKE_BUILD_TYPE=Release
cmake --build out/msc-spike/build --target msc_convert msc_replay_metal -j 4
tools/run-game plan msc-draw-fixture
tools/run-game run msc-draw-fixture
python3 tools/msc-spike/compare.py out/runs/<new-run>/diagnostics
```

The comparison verifies the driver pin, authentic microcode and byte-identical
regenerated SPIR-V before executing either backend. It saves RGBA8 pixels,
RGBA32Float outputs before blending, separate coverage controls, logs and hashes.
It rejects blank draws, differing coverage, differing final pixels and float
errors over `1e-6`. Use `--analyze-only` to recheck retained outputs without GPU
execution. This pixel-stage harness uses common captured post-VS inputs; it does
not compare guest vertex translators or measure speed.
