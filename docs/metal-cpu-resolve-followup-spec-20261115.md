# Native Metal CPU follow-up: GPU resolve reuse and complete Draw attribution

Status: specification only. Finish offline implementation and its correctness
gate, then perform one combined replay verification. No game launch is part of
writing this spec. This follows P01–P05, not a replacement for their invariants.

## 1. Current measured cost

Evidence: `out/runs/20261115T154652Z-metal-title-hold-check-ff9ea1`, final
100 completed frames 5060–5159. Source/report:
`docs/metal-cpu-p01-p05-comparison-20261115.md`.

| Cost | Mean ms/frame | Interpretation |
|---|---:|---|
| Guest Present interval | 46.159 | ~21.66 guest FPS |
| Draw, inclusive | 39.781 | Principal CPU cost |
| Clear | 1.967 | Separate executor scope |
| Resolve | 1.498 | Separate executor scope |
| Outside executor | 2.863 | Guest/runtime/scheduling remainder |
| GPU execution | 10.546 | Separate clock; overlaps CPU, do not add |
| Texture decode inside Draw | 9.982 | Real measured conversion cost |
| Legacy texture parent | 14.640 | Includes children and double-counted upload |
| Lookup/verification | 14.389 | Includes conversion/upload and repeated hash scope |
| Index decode/conversion | 0.064 | Already small |
| Descriptor/sampler sub-scope | 0.053 | Does not cover all resource setup |
| Constants/root sub-scope | 0.147 | Does not cover all descriptor/root packing |
| Vertex copy | 0.235 | Already small |
| Measured state/draw encoding sub-scope | 0.127 | Starts too late to cover all encoder setup |
| Full shader scope | 0.352 | Includes pre-cache work; not just cache lookup |

Tiny bookkeeping scopes and scope-boundary differences explain the remainder
of the top-level total. Do not force overlapping observations to sum exactly.
About 24 ms of Draw remains unattributed after the broad texture value and
other named children. This is an approximate residual, not a measured driver,
map-lookup, or allocation cost. Pure hash and pure upload time are unavailable.

Per frame: ~122.9 hashes / 21.67 MB hashed, **11,567,104 decoded/uploaded bytes**,
zero R8 conversions, zero instrumented new Metal allocations, zero scratch
growth, all shader lookups hit. Index/allocator/R8 work is not the next target.

The P01–P05 candidate is already faster: transition-aligned 100-frame windows
improved 57.108 -> 45.345 ms, with 283.94 -> 283.86 draws/frame. The remaining
problem is sustained slow gameplay, not absence of any improvement.

## 2. What the external analysis establishes and what it does not

Confirmed in the reviewed source: `GuestExecutor::Impl::ResolveDepth` fast path
calls `ResolveDepthGpu`, registers guest byte ownership, and returns without
creating/updating a GPU-resident sampling entry in `resolved`. The slow path
retains depth. This is a demonstrated missing reuse contract.

Still unproven: the identities of all three recurring decoded images, whether
any color entry actually misses because of padded pitch, and the cost of maps
or redundant encoder calls. The byte total fits one 1024² plus two 1280×720
four-byte images; that arithmetic does not prove their formats/addresses.

Corrections required before implementing the proposed plan:

- `r.width >= w` and `r.height >= h` alone are unsafe. Normalized texture UVs
  address the physical texture extent, so binding a padded/wider allocation
  directly can change sampled pixels, derivatives, filtering, wrapping and LOD.
- Full known byte coverage and CPU-write coherency are independent contracts.
  A resolve or inline copy once wrote a range does not prove future guest stores
  are observed. Preserve full-content verification for untracked CPU memory.
- `hash_changed` indicates different observed bytes, not proof of a CPU writer.
  Record producer identity/generation separately.
- A 16-entry diagnostic table can overflow. Aggregate by resource identity,
  count dropped entries/bytes and preserve totals; never silently truncate.
- Timers have overhead and uninstrumented overhead remains. Do not promise
  100% attribution accuracy or enforce exact equality of wall-time sums.
- Cached shader preparation is already included in the ~0.35 ms shader parent;
  it cannot explain the ~24 ms residual a second time.
- Exact replay Present count changes with performance and time-clock input.
  Do not hardcode 5,160 as the definition of a completed workload.

## 3. Ordered offline work

### Q01 — Repair measurements and replay the available fixtures

Files: `native_metal_timing.h`, `native_metal_draw.mm`,
`native_metal_guest.mm`, `native_metal_shader.cpp`, timing tests/runner readers.

Keep a single texture-fetch parent, with distinct non-overlapping hash, decode,
and actual upload children. Remove reuse of the same metric in parent/child
scopes. Preserve old-log parsing, but explicitly version/document changed
metric meanings; do not compare repaired upload-only timing to the old parent.

Cover remaining Draw work with appropriately nested scopes:
executor Draw setup/attachment lookup, ExecuteDraw register/system/viewport
setup, texture/sampler/descriptor preparation, complete descriptor/root packing,
PSO/DSS lookup, resource declarations, encoder state changes, draw submission,
and restoration/cleanup. Include the pre-Draw ownership loop where appropriate.
The shader pre-cache child remains under the existing shader parent.

No scope may introduce a wait, readback, disk write, allocation or new command
buffer solely for timing. Record scope nesting in the report. Unit tests verify
schema, accumulation/reset and no recursive use of a metric; avoid flaky exact
elapsed-time assertions. Report unattributed time honestly.

Add a bounded per-frame resource table for decode/upload and producer rejection:
physical base/mip address, guest format, logical size, backing pitch/height,
layout/endian/mips, requested coverage, candidate producer format/extent/
generation, dirty status, producer-ready ordering, hash change, decoded/uploaded
bytes and calls. Rejection codes distinguish no producer, format/layout/endian
mismatch, incomplete coverage, CPU dirty, pending GPU write, unsupported alias.
Use fixed storage, aggregate repeats, emit once per frame, and count overflow.
Keep global totals correct even when detail is dropped. No invented reason such
as "depth fast path" unless the producer record actually establishes it.

Exercise these records offline with existing authentic resolve/draw fixtures.
If current fixtures lack the live resources, record that limit; the final run's
table will identify them. Do not claim an inferred color mismatch as measured.

### Q02 — GPU-resident depth resolve sampling with guest parity

Files: `native_metal_depth_resolve.{h,mm}`, `native_metal_guest.mm`,
`native_metal_draw.{h,mm}`, submission support and focused depth/replay tests.

Extend the existing depth GPU resolve to retain a private R32Float sampling
image and its producer metadata, in addition to guest-RAM writeback. Reuse the
pinned SDK depth conversion semantics. The sampled value must equal decoding
the **quantized guest D24S8 word**, not the original unquantized host float.
Stencil byte, endian, tiling, source/destination subrect, selected MSAA sample,
clear-after-copy ordering and required guest writeback remain unchanged.
Do not treat k24_8_FLOAT as UNORM24; implement its demonstrated format contract
or retain its explicit fallback/rejection. Do not silently broaden format support.

Store format interpretation, logical size, pitch, coverage, producer sequence/
generation and coherency status. Track each resolve's updated region precisely.
Coverage may become complete through actual rectangle unions, never just a
bounding box with unwritten holes. Retain unaffected regions correctly.

Encode resolve/scatter, sampling-image population and subsequent fetch on the
existing ordered command stream. End conflicting render encoders as needed.
The compute producer must complete in GPU order before sampling. Do not add
per-draw CPU completion waits. Preserve in-flight texture versions if an earlier
consumer still needs older content; keep backing resources alive through fences.

If a consumer must use CPU fallback while guest RAM has pending GPU writes,
publish/synchronize that dependency before reading it. Count and explain this
fallback boundary. Never hash or decode unfinished GPU scatter output, and never
mark the producer complete merely because its command was encoded.

CPU overwrite of a resolved range must invalidate GPU reuse through a real,
audited write observer or a conservative completed-memory check. A dirty flag
without callers is insufficient. Tests must exercise unnotified writes too;
use the conservative path when notification coverage cannot be established.

### Q03 — Correct color producer matching and layout-aware reuse

Files: `native_metal_guest.mm`, `native_metal_draw.{h,mm}`, color/guest/replay tests.

Centralize producer selection so exact format/endian/layout-compatible color
and depth fetches require known coverage of every requested texel. Fix the
existing color/depth coverage asymmetry. Reject stale producers after CPU writes
or reinterpreted guest storage changes. Keep ownership and content generations
separate, including aliases and base/mip allocations.

Represent logical sampling extent independently of backing allocation/pitch.
For padded producers, prefer an exact-logical-size GPU copy/conversion into a
cached sampling image, with no CPU round trip. Reuse only after proving texel,
filtering, clamp/wrap, UV, LOD and swizzle semantics. A Metal mip/slice texture
view does not crop an arbitrary XY subrectangle. Do not merely relax dimensions.

Audit gamma/sign/format aliases against the actual SDK enums and conversions.
Gamma render-target formats are not automatically a new guest texture-format
enum. Apply only demonstrated compatible views/conversions; retain honest
fallback for unsupported reinterpretation. Do not weaken unresolved rejection.

### Q04 — Hashing and map changes only with evidence

Keep complete XXH3 verification for untracked guest CPU ranges. Skip hashes only
where the write-observation contract from P02/Q02 is demonstrably complete,
including later CPU stores, aliases, inline overwrites and GPU writes. Producer
provenance alone is insufficient. No strided/partial hashes.

After correcting GPU producer reuse, measure remaining hash bytes/time offline.
Do not assume the current 21.67 MB will remain, or promise 3–6 ms of hash savings.

Do not replace all maps or introduce a new dependency speculatively. Use existing
dependencies and change only identified hot lookups. Preserve complete cache
identity, namespace/device isolation, synchronization and object lifetime.
Q04 may be deferred with a reason; it is not a correctness-gate blocker.

### Q05 — Encoder state elision only if Q01 identifies material cost

Files: `native_metal_submission.h`, `native_metal_draw.mm`; state/guest tests.

Cache state per active render encoder, never globally. Include pipeline, depth/
stencil state, stencil reference/read/write semantics, buffers with offsets,
viewport/scissor/depth range, winding/cull/fill/bias, blend constant and any
other elided command. Compare actual values, not only object pointer identity.

Resource declarations must preserve union of usage flags and render stages;
prior read-only/vertex residency does not cover a later write/fragment use.
Treat helper passes and external encoding paths as invalidation boundaries.
Reset on EndRender, encoder recreation, compute/blit transitions, batch switches,
clear/resolve/query helpers and error recovery as appropriate. Do not omit a
required resource declaration because it was used by another encoder.

Compare optimized and reference encoding offline using identical authentic
commands and framebuffer/depth/stencil/query results. If Q01 shows trivial cost,
defer Q05 rather than implementing speculative state machinery.

## 4. Offline acceptance gate — before another game launch

Build through CMake. Implement Q01–Q03; record Q04/Q05 as implemented and tested
or explicitly deferred. Preserve unrelated edits and SDK pins. New fixtures/tools
belong in CMake; release assertions must execute under NDEBUG.

Required focused checks:

1. Fast-path resolve-to-fetch for depth with 1×/2×/4× sample contracts currently
   supported; sample selection, quantization endpoints/rounding boundaries,
   source offset, destination offset, subrect unions, endian and stencil bytes.
   Compare GPU sample results against CPU decoding of authentic packed words.
   Require zero guest CPU decode/upload for a compatible GPU-produced fetch.
2. Padded color source and narrower logical fetch using an asymmetric pattern:
   exact UV endpoints, interpolation, filtering, wrap/clamp, swizzle and supported
   mip behavior. Complete coverage permits reuse; holes remain undefined and
   must not be exposed through a relaxed bounding box.
3. Dirty CPU overwrite, alias overwrite, inline mutation, mid-batch mutation,
   unnotified direct store, and incompatible format/layout fallback. Mutation
   must visibly affect the next relevant draw without corrupting queued users.
4. Deferred color/depth scatter followed immediately by GPU sampling and by
   forced CPU fallback. Verify ordered guest bytes, no stale reads, clear-after-
   resolve ordering, more than three in-flight submissions and resource reuse.
5. Diagnostic-table aggregation/overflow, disjoint timing schema and old-log
   compatibility. No timing test based on exact wall-clock equality.
6. If Q05 implemented: reference versus elided PSO, DSS/stencil refs, bias,
   buffers/offsets, scissor, viewport, blend and resource stage/usage changes;
   encoder replacement and helper-pass boundaries. Preserve query results.

Run affected existing depth/color/MSAA/EDRAM/guest/replay/state/query, RGBA8/R8,
unresolved-memory, topology/index and menu-background regressions. Record exact
commands/fixture arguments, new artifacts and results. A usage exit or a known
failing fixture is not a pass. Build `cosmic_destruct`, run runner tests if its
profile/schema changes, and `git diff --check`. Write a gate receipt before launch.

## 5. One combined run after the offline gate

Use the saved time-clock replay and matching configuration from candidate
`20261115T154652Z-metal-title-hold-check-ff9ea1`: Native Metal, 1×, 120 Hz,
same window/output/audio and the same trace SHA-256. Preserve its neutral-hold
provenance. Disable scene probes, white-fragment controls, retain-all evidence
and synchronous draw verification. Keep bounded frame counters and diagnostics.

Prepare a named `tools/run-game` profile and inspect `plan` before launch. Hidden
jobs retain a finite timer. Set completion to replay-complete **plus at least
100 subsequent stable gameplay presents**, with a suitable finite safety timeout.
If the runner lacks that completion mode, implement/test it or choose a properly
bounded existing mode and explicitly report its limits. Do not force
valid_capture=true or lower a Present target merely to make an incomplete run
pass. Visible interactive jobs remain unlimited under project policy.

Retain actual title/menu, first-playable, and two later-gameplay PNGs triggered
by phase/trace markers rather than raw frame >4500. Demonstrate dynamic resource
updates with appropriately separated captures; user judges fine fidelity.
Record actual guest progression and capture timestamps. An early black positive-
present window is not title/gameplay evidence.

Compare to the P01–P05 saved candidate, with the older control as context:
identify heavy-scene onset (ten consecutive >=230-draw frames), compare +41..+140
and final stable 100 frames, and retain shader/primitive/texture identity and trace
phase checks. Renderer speed changes frame numbers and input phase; draw-count
agreement alone is an approximate workload match.

Report full cost breakdown with repaired scope meanings, hash/decode/upload
bytes and identities, producer misses/reasons, CPU fallback synchronization,
residual CPU, GPU time, allocations, errors and visual evidence. Explicitly name
the three recurring resources or state that bounded records were insufficient.
Savings are measured, not promised; label the saved diagnostic comparison and
its workload/metric-version limitations. Reject stale/missing/corrupt rendering
or broken producer ordering regardless of timing improvement.

Do not schedule another speculative game run after this one. Use its corrected
attribution to propose the next concrete offline change if performance remains
insufficient.
