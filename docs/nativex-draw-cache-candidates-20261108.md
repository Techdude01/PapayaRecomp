# Draw cache candidates — 2026-11-08

Historical candidate handoff. The saved A/B did not establish a useful gain; both switches remain
off. Current runtime profiles and capture locations are centralized in [RUNNING.md](RUNNING.md).

Implementation ready for the runner. Both switches default **false** and are sampled at renderer
initialization. No game runtime or benchmark was launched during implementation. No FPS gain or
visual acceptance is claimed.

## Candidate S: sparse specialization memo

`--native_x_renderer_sparse_specialization_cache=true`

`ShaderCache::TextureSpecialized` previously copied a 348-word array, checked all 348 usage flags,
and searched an ordered map with the full normalized array on every draw. This candidate adds a
memo indexed only by the exact words `SpecializeDrawConstants` says it replaces. Key scratch space
is reused; hits avoid the full normalization and large ordered-map keys. Hash collisions still
compare exact words. Each original shader and specialization mask owns a separate memo.

The existing shader ownership, generation, unsupported-shader fallback, failed-creation fallback
and 1024 successful-variant limit remain in place. Misses run the original path and remember its
result. This does not change generated shader instructions or the draw list. The draw's input
array is still constructed; this candidate targets the subsequent lookup work only.

Sources: `external/nativex/NativeXRenderer/src/shaders.{h,cpp}`, `src/used_value_cache.h`.

## Candidate M: sampler input key

`--native_x_renderer_compact_sampler_cache=true`

The existing sampler front cache keys all six fetch words plus the shader binding, LOD bias and
anisotropic override. Texture relocation and swizzle changes therefore miss even when sampling
parameters are unchanged. This candidate keeps clamp/filter/mip/border/dimension inputs and the
dimensions/page-presence inputs required by the SDK's mip-bound calculation. It removes texture
identity and fetch-slot identity, then hashes the whole key into the existing 128-entry table.
Full equality is still required on a hit. LOD bias, anisotropic override, shader filter overrides
and packed-depth point filtering remain in the key; packed-depth status is recomputed as before.

The sampler descriptor creation path is untouched. In particular, this candidate does not try to
repair the existing descriptor-cache LOD-bias quantization; both arms use the same implementation.

Sources: `external/nativex/NativeXRenderer/src/textures.{h,cpp}`, `src/sampler_fetch_key.h`;
SDK reference: `external/rexglue-sdk/src/graphics/pipeline/texture/util.cpp`
(`GetSubresourcesFromFetchConstant`, `GetClampModesForDimension`).

## Validation completed

- `tools/verify-game game`: supported retail profile, all required folders present.
- `cmake --build out/build/mac-arm64-release --target native_draw_cache_test cosmic_destruct -j 6`: passed.
- `out/build/mac-arm64-release/native_draw_cache_test`: passed; 7,104 sampler bit mutations safely
  reused and 4,864 invalidated, across 1D/2D/3D/cube and base/mip page-presence cases. Sparse-cache
  tests cover exact used-word changes, unused-word reuse, interleaved variants, independent
  shader/mask caches and analysis reset.
- `cmake --build out/build/mac-arm64-release --target native_x_texture_specialization_test -j 6`: passed.
- `out/build/mac-arm64-release/native_x_renderer/native_x_texture_specialization_test
  out/draw-cache-candidates-20261108/specialized out/nxr-diag/ps_*.spv`: passed on 20 translated
  shaders exercising specialization. For texture/alpha/fetch/float masks, sparse lookup returns
  the exact expected specialized bytecode and invalidates on each used word's bit change.
- Root and NativeX `git diff --check`: passed.

These host tests are not proof of in-game progression, visual quality or speed. Runtime validation
is assigned to the runner below. The previous view-cache edits were already present and are held
constant in both arms; this work neither ships nor validates those earlier edits.

## Runner handoff

Use the **same freshly built executable** for both arms. Do not compare against run 093's old
executable: CMake regenerated dependencies during this build. First compare the two candidates as
one bundle to minimize runs; keep the independent switches for isolation if results warrant it.

| Arm | Extra arguments |
| --- | --- |
| A | `--native_x_renderer_sparse_specialization_cache=false --native_x_renderer_compact_sampler_cache=false` |
| B | `--native_x_renderer_sparse_specialization_cache=true --native_x_renderer_compact_sampler_cache=true` |

1. On AC power, use the established replay, save state, resolution, SMAA and rendering options.
   Match actual output dimensions in A and B; the previous windowed baseline was 2560×1378,
   so it must not be reported as a 2560×1440 output result. This first test targets the current
   1× heavy-scene baseline, not the separate FSR 3.1 performance target.
2. Run one clean matched A/B with cooldown, attribution off, KosmicKrisp, **verified 120 Hz**.
   Check guest refresh, actual present mode and observed pacing. If 120 selects the known 60 Hz
   behavior, report the setup failure; do not call a capped run an optimization result. A run at
   180 Hz may be diagnostic only under current project policy.
3. Keep hidden runs bounded with a finite timeout or stop after the capture window. Preserve each
   arm's interval CSV and current-run log in separate directories before another launch. The
   established baseline command uses `BASELINE=1 BASELINE_INTERVAL_FRAMES=600
   BASELINE_INTERVAL_LEAD=0 REPLAY_INPUT=1 FULLSCREEN=false`; use `REFRESH=120` only after verifying
   it produces the intended mode. Add the arm's switches through `EXTRA_ARGS`.
4. Confirm startup lines `[NXR_CANDIDATE] sparse_specialization_cache=...` and
   `[NXR_CANDIDATE] compact_sampler_cache=...` match the arm. Warm shader/pipeline caches before
   measuring. Capture the same heavy section, not the idle tail; report draw-count distribution,
   sample count, mean/median/p95/p99 intervals, failures, compiling/skipped draws and exact command.
5. Check gross visual health and retain a capture from each arm for the user's fine visual verdict.
   Accept only at least **1 ms** on a matched workload; flag **0.5–1 ms** for user review.
   Smaller gains or mismatched workloads do not justify enabling the bundle by default.

Do not change defaults, rewrite candidates, run a driver comparison, or enable attribution during
this A/B. Return the artifact paths and measured result to the implementing agent.

## Reproducibility

Candidate-only changes are recorded in `patches/nativex-draw-cache-candidates-20261108.patch`.
It includes root CMake/test wiring and ignored NativeX source changes. It is a record, not a patch
to apply again to this already-modified working tree. NativeX base revision and patch hash are
recorded in `external/nativex/provenance.json`. Existing dirty edits are retained separately.
