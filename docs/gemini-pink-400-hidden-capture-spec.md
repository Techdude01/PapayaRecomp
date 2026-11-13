# Gemini task: locate the remaining pink flicker, entirely off-screen

## Objective and hard boundary

Identify the first rendering stage containing the pink corruption during the
first **400 NativeX presented frames (0–399 inclusive)**. Use background capture,
not desktop screenshots. **No game or launcher window may appear anywhere on
any connected display, even momentarily. Do not activate, focus, minimize, open
with LaunchServices, or bring the app to the foreground.**

Read AGENTS.md and docs/RUNNING.md first. You are authorized to add narrowly
scoped diagnostic controls, build, perform bounded hidden captures and analyze
their artifacts. Do not change renderer defaults, gameplay, user settings,
assets, drivers, or apply a speculative rendering fix. Deliver evidence and a
proposed minimal fix. Do not launch a visible run for verification.

The user still observed pink in `launcher-no-perf`, after optional optimization
switches were disabled. This weakens those switches as explanations; it does
not establish a new root cause. Gemini's tiled-clear correction is already
built in, with no toggle. First-use pipeline waiting is enabled through
`native_x_renderer_wait_offscreen_pipelines=true`. Keep both fixes active.

## 1. Audit the actual hidden path before running anything

Existing entry point: tools/run-game, named profiles in tools/run-profiles.toml.
Use a new profile `startup-pink-400-no-perf`, not the visible launcher profile.

Verified current implementation:

- tools/run-game selects VISIBLE=0, LAUNCH_MODE=process for hidden profiles.
- tools/launch-app adds `--hidden_window=true` and directly executes the bundled
  binary. Do not use `open`, `open -g`, AppleScript activation, or desktop capture.
- external/rexglue-sdk/src/ui/window_sdl.cpp creates with SDL_WINDOW_HIDDEN,
  then, for hidden_window, computes a position past the right edge of every
  connected display **before SDL_ShowWindow**. It is off-screen, not literally
  a never-shown SDL window. Check current source, resize/fullscreen and NativeX
  handoff paths for any later recenter/show/activation operation.

The user's requirement is zero on-screen appearance. Do not merely trust the
profile name or minimize the window after launch. Confirm the complete window
rectangle stays outside every display, including scaled/multiple displays.
If that guarantee cannot be established, add a diagnostic-only strict hidden
mode which keeps SDL_WINDOW_HIDDEN and never calls SDL_ShowWindow or activation
APIs. Wire it through this named profile and preserve existing benchmark/play
behavior. A never-shown window may be throttled or may not support drawable
acquisition: report that limitation, and stop rather than silently showing it.
This is a correctness capture; accepting 60 Hz throttling is fine.

If an existing game is open, do not kill it or touch its save/progression.
Prepare everything, then report the occupied-process blocker. The new run must
own a receipt/PID; shutdown may target only that owned process.

## 2. Extend the capture window correctly

Current renderer.cpp has THREE coupled 60-frame assumptions:

1. native_x_renderer_startup_capture_dir description says first 60 frames.
2. StartupCaptureFrame checks frame < 60.
3. ExecutePresent writes capture-complete.marker at frame == 59, with "60 frames".

Add a bounded diagnostic count cvar, for example
`native_x_renderer_startup_capture_frames` (default 60; validate an explicit
safe range containing 400). Use one shared count for gating and completion.
The new profile sets it to 400. Merely setting runner `frames=400` is insufficient.

Capture must begin before the FIRST resolve/present. Include frame 0; do not use
the settled benchmark window, replay-complete marker, or wait until frame 600.
No input replay is needed for the initial startup capture.

Write completion only after frame 399's required artifacts and manifest entries
are successfully persisted. A null front texture, unsupported MSAA/format,
readback error, early exit or absent image must be recorded explicitly; never
count it as a clean image. Do not mark partial capture complete.

## 3. New profile and settings

Use kind=diagnostic, startup_capture=true, visible=false, launcher_ui=false,
replay=false, fullscreen=false, frames=400, settle_frames=0,
timeout_seconds=180, minimum_draws=0, maximum_draws=10000. Keep the finite timer
and owned-process cleanup, even on capture/analysis errors. Use the pinned
KosmicKrisp driver, AC power and the existing 120 Hz setup; no display changes.
Disable Metal HUD through the managed profile/environment, and use ordinary
audio muting. Never SDL_AUDIODRIVER=dummy.

Copy the effective optional renderer overrides from `launcher-no-perf`:

```toml
cosmic_launcher = false
native_x_renderer_async_submission = false
native_x_renderer_specialize_alpha_constants = false
native_x_renderer_specialize_fetch_constants = false
native_x_renderer_specialize_float_constants = false
native_x_renderer_specialize_texture_constants = false
native_x_renderer_retain_unused_color = false
native_x_renderer_early_z_with_alpha = false
native_x_renderer_grouped_depth_prepass = false
native_x_renderer_binding_cache = false
native_x_renderer_resolve_overwrite_skip = false
native_x_renderer_resolve_to_srv = false
native_x_renderer_upload_ahead = 0
native_x_renderer_continue_bound_clears = false
native_x_renderer_wait_offscreen_pipelines = true
native_x_renderer_startup_capture_dir = "{diagnostics}"
native_x_renderer_startup_capture_frames = 400
```

Retain the other disabled candidate settings inherited from defaults. Inspect
tools/launch-app's baked arguments: effective final overrides must win. Record
the complete argv and effective values, not only the TOML profile.

Read the previous visible no-perf run's settings/artifacts and the product
preferences read-only. Match render resolution, output dimensions, AA, gamma,
VSync and guest cadence as closely as the hidden path permits. Explicitly map
these into the diagnostic profile because bypassing the launcher does not load
its preferences. Do not blindly copy the old startup-pink-capture profile: it
forces AA off and VSync, which may differ from the user's reproducer. Record
all unavoidable differences. Preserve user config files byte-for-byte.

## 4. Capture boundaries and identity

Reuse DiagnosticReadback and existing stage labels where correct. For every
frame 0–399, record:

- Color resolve source(s), immediately before resolve/copy. Capture all relevant
  resolves, with a per-frame operation sequence; never overwrite repeated ones.
- Resolved front buffer consumed for presentation (`front_guest`).
- Final composed output before submit/present (`present`), after the applicable
  AA/gamma composition. If the actual acquired drawable is distinct, identify
  and capture it too when supported; do not mislabel an intermediate as the
  displayed drawable.

For each operation/image, write JSONL metadata: frame, sequence, stage, guest
address, surface dimensions/format/sample count, host texture identity, rect,
tiling extent, guest clear flags/color, pending-clear state, actual draw result,
written state, and filename/readback status. Record enough of the resolve's
source/destination linkage to compare the SAME content across stages. Do not
compare unrelated resolves simply because they share a frame number.

The existing single-frame before_clear/after_clear probes are NOT automatically
enabled by StartupCaptureFrame. After finding the earliest suspect frame,
instrument only its relevant clear/draw/resolve chain in a separate run if needed.
Respect deferred-clear semantics: an intentional pending clear is not expected
to have modified texture memory until it is materialized before a consumer.

Existing readback supports single-sampled RGBA8/BGRA8 only. Treat other formats
as coverage gaps. If necessary, use a correct staging/resolve/conversion path
that does not change the source or invent missing contents; document it.

No sanitizing uninitialized textures, clearing everything to black, skipping
draws, clamping pink pixels, or hiding the startup frames. No guest asset edits.

## 5. Analysis and bounded investigation loop

Create an immutable initial capture, then at most TWO targeted follow-ups
(maximum three runs total). Every run remains completely off-screen and timed.
Do not build a broad flag matrix or automatically run more experiments.

Analyze all frames, including those with no suspicious pixels. Use channel-aware
RGBA/BGRA decoding. Report broad magenta candidates (for example R >= 200,
B >= 200, G <= 80), plus near-exact FF00FF counts. These are anomaly indicators,
not automatic proof: legitimate colored effects exist. Preserve originals.

For each frame/stage report pixel count, fraction, bounding box, connected
components/edge-strip shape, and relevant surface links. Save a CSV and JSON
summary. Make contact sheets and a few source/front/final comparisons around
the first suspect frame; use lossless images. Explain differences in coordinates
when source and output dimensions differ. Do not report cross-resolution pixel
counts as directly comparable.

Decision guide:

- Source already pink: inspect target identity, tiled clear coverage, actual
  first draw, partial write coverage and load/store preservation.
- Source correct, linked resolved front pink: inspect resolve rect, conversion,
  resource state and synchronization.
- Front correct, final composed image pink: inspect composition, AA/gamma and
  output coverage.
- All captured stages clean: hidden capture did not reproduce it, or corruption
  occurs after the last captured boundary. This does NOT prove the visible path
  fixed; investigate the launcher-to-NativeX handoff offline and document the
  hidden/direct-start difference. Do not launch a visible fallback.

Only follow up where the first capture points. Any added readbacks change
submission order/timing and may mask the bug. Explicitly report that possibility;
if needed, a follow-up may use lighter instrumentation of the same first 400
frames. Never use diagnostic timings as a performance result.

## 6. Artifacts, logs and completion criteria

All captures belong under their runner-owned `out/runs/<id>/`, with identity,
effective settings, logs and diagnostic output. Do not reuse old out/nxr-diag.
Keep a stable investigation journal at:

`out/pink-400-investigation/investigation.log`

Before/after each step append timestamp, exact command, run directory, exit
status, captured frame range, coverage gaps, hypothesis and next bounded action.
Also write `index.json` linking each run and its analysis. Never truncate prior
entries. Log process cleanup and whether the hidden-mode checks passed.

Budget disk before launch; raw captures can occupy multiple GiB. Stream lossless
compression if appropriate, retain every requested frame, and abort with an
explicit incomplete result if storage fails. Never silently sample fewer frames
or delete unrelated runs. Limit this investigation to 20 GiB of new artifacts.

Use CMake for compiled changes and appropriate focused tests for frame-count
gating, completion at 399 rather than 59, missing-readback rejection, and hidden
profile/argv behavior. Record dependency changes as incremental patches per
docs/rexglue-pin.md. Then inspect `tools/run-game plan startup-pink-400-no-perf`
before running `tools/run-game run startup-pink-400-no-perf`.

Final deliverable: docs/pink-400-hidden-capture-findings.md with exact build and
driver hashes, proof of the hidden path, coverage for frames 0–399, earliest
suspect stage/frame, mechanism evidence, confounders, artifact/journal paths and
the smallest proposed fix. State "not reproduced" or "inconclusive" when that
is what the evidence supports. Human review owns fine visual acceptance.
