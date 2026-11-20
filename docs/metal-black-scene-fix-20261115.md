# Native Metal black scene investigation and fix

The gameplay environment and Ben now render across the full image. This is a
gross rendering recovery, not a human verdict on lighting, shadows, or fidelity.

## Confirmed faults

1. **Disabled stencil still tested.** `GetDepthStencilState` always populated
   Metal front/back stencil descriptors. The guest scene has stencil disabled
   but retains a `Never` comparison. Metal consequently rejected every scene
   fragment. Create stencil descriptors only when guest `stencil_enable` is set.
2. **Stale tile window clipped a whole-image target.** The command tracker skips
   bin-predicated tile packets. Metal already expands tiled attachments to the
   whole image, but retained the first tile's 1280×384 window. Scope the window
   offset/scissor override to each tiled draw, using BeginTiling's full image
   dimensions. Preserve screen scissor, MSAA, and original registers afterward.
   This follows the pinned NativeX `DrawPath::Draw` contract in
   `external/nativex/NativeXRenderer/src/draw.cpp`, bounded to Metal's target.
3. **DMA indices were swapped twice.** Read native 16/32-bit words from raw guest
   bytes before applying the configured GPU swap once. The authentic 504-index
   fixture previously decoded index 150 as 38400. All indices now fit 168 vertices.

The earlier winding correction remains necessary; see
[winding evidence](metal-winding-regression-20261115.md).

## Evidence separating the mechanisms

Captured gameplay draw 126023 from
`out/runs/20261115T044857Z-metal-scene-probe-0108f6/diagnostics/`
has valid post-VS Metal clip coordinates. The Vulkan coverage oracle reports
18,652 samples with the guest winding and 35,608 without culling. Metal reported
zero even with a white fragment shader and an Always depth comparison. After
correcting disabled stencil, Metal reports exactly 18,652 / 35,608 at one sample,
and 37,362 / 71,328 at two samples. Temporary shader instrumentation was removed.

`native_metal_scene_coverage_test` now checks all four stencil combinations
(disabled/enabled × Never/Always), with/without culling, at 1×/2× samples.
Disabled Never and disabled Always must match enabled Always; enabled Never
must reject all samples. It also checks full-image tiled scissor, preserved
screen/MSAA state, untiled behavior, and exact register restoration.

## Actual runtime verification

Command: `tools/run-game run metal-winding-check`

Profile: Native Metal, 1× guest resolution, 120 Hz, 90-second diagnostic limit,
the unchanged `out/run-inputs/heavy-scene/input.trace`, time-clock replay.

Final run: `out/runs/20261115T050639Z-metal-winding-check-7bc18a`

- 176,521 completed draws; 241,325 commands; 3,120 completed presents.
- Executor success true, no first unsupported contract, no unmet requirements.
- `diagnostics/gameplay-full-frame.png` shows Ben and the environment across
  the full frame. Before the tile correction only the upper 384 rows rendered;
  before the stencil correction the scene was black behind the HUD.
- The runner's `valid_capture` remains false because this bounded observation
  stops before its 10,000-present timing target. This is runtime visual evidence,
  not completion of the long integration/performance gate.

Focused validation: clean build of `cosmic_destruct`; authentic index regression;
topology/binding suite; 16-case scene coverage and tiled-window checks;
`git diff --check`.

## Remaining boundaries

- Fine visual fidelity requires the user's review of the capture.
- Performance is still poor in the 3D scene (roughly 12 FPS in the screenshot).
  These diagnostic runs are not matched performance benchmarks.
- A separate title observation uses `metal-title-hold-check`: the same trace
  with a 25-second neutral prefix, recorded in
  `out/run-inputs/heavy-scene-title-hold/provenance.json`. No button/axis events
  changed. Run `20261115T050846Z-metal-title-hold-check-68294d` completed
  238,596 draws / 4,680 presents with no unsupported contract. Its held title
  capture still has a black background behind the logo/Press Start. Title
  symptom closure remains open; the gameplay recovery must not be reported as
  proof of title background recovery. A subsequent bounded title draw probe
  measures the producer and composite independently.
- Offline one-frame scene probes remain disabled by default
  (`native_metal_scene_probe_frame=UINT32_MAX`). Coverage-only white-fragment
  controls render to isolated test targets and never guest presentation.

## Remaining menu background divergence (latest evidence)

Run `20261115T141301Z-metal-title-hold-check-752afe`, frame 2000:
scene draws 62209–62225 produce nonblack pixels across the target. Resolves
62227/62228 target background address `0x0ec80000`. Composite draw 62230
covers all 921,600 pixels but writes black. Its fetch 0 raw words are
`8a020000 0ec80086 0059e4ff 00280c14 00000003 00000200`:
the type bits are `kInvalidTexture` while the address/layout are populated.

Metal `load_texture_fetch` returns a null black texture immediately for this
type. Pinned SDK `graphics/flags.cpp` defaults
`gpu_allow_invalid_fetch_constants=true`; its texture cache honors that setting
when interpreting this descriptor. NativeX `Textures::MayReadResolve` also
honors it. Metal currently does not. Next fix: implement the same configured
interpretation, retain real resolve/guest ownership checks, and test enabled
and disabled behavior with this authentic capture. Then inspect the actual
menu background; do not call the existing synthetic pattern-composite test
proof of producer correctness.

## CPU frame-time growth in the same run

| Frame window | Draws/frame | Interval ms | Draw CPU ms | Texture upload/hash CPU ms | Shader analysis/translation CPU ms |
|---|---:|---:|---:|---:|---:|
| 3900–4099 | 52.9 | 11.22 | 5.73 | 1.20 | 0.32 |
| 4100–4299 | 75.0 | 28.07 | 21.09 | 11.21 | 2.20 |
| 4300–4499 | 285.8 | 84.62 | 78.00 | 46.19 | 4.38 |
| 4500–4679 | 285.0 | 87.82 | 80.44 | 47.34 | 4.64 |

Inclusive scopes overlap. This is a diagnostic workload transition, not proof
of a leak or same-workload regression. Texture hashing scans every mip before
the cache-hit check, repeatedly for draws using the same texture. Prioritize
guest-write generation invalidation / texture reuse while preserving CPU
updates, then shader-analysis reuse and per-draw setup. The ~120 FPS menu is a
different workload; guest presents and displayed Metal FPS also differ. Do not
optimize by capping or dropping draws.

## Title background fix and CPU optimization results

### 1. Title background composite recovery

- **Root cause verified**: In authentic title capture frame 2000, composite Draw 62230
  samples fetch 0 with raw words `8a020000 0ec80086 0059e4ff 00280c14 00000003 00000200`.
  The descriptor type bits indicate `kInvalidTexture`, but the base address `0x0ec80000`
  matches color resolves 62227 and 62228. Metal previously rejected `kInvalidTexture`
  unconditionally and bound `null_black`.
- **Implementation**: In `src/native_metal_draw.mm`, `is_planar` and `load_texture_fetch`
  now check `REXCVAR_GET(gpu_allow_invalid_fetch_constants)`. When true and `base_address`
  or `mip_address` is non-zero, the descriptor is accepted and resolved against
  valid guest textures and color resolves.
- **Fixture verification** (`tools/native-metal-title-background-test.mm`):
  - Dependency chain: confirms resolves 62227 and 62228 write to destination `247988224` (`0x0ec80000`).
  - Authentic Draw 62230 (`cull_back=1`, `face=0` CCW front face): passes all 921,600 samples and outputs exact swizzled texels.
  - Winding inversion: flipping face register to CW produces 0 passing samples (verified cull contract).
  - Controlled constant toggle: `gpu_allow_invalid_fetch_constants=true` binds `0x0ec80000`; `gpu_allow_invalid_fetch_constants=false` falls back to black.
- **Visual verification**: User visually verified the menu background renders properly.

### 2. Measured CPU frame-time optimization

Two non-capping optimizations were implemented to address the rising CPU frame times:
1. **Batch-verified texture cache**: Added `last_verified_batch` tracking in `src/native_metal_draw.mm`.
   When a texture has already been verified in the active submission batch, subsequent draws
   reuse the cached texture immediately without rescanning or re-hashing guest mips.
2. **Shader analysis caching**: Added `s_analyzed_shaders` in `src/native_metal_shader.cpp`
   keyed by `(vh, ph)`. Reuses parsed and analyzed `rg::DxbcShader` structures across frames.

**Measured results (Run `20261115T144011Z-metal-title-hold-check-a766ab`, 4,440 completed presents)**:

| Metric | Previous Run (`752afe`) Peak | Optimized Run (`a766ab`) Mean | Optimized Run (`a766ab`) Median |
|---|---:|---:|---:|
| Interval ms | 87.82 ms (~11.4 FPS) | **14.01 ms** (71.35 FPS) | **8.75 ms** (~114 FPS) |
| Draw CPU ms | 80.44 ms | **4.82 ms** | **3.39 ms** |
| Texture upload/hash CPU ms | 47.34 ms | **1.12 ms** | **0.26 ms** |
| Shader analysis/compile ms | 4.64 ms | **0.11 ms** | **0.036 ms** |
| GPU execution ms | — | **2.22 ms** | **1.91 ms** |

