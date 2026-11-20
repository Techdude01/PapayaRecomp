# Metal startup timing and next video-plane contract

Incremental milestone-3 progress; no completion or performance acceptance claim.
User reported visible startup imagery, with roughly 1–2 FPS despite a roughly
22 ms GPU indication. We now have measured CPU-wall attribution to distinguish
these clocks. No optimization or synchronous snapshot change was made.

## Changes

- `src/native_metal_timing.h`: scoped inclusive steady-clock timing and counts,
  per-frame snapshot bytes, completed command-buffer GPU start/end durations and
  separate timestamp-availability counts. Thread-local context is installed by
  the synchronous guest executor; inactive callers/tests do not aggregate.
- `native_metal_guest.mm`: `diagnostics/frame-timing.jsonl`, one row per completed
  Present or failed command. Records interval, guest Present FPS, top-level
  command classes, pruning/evidence, detailed child scopes and outside-executor
  elapsed time. Failed last-frame rows are explicitly incomplete.
- Draw/shader/color/depth paths: translation and compilation, pipeline creation,
  512 MB snapshots, guest texture uploads, color/depth readbacks, rectangular
  clears, CPU GPU-wait intervals, draw evidence, resolve guest writeback plus
  evidence, and post-resolve readback/evidence.
- App presenter: each `present-N/present-timing.json` separates UI dispatch
  inclusive wall time, composition, acquisition/upload/encoding/submission,
  poll/readback validation/dumps, and managed screenshot handshake time.
- `tools/metal-timing-summary`: JSON summary; skips initial frames (default 5),
  incomplete rows and screenshot-handshake frames. Does not sum nested scopes.
- Root CMake timing test plus Python summary test; triangle-list coverage test.

### Measurement limits

CPU scopes are **inclusive**: draw contains snapshot, shader work and waits;
resolve contains writeback, compilation, readback, and evidence. Do not add
parents and children. GPU execution overlaps CPU waits and uses a different
clock. Its aggregate covers executor command buffers, **not the drawable GPU
submission on the UI thread**, nor the entire process's GPU work. Missing GPU
timestamps are separately counted. UI dispatch contains composition/submission/
poll children; it also includes scheduling delays. Guest Present FPS is not
positive drawable cadence, display refresh, or a Metal-HUD-equivalent metric.

Compilation includes shader evidence and library setup in the guest translation
scope; some helper pipeline setup remains in parent/readback scopes. Resolve
writeback timing includes per-word guest writes/verification and binary evidence
writes; it does not isolate those two costs. This is intentionally a useful first
breakdown rather than falsely precise exhaustive accounting. Logging itself and
existing diagnostic readbacks perturb the run. No benchmark was run.

## Actual results

Final managed Metal run:
`out/runs/20261113T232638Z-metal-guest-startup-c663a2/`.
`timing-summary.json` was generated with `--skip 65`, selecting the final 79
complete intervals, excluding the failed partial interval and any capture waits.

| Measurement | Result |
| --- | ---: |
| Mean / median frame interval | 751.56 / 741.15 ms |
| Mean executor GPU duration | 25.95 ms |
| Mean draw CPU wall | 329.54 ms |
| Mean resolve CPU wall | 294.45 ms |
| Mean clear CPU wall | 53.95 ms |
| Mean Present CPU wall | 62.64 ms |
| Guest-memory snapshot child | 198.31 ms, 3072 MiB/frame |
| Resolve guest-writeback + evidence child | 219.01 ms |
| Shader translation/compilation child | 25.82 ms |
| CPU GPU-wait child (overlaps parents) | 106.96 ms |
| Post-resolve readback/evidence child | 21.62 ms |
| Draw evidence child | 11.41 ms |
| Pruning top-level | 8.26 ms |

This supports the reported roughly 1–2 FPS despite tens of milliseconds of GPU
work. The large costs are not solely GPU execution or shader compilation.
Future optimization targets: eliminate unnecessary capture writes before they
hit disk, reduce per-word resolve overhead while retaining correctness checks,
then separately design tracked guest-memory uploads rather than copying 512 MB
six times per frame. These are proposals, not measured speedups or permission to
remove validation. Preserve the current synchronous snapshot until explicitly
undertaking and validating that architectural change.

Earlier instrumented run `20261113T232315Z-metal-guest-startup-146bf9` had a
739.4 ms median and 25.23 ms median executor GPU duration for frames 65–134.
It predates the finer resolve child scopes.

## Runtime blocker advancement (same command, deeper validation)

Previous command 3103 failed the hardcoded four-vertex strip guard. Decode of
`VGT_DRAW_INITIATOR=0x00060084` proves **six auto-index triangle-list vertices**,
not DMA index data (`source_select=2`, primitive=4, implicit mode). Pinned
ReXGlue `src/graphics/primitive_processor.cpp` treats triangle lists and strips
as native host primitives. Metal now issues the validated count with the
corresponding primitive; malformed counts/sources still fail explicitly.

The focused draw test expands the captured strip's inline vertices to six
vertices with preserved winding and checks exact output and passing samples
against the strip. This is labeled diagnostic data, not substituted into the
actual guest. Actual runtime now passes topology validation and translation,
then fails explicitly at the next resource contract:

`shader resource layout unsupported: 6 pixel texture views, 3 samplers
(requires single fetch-0 unsigned/signed pair)`.

`diagnostics/draw-3103/unsupported-resources.json`:

| Fetch | Format | Dimensions | Pitch | Layout/endian |
| --- | --- | --- | ---: | --- |
| 0 | k_8 (2) | 1280×720 | 1280 | linear, none |
| 1 | k_8 (2) | 640×360 | 768 | linear, none |
| 2 | k_8 (2) | 640×360 | 768 | linear, none |

Three unsigned/signed view pairs, three samplers, no vertex textures. The
translated authentic PS samples tf2/tf1/tf0 and applies c253–c255 arithmetic
consistent with planar video color conversion. Shader evidence, full registers,
identity hashes and microcode are retained. No inline vertex copies exist for
this draw: its vertex fetches reference guest memory, which also needs authentic
capture for isolated replay. Plane writer/completeness, format/sign rules,
resource descriptors, and transform details remain to be validated before
implementing the next runtime seam. No video frame was fabricated or skipped.

The final run ends at 3104 recorded commands: 657 completed draws, 144 completed
Presents, 140 positive drawable presentations. It is an expected fail-closed
unsupported-contract result (`valid_capture=false`), not completed startup.
Present 434 has authentic front memory, drawable readback and actual
`window-content.png`; its positive presentedTime is `345055.95774916676`.
GPU completion, upload equality and positive presentation are recorded separately.
Alpha-versus-Vulkan and fine visual acceptance remain unproven.

## Prior EDRAM/winding fix retained

The immediately preceding work uses pinned macXenos
`GetMetalCullFrontFaceState` (`face!=0` means clockwise) and physical 80×16-sample
EDRAM word addressing. `ClearedEdram` transfers only words established by actual
GPU readback of completed guest color clears. It does not apply NativeX's black
allocation clear. Unknown/depth/draw-written footprints invalidate this narrow
clear authority. The first single-sample target inherited 921600 known texels;
the now-correctly culled first draw preserves them, while the icon/logo draw.

The initial failed run `20261113T231344Z-metal-guest-startup-f5e495` incorrectly
invalidated wrapped words from expanded virtual targets. The correction follows
macXenos canonical `wrap=false`: out-of-range virtual words do not modulo-wrap
over valid physical words. Successful runs `bce750`, `d162f4`, and `2b46b3`
followed. This is a narrow clear-history transfer, not general EDRAM ownership
for arbitrary mixed-format/MSAA draws. Full cache lifetime coherence remains a
future contract, not an established property.

## Commands / tests

```sh
cmake --build out/build/mac-arm64-release --target cosmic_destruct native_metal_timing_test native_metal_edram_test native_metal_draw_test native_metal_draw_replay_test native_metal_guest_test native_metal_stencil_test native_metal_texture_replay_test native_metal_color_test native_metal_present_test native_metal_backend_test -j 6
# Build log: out/metal-fps-final-build.log
tools/run-game plan metal-guest-startup
tools/run-game run metal-guest-startup
tools/metal-timing-summary out/runs/20261113T232638Z-metal-guest-startup-c663a2 --skip 65
python3 -m unittest discover -s tools/tests -p 'test_*.py'
tools/run-game plan vulkan-default-regression
tools/run-game run vulkan-default-regression
git diff --check
```

All focused regressions pass; exact argv/status/logs are in
`out/metal-fps-final-regressions/results.json`. Includes new timing test, EDRAM,
stencil, replay, strip/list sampling, guest, color, present, real backend drawable
and both authentic textured draw replays (432 and 900). All 77 Python tests pass.
`git diff --check` passes. Source hashes: final run `timing-source-hashes.json`.

Default-Vulkan nonbenchmark regression:
`out/runs/20261113T232841Z-vulkan-default-regression-c801d4/`:
60 contiguous rows, 285–286 draws, zero failed/compiling/mismatched, valid capture.

No benchmarks, commits, uploads, dependency changes or sibling edits. Vulkan
defaults, accepted AA/vertex settings, original PPC and FSR 3.1 policy unchanged.
Visible runs remain unlimited; managed hidden Metal timeout remains 180 seconds.
