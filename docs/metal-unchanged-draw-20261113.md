# Initialized draw validation fixed; first displayed black startup frame proven

The sequence-16 blocker is resolved. A real guest draw may write values already
present in its attachment; a zero pixel difference is not an execution failure.
The current managed run reaches 41 draws and 41 Present commands, with 40
positive drawable presentations, before a new depth-only draw contract stops it.
Milestone 3 remains incomplete; title/menu/gameplay and fine visual acceptance
are not claimed.

## Reproduction and evidence before the fix

Input: `out/runs/20261113T192409Z-metal-guest-startup-44b7da/diagnostics/`.
The original sequence 16 had identical 3,686,400-byte black before/after targets.
It used the same VS/PS hashes, resolved texture address, swizzle, viewport,
scissor, blend and winding as the first draw. Its pixel microcode is tfetch2D
followed by color multiplication, without discard in this observed shader.

Three hypotheses were distinguished: legitimate identical writes, absent
passing coverage, and incorrect/stale bindings. The existing synthetic-fragment
coverage probe could not establish the authentic pixel pipeline's behavior.
A Metal visibility buffer now measures passing samples in the actual guest
pipeline, separately from byte differences. Metal's API describes these as
samples passing depth/stencil tests; this is not a universal fragment-write
counter for future shader classes.

`native_metal_draw_replay_test` replays the captured commands through the real
GuestExecutor, preserving clear/resolve order and target lifetime. It uses the
captured guest programs/registers/inline vertex bytes; the remaining snapshot
is zeroed because this observed VS fetches only those copied vertices and the
PS reads the executor's actual resolved texture. Its test Present callback
validates authentic memory and explicitly reports no display. This test is not
a PPC execution or window-presentation claim; managed runtime validation below
exercises those paths independently.

Before changing the guard, the test failed with the exact sequence-16 error:
`GPU draw completed but produced no destination effect`.
`out/metal-unchanged-replay-red/authentic/draw-16/draw.json` records GPU completion,
921,600 passing samples and zero changed pixels. The first draw records the same
passing count with 921,600 changed pixels from its undefined-target sentinel.

Pinned ReXGlue Vulkan `IssueDraw` and active NativeX `DrawPath::Draw` issue
geometry without requiring a framebuffer byte difference. ReXGlue remains at
`a716bdca44ef8210d930bc8f091fef2229ef9f00`; active NativeX remains at local base
`978391770e0e5664a7bc87e61d91ba4025a38b1a` plus pre-existing local modifications.
No dependency source or PPC logic changed.

## Smallest correction and regression coverage

The executor now accepts a successfully executed draw on an initialized target
even when it changes no bytes. All shader, resource, state and GPU-completion
guards remain. A new/undefined target must still replace **every** magenta
sentinel texel before resolve or Present is permitted. The conservative sentinel
rule may reject legitimate first-draw magenta; it does not count the sentinel as
authentic output.

`draw-validation.json` records initialization state, GPU completion, changed
pixels, passing samples and the decision. The old synthetic fragment/winding
rerenders were removed; the authentic-pipeline counter supplies the measurement.
The 512 MB synchronous guest snapshot remains unchanged and unoptimized.

The focused replay now passes three cases:

- The original two authentic draws: second draw has 921,600 passing samples,
  zero changed pixels and is accepted on its initialized target.
- Reverse the second draw's face: zero passing samples and unchanged pixels
  remain a valid initialized-target cull.
- Reverse the first draw's face: its undefined target retains sentinel pixels,
  so the executor fails explicitly and refuses subsequent GPU progress.

The existing distinct-texel texture and culling test now also checks the actual
passing-sample counter. Clear, color/depth resolve, layout, bounds and real
single-drawable lifecycle regressions pass. All 73 Python tests and
`git diff --check` pass.

## Actual runtime progress

Initial progressed run: `out/runs/20261113T193415Z-metal-guest-startup-0bd0a8/`.
It reached 414 captured commands, 41 draws, 41 Presents and 39 positive
presentations. Its first two drawables had zero timestamps; Present sequence 28
was the first positive one. OS display timing must remain separate from guest
command completion.

Final verification/capture run:
`out/runs/20261113T193621Z-metal-guest-startup-2c235f/`.
It reached the same 414-command boundary with 41 draws, 41 Presents and 40
positive presentations. Sequence 16 now records initialized=true,
GPU-completed=true, passing-samples=921600, changed-pixels=0, accepted=true.

**The first complete displayed black startup frame is guest frame 1, Present
sequence 18.** Its evidence is `diagnostics/present-18/`:

- `front-buffer.rgba` and `contract.json`: authentic guest physical memory,
  1280×720, all texels written, correct translated base and tiled/endian layout.
- `drawable.bgra` / `drawable.ppm`: actual 2560×1378 Metal readback, byte-checked
  against the composition after GPU completion.
- `presentation.json`: submitted=2, completed=2, callbacks=2, positive=1,
  presentedTime=`331227.7490091667` (Metal clock seconds).
- `window-positive.png`: actual owned-window capture after the positive callback,
  before the guest is allowed to advance. The exact native capture command,
  return code 0 and file confirmation are in
  `diagnostics/metal-positive-window-capture.json`.

`first-displayed-frame-comparison.json` records exact front RGB agreement with
unchanged Vulkan frame 1 `front_guest`, and exact composed RGB agreement with
its 2560×1378 `present` capture, both from
`20261111T190739Z-startup-pink-first-draw-f6eaf5`. The startup image is black.
This is narrow evidence for the complete startup-frame path, not a title screen.
Raw guest alpha is zero; runtime Vulkan alpha remains unverified because its
capture is RGB-only. The compose alpha follows NativeX's opaque gamma pass.

The screenshot is 2560×1410 including native chrome. An initially assumed
bottom-1378-row client crop includes one full nonblack row at screenshot y=32;
all rows below it are black. The comparison retains the false exact-crop result
and the measured boundary rather than moving the crop to force agreement.
Native content-to-screenshot boundary mapping and fine fidelity remain for
human acceptance. This boundary measurement does not change the GPU readback
or positive drawable evidence.

## Next unsupported contract

Sequence 413 binds **no color attachment** and a 1024×1024 depth attachment
(object `0x40008CE0`, surface-info `0x10000410`, depth info 0).
The current executor tries to create its assumed color target from the empty
color slot and fails with the generic
`surface format/dimensions unsupported (RGBA8 or D24S8 required)` error.
The demonstrated next contract is a draw with only depth bound; a new color
format is not established by that message. The depth-only draw was not skipped,
and its shader/depth semantics remain unimplemented/unverified.

## Commands, identities and limits

```sh
tools/verify-game game
tools/run-game list
tools/run-game plan metal-guest-startup
tools/run-game plan vulkan-default-regression
cmake --build out/build/mac-arm64-release --target cosmic_destruct native_metal_draw_replay_test native_metal_draw_test native_metal_guest_test native_metal_color_test native_metal_present_test native_metal_backend_test -j 6
out/build/mac-arm64-release/native_metal_draw_replay_test out/runs/20261113T192409Z-metal-guest-startup-44b7da/diagnostics out/metal-unchanged-replay-red
# Before guard fix: exits 1 at sequence 16.
out/build/mac-arm64-release/native_metal_draw_replay_test out/runs/20261113T192409Z-metal-guest-startup-44b7da/diagnostics out/metal-unchanged-replay-green
# After guard fix: all three replay variants pass.
out/build/mac-arm64-release/native_metal_draw_test out/runs/20261113T185914Z-metal-guest-startup-f66590/diagnostics out/metal-unchanged-draw-regression
out/build/mac-arm64-release/native_metal_guest_test out/metal-unchanged-guest-regression
out/build/mac-arm64-release/native_metal_color_test out/metal-unchanged-color-regression
out/build/mac-arm64-release/native_metal_present_test out/metal-unchanged-present-regression
out/build/mac-arm64-release/native_metal_backend_test
tools/run-game run metal-guest-startup
tools/run-game run vulkan-default-regression
python3 -m unittest discover -s tools/tests -p 'test_*.py'
git diff --check
```

The two Metal runs differ only by first-positive-window capture synchronization
in the final run; neither is a benchmark. Complete argv, build/config/game/driver
identities and run-owned logs are retained. Relevant source hashes are in the
final run's `draw-guard-source-hashes.json`. The game verified as known-good
`x360-retail`.

One managed nonbenchmark default-Vulkan regression on the final executable:
`out/runs/20261113T193659Z-vulkan-default-regression-3fcb32/`.
It passes 60 contiguous rows (7338–7397), 286–287 draws, zero failed/mismatched/
compiling draws, valid capture. No performance claim is made.

Existing work, Vulkan defaults, accepted AA/vertex settings and FSR 3.1 policy
are preserved. No benchmarks, commits, uploads, dependency changes, or sibling
project edits were performed. No visible run with a duration cap was launched.
