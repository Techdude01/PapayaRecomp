# Native renderer: missing menu content

## Inline draw correction — 2026-11-02

Guest `sub_82480670` begins an inline draw and returns a writable vertex buffer;
`sub_82480B08` copies the caller's vertices to it and commits the draw. The
integration had hooked the former as a completed indexed draw, before the copy.
The hook now observes `sub_82480B08` as `DrawVerticesUP`; its inline data capture
uses the raw physical mapping. Generated PPC has one direct call to the begin
function, from this wrapper.

A hidden, muted replay of `out/native-menu-input/acknowledgement-20261102.trace`
completed with KosmicKrisp, 2x renderer scale and requested 60 Hz guest mode.
At frame 1700 the scene draw used slot 95 with 96 bytes of vertex data; the
previous build reported 9,680 bytes from a different address. Its target changed
from zero to 3,686,400 nonblack pixels, covering all four quadrants; the final
resolve source and destination also each had 3,686,400 nonblack pixels. These
are mechanism measurements, not a visual correctness verdict. See
`out/cosmic-compat-probe/build/logs/cosmic_destruct_1411.log`. The user must
assess the acknowledgement screen; gameplay and fine visual fidelity remain
unverified.

## Symptom and evidence

On the loading-safety acknowledgement screen, the user sees the green A-button
prompt but the expected message and background are absent on an otherwise black
screen. The user reports that pre-menu cinematics display, while menu and game
content are affected. Preserve the original game behavior and rendering; do not
substitute text, textures, or draws.

The 60 Hz requested diagnostic used NativeXRenderer with a 2560×1440 internal
render size; its window output was 2560×1378. In run `cosmic_destruct_1382`,
sampled presents found the 2560×1440 front-buffer resolve, and sampled frames
reported completed draws and resolves. Those counters do not prove pixels were
written correctly, nor that the acknowledgement screen itself was sampled.
Earlier segment hooks corrected observed malformed draw-state tracking, but the
user reports no visible improvement in the affected screen.

## Investigation

1. Reproduce the exact acknowledgement screen and record its frame range, run
   command, configuration, and logs. Keep the run open long enough to reach it.
2. Identify the draw calls and render targets for the A icon and for the missing
   message/background. Compare their shaders, vertex/index inputs, textures,
   blend/depth/scissor state, target bindings and resolve destinations. Verify
   guest packet and resource data against the actual ReXGlue/Xenos path where
   needed; distinguish unknown values from verified mismatches.
3. Trace the missing elements through target writes, resolve and presentation.
   Use bounded instrumentation or GPU capture to establish where expected
   content disappears. A draw or resolve counter alone is not pixel evidence.
4. Fix the first demonstrated integration mismatch at the nearest compatible
   seam. Preserve original guest execution and guest-visible behavior; do not
   skip unsupported work or synthesize content. Add a focused regression test
   for the proven contract.

## Verification

Build and run the focused test, then repeat the same acknowledgement-screen
diagnostic and capture logs and an authentic image. Verify the affected draw and
resource state and that the A prompt remains present. The human user decides
whether the message and background look correct. Keep menu diagnostics separate
from performance claims; do not conduct level visual checks before the project's
native 1440p / 120 FPS gate.
