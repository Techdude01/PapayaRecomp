# Route v3 replay and capture result — 2026-10-28

The existing sibling `tools/replay-ben` now defaults to `ben-v3`, 90 Hz guest
video mode, and verification frame 4500. The selected v3 recording is
`26ee0dc58432418bb169c0fd32d99e03`, validated against SHA-256
`704339bf01f16754674161dba21ba50f43842388c2e211fcb59e8e45667f978f`.
Its profile is `.gpu-bridge/routes/ben-v3.json`; older route profiles remain
available with `--route`. No automatic human visual acceptance is recorded.

The launch TOML retains `video_mode_refresh_rate = 90.0` after cleanup, so
ordinary launches retain the requested refresh setting too. This changes
guest-visible vblank frequency, not physical display refresh. Clock scaling
was not changed.

## Requested diagnostic pass

Job: `ad13272c66b84d31964ed85f58d51ddf`.

**Nine FPS-watermarked images** were saved at frames 500, 1000, 1500, 2000,
2500, 3000, 3500, 4000, and 4500. Only **4500** is designated for verification.
The others are diagnostics, not additional visual acceptance frames.

- [Verification frame 4500](../out/replay-v3-20261028/diagnostic/verification-frame4500.ppm)
- [All nine diagnostic frames](../out/replay-v3-20261028/diagnostic/periodic-captures/)
- [Receipt](../out/replay-v3-20261028/diagnostic/run-receipt.json)
- [Summary and image hashes](../out/replay-v3-20261028/diagnostic/summary.json)

The run used original retail inputs, native 1× 1280×720 guest output, hidden
and muted, with async submits, hoisting, C5 and presenter skipping ON.
It ended at the requested frame with outer and nested cleanup verified.
The full v3 trace is 7490 polls; replay completion was false at frame 4500.
This is an intentionally bounded prefix of v3, not a completed-route claim.

The audit contains 1500 contiguous frames, 3000–4499. Average draws differ
substantially across its 500-frame portions (1302.95, 607.53, 548.58), so this
is not a single stable scene. Its swap/GPU means (14.815/14.661 ms) include
periodic diagnostic capture overhead and must not be credited as a speedup.
No face/body/eye acceptance was made.

Exact command used, from the project root:

```sh
uv run --no-project ../cosmicR-gpu-runner/tools/replay-ben \
  --fps-audit --fps-audit-start 3000 --fps-audit-end 4499 \
  --capture-frame 4500 --capture-every 500 --refresh-rate 90 \
  --scissor-render-area --present-skip-unchanged \
  --plugin-source ./out/cosmic-compat-probe/build/librexgpu-xenos.dylib \
  --env MVK_CONFIG_SYNCHRONOUS_QUEUE_SUBMITS=0 --duration 240
```

`--capture-every` defaults to zero to avoid routine capture overhead. Capture
files are kept in a unique per-run folder, with paths and hashes in the receipt.
The selected target remains the only bridge verification capture. The runner
now stages the current build by default instead of selecting an older SDK
Release plugin. Source/plugin backups remain in `out/replay-v3-20261028/`.

Implementation adds default-disabled periodic capture scheduling and an
explicit output directory to the existing GPU provenance path. The schedule
regression passed 13 assertions and its registered CTest. Builds used the
official CMake targets; the GPU plugin passed strict signature verification.

## Continued Option C investigation

Three additive CSV counters distinguish isolated and overlapping reuse
failures. Existing reason counters remain unchanged and may overlap. No
rendering dependency, attachment, or required pass was removed.

Follow-up job: `ba344372be864e8fbbe3d4a8c09defc0`, same v3/90 Hz settings,
periodic capture OFF, verification frame still 4500, measured frames 4000–4499.

| Quantity | Mean/frame |
| --- | ---: |
| Draws | 545.242 |
| Successful resolves | 17 |
| Main passes | 47.636 |
| Transfer passes | 31 |
| Barrier breaks | 33.812 |
| Framebuffer-change rejections | 26.426 |
| Color-growth rejections | 9.720 |
| Depth-growth rejections | 2.990 |
| Attachment growth as the only reuse failure | **0** |
| Growth overlapping framebuffer change | **12.710** |
| Framebuffer change as the only reuse failure | **8.720** |
| Shared-memory hoist fallbacks | 1.084 |

The audit covered 500 contiguous frames; cleanup was verified at both levels.
Replay remained incomplete at the requested endpoint. Swap/GPU mean values
were 13.424/13.363 ms; these are diagnostics, not an accepted comparison
against the earlier capture-heavy mixed-scene pass.

[Attribution evidence](../out/replay-v3-20261028/attribution/) includes CSV,
receipt, logs, summary and the frame-4500 verification image. All ten parser
tests passed after adding support for the appended counters.

### Implication for the next optimization

Simply loosening the color/depth reuse clauses has no isolated target in this
interval. The SDK framebuffer cache key includes the render-pass key, used
attachments, EDRAM bases and pitch. Its pipeline dynamic-rendering formats
also derive from that render-pass key. A different framebuffer pointer cannot
be treated as equivalent merely because its dimensions match.

The next Option C contract is to establish actual attachment/image-view and
pipeline-format compatibility across the 8.72 framebuffer-only and 12.71
growth-plus-framebuffer transitions. Real render-to-texture dependencies stay
intact. Inspecting these transitions comes before any wider reuse change;
there is no measured justification yet for a blind full-attachment superset.
Options D and transfer pruning still require liveness/overwrite evidence.

No new gameplay optimization is claimed by this capture/attribution work.
The bridge was idle afterward, and the requested 90 Hz setting remains saved.
