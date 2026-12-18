# Visual & Performance Acceptance Log

Central record of Native Metal performance baselines, trace seeds, and visual acceptance findings. Check this before running new A/B sweeps or searching historical logs.

## 1. Active Native Metal Baselines (Apple M3 Pro)

### Steady-State Resolution Matrix (`docs/DEVELOPMENT.md` & `README.md`)
Measured in-game on Apple M3 Pro (`t=[60,92)s` steady gameplay window vs full replay `aggregate_guest_present_fps`):

| Mode | Guest target | Recommended cap | Gameplay avg (guest / displayed) | Full replay avg | Saved run suffix |
| --- | ---: | ---: | ---: | ---: | --- |
| 720p native | 240 | 240 | 250.3 / 231.4 | 193.9 | `6a54a6` |
| 1080p native | 240 | 180 | 189.4 / 179.1 | 152.5 | `af1c42` |
| 1440p native | 180 | 120–180 | 157.3 / 156.0 | 152.8 | `935678` |
| 4K MetalFX Spatial (`1080p -> 4K`) | 120 | 120 | 123.0 / 119.5 | 101.5 | `f22de2` |
| 4K native | 60 | 60 | 60.8 / 59.7 | 54.0 | `c776da` |

### Bandwidth & Standalone Profile Baseline (`docs/BENCHMARKING.md`)
- **Latest 1440p @ 180 Hz Amazon standalone baseline (`2026-12-10`, `74f5850` / `935678`):** `metal-native-1440p-standalone` with Direct Xenos-to-MSL + ThinLTO/PGO: `6.545 ms` full replay mean (`152.8` guest FPS), `6.069 ms` heavy mean (`164.8 FPS` via `metal-ab`; `>=1200`-draw section averages `157.3` guest / `156.0` displayed FPS, `158.0` median displayed). Earlier `e483498` (`9dbd91`) measured `6.002 ms` heavy mean / `6.588 ms` full replay mean.
- **Historical accepted 1440p @ 180 Hz profile (`2026-11-20`):** `metal-native-1440p-bandwidth` (~8.13 ms mean interval / ~123 guest FPS on `heavy-scene-title-hold`).
- **Acceptance threshold:** `>= 0.05 ms` matched mean frame-interval gain (never accept/reject sub-0.2 ms deltas from a single unmatched run due to ±0.8 ms run-to-run drift).

---

## 2. Recorded Traces & Visual Acceptance Notes

### Paris Catacombs (Level 1) A/B Suite (`out/ab-compare/20261203T011419Z-paris-ab/`)
- **Profile / Seed:** `B13EBABEBABEBABE`, `1440p` (`2560×1440`), `120 Hz`, replayed via `tools/compare-ab-frames` using `input.final.trace` (frame `6400`).
- **Verified findings & defaults established from these captures:**
  1. **Balanced Lighting (`half_res_lights=true`, `depth_aware_lights=true`):**
     - Intercepts deferred point-light sphere accumulation (`ps_hash` `0xcb6752c391db721f` / `0x3cc2a52f0a5cb063`) at native `720p` (`1×`) when upscaling (`>= 2×`), saving ~35–38% GPU frame cost in heavy scenes.
     - Plain nearest-neighbor upsampling introduced visible `2×2` / `3×3` stair-stepping on stone floors; bilinear + slope-aware depth reconstruction (`depth_aware_lights=true`) + linear `2×` G-buffer normal filtering eliminated the stair-stepping and gritty floor artifacts while keeping locked `120 FPS` on the `120 Hz` Paris trace.
  2. **Anisotropic Filtering (`anisotropy=16`) & CAS (`cas_sharpness=0`):**
     - Enabling trilinear mip promotion + clamped negative LOD bias resolved mip-aliasing shimmer on oblique stone floors (`enhanced-1440p-before-af-fix.png` vs `enhanced-1440p.png`).
     - `cas_sharpness` defaults to `0` (`Off`) to avoid over-sharpening oblique HD textures.
  3. **Anti-Aliasing (`Off | FXAA | 2x MSAA | 4x MSAA`):**
     - Mutually exclusive selector in the launcher; hardware MSAA (`2×`/`4×`) and `FXAA 3.11` in `PresentQuad` verified at `1440p` (`aa-none-1440p.png`, `aa-fxaa-1440p.png`, `aa-msaa4x-1440p.png`).
  4. **4× BC7 HD Texture Packs + `k_8` (`R8`) UI/Font Upscaling:**
     - `4×` BC7 `.dds` packs add ~2–3% GPU cost at `1440p` on M3 Pro (`docs/ENHANCEMENTS.md`).
     - Dynamic `k_8` (`R8`) UI/font textures are upscaled `4×` on GPU via `UpscaleR8UiTexture4x` (`r8_upscale=true` default).

---

## 3. Recording New Entries

When accepting a performance or visual change:
1. Run matched A/B comparisons (`tools/metal-ab` or `tools/compare-ab-frames`) and gross visual sanity checks (`tools/crop-inspect`).
2. Append the commit/date, trace, settings, matched `interval_ms` / `displayed_fps` delta, and capture summary here.

- **2026-12-13 (`elide_resolve_clear_materialization=true`, `metal-native-1440p-standalone` @ 4K `scale=3`, `out/run-inputs/amazon/input.trace`):** Accepted across two alternating pairs (`ee6715`/`ec754d` and `66c900`/`57f03c`): `-0.073 ms` (`+0.8` heavy FPS) and `-0.464 ms` (`+4.2` heavy FPS), mean `-0.269 ms` (`+2.5` heavy FPS), `-1.106 ms` GPU envelope; GPU census (`404a41` vs `9e5e4d`) confirmed `materialized_clears` `6 -> 0` and encoders `22 -> 16` on frame `4500`. Visual sanity verified via `out/ab-compare/resolve-clear-elision/` frame `4500` captures.
- **2026-12-18 (Papaya `v1.2.0`, commit `c685044`, 180 Hz cap, all 4 fast-path flags on by default, `2560×1440` window):**
  - Heavy `amazon/input.trace` (`max_draws = 1,512`, `draws >= 1400` bucket):
    - **720p (`scale=1`, `4bb992`):** `5.42 ms` (`184.6 FPS` guest / `179.0 FPS` displayed, `1.45 ms` GPU med); full replay `6.30 ms` (`158.7 FPS`).
    - **1440p (`scale=2`, `a4530c`):** `5.40 ms` (`185.1 FPS` guest / `180.0 FPS` displayed, `4.72 ms` GPU med); full replay `6.27 ms` (`159.6 FPS`).
    - **4K (`scale=3`, `ae1ef3`):** `9.81 ms` (`101.9 FPS` guest / `100.6 FPS` displayed, `14.43 ms` GPU med); full replay `7.75 ms` (`129.1 FPS`).
  - Normal `ben-face-rotate/input.trace` (`max_draws = 536`): **720p** (`a43d08`) `180.0` displayed (`1.17 ms` GPU med), **1440p** (`a67ea1`) `177.0` displayed (`3.06 ms` GPU med), **4K** (`822554`) `177.9` displayed (`4.90 ms` GPU med).

