# Benchmarking & Performance Policy

Use `tools/run-game` / `tools/run-cvar` for benchmark runs, `tools/metal-ab` (or `tools/compare-ab-frames` for visual frame diffs) for A/B triage, and `tools/crop-inspect` for gross visual checks. Each managed run writes self-contained artifacts under `out/runs/`. Record accepted baselines in [level-visual-acceptance.md](level-visual-acceptance.md).

## Active baseline (Native Metal 1440p @ 180 Hz)

- **Latest v1.2.0 standalone M3 Pro sweep (`2026-12-18`, commit `c685044`, 180 Hz cap, all 4 fast-path flags on by default, `2560×1440` window):**
  - Heavy `amazon/input.trace` (`draws_deferred` up to `1,512`):
    - **720p (`scale=1`, `4bb992`):** `5.42 ms` heavy mean (`184.6 FPS` guest / `179.0 FPS` displayed, `1.45 ms` GPU med); full replay `6.30 ms` (`158.7 FPS`).
    - **1440p (`scale=2`, `a4530c`):** `5.40 ms` heavy mean (`185.1 FPS` guest / `180.0 FPS` displayed, `4.72 ms` GPU med); full replay `6.27 ms` (`159.6 FPS`).
    - **4K (`scale=3`, `ae1ef3`):** `9.81 ms` heavy mean (`101.9 FPS` guest / `100.6 FPS` displayed, `14.43 ms` GPU med); full replay `7.75 ms` (`129.1 FPS`).
  - Normal `ben-face-rotate/input.trace` (`max_draws = 536`): **720p** (`a43d08`) `180.0` displayed (`1.17 ms` GPU med), **1440p** (`a67ea1`) `177.0` displayed (`3.06 ms` GPU med), **4K** (`822554`) `177.9` displayed (`4.90 ms` GPU med).
- **Prior standalone 1440p @ 180 Hz Amazon baseline (`2026-12-10`):** `metal-native-1440p-standalone` on ThinLTO/PGO (`935678`, commit `74f5850`: `6.069 ms` heavy mean / `6.545 ms` full replay mean, `152.8` full / `157.3` heavy guest FPS; prior `9dbd91` `6.002 ms` heavy mean).
- **Historical accepted profile (`2026-11-20`):** `metal-native-1440p-bandwidth` (compact resolves, full-clear attachment discards, native 320×180 offscreen targets; ~8.13 ms mean interval / ~123 guest FPS on `heavy-scene-title-hold`).
- **Post-Step 3 control profile:** `metal-native-1440p-direct-resolve`.
- **Acceptance threshold:** **≥ 0.05 ms** matched mean frame-interval gain, backed by correctness, stability, and gross visual health checks (supersedes older 1 ms / 3 ms Vulkan thresholds for this series).
- **Run-to-run variance:** Unchanged full-replay runs can drift by up to ±0.8 ms across sessions. Never accept or reject sub-0.2 ms deltas from a single unmatched run; use matched pairs with cooldown.

## Frame-time clocks (do not conflate)

The Native Metal timing summary reports three distinct clocks:

1. **`interval_ms` / `guest_submit_*`** — Spacing between guest `Present` calls (submit cadence).
2. **`displayed_*`** — On-glass display truth from `MTLDrawable.presentedTime` deltas (1-second sliding window). Matches the in-game HUD.
3. **`gpu_envelope_ms`** (alias `gpu_execution_ms`) — Overlapping in-flight command-buffer envelope (`GPUStartTime` → `GPUEndTime`). **Not** exclusive per-frame GPU time; see `gpu_submission_streams` for union/busy context.

Coalesced presents (`presentedTime == 0`) and dropped presents (`dropped_busy_slots`, `dropped_no_drawable`) are tracked separately from displayed frames.

## Execution rules

Use the target gameplay trace to identify what limits frame time. Prioritize changes by their expected impact on that bottleneck and confirm the gain with matched runs.

- **Hidden vs visible timers:** Hidden benchmark runs must use finite timers; visible interactive runs must use unlimited duration (`--duration 0`).
- **HUD:** Keep `show_fps = false` during performance runs so the guest debug overlay does not perturb results. Use `MTL_HUD_ENABLED=1` when an on-screen HUD is requested.
- **Traced runs:** Metal System Traces and Instruments captures (`metal-native-1440p-encoder-trace`, `metal-native-1440p-gpu-frame*`) are diagnostic only, not clean A/B timing evidence.
- **Visual checks:** Automated checks (`tools/crop-inspect`) catch gross failures (black/pink/corrupted frames). Fine visual quality is judged by the user only.

## Historical baselines (archived)

Older KosmicKrisp/NativeX 120 Hz and 180 Hz AA+vertex baselines and FSR 3.1 1080p→1440p records are preserved in git history. Do not mix NativeX `[NXR_PERF]` intervals with Native Metal timing summaries.
