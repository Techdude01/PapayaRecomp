# Codex review: findings and evidence snapshot

Advisory snapshot, 2026-10-27. See [scope](README.md). Source state:
[active STATE.md](../out/fps-next-20261027/STATE.md). Files are being edited by
another worker; recheck everything before acting. This review did not inspect
the live bridge or change its jobs.

## What the evidence supports

The historical Option A table reports GPU time falling from about 26.44 ms to
16.58–16.62 ms, with main passes falling from about 237 to 58.1. That is a
substantial reported gain. Its 99.5–99.7% one-vblank share describes that
window, not a guaranteed 60 FPS lock. Mean GPU time has only about
0.05–0.09 ms below a nominal 16.67 ms budget; tails and heavier scenes matter.
CPU wall time near 16.4–16.5 ms also deserves attention after GPU savings.

The earlier C5 run reports much smaller render area without a clear timing
win. That does not isolate the exact GPU bottleneck. Render-area pixels are
an area proxy, not measured physical attachment bandwidth. Pass-count and
timing changes support an optimization result, not a precise attribution of
all saved time to tile LOAD/STORE traffic.

## Concrete issues found in the current files

1. **Fallback test coverage is overstated.**
   [shared_memory_hoist_test.cpp](../external/rexglue-sdk/tests/unit/graphics/vulkan/shared_memory_hoist_test.cpp)
   implements a separate `SharedMemoryHazardSimulator`. It tests its own
   counters and decisions, not `VulkanSharedMemory::UploadRanges`, actual
   command placement, or production fallback counters. The reported 32
   assertions are not proof of the production fallback. Tests were read,
   not executed, during this review.
2. **A future hoist control can silently enable the candidate.**
   [run-hoist-abba.py](../out/fps-next-20261027/run-hoist-abba.py)
   appends `--hoist-shmem-uploads` only for B and omits it for A.
   [replay-ben-phase1e.envpass](../out/fps-next-20261027/replay-ben-phase1e.envpass)
   now defaults that setting to true and supports `--no-hoist-shmem-uploads`.
   A future Option A comparison therefore needs explicit OFF for A. This
   observation does not retroactively invalidate runs made with older scripts.
3. **C5 relies on an inherited hoist setting.**
   [run-c5-abba.py](../out/fps-next-20261027/run-c5-abba.py)
   currently supplies no explicit hoist flag in either arm. The current helper
   defaults it ON, but the transcript documents an earlier OFF override.
   Explicit settings plus actual runtime evidence are more robust than either
   C++ or helper defaults.
4. **Artifact prefixes are reused.** Both scripts name results by scale and
   arm, without a unique experiment ID. Current files differ from the original
   ABBA table; preserve immutable per-experiment copies before another rerun.
5. **1440p remains unmatched.** Current A1/B1 CSVs average 147 versus about
   435 draws. These cannot establish an Option A performance delta or satisfy
   the requested matched 1440p default-on gate. Nonzero fallback telemetry is
   useful diagnostic evidence, not proof of correct command ordering.

## Current CSV snapshot

Read-only means across all 1,000 rows in each file; these are the files present
at inspection, not a reconstructed historical experiment. All show 17 successful
resolves per frame. Receipts, loaded binaries, contiguous frame IDs, and capture
comparisons were not independently revalidated for this table.

| File stem | Draws | Swap mean ms | GPU mean ms | Hoists/frame | Fallbacks/frame |
| --- | ---: | ---: | ---: | ---: | ---: |
| hoist-1x-a1 | 1270 | 25.901 | 25.597 | 0 | 0 |
| hoist-1x-b1 | 1258 | 17.584 | 16.969 | 261.753 | 0 |
| hoist-1x-b2 | 1262 | 16.716 | 16.619 | 261.819 | 0 |
| hoist-1x-a2 | 1262 | 26.517 | 26.437 | 0 | 0 |
| hoist-2x-a1 | 147 | 46.651 | 45.737 | 0 | 0 |
| hoist-2x-b1 | 435.008 | 49.033 | 47.920 | 231.472 | 0.201 |

The current 720p A1/B1 files have different draw counts. Investigate whether
the difference is capture instrumentation or a changed guest scene; do not
silently label them matched. The current A2/B2 matching average alone does not
validate scene equivalence or a full ABBA.

SHA-256 for the CSVs under `out/fps-next-20261027/`:

```text
af0341182f82613279d6e651015594678571b3ae7151168b7981175b27ecbbd0  hoist-1x-a1.csv
03ca9cd69594f6f0556561f0a68a9e3ef1732d93213a51778ea39d5a49a98a54  hoist-1x-b1.csv
763b49c137f1f7b7caee3230b31a313773b90af9320873a172cdace11949db0b  hoist-1x-b2.csv
12c9a263c060bf9edf4d8535c81a0d65c64677e319436d12eb21351cd6149058  hoist-1x-a2.csv
8a758ee08bb0ec714ed7b79b424652a668fa2a7a95e24efe358aab74595e62a8  hoist-2x-a1.csv
29e6f5bfbbe8f59da2e76ddc52b730a8046d36639fddd9fed78f136dfeef10db  hoist-2x-b1.csv
```

## Correct the barrier interpretation before reusing it

Verified against the pinned
[Vulkan header](../external/rexglue-sdk/thirdparty/vulkan-headers/include/vulkan/vulkan_core.h).

| Value/tuple | Meaning | Implication |
| --- | --- | --- |
| `0x822` | INDEX_READ + SHADER_READ + TRANSFER_READ | Read accesses |
| `0x1000` | TRANSFER_WRITE | A real write |
| `0x40` | SHADER_WRITE | Not INDEX_READ |
| `0x800` | TRANSFER_READ | Not TRANSFER_WRITE |
| `0x822 → 0x1000` | Reads → transfer write | Preserve ordering when moving uploads |
| `0x20 → 0x822` | Shader read → combined reads | Candidate for later analysis; masks alone do not prove removal safe |
| `0x1000 → 0x1000` | Transfer write → transfer write | Preserve required write ordering |
| `0x20 → 0x1000` | Shader read → transfer write | Preserve required write-after-read ordering |
| Image layout `2` | COLOR_ATTACHMENT_OPTIMAL | GENERAL is `1` |

Consequently historical tuples #3 and #6 also need corrected labels: shader
read → shader write, and transfer read → shader write, respectively. Do not
derive counts per frame by dividing lifetime tuple counts by a different
measurement window. No barrier deletion is recommended by this review.

## KosmicKrisp 1440p Tuning Sequence (2026-10-28)

Controlled A/B evaluation at 2× guest resolution (2560×1440) on KosmicKrisp (Mesa Honeykrisp arm64). All runs evaluated over 500 audit frames (4000–4499) with mandatory 45s cooldowns between runs.

**Refresh rate check**: All four arms executed with `--refresh-rate 90` (`configured_refresh_hz: 90.0` verified in each run receipt). Workloads are strictly matched (1,159 draws, 17 resolves). Both cleanup checks passed `true`.

| Candidate Arm | Job ID | Refresh Rate | Swap Mean (ms) | FPS | Draw Mean | Resolves | Main Passes | Delta vs Base | Decision |
| :--- | :--- | :---: | :---: | :---: | :---: | :---: | :---: | :---: | :---: |
| **Base (C5 + Hoist)** | `70bd23c0dd364adc86ac242d816f9e4a` | **90.0 Hz** | 29.712 ms | 33.66 | 1159.8 | 17.0 | 58.98 | — | Reference Base |
| **Cand 1 (Attachment Retention)** | `7fb85f5415d44d7ca5c0e77a1903b25a` | **90.0 Hz** | 26.266 ms | 38.07 | 1162.6 | 17.0 | 29.11 | **-3.446 ms** | **ACCEPTED** (Exceeds $\ge 3\text{ ms}$ threshold) |
| **Cand 2 (Transfer-Scope Reuse)** | `9561f1b719834793886106f340ab1b5c` | **90.0 Hz** | 29.380 ms | 34.04 | 1159.6 | 17.0 | 46.09 | -0.332 ms | **REJECTED** (Below threshold, stays gated) |
| **Cand 3 (Both Combined)** | `4e11ac0e958f4ab89bde39901e32ecb9` | **90.0 Hz** | 25.979 ms | 38.49 | 1165.7 | 17.0 | 16.12 | **-3.733 ms** | **ACCEPTED** (Compound gain over Base) |
| **Cand 4 (Cand 3 + DONT_CARE Pruning)** | `0abc8741b43e408fa10ea58c3acb64ec` | **90.0 Hz** | 26.912 ms | 37.16 | 1162.8 | 17.0 | 16.22 | +0.933 ms vs C3 (-2.800 ms vs Base) | **REJECTED** (Adds 0.93 ms overhead vs C3; stays gated) |
| **Cand 3 + G (Pass Coalescing + TBDR Pruning)** | `efbcb31fa2e845019e5a45639b12537e` | **90.0 Hz** | 19.230 ms | 52.00 | 1166.0 | 17.0 | 22.25 | **-2.29 ms vs Control (Fence: -2.88 ms)** | **ACCEPTED** (User decision 2026-10-31: close enough to 3.0 ms bar; breaks 50 FPS barrier at native 1440p) |
| **Cand 3 + G + Option 1 (Depth Pre-Binding)** | `c39d228710d8442fbbebe9ad576e3b3d` | **90.0 Hz** | 18.492 ms | 54.08 | 1166.0 | 17.0 | 18.28 | **-3.03 ms vs Control (Fence: -3.18 ms, -0.74 ms vs C3+G)** | **ACCEPTED** (User decision 2026-10-31: officially crosses >= 3.0 ms bar; reduces passes to 18) |

## Current Directive: 1440p GPU Bottleneck Attribution

Continuation specification written: [GPU_PROFILING_CONTINUATION_SPEC.md](GPU_PROFILING_CONTINUATION_SPEC.md).

- **Objective**: Identify where the remaining ~26.0 ms of GPU time goes at 1440p (Candidate 3 settings) without implementing new optimizations yet.
- **Driver Finding**: Mesa Honeykrisp reports `timestampValidBits = 0` and `_kk_CmdWriteTimestamp2` is a stub `ret`. In-stream Vulkan query timestamps are unavailable in Honeykrisp; fallback uses `GpuCompletionTracker` fence intervals (`gpu_complete_interval_ms` = 25.827 ms). MoltenVK natively supports 64-bit query timestamps on the same hardware.
- **Code Status**: Scope profiling infrastructure implemented in `external/rexglue-sdk` (commit `90a6fa9`). `rexgpu-xenos` build passes cleanly. Next agent continues at Step 1 of the continuation spec.


