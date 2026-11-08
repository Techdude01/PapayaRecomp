# Alpha-to-coverage and the broken trees (2026-11-07)

User report: tree canopies and distant walls are speckled/broken in a cutscene, at 1x.
Save point exists; the scene is a stable 90 fps.

Status: **alpha-to-coverage is ruled out for this scene** — the guest never enables alpha-to-mask
(`alpha_to_mask_enable` is 0 on all 1240 recorded draws), so the mask is 0 and the translator does
not even emit the alpha-to-coverage block. Two real defects in that code were found on the way and
are recorded below; they need their own scenes to show. The scene's 38% of draws that run an alpha
test are the live suspect.

## What the guest asks for

`NXR_DRAW_STATE` records (every 300th frame, run `cosmic_destruct_013.log`, 1240 draws):

| RB_COLORCONTROL | alpha_func | alpha_test_enable | alpha_to_mask_enable | offsets | share |
| --- | --- | --- | --- | --- | --- |
| `87000004` | Greater (4) | 0 | 0 | `[3, 1, 0, 2]` | 62% |
| `8700000C` | Greater (4) | 1 | 0 | `[3, 1, 0, 2]` | 38% |

Fields per `external/rexglue-sdk/include/rex/graphics/registers.h:692-735`: `alpha_func` is bits 0-2
(a comparison code, `xenos.h:677-686`), `alpha_test_enable` bit 3, `alpha_to_mask_enable` bit 4; the
four 2-bit dither offsets are bits 24/26/28/30. `[3, 1, 0, 2]` is the AMDVLK/RADV dithered
alpha-to-mask pattern. **38% of the scene's draws run an alpha test (`alpha > RB_ALPHA_REF`).**

Scene surfaces are 1x (`msaa_samples = 1`, `draw-inventory.csv`).

## Defect 1 — D114's "auto" degenerates to "dither", and its predicate never reads the real bit

`draw.cpp:997`:

```cpp
bool alpha_to_coverage_blended = (guest_msaa ? alpha_to_coverage_blend_.msaa : alpha_to_coverage_blend_.one) &&
                                 pixel_shader && regs.Get<reg::RB_COLORCONTROL>().alpha_to_mask_enable;
```

- `guest_msaa` (line 996) reads `RB_SURFACE_INFO.msaa_samples`. `draw.cpp:599` has already cleared
  that field in `regs` for the whole draw (`ScopedRegisters`, "Host targets have one sample (D60)").
  So `guest_msaa` is **always false** here, and D114's MSAA branch is dead code in this renderer.
- The predicate uses `RB_COLORCONTROL.alpha_to_mask_enable`, which is **alpha-to-mask**. The SDK's
  `RB_COLORCONTROL` and `RB_MODECONTROL` (`registers.h:665-735`) have no alpha-to-coverage field at
  all, so nothing in this SDK can distinguish the two. D114's MSAA branch therefore tests the wrong
  feature. So with `auto` (the default) on every 1x surface the outcome is "dither", identical to
  `--native_x_renderer_alpha_to_coverage=dither`. (Where the console actually keeps the
  alpha-to-coverage enable bit is not established by this SDK and is not claimed here.)
- `draw.cpp:1876` (D69: depth where alpha >= 0.5) and the `blend` semantics of
  `draw.cpp:1959` are therefore unreachable on 1x surfaces.

For this scene it changes nothing: `alpha_to_mask_enable` is 0 on all 1240 recorded draws, so the
mask NativeX passes to the shader is 0 and the translator's alpha-to-coverage block
(`spirv_translator_rb.cpp:1577`, gated on the mask being non-zero) is not emitted at all.
**A `blend`-vs-`auto` A/B on this save point would measure nothing** and should not be run.

## Defect 2 — the quad-pixel offset mapping is transposed

`spirv_translator_rb.cpp:1616-1629` reads the offset at bit `2 * ((x & 1) | ((y & 1) << 1))`, so
offset1 goes to quad pixel (1, 0) and offset2 to (0, 1). `registers.h:727-731` cites the Evergreen
reference: offset1 is for (0, 1), offset2 for (1, 0). With a 2x2-dithered pattern this swaps two of
the four pixels and breaks the diagonal. Not visible in this scene (nothing consumes the mask);
it would show the moment a game uses alpha-to-mask.

Both defects live in `external/` and under the `docs/rexglue-pin.md` rule would need a captured
patch rather than a hand edit. Not done.

## Where the speckle must come from instead

The canopy breaks into dots, so something varies per pixel with an unstable threshold. Remaining
candidates, in the order they can be checked:

1. **The guest's own alpha test, on 38% of the scene's draws.** `alpha_func = Greater`,
   `alpha_test_enable = 1`, so every fragment whose PS alpha does not exceed `RB_ALPHA_REF` is
   `OpKill`ed (`spirv_translator_rb.cpp:1481-1574`, fed from the `alpha_test` in `draw.cpp:1885`).
   This is the only per-pixel kill switch enabled on the recorded draws. A cutout threshold sitting
   within the noise of the alpha value produces exactly a stippled canopy, and it will differ from
   the console if `RB_ALPHA_REF`, the PS alpha value, or the texture filtering differ at all.
   **`RB_ALPHA_REF` is not in `NXR_DRAW_STATE`** — it must be captured to go further.
2. **Alpha input filtering.** The 8-bit alpha of a canopy texture, bilinearly filtered, crossing a
   hard threshold gives per-pixel holes; the console's nearest/point filtering or its coarser
   mip would not. Check the sampler state on the draws that carry the alpha test.
3. **Resolution scale.** The scene is reported at 1x; confirm from the log's startup line before
   comparing any captures, since a different scale changes the sampling pattern.

The next measurement is per-draw and needs no new build: `RB_ALPHA_REF` (register `0x210E`), the
sampler state and the bound textures for the 38% of draws that carry the alpha test. `NXR_DRAW_STATE`
does not record any of those today; extending it is a NativeX change under the same patch rule.
No runs have been made for this.

## `anisotropic_override=1` — tried, does not fix the canopy

`anisotropic_override` defaults to `-1` (off, `texture/cache.cpp:67`). Set to `1` on the tree scene,
the user reported the trees still look off. The sampler state recorded below also explains why it
could not have helped: every sampler in every capture is `3/3/3/7`, which is `kUseFetchConst`
(`xenos.h:130-147`) for both filters and anisotropy, so the guest's fetch constants already decide
the filtering and the override has no footprint to remove.

## What run 016 measured (`cosmic_destruct_016.log`, frames 300–13800)

`NXR_DRAW_STATE` now also records `alpharef`, the surface sample count, the pixel shader's sampler
bindings (`fetch:mag/min/mip/aniso`) and `SQ_SAMPLE_COUNT_CTL`:

- **`RB_ALPHA_REF` is `0.498039` on all 5186 records** — 127/255, a fixed cutout threshold.
- **`SQ_SAMPLE_COUNT_CTL` is `2` on every draw, through `ScopedRegisters`.** `draw.cpp:594` masks
  `RB_SURFACE_INFO.msaa_samples` out of the registers ("Host targets have one sample (D60)"). The
  real `RB_SAMPLE_COUNT_CTL` is not masked, so `SQ_CONTEXT_MISC.sc_sample_cntl` reads as 2× at
  `draw.cpp:743`, `GetInterpolatorSamplingPattern` chooses the 2× centroid pattern
  (`regs.Get<reg::RB_SURFACE_INFO>().msaa_samples` is 0 there, so `sc_sample_cntl` decides), and the
  pixel shader's centroid interpolators follow a 2× pattern on a 1× target. That is an inconsistent
  read-modify-write of the sample state, and it can move any interpolated value per pixel.
- **Every recorded sampler is linear with `kUseFetchConst` anisotropy** (above), and sampled alpha
  that is linearly filtered next to a `Greater 0.498039` cutout gives up to 46% blending tolerance.
  Per-sample (centroid) interpolation would then break the canopy into dots instead of a clean edge.
- **The draws that carry the alpha test are tiling draws** (`tiling=true`) with a 4× sample mask, and
  they write depth (`mask=0000000F`). They are the region-pass geometry; the 1× non-tiling draws are
  the screen-space passes.
- **Draw fingerprints for the scene (frame 13200/13800):** the alpha-tested draws are
  `2D4C010D3D75DEA5` with samplers `[2, 14, 0]` (194 draws of 643), `6E6F06115807B602` with `[0]`
  (106), `3EB44C3A6D2D267B` with `[2, 0, 5, 14]` (84), `BB76BFE616E4DF1F` with `[14, 0]` (16) and
  `87FD1A43CBC71E4E` with `[0, 5]` (4). The untested draws in the same frames include
  `6E6F06115807B602` and `7ABDFEFBCADB4BF9`; the same shader appears both tested and untested, so
  the test is a state decision per draw, not a property of the shader.

## Candidates remaining, in the order they are cheap to test

1. **The `SQ_SAMPLE_COUNT_CTL` leak in `draw.cpp:594`.** One line: mask `sc_sample_cntl` (and
   `SQ_INTERPOLATOR_CNTL`) when `msaa_samples` is masked, so centroid interpolation on the 1× host
   target uses the 1× pattern. This is a renderer change under the `docs/rexglue-pin.md` rule and is
   the only candidate above that is both a real inconsistency and a plausible stipple source.
2. **The shader itself.** `dump_shaders` (`sdk_cvars.cpp:22`) can dump the translated SPIR-V for
   `2D4C010D3D75DEA5`; reading whether its alpha comes from a texture `.w`, a computed value, or a
   centroid interpolator settles whether the cutout sees filtered alpha at all.
3. **The sampled alpha's source texture.** The binding above names fetch constants, not textures;
   each sampler's bound texture and mip would show whether the alpha is mipmapped and filtered
   across the threshold.

None of these has been run yet. The user still judges whether the canopy is fixed.
