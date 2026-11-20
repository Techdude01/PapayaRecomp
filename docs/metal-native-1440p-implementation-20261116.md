# Native Metal fixed-2x rendering: offline implementation

## Result

Native Metal now supports a startup-fixed integer render scale of 1 or 2. Scale 2 maps a 1280x720 guest scene to a real 2560x1440 host scene, with corresponding scaling of other scene attachments. Default scale 1 is preserved. The application reads the existing `native_x_renderer_resolution_scale` override: 0 retains native Metal's default 1, and explicit 1/2 select that scale. Fractional scales are rejected explicitly. The high-resolution implementation requires the GPU fast path; slow/retain-all executor modes at 2x reject rather than execute incorrect logical-size paths.

This is an offline implementation result. No game launch, new performance measurement, 180 FPS claim, display-resolution claim, or fine visual acceptance is made here.

## Changes

- `native_metal_scale.h`: bounded fixed-integer extent/rectangle mapping. Guest addresses, pitches, resolve offsets, coverage and EDRAM authority remain in logical guest coordinates.
- Guest executor: allocate scaled color/depth attachments and retained resolve textures; scale partial clears and resolve-clear rectangles; preserve guest MSAA count; expand authoritative inherited clear values to host resolution; pass scale through draw/stencil paths and normalize visibility samples by scale squared. Scale is immutable after commands begin.
- Draw/shader: scaled viewport/scissor, point-size and polygon-offset handling; pass the SDK's real resolution-scale translator arguments; mark GPU-resident scaled texture fetches in system constants. Separate shader analysis by stage AND scale, and translated shader/PSO variants by scale. Read the pinned SDK constructor and parameter-generation/memexport logic rather than importing renderer code.
- GPU color/depth resolves: retain every native host texel in the sampling texture, quantized with existing guest color/depth contracts. Scatter guest RAM at original dimensions using the representative lower-right center host texel of each 2x2 region. This is a defined supersampling projection policy; it is not a claim that original Xbox hardware had 2x resolution semantics. Endian, tiled offsets, selected MSAA sample/average, stencil and destination offsets remain intact.
- Padded producer crops and Present: crop scaled host extents, preserve per-host-pixel detail, refresh crops after generation OR backing-source change, and present the exact logical region. The startup composition oracle reads the actual high-resolution GPU source for independent CPU composition; it does not compare a supersampled source against its lower-resolution RAM projection.
- Telemetry: render_scale in result/frame records, host dimensions in GPU resolve encoder labels, scaled host pixel/texture-byte counts; guest RAM accounting stays separate. Existing approximate census packet accounting is not a hardware bandwidth measurement.
- Diagnostic identity check: cached shader lookup now verifies supplied bytes when evidence is requested, fixing an existing stale identity-test failure exposed while extending the draw suite. Fast-path cache hits keep their existing behavior.

## Consumer verification

`tools/native-metal-resolve-sampling-test.mm` now covers:

- 1x/2x scale combined with 1/2/4 MSAA depth attachments, quantized depth/stencil scatter and retained private sampling textures.
- Distinct native-depth subrectangles, checking every high-resolution sampling texel against the independent depth readback.
- Color native-detail preservation, nonzero source/destination offsets, guest tiled/endian writes and a whole-buffer guard comparison.
- Exact scaled crop extent/pixels, source replacement with unchanged sequence, generation refresh, dirty/incomplete producer rejection, invalid scale and overflow bounds, and R32Float crops.

`tools/native-metal-draw-test.mm` uses authentic captured shader/vertex data plus a controlled opposite-face sampling stimulus. It checks 3,686,400 changed pixels and passing samples and every alternating high-resolution texel at 2560x1440. This proves rasterization/detail rather than a 720p image stretched at presentation. The old standalone test's orientation assumption predated the winding correction; only the test stimulus changes. Unmodified guest commands are verified separately.

`tools/native-metal-draw-replay-test.mm` additionally runs the authentic two-draw startup sequence through fixed-2x fast-path GuestExecutor, preserving logical front-buffer metadata while observing a real 2560x1440 GPU presentation source and its expected black startup contents. It does not open or validate a display.

Final native gate: 13 suites, exact invocations and results in `out/native-1440p-offline-tests/gate-results.json`. Includes timing, EDRAM, color, resolve sampling, write watch, depth texture, guest, authentic draw replay, scene coverage, title background, state and draw contracts. App build logs are in the same directory. Existing SDK/duplicate-library warnings remain; builds succeed. Runner and timing Python suites and whitespace checks are recorded alongside them.

The early failed attempts in this directory document a missing historical fixture path, the stale opposite-winding assumption, and the diagnostic shader identity bug; they are not successful gate results. The final JSON is authoritative.

## Next runtime verification (NOT RUN)

Prepared profile: `metal-native-1440p-180-verification`.

- Same saved `out/run-inputs/heavy-scene-title-hold/input.trace`, time-clock replay and 180 Hz cap as the accepted 1x series.
- Explicit scale 2, hidden finite timeout, replay completion tail, phase captures, GPU census, normal GPU fast path.
- `tools/run-game plan metal-native-1440p-180-verification` succeeds; saved at `out/native-1440p-offline-tests/1440p-plan.json`.
- Later command: `tools/run-game run metal-native-1440p-180-verification`.

Runtime acceptance must confirm actual 2560x1440 scene attachments and resolve sampling sources, valid_capture=true / positive drawable presentation, correct replay progression and no fallback regression. Retain menu and gameplay captures for the user's fidelity judgment. Compare costs only against a same-resolution workload; a 1x-to-2x comparison is a scaling study, not a CPU optimization A/B. Pixel count is four times higher; FPS requires measurement. Fractional/dynamic scale, CPU fallback supersample fidelity, and fine full-game 2x visual correctness remain unverified/out of scope.

## CPU work handoff

The reviewed next CPU implementation specification is `docs/metal-cpu-next-offline-spec-20261116.md`, with identical plain-text copy `out/handoffs/carbon-metal-cpu-next-offline-spec-20261116.txt`. Carbon should execute that offline against the current scale-aware code, preserving all new regression coverage. Its original proposed shader keys, global encoder cache and invented tests must not be applied verbatim.
