# Amazon and AmpFibian Metal performance handoff

Updated 2026-12-14 UTC · Apple M3 Pro · standalone Native Metal · 1440p · 180 Hz target (5.56 ms)

**The 99.78 ms stall at B frame 7504 is resolved (`6.89 ms`, `0.00 ms` slot wait, `5.27 ms` GPU in run E).** The earlier 598 ms compilation hitch disappeared on B, and replacing the 512 MiB `shared_guest_memory` no-copy GPU binding with a 16 KiB-aligned `GuestMemoryRangeBuffer` (~1 MiB) eliminated the AGX IOMMU wiring stall two frames later. Separating `s_dxt_cache_epoch` also raised sustained AmpFibian DXT cache hit rate from `88.23%` to `100.00%`, and retiring `guest_writes` by async batch ID cut AmpFibian `self draw` from `1.147 -> 1.054 ms` (`draw_incl 3.822 ms`). Heavy Amazon matched B within thermal drift (`iv 7.073 -> 7.098 ms`, `p95_dur 8.29 -> 8.02 ms`).

## Workspace and constraints

- Branch `perf/metal-drawable-fence-retirement`, HEAD `67790ad`. That commit fixes the separate undefined-target sentinel hitch. **The current CPU, texture and warmup changes are uncommitted.** Run `git status --short` as well as `git diff`. New headers and tests are untracked. Preserve them.
- A and B shared the earlier CPU work. Checking out HEAD would lose that work and would not reconstruct A. The exact A source snapshot was not committed. Use the saved run metadata to identify the binaries.
- Read [AGENTS.md](../AGENTS.md) and [benchmarking guidance](BENCHMARKING.md). Preserve guest behavior, draw order, resource lifetimes and visual correctness. Keep recordings, assets and generated evidence in ignored paths.
- The user prefers offline investigation first and minimal game launches. The last request used one new B against the existing A. No new capture is needed to inspect the evidence below.

## What changed

| Area | State and code |
|---|---|
| Shared by A and B | ARM64 vertex equality, shared stencil/color uploads, 4 KiB dirty tracking, cached constant ranges and active vertex slots. See `src/native_metal_vertex_compare.h`, `src/native_metal_vertex_watch.h`, `src/native_metal_draw_layout.h`, `src/native_metal_shader.cpp` and `src/native_metal_draw.mm`. Keep byte checks unless the write provider guarantees coverage. Raw physical writes may bypass notifications. |
| Shared guest upload experiment | `src/shader_direct_upload.h` and `src/native_x_renderer_ben10.cpp` handle eligible aligned single-stage vectors and matrices. Scalar and dual-stage cases fall back. `native_metal.direct_shader_upload` defaults off and was explicitly enabled in both runs. The broader packer was previously rejected in [the submission spec](PAPAYA-NATIVE-SUBMISSION-SPEC.md). |
| B only, first use | `WarmupColorResolvePipelines` in `src/native_metal_color_ops.mm` shares device-checked render, scatter, detile and seed pipelines with runtime. `src/native_metal_warmup_impl.h` calls it on the existing warmup thread. Detile already had warmup in A. Errors log and allow on-demand retry. |
| B only, sustained load | `SubmissionBatch::FindDxtSlot` in `src/native_metal_submission.h` and `load_texture_fetch` in `src/native_metal_draw.mm` use a 512-slot per-executor DXT cache, hash all six descriptor words and probe up to eight slots. Preserve epoch, session, device, raw descriptor and view checks. |
| B only, diagnostics | `src/native_metal_timing.h` replaces linear identity counting with a bounded hash table. `src/native_metal_oracle.mm` exports DXT lookups, hits and hits beyond the home slot. The sampler audit now reports anisotropy on cache hits. Profiling overhead changed, so measured gains cannot all be attributed to the production cache. |
| C + D + E (latest) | `GuestMemoryRangeBuffer` (8-entry cache of 16 KiB-aligned `newBufferWithBytesNoCopy` range buffers in `src/native_metal_submission.h`, wired into `ResolveColor` in `src/native_metal_guest.mm` and `DetilePendingPartialResolve` in `src/native_metal_draw.mm`) + `MTLBarrierScopeBuffers` before `DetileGuestColor` dispatch in `src/native_metal_color_ops.mm`. Separate `s_dxt_cache_epoch` (`is_dxt` flag on `CachedGuestTex`), `1024`-slot `dxt_slots`, passing already-unpacked `x::TextureFetch` into `create_sampler`, and enlarging `s_sampler_fast` (`64 -> 256`) in `src/native_metal_submission.h` and `src/native_metal_draw.mm`. `GuestWriteRange { start, end, batch }` retired on async batch completion in `SubmissionBatch::RetirePendingSlot`, plus `std::optional<nlohmann::json>` debug-only gating and bitmask-tracked texture/sampler arrays in `src/native_metal_draw.mm`. |

## Evidence and results

Local artifacts live under `out/runs/`. The recording ended with controls released at 62.751476 seconds. Both timed runs used the same trace, launch options and runtime libraries. Window capture was off. Character labels are inferred from the player's description and controller timing.

| Role | Run directory | Executable SHA-256 prefix |
|---|---|---|
| Recording | `20261214T020621Z-record-amazon-88013f` | `b0abedc71287` |
| A, prior timed run | `20261214T020824Z-metal-native-1440p-standalone-8e5a5a` | `b0abedc71287` |
| B, fixed build | `20261214T023130Z-metal-native-1440p-standalone-4a7827` | `1ded1b969b2d` |
| C, range buffer & detile barrier | `20261214T041033Z-metal-native-1440p-standalone-11a8b9` | — |
| D, DXT epoch & sampler fast path | `20261214T041955Z-metal-native-1440p-standalone-f15b82` | — |
| E, latest build (`guest_writes` batch retire + JSON gating) | `20261214T043030Z-metal-native-1440p-standalone-d9149f` | — |

| Seconds from first poll | Section | A FPS | B FPS | Change | A → B p95 ms |
|---|---|---:|---:|---:|---:|
| 37–38 | Early dip | 156.18 | 160.92 | +3.0% | 7.06 → 6.63 |
| 40–43 | Recovery | 179.01 | 178.35 | −0.4% | 5.91 → 5.59 |
| 44–49 | Heavy Amazon | 142.96 | 138.00 | −3.5% | 7.55 → 8.25 |
| 50–59.6 | Likely AmpFibian | 120.88 | 125.02 | +3.4% | 9.62 → 8.57 |
| 60–62.75 | Likely Big Chill | 135.38 | 142.86 | +5.5% | 8.67 → 7.44 |

These are guest submit rates including logging overhead. Compute each frame duration as `interval_ms + previous_frame_timing_serialization_ms`, then divide 1000 by the window mean. The comparison aligns timestamps to the replay end marker and the last four presentation log anchors. Compare equivalent workloads across runs because frame numbers drift. GPU time overlaps CPU work. Avoid adding nested timing scopes or counting waits twice.

### Switch at 49.2 seconds

Both runs reached 1,760 draws, 24 resolves and two partial detiles on the switch frame. A recorded incomplete coverage on two 512 × 512 RGBA8 resources at `0x0fb7b000` and `0x0dc20000`. All 1,760 guest shader requests hit cache. The original trace lacks individual helper kernel names.

| Measurement | A | B | E |
|---|---:|---:|---:|
| Equivalent frame | 7585 | 7502 | switch (`detiles=2`) |
| Frame duration | 597.61 ms | 6.41 ms | 5.68 ms |
| Extra compilation scopes above draw count | 2 | 0 | 0 |
| Shader translation/compilation self time | 454.63 ms | 0.07 ms | — |
| Texture verification self time | 135.94 ms | 0.33 ms | — |
| Two frames later | 7587 · 64.63 ms | 7504 · 99.78 ms | +2 · 6.89 ms |
| Slot wait on that later frame | 53.24 ms | 91.57 ms | 0.00 ms |
| GPU envelope on that later frame | 62.81 ms | 102.27 ms | 5.27 ms |
| Post-switch max GPU / run-wide max GPU | 62.81 ms / — | 102.27 ms / — | 6.18 ms / 8.16 ms |

- **Sustained AmpFibian (`>= 1650 draws`, `~1759 draws`, `24 resolves`) in E vs B:** `dxt_cache_hits` rose `88.23% (1588.4/1800.4) -> 100.00% (1800.4/1800.4)`, `probe_hits` fell `17.61% -> 7.00%`, `texture_lookup_verification` fell `0.234 -> 0.181 ms`, `self draw` fell `1.118 -> 1.054 ms` (`1.147 -> 1.054 ms` vs D), and `draw_incl` improved `3.853 -> 3.822 ms` (`3.924 -> 3.822 ms` vs D). Across the four back-to-back runs B → C → D → E, thermal drift pushed `outside_executor_ms` from `3.649 -> 3.891 ms` (`+0.24 ms`), making single-run AmpFibian interval read `8.069 ms` (`123.93 FPS`, `120.35 FPS` incl serialization) vs B `7.818 ms`; a cooldown-matched A/B run is still needed for total FPS sign-off.
- **Heavy Amazon (`~1519 draws`) in E vs B:** `iv 7.098 ms` (`p95_dur 8.02 ms`, `draw_incl 3.374 ms`, `dxt_cache_hits 99.88%`) vs B `iv 7.073 ms` (`p95_dur 8.29 ms`, `draw_incl 3.366 ms`).

**Keep the warmup provisionally.** The first-use spike was absent on B, although previous runs may also have warmed driver caches. A separate stall persisted. The early dip at 37 seconds coincided with more draws and CPU work. It recovered before the heavier scene.

## Next investigations in order

1. **Resolved — Attribute B frame 7504.** `B` frame `7502` (`detiles=2`) was the first frame that bound the `512 MiB` `shared_guest_memory` `newBufferWithBytesNoCopy` buffer on the GPU (via `ScatterResolvedColorToGuestGpu` + `DetileGuestColor`), causing macOS/Apple Silicon AGX to wire 512 MiB into the GPU IOMMU (`62.8–102.3 ms` GPU stall) retired two frames later in `Prepare` (`kMaxAsyncInFlight = 2`). Candidate C's `GuestMemoryRangeBuffer` wraps only the 16 KiB-aligned span (~1 MiB) and eliminated the stall (`102.27 -> 5.27 ms` GPU, `0.00 ms` slot wait, `6.89 ms` total duration, post-switch max GPU `6.18 ms`, run-wide max GPU `8.16 ms`). Keep the two-batch limit and four staging banks intact.
2. **Check the Heavy Amazon regression.** Draw count stayed near 1,521 and index count near 529k. In E, Heavy Amazon `p95_dur` dropped `8.29 -> 8.02 ms` and mean `iv` matched B (`7.098 vs 7.073 ms`) despite back-to-back thermal drift in `outside_executor_ms`. Inspect B frame 6105 (a 23.21 ms recovery outlier with 8.48 ms in resource binding) and compare producer/scheduler costs cleanly in a cooled run.
3. **Isolate remaining sustained AmpFibian CPU cost.** Candidates D and E resolved both the 212/frame DXT miss storm (`s_dxt_cache_epoch` took `dxt_cache_hits` `88.23% -> 100.00%`, `texture_lookup_verification 0.234 -> 0.181 ms`) and post-switch `guest_writes` non-emptiness (`RetirePendingSlot` batch-ID pruning cut `self draw 1.147 -> 1.054 ms`, `draw_incl 3.924 -> 3.822 ms`). Remaining AmpFibian work (`~8.0 ms` total, GPU `4.96 ms`) is purely CPU-bound across `outside_executor_ms` (`3.89 ms`) and `draw_incl` (`3.82 ms`: `self draw 1.05 ms`, `resource_residency_bind 0.79 ms`, `vertex_copy 0.63 ms`, `metal_state_draw_encoding 0.52 ms`, `index_decode 0.21 ms`, `resolve 0.20 ms`, `tex_verify 0.18 ms`). Target `resource_residency_bind` and `outside_executor_ms` next.
4. **Validate before promotion.** Run a cooldown-matched A/B and verify visual parity around both switches, pacing and the heavy windows before committing. All offline checks (`tools/metal-test native_metal_timing_test native_metal_resolve_sampling_test native_metal_guest_test`, `test_metal_timing_counters.py`, `COSMIC_PARITY_ONLY=1 tools/test-shader-packer`) passed on E. The existing diagnostic captures do not prove visual equivalence.

## Reproduce from the repository root

The following checks use saved files and offline tests. The Metal tests need a real device.

```sh
git status --short
shasum -a 256 out/run-inputs/amazon-ampfibian/input.trace
uv run --no-project out/combo-compare.py
tools/metal-test native_metal_timing_test native_metal_resolve_sampling_test native_metal_guest_test
uv run --no-project python -m unittest discover -s tools/tests -p 'test_metal_timing_counters.py'
COSMIC_PARITY_ONLY=1 tools/test-shader-packer out/build/mac-arm64-release
```

Trace SHA-256 is `e42058f28b540fb9c64db1e66f31463519dcb25dfc3446cc408b491bcd0f5aa4`.
The local comparison script reads `out/combo-timing.py` and has the original A/B IDs embedded. Copy it under `out/` and change the IDs and B-specific counter condition for future runs. Its output is `out/amazon-ampfibian-ab.csv`. The earlier `out/amazon-ampfibian.html` and `out/amazon-ampfibian-offline.md` describe A and the offline investigation. These ignored files may be missing on another checkout. Each run's `diagnostics/frame-timing.jsonl`, `process.log`, `profile-args.json` and `build-identity.json` are the underlying evidence.

Offline checks passed on B. The resolve test compiles four libraries during cold warmup and zero on reuse, then verifies all 512 × 512 pixels including 13 untouched rows. The DXT tests cover collisions, wraparound, overflow, device, epoch and session changes. The synthetic cache sweep is local at `out/combo-cache.cpp` and does not measure gameplay FPS.

### Exact B launch for a future timed replay

This launches a new run. Use it only when a new measurement is needed. The earlier Amazon-only input is a different route.

```sh
cmake --build out/build/mac-arm64-release --target cosmic_destruct -j 6
tools/run-game run metal-native-1440p-standalone \
  --trace out/run-inputs/amazon-ampfibian/input.trace \
  --cvar native_metal.direct_shader_upload=true \
  --cvar native_metal.vertex_write_watch_shadow=false \
  --cvar native_metal_fast_path=true \
  --cvar native_x_renderer_specialize_texture_constants=false \
  --no-window-capture
```
