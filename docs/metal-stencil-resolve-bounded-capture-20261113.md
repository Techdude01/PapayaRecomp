# Stencil-only draw + 1× depth resolve in actual guest; bounded Metal evidence

Incremental milestone-3 progress. Milestone 3 is **not** complete. No title,
menu or gameplay claim. Human visual acceptance is still required. RGB agreement
does not establish alpha correctness.

## Implemented (previously undocumented)

- `src/native_metal_draw.{h,mm}` `ExecuteStencilDraw`: the observed depth-only
  EDRAM draw (no PS executed, depth test off, stencil Always/Replace, masks 0xFF,
  auto-index 3-vertex triangle list). It uses the authentic translated VS,
  captured inline vertices and an already-initialized D24S8 (host D32F_S8)
  target. Anything outside this fails explicitly, and so does any change to
  guest depth.
- `src/native_metal_depth_resolve.mm`: single-sample depth/stencil readback
  alongside the existing MSAA path.
- `ResolveDepth` accepts 1× implicit sample selection (flags `0x4`) and
  retains the 2× explicit sample-0 path (`0x14`). This follows pinned ReXGlue
  `SanitizeCopySampleSelect`.
- Focused evidence: `out/metal-stencil-resolve-green/`. Vulkan oracle:
  `out/metal-stencil-final-vulkan-oracle/` (packed bytes matched exactly for
  stencil refs 0 and 0xA7).

## Bounded diagnostic capture (this session)

The cause of the disk problem was **not** draw-input snapshots: across 40 draws
they totalled 3.9 MB. Run `29e12e` reached 4.3 GB because of repeated bulky
dumps:

| Dump | Size |
|---|---|
| `present-N/` drawable `.bgra`, `.ppm` and front buffer (~41 MB each) | 1.6 GB |
| `post-resolve-*` | 1.2 GB |
| `color-resolve-*` and `depth-resolve-*` `.packed`/`.writes` | 1.07 GB |
| Draw before/after targets | 288 MB |
| Clears | 141 MB |

That run's disk filled at Present 398 (`drawable.ppm` write failed).

Change (`src/native_metal_guest.{h,mm}`, `src/cosmic_destruct_app.h`):
- After a command **succeeds**, its bulky per-command files are deleted unless
  it is among the first 4 commands of its kind.
- These are always kept:
  - the failing command's files, because pruning never runs on failure;
  - any Present with `window.png` or `window-positive.png`, because capture
    completes synchronously inside the presenter;
  - all JSON, `draw-input-N/`, shaders, the gamma table and `guest-commands.jsonl`.
- Validation still runs on the actual bytes before pruning. GPU readback
  comparison, sentinel checks and write masks are unchanged. The synchronous
  512 MB guest-memory snapshot is unchanged and unoptimized.
- Opt-out: `--native_metal_guest_retain_all=true` (default false).
  `metal-guest.json` records `evidence_retention`, `pruned_files` and
  `pruned_bytes`.

Result: the new run used 272 MB instead of about 4.4 GB (942 files and
4.59 GB pruned during the run).

## Actual managed run

`out/runs/20261113T221802Z-metal-guest-startup-2b139b/`
- 433 commands, 46 draws, 41 Presents completed, 40 positive presentations.
- Seq 413–416: four stencil-only draws completed.
- **Seq 418: single-sample 1024×1024 D24S8 depth resolve completed in the
  actual guest.** Dest base `0x0D820000`, dest_info `0x302`, pitch
  `0x04000400`, flags `0x4`. This is the first combined actual-guest
  confirmation of the fix.
- Seq 419–431: further clears and color/depth resolves, Present 425 path,
  FrameEnd 430 and draw 431 all completed. Draw 431 recorded 0 passing samples
  and 0 changed pixels on an initialized target, which is accepted per the
  existing rule.
- Positive display evidence, `diagnostics/present-18/`:
  - `presentation.json`: GPU completed, readback matches upload,
    presentedTime=340928.86, outcome "displayed".
  - Actual window capture: `window-positive.png`. Receipt
    `metal-positive-window-capture.json` (rc 0, exists).
  - Authentic front buffer `front-buffer.rgba` with `contract.json`; drawable
    readback `drawable.bgra` and `drawable.ppm`.
  - First-callback zero-time capture: `present-8/window.png`.

GPU completion and positive presentation are recorded separately, as before.
This run was not separately RGB-compared to Vulkan. That agreement is
established only for the earlier run (`2c235f`, Present 18).

## Next genuine unsupported contract

Seq 432: `texture fetch outside resolved RGBA8 2D contract`.

| Item | Value |
|---|---|
| PS | `tfetch2D r0, r0.xy, tf0; mul oC0, r0, r1` (same PS hash as draw 431) |
| Target | RGBA8 1280×720 (`0x40008350`) |
| Fetch 0 words | `81024802 0FB37054 0007E03F 00280D10 00000043 0FB3BA00` |
| Decoded | 2D, tiled, **format 20 = `k_DXT4_5`**, endian 1 (8-in-16), base `0x0FB37000`, 64×64, pitch 128, mip data present |

No resolve wrote this address, so this is a guest-memory (CPU-loaded) BC3
texture. The next seam is guest-texture upload (untile, endian, DXT4_5→BC3 and
mips) per ReXGlue `TextureCache` / `texture_util`. It is not implemented, and
the draw was not skipped. Mip/filter state and signed views still need to be
decoded before implementation.

## Regressions (all pass, post-change build)

```sh
cmake --build out/build/mac-arm64-release --target cosmic_destruct native_metal_stencil_test native_metal_draw_replay_test native_metal_draw_test native_metal_guest_test native_metal_color_test native_metal_present_test native_metal_backend_test -j 6   # log: out/metal-bounded-capture-build.log
out/build/mac-arm64-release/native_metal_stencil_test out/runs/20261113T214246Z-metal-guest-startup-f5b50e/diagnostics out/metal-bounded-stencil-regression
out/build/mac-arm64-release/native_metal_draw_replay_test out/runs/20261113T192409Z-metal-guest-startup-44b7da/diagnostics out/metal-bounded-replay-regression
out/build/mac-arm64-release/native_metal_draw_test out/runs/20261113T185914Z-metal-guest-startup-f66590/diagnostics out/metal-bounded-draw-regression
out/build/mac-arm64-release/native_metal_guest_test out/metal-bounded-guest-regression
out/build/mac-arm64-release/native_metal_color_test out/metal-bounded-color-regression
out/build/mac-arm64-release/native_metal_present_test out/metal-bounded-present-regression
out/build/mac-arm64-release/native_metal_backend_test        # real drawable presentation
python3 -m unittest discover -s tools/tests -p 'test_*.py'   # OK
tools/run-game plan metal-guest-startup
tools/run-game run metal-guest-startup                        # 2b139b, log out/metal-bounded-run.log
tools/run-game run vulkan-default-regression                  # a6fbe9, log out/metal-bounded-vulkan-regression.log
```

Default-Vulkan nonbenchmark regression
`out/runs/20261113T221919Z-vulkan-default-regression-a6fbe9/`:
- 60 contiguous rows, 286–287 draws, 0 failed, 0 mismatched, 0 compiling.
- Valid capture.

Timings are not benchmark evidence.

## Assumptions / limits

- Retention assumes the first 4 commands per kind plus captured Presents are
  sufficient for replay tests. Existing tests consume only early sequences and
  `draw-input-*`. Use `retain_all` when a later command's bulk data is needed.
- The stencil path covers only the observed Always/Replace untextured contract.
- Alpha versus Vulkan is still unverified, and fine fidelity needs the user's
  visual verdict.
- Vulkan defaults, AA/vertex settings and the FSR 3.1 policy are unchanged.
- No benchmarks, commits, uploads, dependency changes or `../cosmic` edits.
