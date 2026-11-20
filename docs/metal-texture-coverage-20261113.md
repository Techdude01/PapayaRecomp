# Metal guest textures: runtime progress, but coverage regression exposed

Milestone 3 remains incomplete. Guest-memory DXT1/BC1 and DXT4_5/BC3 uploads
execute, but **the loading icon and logo do not render in the actual Metal
startup**. A positive drawable callback still presents black. Do not interpret
more accepted commands as visual progress.

## Current evidence

Final build: `out/metal-texture-final-build.log` (root CMake, success).
Final managed Metal run:
`out/runs/20261113T230520Z-metal-guest-startup-f0757d/`.

- The runner stopped this hidden diagnostic at its 60-second timeout, exit 1;
  `valid_capture=false`. It did not stop at an unsupported-format contract.
- Last completed-Present summary: 2,125 commands, 437 draws, 107 completed
  Presents, 104 positive drawable presentations. Command log continues through
  sequence 2149 completed; Present 2150 was in progress at termination.
- 67 guest-texture draws have zero passing samples and zero changed pixels.
- Retained raw front buffers (including pending Present 2150) are all black RGB,
  alpha zero. `texture-coverage-audit.json` contains the measured census.
- `diagnostics/present-28/`: authentic `front-buffer.rgba`, `contract.json`,
  actual `drawable.bgra`/`drawable.ppm`, `presentation.json`, and actual window
  screenshot `window-positive.png`. GPU completion/readback equality are
  separate from the positive presentedTime `343765.6539269584`.
  `metal-positive-window-capture.json` records the capture receipt.
- Size: 328 MiB. Retention pruned 17,632,729,815 logical bytes during execution.
  The policy bounds the large old dumps, not all metadata or newly added texture
  dumps indefinitely. Do not enable unlimited bulk retention for routine runs.
- `texture-source-hashes.json` records the implementation, tests and relevant
  active NativeX source identities.

Earlier intermediate runs, retained:

| Run | Result |
| --- | --- |
| `20261113T222909Z-metal-guest-startup-02aad2` | BC3 upload accepted; stopped at sequence 900, format 18 (DXT1). 154 draws, 59 Presents, 57 positive presentations. |
| `20261113T223545Z-metal-guest-startup-e2c5b4` | BC1 also accepted; hidden timeout. 101 completed Presents / 100 positive in last summary. Authentic raw texture inputs used by replay tests below. |

## Implementation verified

`src/native_metal_draw.mm` uploads observed tiled, unsigned 2D DXT1/DXT4_5
textures directly from guest physical memory. Uses pinned ReXGlue
`GetSubresourcesFromFetchConstant`, `GetGuestTextureLayout`,
`GetPackedMipOffset`, `GetTiledOffset2D`, `FormatInfo::bytes_per_block` and
`texture_conversion::CopySwapBlock`. Host formats follow the SDK Vulkan cache:
BC1_RGBA and BC3_RGBA. It does not decode compressed data into invented pixels.
Mip views, fetch swizzle, filter and sampler state feed the authentic translated
VS/PS. Devices lacking BC support fail explicitly.

Observed inputs:
- Sequence 432: 64×64 DXT4_5, physical base `0x0FB37000`, mip address
  `0x0FB3B000`, levels 0 and 1, pitch 128, tiled, endian 8-in-16,
  unsigned RGBA swizzle, linear min/mag and point mip filtering.
- Sequence 900: 1280×720 DXT1, base `0x0CF3F000`, pitch 1280, tiled,
  endian 8-in-16, no mip chain.

No executed resolve at those bases was observed. **This is not proof of the CPU
writer or its completeness.** Metadata now states that CPU write provenance is
unverified. All-zero BC blocks are counted, not rejected as necessarily invalid.
Raw level extents and host-linear compressed bytes are retained for re-derivation.
Evidence write failures are explicit. The synchronous 512 MB guest draw snapshot
is unchanged.

A review found and corrected a packed-tail origin bug in the new helper: if
`packed_level == 0`, only the base level uses `base_address`; subsequent levels
use `mip_address` even though their stored-level index is zero. Origin arithmetic
now stays 64-bit before the physical-memory bounds check. This case is **not
covered by the two observed runtime textures** and still needs a focused
nonzero-tail-content regression before claiming general packed-mip support.

The overlap check against resolved RGBA textures is conservative and incomplete
for arbitrary tiled extents; general resource lifetime/aliasing remains unproven.
No address was patched and no alias was assumed to manufacture output.

## Tight coverage reproduction

New root-CMake target: `native_metal_texture_replay_test`.
It restores captured registers, programs, inline vertices and raw guest texture
extents, then calls production `ExecuteDraw`. The remaining physical snapshot is
zero only in this isolated test, not substituted into the game. It compares the
re-uploaded compressed bytes with the captured bytes. Its altered-culling cases
are diagnostic variants, **never production rendering or display evidence**.

`out/metal-texture-432-red/results.json`:

| Variant | Passing samples | Changed pixels |
| --- | ---: | ---: |
| Authentic state | 0 | 0 |
| Only culling disabled | 6912 | 4855 |
| Only front-face bit reversed | 6912 | 4855 |

`out/metal-texture-900-red/results.json`:

| Variant | Passing samples | Changed pixels |
| --- | ---: | ---: |
| Authentic state | 0 | 0 |
| Only culling disabled | 921600 | 921600 |
| Only front-face bit reversed | 921600 | 921600 |

The test exits 1 on the actual missing coverage; it is an intentionally retained
**red regression**, not a passing feature test. Its modified-state output cannot
establish correct alpha, fine filtering, visual acceptance, or a completed frame.

Hypotheses separated: geometry/constants or clipping would remain absent without
culling; sampling/blending cannot explain the zero passing-sample count for this
PS (no discard); changing only culling restores both expected rectangle coverage
and destination effect. Thus front-face classification is the immediate cause.

## Independent Vulkan coverage oracle and important correction

New target `native_coverage_vulkan_oracle` translates the authentic guest VS with
ReXGlue SPIR-V, packs its actual constants and inline data, and measures occlusion
on a depth-only target with no fragment stage. This isolates raster coverage; it
is **not** a full color/texture oracle. The primary case uses active NativeX
`front_counter_clockwise = !mode.face`; inverted/no-cull variants are labeled.

| Captured draw | Active NativeX rule | Inverted front rule | No cull |
| --- | ---: | ---: | ---: |
| 432, loading icon | 6912 | 0 | 6912 |
| 900, logo | 921600 | 0 | 921600 |
| 6, first fullscreen draw | 0 | 921600 | 921600 |

Results: `out/metal-coverage-oracle-{432,900,6}/coverage.json`.
The present Metal rule agrees with the *inverted* rule, not active NativeX.
Both draw classes have positive NDC triangle area, but opposite guest front-face
bits. A global flip would fix loading imagery but cull the initial fullscreen
strip, leaving Metal's first-target sentinel untouched. A per-shader winding
exception or disabling culling would fabricate coverage and was not implemented.

To check the oracle against the actual Vulkan runtime, ran the existing managed
`startup-pink-first-draw` profile:
`out/runs/20261113T230124Z-startup-pink-first-draw-d1592c/`.
It captures two frames successfully; the log says
`[NXR_FIRST_DRAW_SAMPLES] frame=0 ready=true samples=0`.
`before_draw_1` and `front_guest` are already black.

The source explains why: active NativeX `src/targets.cpp`,
`RenderTargets::Get`, unconditionally calls `target.DeferClearColor(black)` on
new color targets. Its diagnostic readback can flush that pending clear before
the draw. `DrawPath::DrawInternal` also applies pending clears. Thus **black RGB
agreement with this Vulkan first frame does not prove matching guest draw
coverage or guest-origin initialization**. The older winding report describes a
different local implementation; current source and this new run take precedence.

This does not retract the Metal GPU completion, actual memory writeback or
positive drawable events, but it does invalidate using the earlier black RGB
match as corroboration for the first draw's culling semantics. Alpha correctness
and human visual acceptance were never established.

## Next justified seam

Establish the first color target's authentic EDRAM contents/ownership across
MSAA-to-single-sample reuse, together with the pinned guest winding semantics.
Then apply the verified front-face rule without losing valid prior attachment
writes. The captured earlier clears are MSAA surfaces at the same EDRAM base,
but that alone does not prove a legal alias, full coverage or the correct
cross-layout transfer. Inspect SDK render-target ownership/transfer semantics
before implementing anything.

Do not copy NativeX's unconditional black allocation clear, remove Metal's
undefined-target guard, or special-case shader hashes to get through startup.
Production winding is intentionally unchanged pending this contract. The current
Metal startup is known to omit the textured loading draws; no fine visual review
is needed until this gross defect is resolved.

## Commands and regression results

All commands from repository root; exact launch argv/config/game identity are in
managed run manifests. ReXGlue remains at
`a716bdca44ef8210d930bc8f091fef2229ef9f00` with pre-existing dirty work preserved.

```sh
cmake --build out/build/mac-arm64-release --target native_metal_texture_replay_test native_coverage_vulkan_oracle -j 6
out/build/mac-arm64-release/native_metal_texture_replay_test out/runs/20261113T223545Z-metal-guest-startup-e2c5b4/diagnostics 432 out/metal-texture-432-red
out/build/mac-arm64-release/native_metal_texture_replay_test out/runs/20261113T223545Z-metal-guest-startup-e2c5b4/diagnostics 900 out/metal-texture-900-red
# Both return 1: authentic coverage is absent; diagnostic alternatives retained.
# Run for N=432,6,900 (individual outputs/logs retained):
VK_ICD_FILENAMES="$PWD/out/build/mac-arm64-release/vulkan/kosmickrisp_icd.json" out/build/mac-arm64-release/native_coverage_vulkan_oracle out/runs/20261113T223545Z-metal-guest-startup-e2c5b4/diagnostics/draw-input-N out/metal-coverage-oracle-N
tools/run-game plan startup-pink-first-draw
tools/run-game run startup-pink-first-draw
cmake --build out/build/mac-arm64-release --target cosmic_destruct native_metal_texture_replay_test native_coverage_vulkan_oracle native_metal_draw_test native_metal_draw_replay_test native_metal_guest_test native_metal_stencil_test native_metal_color_test native_metal_present_test native_metal_backend_test -j 6
tools/run-game plan vulkan-default-regression
tools/run-game run vulkan-default-regression
tools/run-game plan metal-guest-startup
tools/run-game run metal-guest-startup
git diff --check
```

Focused existing regressions all pass: stencil, unchanged-draw replay, patterned
draw, guest, color, present, backend real drawable lifecycle. Exact test argv,
return codes and logs: `out/metal-texture-final-regressions/results.json`.
All 76 Python tests pass. `git diff --check` passes. The two coverage tests were
also rerun on the final executable and remain red with the same measurements:
`out/metal-texture-432-final-red/` and `out/metal-texture-900-final-red/`.

One final managed nonbenchmark default-Vulkan regression:
`out/runs/20261113T230354Z-vulkan-default-regression-ae2d7f/` — 60 contiguous
rows, 286–287 draws, zero failed/compiling/mismatched draws, valid capture.
This is not proof of startup culling correctness and not benchmark evidence.

No commits, uploads, dependency edits, sibling-project edits, benchmarks or
finite visible runs. Vulkan defaults, accepted AA/vertex settings and FSR policy
are preserved. No new nonblack actual window presentation or milestone completion
is claimed.
