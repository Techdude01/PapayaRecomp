# Startup pink: 400-frame off-screen capture findings

## Result

**Reproduced at frame 0; exact first-draw mechanism remains inconclusive.**
The presentation-linked resolve source is already uniformly RGB `FF00FF` after
an issued draw. Resolve destination and consumed front buffer have byte-identical
RGB content. Final composition preserves the pink, with black side bars.
Frames **1–399** contain zero broad, near-exact or exact magenta candidates across
all captured color boundaries. This is not proof that the visible launcher flicker,
later transformation strip, or any fine-fidelity issue is fixed.

No speculative rendering fix was applied. The three conservative attempt
reservations are exhausted; no follow-up or visible fallback was launched.

## Hidden-path audit and user override

The initial audit found that existing `hidden_window` is off-screen-but-shown,
not a never-shown invariant. The user subsequently explicitly requested that
existing path and rejected a new never-shown mode. Temporary strict-mode work
was reversed to saved pre-agent SDK contents, retaining unrelated local changes.

- The named `startup-pink-400-no-perf` profile selects `VISIBLE=0`,
  `LAUNCH_MODE=process`, `START_LAUNCHER=0`, `hidden_window=true`, and
  `fullscreen=false`. Final argv and environment are checked before execution.
- `tools/launch-app:201–225` deduplicates diagnostic scalar arguments,
  checks effective settings, then directly executes the bundle binary. This
  branch does not use LaunchServices, `open`, AppleScript activation, or screenshots.
- `external/rexglue-sdk/src/ui/window_sdl.cpp:188–201` computes the maximum
  connected-display right edge and moves the window to `(right_edge + 64, 64)`
  before `SDL_ShowWindow`. For successful positioning, the entire window begins
  to the right of all display rectangles. It is deliberately shown off-screen.
- The audited NativeX handoff reuses the existing NSView/swapchain; no handoff
  recenter/show operation was found. Launcher UI and fullscreen paths are disabled.

**Limit:** SDL positioning success/actual global window bounds were not independently
measured during the run, and the existing show path can activate the application.
This is the user-authorized existing off-screen path, not proof of the original
stronger never-shown/no-activation guarantee. No desktop capture was taken.
The initial contrary audit and later override are retained in the journal.

## Attempts and ownership

All directories below are under `out/runs/`:

| Attempt | Directory | Result |
| --- | --- | --- |
| 1 | `20261111T175426Z-startup-pink-400-no-perf-3fcf12` | CLI11 rejected duplicate `--window_width`; exited before capture. PID 9488; no images. |
| 2 | `20261111T175522Z-startup-pink-400-no-perf-398da8` | Launcher Bash process-substitution parsing failed before game execution; no game receipt/images. |
| 3 | `20261111T175623Z-startup-pink-400-no-perf-9a1dba` | Complete capture, frames 0–399; owned PID 9775 stopped. |

Attempt 1 was diagnostic argument plumbing, not a pink observation. A diagnostic-only
last-value-wins argv filter removed duplicate scalar options. Attempt 2 was corrected
by using a direct Python heredoc plus a NUL-separated argv file instead of heredoc
inside process substitution. The exact final shell block was exercised offline,
including paths containing spaces. These are launch/capture fixes, not rendering fixes.

The successful run used the finite 180-second budget and completed in about 49 seconds.
No preexisting game process was killed. Per-run launch receipts, logs, manifests,
failed statuses and cleanup entries are preserved.

## Build, driver and settings

Successful run identity is contemporaneous, not reconstructed from later builds.
Full argv/effective values are in `launch.json`, `manifest.json`, and
`diagnostics/effective-argv.json` inside attempt 3.

| Component | Revision or SHA-256 |
| --- | --- |
| Root checkout | `main`, with preexisting uncommitted work; not a clean-release build |
| ReXGlue SDK HEAD | `f7fb39e7482c2f38fbd5ea962356947e7e743d21` plus local changes |
| NativeX HEAD | `978391770e0e5664a7bc87e61d91ba4025a38b1a` plus local changes |
| DiligentCore HEAD | `28f889cdae871ab894142bb96b850f1c68d4de0a` plus local changes |
| Signed `cosmicR` | `f062541729df26e681fa51ab52212822b5d74f739940a335e02885c2cca09c3f` |
| Signed `librexruntime.dylib` | `6162d5a3d0062541b16d4153f321157220184e3813a4f984007f70edabb2c58d` |
| Signed `librexgpu-xenos.dylib` | `402b144d88339277d743333130254ebacd87966c3068bf47428ad8c00d0427c1` |
| Signed `libvulkan.1.dylib` | `495b9978060bd61b62f6adf23bd4cc842f9bca00331c590bc33012e5819a8454` |
| KosmicKrisp revision | `1bf320f5e9a72f5bd0ed4e311979feba1f5d8f5a` |
| KosmicKrisp library | `12fd99ce3ed46c6d6a3233e274ae7d74ef5440358c34d0e446fa26a8b37e0f17` |
| Runtime config | `1e1fed087a9630dd1a5c12218e657a6e3d7cf6eab35531ab8816717636bd3262` |
| Verified user XEX | `4e8c3b121081ce26fd3ec61f28e935951a755d7015ae42e23a2c7899b730dd89` |

The loaded driver reported Mesa 27.0.0-devel `git-1bf320f5e9`; no MoltenVK fallback
was observed. The driver artifact's existing provenance does not claim a fully
reproducible build environment. Unsigned inputs and packaging hashes are retained
separately in `build-identity.json`/the manifest.

- 1× internal 1280×720, SMAA, bilinear unsharpened output scaling, guest 256-entry
  gamma table, FIFO/VSync, requested guest refresh 120 Hz.
- Output requested 2560×1440; actual windowed capture **2560×1378**. The earlier
  visible no-perf reproducer was fullscreen 2560×1440. This difference is explicit.
- AC power, existing 120 Hz displays; no new display setup. Existing launch-app
  Game Mode reassertion remains unchanged.
- All requested optional no-perf overrides are false/zero; pipeline waiting is true.
  Gemini's existing tiled-clear/actual-draw fixes remain built in.
- Metal HUD disabled, guest FPS overlay disabled, ordinary audio mute, no dummy
  audio driver, no replay, no launcher UI.
- An empty `native_x_renderer_attribution_dir=` in the earlier launcher argv
  consumed a following option. This redundant empty option is omitted here.
  No attribution capture is enabled.
- Preferences and backup remained byte-for-byte unchanged; recorded SHA-256:
  `eb7a5c6b88b5b6c15d0bdf268b3fb8e044dbe5c18386281373d08ed9b97d53da`.

## Coverage and analysis

`diagnostics/capture.jsonl` records frame/sequence, guest/host surface identity,
resolve operation and rectangles, pending clear state, actual draw result,
written version, image filename/status, and distinct host `present_index`.
The completion marker follows checked image persistence, manifest sync, all required
coverage, and return from host Present for frame 399; it is not display visibility proof.

| Stage | Original images | Covered frames |
| --- | ---: | ---: |
| Resolve source | 1,918 | 400 |
| Resolve destination | 1,918 | 400 |
| Consumed `front_guest` | 400 | 400 |
| Composed `present` | 400 | 400 |
| Acquired swapchain | 0 additional; 400 `same_image` identity records | 400 |

Total: **4,636 original PPMs**, no recorded required color-boundary gaps. On this
direct path the composed target is the acquired Diligent/Vulkan backbuffer:
frame-zero present and swapchain both have host ID **10**. Thus the swapchain
aliases the present readback rather than requiring a duplicate file. All 400 alias
identities were checked against corresponding present dimensions and host IDs.
No distinct post-driver CAMetalDrawable/Cocoa compositor image was read back;
these artifacts do not independently exclude corruption after Vulkan presentation.

Analysis scans every original image, including clean frames, using RGB PPM output
from channel-aware RGBA8/BGRA8 decoding. Broad threshold: R/B ≥200, G ≤80;
near-exact: R/B ≥252, G ≤3; exact: RGB FF00FF. Components use four-neighbor
connectivity. CSV/JSON include per-image counts/fractions, bounds, component counts,
edge contact/strip indicators, copy-ROI counts and identity links for each frame/stage.
Swapchain rows explicitly reuse matched present-image metrics.

### Frame-zero evidence, in operation order

| Sequence / stage | Texture identity / linked operation | Exact pink | Bounds (inclusive) |
| --- | --- | ---: | --- |
| 2: partial destination | source 86 → destination 112; operation 1, guest `0x0EC80000` | 430,080 / 921,600 (46.667%) | `(0,384)–(1279,719)` |
| 4: completed destination | same destination 112; operation 3 | 0 | none |
| 5: draw record | target 233, guest surface `0x40008350`; draw result true | no draw readback | unknown |
| 6: resolve source | source 233 → destination 339; operation 6 | 921,600 / 921,600 (100%) | `(0,0)–(1279,719)` |
| 7: resolve destination | destination 339; guest `0x0F018000`; operation 6 | 921,600 / 921,600 (100%) | full frame |
| 8: consumed front | host 339; link frame 0, operation 6 | 921,600 / 921,600 (100%) | full frame |
| 9: final composed output | host 10; 2560×1378 | 3,374,722 / 3,527,680 (95.664%) | `(55,0)–(2503,1377)` |
| 10: acquired swapchain | host 10; present index 0; same image | same as sequence 9 | same image |

All pink-containing images have one connected component; the partial destination
touches left/right/bottom, the full source touches all edges, and composed pink
touches top/bottom with black side bars. The band is too thick for the analyzer's
thin-edge-strip heuristic; bounds/shape are reported rather than calling it a strip.

**The chronological earliest pink is not the presented-chain origin.** Sequence 2
copies only `(0,0,1280,384)`; its pink is entirely outside that ROI, with **zero pink
copied pixels**. The second copy covers `(0,384,1280,336)` and the destination is
then clean. Clearing the entire destination would hide undefined unused storage,
not explain this later full-frame pink.

**The earliest presentation-linked pink is sequence 6, before resolve.** That
source has no pending clear, written version 7, last draw sequence 5 and draw=true.
Its clear color metadata `(0,0,0,0)` belongs to the resolve's clear-after request,
not evidence that target 233 was cleared before the draw. Last explicit clear
sequence for target 233 is absent (`-1`). The frame-start clear targets a different
tiled/MSAA surface; EDRAM base equality alone does not establish shared host storage.

The first draw's runtime summary reports one draw issued, zero failed/translation
skips, and one offscreen pipeline wait. It reports two resolved texture bindings
and zero placeholders. Pipeline waiting therefore worked in this capture; an
issued draw still does not prove surviving fragment writes or correct sampled content.
See `logs/cosmic_destruct_054.log:238–275`, `capture.jsonl:6–11`,
`renderer.cpp:1123–1144`, and `draw.cpp:1580–1675` under the NativeX source directory.

Source, linked destination and front RGB bytes are identical for frames 0, 1 and 2;
`analysis/comparisons.json` records hashes. Final output is larger/aspect-boxed:
absolute coordinates and counts must not be equated across 1280×720 and 2560×1378.
Uniform magenta is invariant under R/B swapping; this does not validate general
resolve channel conversion for non-symmetric colors.

## Minimal repair proposal and remaining uncertainty

**No specific rendering patch is justified yet.** The smallest justified target
is the first non-tiled draw into host target 233, before operation 6, not resolve,
SMAA, gamma, or the final presentation compositor. Ranked falsifiable possibilities:

1. **Target identity/coverage:** the issued draw leaves undefined target contents
   because scissor, viewport, masks, depth/discard, or EDRAM alias selection exclude
   writes. Prediction: first-draw state plus before/after target readbacks show
   missing surviving writes despite draw=true.
2. **Sampled input/binding:** the first draw samples incorrect resolved content,
   including the uncaptured depth/packed path. Prediction: the two actual SRVs and
   shader-consumed regions identify pink before it reaches target 233.
3. **Load/store/resource-state loss:** valid contents are discarded or not preserved
   at the first target bind/consumer. Prediction: before/after binding/submit evidence
   shows correct content becoming invalid without the guest requesting that change.
4. **Shader translation:** the issued shader produces pink despite correct inputs
   and coverage. Prediction: captured shader identities/state and a minimized
   execution disagree with the original guest operation.

A separately authorized follow-up should probe only frame 0's draw sequence 5:
actual shader hashes, viewport/scissor/masks, SRV identities, and before/after target
contents. If a guest-requested clear or earlier EDRAM write is demonstrated to
belong to this same storage, the minimal fix is to preserve/map that observed
write at the target-selection/first-bind seam, respecting its rectangle and aspects.
If sampled input is wrong, repair that specific binding/resolve-consumer seam instead.
These are **conditional proposals, not established fixes**; there is no evidence
supporting a blanket allocation clear or another forced pipeline wait.

There is no before-first-draw image or per-fragment write evidence in the completed
capture. No depth-source image was captured. No further run was performed after
using all three reservations. Readbacks change command submission, attachment binding
and timing, so a race may be altered. Direct startup bypasses launcher handoff, and
no human fine-visual verdict or performance claim follows from this diagnostic.

## Artifacts and verification

Stable journal/index:
`out/pink-400-investigation/investigation.log` and `index.json`.
Successful run:
`out/runs/20261111T175623Z-startup-pink-400-no-perf-9a1dba/`.

Within that run:

- `diagnostics/capture.jsonl`, `capture-complete.marker`, every original PPM.
- `summary.json`: capture completeness; `analysis/summary.json` and
  `analysis/stage-images.csv`: all-frame/stage metrics and identities.
- `analysis/pixels.csv`, `images.tsv`: original pixel scan and input manifest.
- `analysis/frame000-source.png`, `frame000-destination.png`, `frame000-front.png`,
  `frame000-present.png`; corresponding native-resolution lossless PNGs for frames 1–2.
- `analysis/frame000-partial-destination.png` and `frame000-completed-destination.png`.
- `analysis/contact-sheet-frames000-005.png`: rows 0–5; columns source/front/present.
  Thumbnails use nearest-neighbor sampling, with layout in `contact-sheet-layout.json`;
  original-resolution PPM/PNG comparisons remain lossless and unchanged.
- `analysis/comparisons.json`, `summarize.py`, build/analysis logs; launch/build/config
  identities, runtime logs and actual receipt.

New investigation artifacts total approximately **14.87 GiB**, below 20 GiB;
originals and failed-run evidence were retained. No uploads, installs, commits or
pushes were performed. Unrelated dirty work was preserved.

Build/verification commands, recorded in the journal:

```sh
cmake --build out/build/mac-arm64-release --target cosmic_destruct native_x_startup_capture_test -j 6
out/build/mac-arm64-release/native_x_renderer/native_x_startup_capture_test
python3 -m unittest discover -s tools/tests -p 'test_*.py' -q
bash -n tools/launch-app
bash -n tools/package-app
tools/run-game plan startup-pink-400-no-perf
cmake --build out/build/mac-arm64-release --target pink_pixels -j 6
out/build/mac-arm64-release/pink_pixels out/runs/20261111T175623Z-startup-pink-400-no-perf-9a1dba/analysis/images.tsv out/runs/20261111T175623Z-startup-pink-400-no-perf-9a1dba/diagnostics out/runs/20261111T175623Z-startup-pink-400-no-perf-9a1dba/analysis/pixels.csv
python3 out/runs/20261111T175623Z-startup-pink-400-no-perf-9a1dba/analysis/summarize.py
```

All **32 offline tooling tests** passed. Focused C++ tests check frame 0/399 gating,
completion only after 399 rather than 59, missing-readback/persistence rejection,
and the default 60-frame contract. Offline shell tests exercise the actual final
argv block without launching; summary tests reject absent images and mismatched
swapchain aliases. Runtime capture completeness is separate from those tests.

The diagnostic dependency delta is preserved in
`patches/nativex-startup-pink-400-diagnostics-20261111.patch` (SHA-256
`f7b4eef02ec9737e5cf05bafc1e23537b690f6cfb2c7069d5b40ca578c02f310`),
reverse-applicability checked without applying. Baselines, provenance and
`docs/rexglue-pin.md` distinguish this incremental diagnostic delta from earlier
correctness changes. No new strict-window SDK mode remains.
