# Native Metal feature inventory and implementation order

Follow-up: the user authorized one fresh run and then requested implementation
before any further game runs. The [implementation TODO and agent handoff](metal-gap-implementation-spec-20261114.md)
records that run, the Start-triggered RGBA8 failure, package ownership, offline
tests and the no-further-run gate. Its sequencing supersedes the proposed new
live census below. Future integration uses the existing input trace automatically.

Audit date: 2026-11-14 UTC. Scope: current local source and retained startup/menu
runs. This is an implementation backlog, not a claim of complete game coverage.
The user reports a menu with its background missing. That symptom has not yet
been attributed to a particular draw, texture, or resolve.

## What the recent evidence establishes

The recent runs show narrow contracts being extended one failure at a time:

| Managed run suffix (all under `out/runs/`) | Recorded failure | Current source status |
| --- | --- | --- |
| `20261114T032719Z-metal-guest-startup-visible-305acc` | At command count 52,326: multiple render targets/depth attachment unsupported | Color plus D24S8 depth now accepted; MRT still rejected. The combined error does not establish MRT usage. |
| `20261114T041731Z-metal-guest-startup-long-54b476` | At 53,754: primitive 4, DMA source 0, count 144 | Triangle-list DMA path now exists; index semantics need validation. |
| `20261114T042436Z-metal-guest-startup-long-949825` | At 53,675: invalid texture fetch, type 0 | Current source binds a null texture; its initialization/semantics need verification. |
| `20261114T042641Z-metal-guest-startup-long-839842` | At 53,945: primitive 13, auto-index source 2, count 4 | Auto-index quad expansion now exists; DMA quads and large counts remain gaps. |
| `20261114T042808Z-metal-guest-startup-long-860b90` | At 58,443: texture format 2 (R8) | Base-level R8 branch now exists. |
| `20261114T043339Z-metal-guest-startup-long-6706b3` | At 58,908: tiled 32x32 R8, pitch field 1, address `0x0ce22000` | Current branch untile support exists; packed/tiled footprint bounds still need validation. |
| `20261114T043438Z-metal-guest-startup-long-4ffd16` | At 278,420: fetch-bound RGBA8 without an executed resolve producer | Still explicitly rejected in current source. Guest-memory RGBA8 upload is missing. |

These are historical results from different local implementations. They do not
prove the corresponding current paths are correct. Values above are the
`guest_commands` counts in `diagnostics/metal-guest.json`, not inferred GPU draw IDs.

The next visible run, `20261114T044248Z-metal-guest-startup-visible-cc02d8`,
records 352,313 commands, 215,954 draws, 6,840 completed Present commands, no
`first_unsupported`, and `milestone_complete=false`. This does not establish a
correct menu background. Its `presented=2` counter is also not a display-rate
measurement: the fast presentation callback enqueues/coalesces UI work and returns
without reporting a synchronous positive presentation for those later frames.

The newest approach0 visible run,
`20261114T044430Z-metal-guest-startup-approach0-visible-1f0b5b`, has no retained
`metal-guest.json`. Its app log, `cosmic_destruct_373.log` under the packaged
app's `Contents/MacOS/logs/`, reports an invalid/out-of-order input trace and
input disabled. The earlier hidden approach0 run's `cosmic_destruct_371.log`
reports the same. Neither establishes gameplay progression through that replay.
Do not interpret a stationary menu as solely a rendering problem until input
replay validity is established separately.

The reviewed runs include successful `verify-game.txt` for `x360-retail`.
No new runtime was launched for this audit. Fast-path command JSONL in the
reviewed 044248 run is empty, so it cannot supply a feature-frequency census.
Retained first-failure reports omit everything after each stop.

## Coverage matrix

**Observed** means a retained run exercised or rejected the feature. **Source**
means an explicit current implementation restriction. **Audit risk** means state
can reach a partial implementation without an adequate rejection; it is not a
proven cause of the reported background defect. Priorities are dependency order,
not estimated runtime frequency.

| ID / priority | Feature | Current support and remaining work | Evidence / production seam | Acceptance check |
| --- | --- | --- | --- | --- |
| T1 / P1 | Guest texture producers and coherence | BC1/BC3 guest upload, R8 base-level upload, planar R8 video, and exact matching resolved RGBA8 exist. Add genuine guest-memory RGBA8 upload, shared producer selection, CPU-write invalidation, partial/subregion resolve views, and format/layout-aware reuse. | Observed RGBA8 failure; `src/native_metal_draw.mm:351-418`. Draw lookup does not test `dirty_by_cpu`, unlike Present. | Captured guest RGBA8 bytes upload identically after endian/untile conversion; CPU overwrite after resolve is visible on the next fetch; no stale GPU view. |
| R1 / P1 | Color + depth attachment state | Color plus depth was recently added. Depth32Float/Stencil8 hosts guest D24S8. Prove attachment initialization and depth/stencil persistence. Separate depth-only draws from the current narrow stencil-only path. | Observed combined attachment failures; `src/native_metal_guest.mm:203-249`; `src/native_metal_draw.mm:628-633,689+`. | Replay a real menu color/depth draw with captured initial depth/stencil; compare passing samples, depth writes, stencil, and destination effects. |
| M1 / P1 | MSAA end to end | Surface allocator accepts encoded 1x/2x/4x; color draw and color resolve reject sample counts above 2. Color PSO creation does not set `rasterSampleCount`. Add consistent PSO sample count, shader sample constants, sample masks/positions, centroid behavior, and all used resolve selections. | Source and audit risk; draw `:251-272,589-595`; guest `:284-290,465-483`. Allocation support alone is not draw support. | Same real workload at each observed sample count; pipeline/attachments agree, per-sample coverage is measured, selected/averaged color matches SDK semantics. |
| S1 / P1 | Alpha test and alpha-to-coverage | Main color draw sets alpha comparison to Always; system constants are zero-initialized without filling alpha reference/alpha-to-mask. No color PSO alpha-to-coverage setup. Translate actual guest state and distinguish shader-based mask semantics from host A2C. | Audit risk; draw `:456-466,591-595`; compare SDK D3D12 command processor `:3839-3854` and NativeX draw `:2330-2353,2426-2427`. | Captured cutout draw with alpha test enabled; threshold sweep affects coverage as expected, with depth/coverage checked separately. |
| G1 / P1 | Indexed triangles and quads | Lists/strips accept DMA and auto-index. Auto-index quads expand through a fixed 16-bit triangle pattern. DMA quads enter the generic DMA triangle branch without quad expansion. Validate raw endian decoding, guest vertex offsets/ranges, restart, quad diagonal/order, and use a safe index width. | Observed DMA triangles and auto quads; draw `:179-209,254-268,648-662`; SDK `primitive_processor.cpp`. | Captured DMA triangle and quad fixtures with nontrivial indices; correct vertex IDs and coverage; include restart and >16-bit quad ranges where applicable. |
| E1 / P1 | EDRAM ownership and alias transfers | Clear-word inheritance exists, but it only reconstructs known color clears into single-sample targets. Draw/depth writes invalidate that knowledge. General overlapping surfaces and sample/layout transitions have no transfer engine here. | Source; `src/native_metal_edram.h`; guest `:216-234,269-275`; SDK render-target ownership/transfer model. | Write patterned pixels, alias overlapping tiles with different layout/sample count, and verify surviving destination words and samples. Never initialize missing content with invented black. |
| C1 / P2 | Color masks, formats, MRT | Color draw requires mask `0xF`, RGBA8, target slot 0 only. Implement per-channel masks, per-target blend/format state and shader exports for formats/slots actually observed. | Source; draw `:271,591-593`; guest `:248,465-469`. MRT requirement for this game is not yet established. | Real captured masked/MRT/format draw; untouched channels and other attachments remain unchanged; written outputs match. |
| T2 / P2 | General shader resource binding | Only zero pixel textures, one unsigned/signed pair on fetch 0, or the three-plane video arrangement are accepted. No vertex textures; arbitrary slots/counts and multiple samplers per fetch rejected. | Source; draw `:274-275,311-330`. | Captured shader with sparse/nonzero slots and multiple resources; descriptor indices, texture dimensions and sampler overrides agree with translation metadata. |
| T3 / P2 | Texture layout, mip and format coverage | No general cube/3D/stacked/array path; nonplanar linear textures rejected at the outer guard. R8 is base-level only. BC loader has a narrower mip/array contract. Signed/gamma fetches and exponent adjustment rejected. Add formats/dimensions according to census. | Source; draw `:70,334,354-423`. | Captured formats plus nonzero packed mip tail, tiled edge extents, swizzle, endian, and signed/gamma variants; validate actual guest footprint bounds. |
| T4 / P2 | Sampler semantics | Repeat/clamp-to-edge, point/linear/base-map only; anisotropy and other addressing rejected. Add guest LOD/bias/clamp, border/mirror and per-instruction overrides that are used. | Source; draw `:429-434`; SDK texture cache and NativeX sampler derivation. | Captured sampler variants with measured sample locations/LOD, including texture edges and mip boundaries. |
| D1 / P2 | Depth precision and resolves | D24S8 stored as D32FloatS8; general quantization is unproven. Depth resolve accepts only the observed 1x implicit / 2x explicit sample-0 packet, no source rectangle/destination point. Endpoint-only depth clears. | Source; guest `:397-418,479-480,521-523`. | D24 packing/rounding and stencil bytes match at representative nonendpoint values; each observed selection and partial resolve preserves untouched words. |
| R2 / P2 | Raster state and shader-generated parameters | Nonzero window offset, polygon mode and depth bias rejected. User clip planes, pixel parameter generation, point/vertex-kill modifications rejected. Add only used combinations. | Source; draw `:270`; shader `:57-63`. | Captured affected primitive: clip/coverage/depth results and pixel-position parameters match the SDK contract. |
| Q1 / P2 | Partial clear / general color resolve | Full ClearF only; resolve-owned partial clears exist. Color resolve restricts formats/endian/flags, sample selection and bias. Extend rectangles, destination offsets, selections and conversion only where required. | Source; guest `:277-295,509-523`; color ops `:147`. | Small asymmetric patterned surface with untouched border; compare physical guest-memory writes and source post-clear contents. |
| G2 / P3 | Other primitive classes | Points, lines, fans, rectangles, loops, explicit-major-mode/tessellation paths are outside the main draw contract. Do not implement the full Xbox topology catalogue without evidence of use. | Source; draw `:256-264`; SDK primitive processor/utilities. | First retained fixture for each observed class; match primitive count, vertex IDs, coverage and ordering. |
| S2 / P3 | Memexport and other shader side effects | Memexport rejected. General pixel-stage-absent draws rejected by color resource guard; stencil path supports a small special case. | Source; shader `:57`; draw `:311,689+`. | Observe requirement first; then verify guest memory/depth side effects and completion ordering, not just compilation. |
| X1 / P0 | Translation/PSO cache dependencies | Translation computes interpolator state from `SQ_CONTEXT_MISC` and `SQ_INTERPOLATOR_CNTL` but neither is in its key. Key also precedes state-dependent pixel-stage selection. Review every shader/PSO input, including sample count and attachment formats. | Audit risk; shader `:33-43,58-77`; draw `:577-595`. | Identical shader hashes with changed context/sampling/depth state produce required distinct translations/pipelines; reverting state reuses the correct entry. |
| X2 / P0 | Resource identity and lifetime | R8 and planar pool keys use slot/width/height without format. Invalid-fetch path allocates a private texture intended to be black but does not explicitly initialize it. Audit reused encoders' depth state, async guest-memory snapshots, resolved texture mutation and UI submission ownership. | Audit risk; draw `:337-345,361-367,382-389,615-633`; guest Present and app mailbox paths. | Alternating formats/states and multiple in-flight frames cannot expose stale contents, stale depth state, overwritten vertices, or a later resolve in an earlier frame. |
| X3 / P0 | Capability visibility and input replay | First unsupported error stops execution; fast command log is empty. No complete per-scene requirement inventory. Newest approach0 replay is rejected by the input parser. | Observed logs above; guest `:672+`; NativeX external executor replaces normal rendering. | Valid replay marker plus one bounded requirement summary containing every observed state signature, including all failures for a signature. |

P0 work establishes trustworthy capture/validation. P1 is the first implementation
batch to make the menu path complete. P2 follows observed requirements for menu
effects and the first playable scene. P3 is conditional on observed usage.

## Implementation sequence

1. **Establish a complete requirement census on the working renderer.** Validate
   the replay parser and replay-complete marker first. Observe the existing
   NativeX/KosmicKrisp command stream through startup, menu, transition, and the
   first playable scene. Collect unique feature signatures and counts by scene:
   topology/source/index endian/restart, target formats/masks/samples, raster and
   depth/stencil state, texture dimensions/formats/mips/signs, resource slots,
   samplers, shader modifications, resolves, tiling, and query commands. Run a
   side-effect-free Metal capability classifier against each signature and
   report **all** unmet requirements. Retain one bounded authentic fixture per
   signature plus producer/consumer links for textures and EDRAM. Existing
   offline draw capture is a starting point, not a full-stream census already
   available today. Do not install the external Metal executor to do this: it
   explicitly disables host rendering and replaces the normal executor.
2. **Close silent correctness gaps and shared data ownership first.** X1/X2,
   then T1/E1 establish valid inputs and attachments. Keep resource ownership
   GPU-resident in normal play and use completion-fenced lifetimes. Build
   focused replay cases before enabling broader capabilities.
3. **Complete the menu draw family together.** R1/M1/S1/G1 as a coherent batch:
   indexed geometry + real texture producers + color/depth + sample/alpha state.
   A feature is complete only through allocation, translation, bindings, PSO,
   encoding, resolve, alias transfer and presentation. Removing a guard is not
   completion. Trace the missing background's producer-to-present dependency
   chain and identify its first missing write/consumer.
4. **Close remaining observed first-level features.** Implement the P2 rows
   required by the census in dependency order, retaining one regression per
   consumer-visible invariant. Expand P3 only when encountered in that census.
5. **Validate a scene matrix.** Startup/FMVs, title/menu background and UI,
   menu transition, first gameplay scene, alpha-cutout geometry and postprocessing.
   Require zero unclassified signatures and zero unsupported required commands;
   use captured coverage/sample/guest-memory measurements and real window
   captures. The user decides fine visual acceptance. Then measure performance
   against the applicable accepted baseline; diagnostic timings are not A/B
   evidence. Keep fast playback free of per-draw readback/disk dumping.

This approach preserves fail-on-unsupported production behavior. The working
renderer supplies the census beyond Metal's first failure; the classifier is
read-only and does not skip draws or invent query results to advance the guest.
Queries and less common command types must be inventoried even if absent from
the present startup evidence.

## Reference implementation and verification limits

Pinned ReXGlue HEAD inspected: `a716bdca44ef8210d930bc8f091fef2229ef9f00`;
the SDK and root workspace have pre-existing local modifications. Relevant
actual implementation seams:

- `include/rex/graphics/pipeline/render_target/cache.h`: EDRAM ownership ranges
  and transfers, rather than treating each host texture as unrelated storage.
- `src/graphics/util/draw.cpp`, `SanitizeCopySampleSelect`: normalizes color and
  depth sample selection; depth is never averaged.
- `src/graphics/primitive_processor.cpp`: topology/index conversion and bounds.
- `include/rex/graphics/pipeline/texture/util.h` and
  `src/graphics/pipeline/texture/`: guest layout, packed mips and conversion.
- `src/graphics/d3d12/command_processor.cpp`: system constants for samples,
  alpha reference and alpha-to-mask. Reuse semantics, not D3D12 platform code.
- Active NativeX `src/draw.cpp`, `src/textures.cpp`, `src/targets.cpp`, and
  `src/offline_draw_capture.h`: current consumer state/bindings and existing
  capture seam; these are comparison evidence, not proof of Xbox fidelity.

Audit commands were read-only `rg`, targeted source reads, `git status --short`,
`git -C external/rexglue-sdk rev-parse HEAD`, and parsing retained run JSON.
No build, game launch, benchmark, renderer change, or new visual acceptance is
claimed. This document is the only intended tracked addition from this audit.
The next blocker is the missing full per-scene census; the most concrete
remaining observed implementation gap is guest-produced RGBA8 texture loading.
