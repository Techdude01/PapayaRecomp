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

## Cheapest experiment, when a run is next allowed

`anisotropic_override` defaults to `-1` (off, `texture/cache.cpp:67`). Setting it to `1` removes the
anisotropic footprints on mipmapped linear textures and makes the sampled alpha closer to the
console's. If the canopy solidifies, the stipple is a filtering artefact amplified by the alpha test
and the fix belongs in the sampler path, not in alpha-to-coverage. It is one cvar alongside the
alpha test's own reference value, so both can be read off a single capture.
