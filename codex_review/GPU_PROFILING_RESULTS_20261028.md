# Candidate 3 scope profiling — 2026-10-28

## Scope and status

Diagnostic instrumentation only. No new rendering optimizations, gate/default changes, gameplay changes, or visual acceptance claims. Candidate 3: C5 scissor render area, shared-memory hoist, color attachment retention and transfer-scope reuse. Both drivers use 2× resolution (2560×1440 output), 90 Hz, `ben-v3`, audit frames 4000–4499 inclusive, capture/stop frame 4500. 90 Hz is a benchmark setting, not a gameplay-speed claim.

Completed: one primary KosmicKrisp diagnostic, one rejected MoltenVK scope-counter attempt, and one corrected MoltenVK counter cross-check. KosmicKrisp structural counts are accepted; its per-scope durations remain unavailable. The corrected MoltenVK run supplies nonzero timestamp spans for comparison only, not a timing attribution of KosmicKrisp. Stop here: no new optimization implementation is authorized by these results.

## Reproduction

From `.`:

```sh
make -C out/cosmic-compat-probe/build rexgpu-xenos -j8
codesign -f -s - external/rexglue-sdk/out/mac-arm64/librexgpu-xenos.dylib
codesign --verify --strict external/rexglue-sdk/out/mac-arm64/librexgpu-xenos.dylib
external/rexglue-sdk/out/mac-arm64/scope_profile_timing_tests

python3 ../cosmicR-gpu-runner/tools/replay-ben \
  --route ben-v3 --resolution-scale 2 --refresh-rate 90.0 \
  --scissor-render-area --hoist-shmem --retain-color-on-depth-only --reuse-transfer-scope \
  --kosmickrisp --fps-audit --fps-audit-start 4000 --fps-audit-end 4499 \
  --capture-frame 4500 --profile-scopes \
  --plugin-source ./external/rexglue-sdk/out/mac-arm64/librexgpu-xenos.dylib
```

Omit `--kosmickrisp` for MoltenVK. Runs are sequential, never concurrent. `--plugin-source` matters: this CMake configuration writes its freshly linked library under the SDK output directory, not the older staged probe-library path. The runner verifies signatures, stages the exact source hash, archives configuration/CSV and restores shared launch files.

Parent checkpoint `e772d1b`; SDK base `90a6fa9`; profiling changes are uncommitted. Runner checkout already contained unrelated modifications and an untracked `tools/replay-ben`; these were preserved. Input recording `26ee0dc58432418bb169c0fd32d99e03`, SHA-256 `704339bf01f16754674161dba21ba50f43842388c2e211fcb59e8e45667f978f`.

## KosmicKrisp: accepted structural measurements

- Job: `20cbfe0e386e4240af4e47ca38d0ce87`, exit 0, `capture_complete`.
- Route archive: `../cosmicR-gpu-runner/.gpu-bridge/route-runs/b7e3a815793f4fe69e477b5561e80a04/`.
- Log: `../cosmicR-gpu-runner/.gpu-bridge/jobs/20cbfe0e386e4240af4e47ca38d0ce87/captures/20261028T194222.027018Z-38851/cosmic_destruct_1125.log`.
- Driver: KosmicKrisp, Mesa 26.2.0-devel (`git-c5fb1c3265`), timestamp valid bits 0, period 1 ns.
- Plugin SHA-256: `e61b5b33aa409d120cf2fc2d9e4003fa61f23acdb49213a16275b3b788d0957e` (source and staged hashes match).
- Exactly 500 unique scope frames, in order 4000–4499. On every frame the main and transfer counts match the independent frame-audit pass counters.
- 32,618 recorded scopes; maximum 83/frame; no saturation against the then-current 256/frame cap.

| Measurement | Result |
|---|---:|
| Mean swap interval | 26.533124 ms |
| Throughput from mean interval | ~37.69 FPS |
| Hardware GPU frame timestamps | Unavailable (CSV's 0 is not a duration) |
| Completion interval, nonzero observed samples | 26.474013 ms, 308/500 samples |
| Completion samples missing at CSV emission | 192/500 |

The original `SCOPE_SUMMARY` averaged all 500 completion rows, including missing values encoded as 0, yielding **16.307975 ms**. This is not an accepted completion-time estimate. `FlushCompletedAuditRows` can consume a row before the independent completion-tracker thread publishes its result; its return boolean was ignored. The observed completion interval is a host fence-observation interval (500 μs fence-wait polling), not an exact hardware execution duration or a per-scope fallback. The post-run summary implementation now counts available completion samples separately; existing CSV semantics are unchanged.

| Category | Total occurrences | Per frame | GPU ms/frame |
|---|---:|---:|---|
| Main | 8,118 | 16.236 | N/A |
| Transfer | 15,500 | **31.000** | N/A |
| Resolve, inclusive | 8,500 | 17.000 | N/A |
| Compute | 500 | 1.000 | N/A |

### KosmicKrisp top 15 archetypes by frequency, then draw count

These are **not** a GPU-cost ranking. Counts and draws are totals over 500 frames. `L/S` denotes LOAD/STORE, `D/D` DONT_CARE/DONT_CARE; dash means an absent attachment with DONT_CARE placeholders. Vulkan numeric load ops: 0=LOAD, 1=CLEAR, 2=DONT_CARE; store ops: 0=STORE, 1=DONT_CARE.

| # | Category | Recorded extent | Format/tag | Color ops | Depth ops | Count | Draws |
|---|---|---|---|---|---|---:|---:|
| 1 | Resolve | 640×368 | dest:6 | — | — | 3,500 | 0 |
| 2 | Transfer | 2560×4096 | COLOR_TRANSFER | L/S | — | 3,000 | 6,758 |
| 3 | Transfer | 2080×5056 | DEPTH_TRANSFER | — | L/S | 2,500 | 11,456 |
| 4 | Main | 640×360 | k_8_8_8_8 | L/S | — | 2,500 | 2,500 |
| 5 | Transfer | 1280×2048 | DEPTH_TRANSFER | — | L/S | 2,000 | 3,000 |
| 6 | Main | 1280×2048 | k_8_8_8_8 + kD24S8 | L/S | L/S | 2,000 | 2,500 |
| 7 | Resolve | 2560×1440 | dest:6 | — | — | 2,000 | 0 |
| 8 | Transfer | 1040×2528 | DEPTH_TRANSFER | — | L/S | 1,500 | 3,000 |
| 9 | Transfer | 2560×2048 | COLOR_TRANSFER | L/S | — | 1,500 | 3,000 |
| 10 | Transfer | 1280×2048 | COLOR_TRANSFER | L/S | — | 1,500 | 2,500 |
| 11 | Transfer | 2560×2048 | DEPTH_TRANSFER | — | L/S | 1,500 | 500 |
| 12 | Main | 2560×1440 | k_8_8_8_8 + kD24S8 | L/S | L/S | 1,095 | 128,856 |
| 13 | Main | 2560×768 | k_8_8_8_8 + kD24S8 | L/S | L/S | 1,002 | 213,698 |
| 14 | Transfer | 640×16384 | COLOR_TRANSFER | L/S | — | 1,000 | 2,000 |
| 15 | Transfer | 2560×4096 | DEPTH_TRANSFER | — | L/S | 1,000 | 500 |

All GPU durations in this table are unavailable. Resolve extents are padded copy rectangles in host-scaled guest 8-pixel units; main extents are rendering areas; transfer extents are full host framebuffer extents, **not** measured touched-pixel counts. `dest:6` is the raw resolve destination format code, not a decoded format name. Transfer/classic tags are generic; full concrete format attribution is not implemented there. Main dynamic-rendering records include all used color format names and per-color load/store metadata plus depth format.

## Initial MoltenVK cross-check: rejected per-scope durations

- Job: `ecbeeb82f1dd46fe8c89a3e2b975ead1`, exit 0, `capture_complete`.
- Route archive: `../cosmicR-gpu-runner/.gpu-bridge/route-runs/828d824ee0da4f73b11acf46394e7bf0/`.
- Log: `../cosmicR-gpu-runner/.gpu-bridge/jobs/ecbeeb82f1dd46fe8c89a3e2b975ead1/captures/20261028T194428.548906Z-39890/cosmic_destruct_1126.log`.
- Same plugin hash as KosmicKrisp; timestamp valid bits 64, period 1 ns.
- Critical log line 117: `VK_ERROR_OUT_OF_DEVICE_MEMORY: Could not create MTLCounterSampleBuffer of size 65536, for 8192 queries ... Reverting to emulated behavior ... Invalid sample buffer length: 65536 B. Expected range: 8 -> 32768`.
- All 32,501 scope records returned availability, but every aggregate scope duration was zero. **Availability does not establish native hardware-counter validity. These zeros must not be reported as measured zero-cost work.**
- Existing frame timestamps still returned nonzero values: GPU frame mean 62.743064 ms, GPU submit mean 62.734358 ms, completion mean 63.134600 ms (500/500), swap mean 63.133618 ms. These describe this invalid-scope cross-check, not KosmicKrisp performance.
- Counts: 16.002 main, 31 transfer, 17 resolve and 1 compute per frame. Exactly 500 expected frames, independent main/transfer counters match on every frame, maximum 66 scopes/frame.

Smallest measurement-only correction: 128 scopes/frame × 2 queries × 16 frame slots × 8 bytes = **32,768 bytes**, within the device's stated Metal limit. This changes profiler capacity, not guest logic or rendering. Both observed maxima are below 128. The summary also rejects all-zero scope totals as unusable, instead of claiming `timing=available` solely from query availability.

## Corrected MoltenVK cross-check — comparison only

**KosmicKrisp remains the primary driver.** This was the continuation specification's temporary hardware-counter cross-check, not a driver migration or replacement performance baseline.

- Job: `77a949d67c85457b9c27e6b35516456d`, exit 0, `capture_complete`.
- Route archive: `../cosmicR-gpu-runner/.gpu-bridge/route-runs/2e7b66f77bdc4d578e0e353a36aea109/`.
- Log: `../cosmicR-gpu-runner/.gpu-bridge/jobs/77a949d67c85457b9c27e6b35516456d/captures/20261028T195052.911618Z-42422/cosmic_destruct_1127.log`.
- Driver: MoltenVK 1.4.1, Apple M3 Pro; timestamp valid bits 64, period 1 ns.
- Final plugin SHA-256: `736584d780ebdf795943ab6f1b250af19eac03ecd9b792358935cbe6494536b7`; staged hash matches. Versus the initial plugin, only profiler capacity/summary reporting changed: 128-scope cap, completion-sample-aware averaging, rejection of all-zero scope-duration summaries.
- Exactly 500 unique expected frames; independent main/transfer pass counters match every scope-frame summary. All **32,502/32,502** scope records have available query endpoints; nonzero aggregate durations; no Metal counter-buffer allocation fallback in the log. Maximum 66 scopes/frame, no saturation at the final 128-scope cap.
- Summary uses available completion samples only: **499/500**. CSV still encodes the missing sample as 0; its unfiltered 63.289664 ms mean is not the accepted completion mean.
- Cleanup receipts confirm restoration of the launch TOML, diagnostic gates and staged plugin after the run. Source changes and final built plugin remain available for explicit staging; no default-driver change was persisted by this run.

| Measurement | Mean |
|---|---:|
| GPU frame span, full precision log aggregate | 63.023439 ms |
| GPU submit spans, rounded CSV | 63.016992 ms |
| Completion observation interval, 499 available samples | 63.416507 ms |
| Swap interval, full precision log aggregate | 63.398676 ms |

CSV values are rounded per frame; log summary values retain higher precision, explaining small last-digit differences.

| Category | Total occurrences | Per frame | Timestamp span ms/frame |
|---|---:|---:|---:|
| Main | 8,002 | 16.004 | 42.888093 |
| Transfer | 15,500 | **31.000** | 10.434256 |
| Resolve, inclusive | 8,500 | 17.000 | 7.110153 |
| Compute | 500 | 1.000 | 0.222774 |

### MoltenVK top 15 archetypes by cumulative timestamp span

`ms/frame` is each archetype's summed spans over the window divided by 500, not the average duration of one occurrence. Counts/draws are window totals. Ops notation is the same as in the KosmicKrisp table.

| # | Category | Recorded extent | Format/tag | Color ops | Depth ops | Count | Draws | ms/frame |
|---|---|---|---|---|---|---:|---:|---:|
| 1 | Main | 2560×672 | k_8_8_8_8 + kD24S8 | L/S | L/S | 502 | 213,039 | 22.043642 |
| 2 | Main | 2560×768 | k_8_8_8_8 + kD24S8 | L/S | L/S | 1,000 | 213,039 | 13.252796 |
| 3 | Main | 2560×1440 | k_8_8_8_8 + kD24S8 | L/S | L/S | 1,000 | 128,500 | 5.492233 |
| 4 | Resolve | 2560×1440 | dest:6 | — | — | 2,000 | 0 | 2.882222 |
| 5 | Transfer | 2080×5056 | DEPTH_TRANSFER | — | L/S | 2,500 | 11,500 | 2.251349 |
| 6 | Transfer | 2560×4096 | COLOR_TRANSFER | L/S | — | 3,000 | 7,000 | 2.007977 |
| 7 | Transfer | 1040×2528 | DEPTH_TRANSFER | — | L/S | 1,500 | 3,000 | 1.676303 |
| 8 | Transfer | 2560×2048 | COLOR_TRANSFER | L/S | — | 1,500 | 3,000 | 1.139592 |
| 9 | Transfer | 2560×2048 | DEPTH_TRANSFER | — | L/S | 1,500 | 500 | 1.049957 |
| 10 | Resolve | 2560×672 | dest:6 | — | — | 500 | 0 | 0.956125 |
| 11 | Resolve | 2560×768 | dest:6 | — | — | 500 | 0 | 0.898504 |
| 12 | Transfer | 1280×2048 | DEPTH_TRANSFER | — | L/S | 2,000 | 3,000 | 0.877762 |
| 13 | Main | 1280×2048 | k_8_8_8_8 + kD24S8 | L/S | L/S | 2,000 | 2,500 | 0.685923 |
| 14 | Main | 640×360 | k_8_8_8_8 | L/S | — | 2,500 | 2,500 | 0.607643 |
| 15 | Resolve, depth | 2560×768 | dest:22 | — | — | 500 | 0 | 0.595295 |

The three highest-ranked main archetypes contribute **40.788671 ms/frame** of MoltenVK timestamp spans, versus 42.888093 ms/frame across all main archetypes. This is the strongest measured concentration in the cross-check. It is **not** evidence that they consume the same time or proportion on KosmicKrisp.

Query timestamps use the runtime's existing BOTTOM_OF_PIPE writes. These are boundary-to-boundary GPU spans under profiling, not isolated shader timings. Resolve envelopes overlap nested operations; uninstrumented work, barriers, timestamp perturbation and category overlap prevent treating category sums or subtraction from frame time as an exact disjoint breakdown.

## Verification and review

- CMake plugin builds and ad-hoc signing/strict signature verification passed before the initial runs and corrected cross-check. Existing compiler warnings remain; no zero-warning claim is made.
- Final rebuild verified that the binary contains the sample-aware `completion_samples` summary format, and re-ran the focused test successfully (9 assertions).
- Focused regression test `scope_profile_timing_tests`: 9 assertions, 2 test cases; unsupported timestamps, incomplete endpoints, zero counter validity, narrow/64-bit wraparound.
- CLI rejects `--profile-scopes` without `--fps-audit`; full Candidate 3 dry-run preserves bounds/settings and reports `profile_scopes=true`.
- `git diff --check` passed for parent and SDK changes.
- Luna-low independent review identified missing unsupported-device gating, active render-scope clobbering by nested scopes and missing Resolve/aggregation coverage; those seams were addressed. A subsequent review claimed Resolve was absent after searching only `command_processor.cpp`; counter-evidence is the actual call and RAII end in `render_target_cache.cpp`. Its capacity/index-shift concern is not reachable under matched 2-query-per-scope caps and the explicit `query_start != UINT32_MAX` readback guard. No reviewer verdict is treated as runtime evidence.
- Actual draw counting is at Vulkan guest and transfer draw emission, not `IssueDraw` entry before pass selection.
- Resolve timings are inclusive envelopes, potentially overlapping transfer/compute/main spans; category durations must not be added as a disjoint GPU-frame partition.

## Boundaries and remaining uncertainties

No screenshots were used for model/human visual acceptance, and no visual fix is claimed. Capture completion is runtime execution evidence only. No performance optimization was added, accepted, rejected or promoted in this continuation. Existing candidate gates remain unchanged.

The successful corrected MoltenVK counter run describes MoltenVK on the same Apple GPU; it does not establish an exact per-scope attribution of KosmicKrisp's ~26.5 ms. Driver/shader differences, profiling overhead and slight pass-count differences prohibit directly transferring timing shares between them. Unsupported KosmicKrisp scope timings remain unknown.
