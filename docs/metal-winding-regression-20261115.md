# Metal winding regression: offline reproduction and fix

## Subsequent user-requested runtime check

`tools/run-game run metal-winding-check` used the existing heavy-scene trace
and the rebuilt binary. Run:
`out/runs/20261115T042507Z-metal-winding-check-11b6e5/`.
Game verification passed and the log confirms replay completion with controls
released. It recorded 192,530 draws and 3,120 completed Present commands without
an unsupported contract. Manifest status is `captured`, but summary
`valid_capture=false` (the profile requested 10,000 presents); no full integration
or benchmark PASS is claimed.

`diagnostics/scene-window.png` is an actual window capture: gameplay HUD is
visible over a black scene. **The missing 3D/background symptom remains after
the winding fix.** `winding-check-result.json` retains the result and screenshot
hash. The next diagnostic seam is surviving scene color/depth writes before
resolve/composition. The offline results below prove a specific winding
regression, not complete restoration of game rendering.

## Original offline investigation

The main draw path's global front-face reversal was reproduced on retained
authentic guest inputs. Restoring `face ? Clockwise : CounterClockwise` fixes
the measured coverage regression. No game was launched, and the title/gameplay
background is not claimed visually fixed.

## Evidence

Production `ExecuteDraw`, captured registers/programs/inline data and guest
texture bytes from
`out/runs/20261113T223545Z-metal-guest-startup-e2c5b4/diagnostics`:

| Captured draw | Regressed authentic state | Regressed opposite face only | Fixed authentic state | Changed pixels after fix |
| --- | ---: | ---: | ---: | ---: |
| 432 / loading icon | 0 samples | 6,912 samples | 6,912 samples | 4,855 |
| 900 / fullscreen texture | 0 samples | 921,600 samples | 921,600 samples | 921,600 |

For both captures, the no-cull control matches fixed authentic coverage and
changing only the face bit after the fix gives zero coverage. Texture upload
bytes remain identical to the original captured bytes. Production culling is
preserved; controls change state only in the offline tests.

A separate 504-vertex textured fixture from
`out/runs/20261113T165909Z-msc-vertex-draw-fixture-c6d13f/diagnostics`
was replayed with the existing MSC coverage harness. The captured post-VS
geometry with NativeX winding exactly matches its saved Vulkan coverage
(921,600 covered pixels, zero differing pixels). Reversing only winding gives
zero covered pixels. No-cull matches the reference. This uses genuine captured
post-VS positions with a diagnostic coverage shader: it does **not** validate
today's production guest VS translation, pixel shader, depth or lighting.

Results and source hashes: `out/metal-winding-audit-20261115/results.json`.
Original captures were read-only; 3D state variants and outputs are derived
copies under that audit directory.

## Change and regression checks

- Restored only the main `ExecuteDraw` winding rule in
  `src/native_metal_draw.mm`. Its earlier comment had applied an extra
  orientation reversal based on superseded first-draw findings.
- Extended `native_metal_texture_replay_test` with an optional expected sample
  count. It checks exact authentic/no-cull coverage and zero opposite-face
  coverage for these fixtures, using always-active checks in Release builds.
- The authentic sequence-16 two-draw executor replay passes, including its
  undefined-target rejection and valid retained/cull behavior. A valid culled
  draw is not forced to produce output.
- `cosmic_destruct` and the affected test executables build successfully.
  Sandbox address reservation/GPU access required normal tool escalation;
  no game launch was used to work around those restrictions.

Commands, from repository root:

```sh
cmake --build out/build/mac-arm64-release --target cosmic_destruct native_metal_texture_replay_test native_metal_draw_replay_test -j 6
out/build/mac-arm64-release/native_metal_texture_replay_test out/runs/20261113T223545Z-metal-guest-startup-e2c5b4/diagnostics 432 out/metal-winding-audit-20261115/final-432 6912
out/build/mac-arm64-release/native_metal_texture_replay_test out/runs/20261113T223545Z-metal-guest-startup-e2c5b4/diagnostics 900 out/metal-winding-audit-20261115/final-900 921600
out/build/mac-arm64-release/native_metal_draw_replay_test out/runs/20261113T192409Z-metal-guest-startup-44b7da/diagnostics out/metal-winding-audit-20261115/final-startup-replay
```

## Remaining limits

The broader stencil executor suite did not pass: it expects
`pattern/draw-1/target-before.packed`, but today's dispatch routes that capture
to the general depth draw path, which does not emit that stencil-only evidence.
Its assumptions about unsupported depth work and uninitialized-target rejection
also predate the newer generalized executor. This is a separate harness/contract
gap; no stencil-suite PASS is claimed. The stencil-only winding was left
unchanged because that path was not verified by this comparison.

The runtime symptom can have further causes after this confirmed regression.
The next eventual integration check must use the existing automatic trace and
retain title/scene-specific captures. Human visual acceptance and complete
gameplay rendering remain unverified. No performance claim, guest patch,
dependency change or new game run is part of this fix.
