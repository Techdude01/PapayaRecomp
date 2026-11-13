# Menu text readability handoff

## User correction: broad adjustment disabled

The human confirmed the inner Gameplay settings became readable, but unselected
SOUND/GAMEPLAY/CREDITS labels on the parent menu became too bright. Those parent
labels were correct originally and must retain their original shading. The
requirement is specifically the contents of the Gameplay submenu, not its parent
GAMEPLAY label or all menu text.

`native_x_renderer_menu_text_readability` now defaults false to remove that
regression. This temporarily restores original dark inner labels too; this is
not a completed submenu-scoped fix. The implementation remains available as a
diagnostic. Do not re-enable by default based on shader hashes or brightness alone.

Offline inspection confirms both views share the text shader. The frontend
script has `GameplayMenu_Enter` CRC `57E7B20C`; this is a script identity, not a
PPC address. A reliable follow-up needs an observed active-menu/draw association,
then separate original and adjusted shader variants selected by that association
in captured command order. Merely checking both VS and PS hashes is insufficient.
Do not use a screen-coordinate mask or widen/narrow the brightness threshold as
a substitute for identifying the Gameplay submenu.

No game launch was performed for this correction. The following section records
the original broad implementation and its offline tests, not visual acceptance
for the parent menu.

## Original implementation

Gemini's handoff identified dark vertex colors and working display-gamma plumbing.
No text-remap implementation was present when this pass began. Its supplied raw
color measurements were not independently recaptured; the captured pixel shader's
input layout was inspected directly.

Implemented the requested presentation adjustment, enabled by default via
`native_x_renderer_menu_text_readability` (read at startup). It applies only to
pixel shader `DC1AE59BDC405EAF`, loading float4 `xe_in_interpolator_1` at location 1.
Nonblack RGB with a peak below 0.25 is scaled by `0.55 / max(peak, 0.01)` before
the existing shader consumes it. Alpha, true black and RGB at/above the threshold
stay unchanged. Unrecognized layouts retain the original shader with a warning.
Draw-constant specialization consumes the adjusted host bytecode, so it retains
the adjustment. Other shader hashes and the global gamma curve are untouched.

This is an intentional readability remap authorized by the user, not proof of a
shader-translation error. The hash gate covers all uses of this pixel shader;
there is no independent menu-state or vertex-shader gate. Human inspection should
also check other UI using that shader for unwanted brightening.

Offline validation:

```
cmake --build out/build/mac-arm64-release --target cosmic_destruct native_menu_text_test -j8
out/build/mac-arm64-release/native_menu_text_test out/nxr-diag/ps_dc1ae59bdc405eaf_800000000003.spv out/menu-text-patched.spv
spirv-val --target-env vulkan1.2 --scalar-block-layout out/menu-text-patched.spv
python3 -m unittest discover -s tools/tests -q
tools/package-app
```

All passed. The host test interprets the actual injected scalar instructions and
checks the observed dark RGB, hue, selected RGB, threshold, black, alpha, unrelated
hash and malformed input. Scalar-block-layout validation is required by the
original captured bytecode too. No game was launched; visual acceptance is pending.

The 96 MiB allocation, 64-slot callback markers and adaptive spin call remain in
generated code. Protected source/seed/helper hashes match their pre-pass values;
the Present/VdSwap hook was not edited. Existing generated-code patch tooling was
not run or changed. No game assets were modified.

Gemini continuation: when the human requests the next interactive run, use
`tools/run-game run play` (unlimited). Check unselected Options/Pause labels, selected
lime labels, OFF values, alpha edges and other UI. `[NXR_MENU_TEXT]` confirms patch
application. To compare original colors, set the startup cvar false in a named
profile; this pass did not alter existing run profiles or start another instance.
