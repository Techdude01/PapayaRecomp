# Startup Pink First-Draw Culling Root Cause & Fix

Date: 2026-11-11\
Related documents: `docs/pink-startup-isolation-20261111.md`, `docs/pink-400-hidden-capture-findings.md`, `docs/pink-startup-fix-spec-20261111.md`

## 1. Executive Summary & Measured Verdict

Frame 0 presented solid magenta (`#FF00FF` uninitialized GPU memory on Metal/KosmicKrisp) across all 921,600 guest pixels (and 3,374,722 aspect-boxed presentation pixels).

Through occlusion queries and vertex transformation tracing, the root cause was conclusively isolated:
- **Prior state:** Occlusion query on Frame 0 Draw 1 returned `ready=true, NumSamples=0`. The draw was completely culled by the Vulkan rasterizer due to an inverted winding rule under DiligentCore's negative viewport height convention.
- **Fixed state:** Occlusion query on Frame 0 Draw 1 returned `ready=true, NumSamples=921600` (100% full-screen coverage).
- **Readback results on Frame 0:**
  - `before_draw_1`: 921,600 pixels non-black, `rgb_sum=470016000` (uniform magenta).
  - `after_draw_1`: **0 pixels non-black**, `rgb_sum=0` (clean black).
  - `resolve_source_0F018000`: **0 pixels non-black**, `rgb_sum=0`.
  - `resolve_destination_0F018000`: **0 pixels non-black**, `rgb_sum=0`.
  - `present (2560×1378)`: **0 pixels non-black**, `rgb_sum=0`.
- Frame 0 startup magenta flash is **completely eliminated**.

---

## 2. Mechanism & Mathematical Root Cause

### 2.1 Draw Context
1. Frame 0 begins with guest tiling, clearing the EDRAM tile to black `(0, 0, 0, 0)`.
2. The cleared content is resolved to guest memory address `0x0EC80000` (`nonblack=0 rgb_sum=0`).
3. Guest ends tiling and issues Draw 1: a full-screen triangle strip (4 vertices) into `targets[0]` (`0x0F018000`).
4. Draw 1 binds `0x0EC80000` as input SRV in pixel shader `0x7ABDFEFBCADB4BF9`. Its purpose is to blit the cleared scene into the presentation buffer.
5. The guest vertex strip coordinates are:
   - $V_0 = (-1.0, +1.0)$ (top-left)
   - $V_1 = (-1.0, -1.0)$ (bottom-left)
   - $V_2 = (+1.0, +1.0)$ (top-right)
   - $V_3 = (+1.0, -1.0)$ (bottom-right)

### 2.2 Winding Inversion Mechanism
1. On Xbox 360 / Direct3D 9:
   - Window coordinates place $(0, 0)$ at the top-left with $Y$ increasing downwards.
   - Vertices transform to screen space: $V_0 = (0, 0)$, $V_1 = (0, H)$, $V_2 = (W, 0)$.
   - Triangle $V_0 \to V_1 \to V_2$ vectors are $(0, H)$ and $(W, 0)$.
   - Cross-product area $x_1 y_2 - x_2 y_1 = 0 - HW < 0$.
   - In Direct3D / Xbox 360 screen space, negative area is **Clockwise (CW)**.
   - Guest register `PA_SU_SC_MODE_CNTL` sets:
     - `cull_back = 1` (cull back faces)
     - `face = 1` (front-facing is CW)
   - Therefore, on Xbox 360, this full-screen triangle is front-facing and drawn.

2. In NativeX with DiligentCore Vulkan:
   - DiligentCore flips the Vulkan viewport to match Direct3D NDC:
     $$y_{vk} = y + height, \quad height_{vk} = -height$$
   - In the **Vulkan 1.1 Specification (section 24.6.1 "Basic Polygon Rasterization")**:
     When viewport height is negative ($height_{vk} < 0$), Vulkan negates the orientation area:
     $$a = -\frac{1}{2} \sum_{i} (x_i y_{i+1} - x_{i+1} y_i)$$
   - Because $\sum (x_i y_{i+1} - x_{i+1} y_i) = -HW < 0$, the negative viewport height causes Vulkan to compute:
     $$a = -\frac{1}{2} (-HW) = +\frac{1}{2} HW > 0$$
   - Vulkan defines $a > 0$ as `VK_FRONT_FACE_COUNTER_CLOCKWISE`.
   - NativeX had previously set:
     ```cpp
     state.front_counter_clockwise = mode_cntl.face ? 0 : 1;
     ```
     With `mode_cntl.face == 1`, this evaluated to `front_counter_clockwise = 0`, telling DiligentCore:
     `frontFace = VK_FRONT_FACE_CLOCKWISE`.
   - Vulkan evaluated:
     - Triangle winding: `VK_FRONT_FACE_COUNTER_CLOCKWISE` (due to $a > 0$ under negative viewport height)
     - Pipeline front face: `VK_FRONT_FACE_CLOCKWISE`
     - Triangle is **back-facing**!
     - Pipeline cull mode: `VK_CULL_MODE_BACK_BIT`
     - **Action: Triangle culled (0 samples rasterized).**

3. The consequence:
   - Draw 1 was culled and wrote 0 pixels to `targets[0]` (`0x0F018000`).
   - `0x0F018000` retained its uninitialized allocation state (solid magenta).
   - Resolve and Present displayed the magenta buffer as Frame 0.

---

## 3. The Fix

In `external/nativex/NativeXRenderer/src/draw.cpp`:
Because DiligentCore's Vulkan backend always applies a negative viewport height, Vulkan's area sign negation inverts the orientation classification relative to Direct3D. The front face condition must therefore account for this inversion:

```cpp
// DiligentCore Vulkan flips Y via a negative viewport height. In the Vulkan specification,
// a negative viewport height negates the sign of the polygon area, inverting the apparent
// winding relative to D3D. Therefore front_counter_clockwise is inverted relative to positive height.
state.front_counter_clockwise = mode_cntl.face ? 1 : 0;
```

---

## 4. Verification Evidence

Run `startup-pink-first-draw` (`out/runs/20261111T190920Z-startup-pink-first-draw-5add2d`):
- `[NXR_FIRST_DRAW_SAMPLES] frame=0 ready=true samples=921600` (previously 0)
- `[NXR_READBACK] after_draw_1 frame=0 nonblack=0 rgb_sum=0` (previously 921600 nonblack, rgb_sum=470016000)
- `[NXR_READBACK] resolve_source_0F018000 frame=0 nonblack=0 rgb_sum=0` (previously solid pink)
- `[NXR_READBACK] present frame=0 nonblack=0 rgb_sum=0` (previously solid pink)
- Tooling unit tests: 32/32 tests passed in `tools/tests/`.
- Regression test suite: clean build, no warnings.
