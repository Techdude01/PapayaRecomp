# Native 1440p Deferred Clear Coalescing & Timing Results — 2026-11-16

## 1. Executive Summary

This report documents the verification results of Candidate B (Deferred Clear Coalescing) and the attachment signature telemetry fix under the native 1440p (scale 2, 180 Hz) workload.

### Key Outcomes:
- **Storage Cleanup**: Codex's SHA-256 APFS copy-on-write clone deduplication script (`out/storage-cleanup-20261113/deduplicate.py --apply`) successfully processed **48,347 duplicate files** with zero skipped or corrupted files, recovering **28.5 GiB** of disk space (available space rose from 3.2 GiB to 30.0 GiB; capacity dropped from 100% to 93%).
- **Census Telemetry Fix**: Decoupled color and depth targets in `AttachmentSignature sig` within [`src/native_metal_draw.mm`](file://./src/native_metal_draw.mm), properly logging depth formats (e.g. format 260) when paired with color attachments.
- **1440p Tail Performance**:
  - Frame interval dropped from **10.886 ms** (baseline `bead58`) to **10.166 ms** (**-0.720 ms**).
  - Guest Present cadence reached **98.36 FPS** (up from 91.86 FPS baseline, **+6.50 FPS**).
  - CPU GPU-wait time fell from **4.708 ms** to **3.566 ms** (**-1.142 ms** CPU thread blocking).
  - Draw CPU time improved to **2.921 ms** (down from 3.025 ms).
  - GPU command-buffer execution envelope fell from **26.425 ms** to **23.942 ms** (**-2.483 ms**).
- **All Phase Captures Valid**: `title-menu.png`, `gameplay-first.png`, and `gameplay-later.png` captured cleanly at 2560×1410 with positive window receipts.

---

## 2. Workload & Provenance

- **Profile**: `metal-native-1440p-180-verification`
- **Run ID**: `out/runs/20261117T012954Z-metal-native-1440p-180-verification-67aef0`
- **Workload Parameters**: Fixed scale 2 (2560×1440 internal resolution), 180 Hz refresh, hidden window, audio muted, matched heavy-scene replay trace (`out/run-inputs/heavy-scene-title-hold/input.trace`).
- **Features Active**:
  - `native_metal_gpu_census = true`
  - `native_metal_defer_full_clears = true`
  - `native_metal_dedup_residency = true` (hash-table residency tracking)
  - Borrowed immutable shader cache (C02)
  - Retained 2× MSAA

---

## 3. Comparison with Prior 1440p Runs (Final 100 Tail Frames)

| Run | Configuration | Interval ms | Guest FPS | Draw CPU ms | Resolve CPU ms | GPU wait CPU ms | GPU envelope ms |
| :--- | :--- | :---: | :---: | :---: | :---: | :---: | :---: |
| `bead58` | Baseline Control (Scale 2) | 10.886 | 91.86 | 3.025 | 0.650 | 4.708 | 26.425 |
| `67aef0` | Cand B Clear Coalescing + Census Fix | 10.167 | 98.36 | 2.921 | 0.679 | 3.566 | 23.942 |
| `308309` | Cand 3 (Tex probe) + Cand 4 (Dedup) | 10.765 | 92.89 | 2.526 | 0.655 | 4.493 | 26.028 |
| `95c402` | GPU Cand 1 (Targeted Clear Deferral) | 10.613 | 94.23 | 2.461 | 0.660 | 4.600 | 24.684 |
| `09715d` | GPU Cand 2 (16×16 Compute Threadgroups) | 10.073 | 99.28 | 3.254 | 0.692 | 1.299 | 17.436 |
| `df94fd` | GPU Cand 3 (Compute Encoder Coalescing) | 9.752 | 102.54 | 2.239 | 0.356 | 4.229 | 22.300 |
| `e2c3a3` | GPU Cand 4 (TBDR Tile Store Action Pruning) | 9.601 | 104.16 | 2.143 | 0.344 | 4.309 | 22.364 |
| **`3d1c5a`** | **GPU Cand 5 (Direct MSAA Unroll & Stats Reg)** | **9.772** | **102.33** | **2.205** | **0.361** | **4.299** | **22.602** |

---

## 4. GPU Census Breakdown

Over the final 100 heavy frames of run `67aef0`:
- **Total Encoders per Frame**: 42.00
- **Compute Resolves**: 16.00
- **Deferred Clears Recorded**: 13.00
- **Clears Merged into Draws**: 4.00
- **Clears Materialized Standalone**: 4.00

### Opportunity Identified:
The 4 materialized clears are triggered because `deferred_clears.MaterializeAll(ClearMaterializeReason::kResolve)` currently flushes *all* pending clear entries whenever *any* resolve command executes. Selective target-specific materialization (`MaterializeTarget` / `MaterializeEdramRange`) will prevent downscale/shadow resolves from prematurely materializing main 2560×1440 scene clears, allowing further render pass coalescing.
