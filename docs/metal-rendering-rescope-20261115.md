# Native Metal rendering scope: title background and resource completeness

Status: implementation scope reopened after source/evidence audit. This document
supersedes the blanket W01–W10 completion claim in the previous handoff.
No new game run or renderer change was made for this audit.

## Outcome we actually need

### User clarification and historical comparison

The user additionally confirms that gameplay is controllable and Ben's sounds
continue, while the gameplay scene and the title's background imagery are both
missing; options/menu rendering is fine. Treat this as a shared **scene-rendering
defect with functioning UI and guest progression**, not evidence that the guest
is stuck at the title. The earlier run receipts' milestone limits still stand;
this is separate human-observed progression evidence.

Read-only archived NativeX notes identify two prior relevant mechanisms:

- `native-renderer-missing-menu-spec.md`, correction dated 2026-11-02: the old
  integration observed inline draw begin `0x82480670` before vertex copying.
  Moving capture to completed wrapper `0x82480B08` restored measured target
  writes. Current shared hook source already uses `0x82480B08` at
  `src/native_x_renderer_ben10.cpp:228-238`.
- `native-x-session-notes-20261102.md`, lighting/depth section: missing Clear
  `0x82489238` and ClearF `0x82489110` hooks left stale depth/shadow state and
  dim/missing lighting. Both hooks exist in current source at `:286-304`.
  Their presence does not prove the Metal executor reproduces every clear,
  alias, sample and later depth-consumer effect correctly.

These historical fixes are comparison evidence, not a demonstrated current
root cause. Do not reapply hook changes that are already present.

Prioritize one authentic scene draw and its consumer chain over more UI-only
tests. First establish: (1) captured vertex/index/constants match the committed
guest draw and yield in-bounds post-VS geometry; (2) real raster/depth/stencil
coverage survives; (3) scene color/depth contain the draw's writes; (4) resolves
and lighting/composition preserve them before UI draws are overlaid. The first
stage that differs from working NativeX determines the fix. Compare viewport
and depth transformations semantically: NativeX permits reverse Z and passes
actual pixel-shader depth-write metadata, while Metal's current viewport helper
call hardcodes both off. That difference needs a captured state demonstrating
an effect before changing either argument.

Use the existing replay for eventual bounded scene capture; no manual controller
steps. No game run or fix was performed for this historical comparison.

The user confirms that title text/Press Start and the other visible elements
look fine, while the background imagery is still missing. Preserve that accepted
appearance and identify where the background's authentic rendering contribution
is lost. Separately, complete the resource family responsible for the later
format-22 failure. Neither defect is fixed merely by accepting more commands.

Do not scope this as "add k_24_8, run again, find the next guard." Scope it as
**complete the background's producer → draw → attachment → resolve → composite
→ presentation chain, including its color/depth resource dependencies**.
No guest branch changes, synthetic game imagery, forced query results or skipped
draws. The user alone decides fine visual acceptance.

## Corrections to the last report

Retained integration run:
`out/runs/20261115T005954Z-metal-gap-integration-0118b4/`.

- The runner records `valid_capture=false`, `success=false` and
  `milestone_complete=false`, with 72,796 completed draws and 2,766 completed
  Present commands. Its first unsupported contract is texture format 22.
- Replay initialized at 19:59:58.366 local; the unsupported-contract log is at
  20:00:30.230. The preserved input trace ends at 66.850009 seconds. There is no
  replay-complete log in this run. **Replay startup and accepted draws do not
  establish completed replay or a playable-scene milestone.**
- The referenced positive screenshot receipt points to `present-18`, while the
  failure is at sequence 127686. Initial positive presentation is not evidence
  of a correctly rendered menu background or first gameplay scene.
- The earlier Start-press failure was after **93,991** completed draws, not 93.
  The newer path no longer stopped on that exact RGBA8 error; runtime validation
  of all texture-producer cases is still incomplete.
- The prior test PASS statements are retained as reported results. They were
  not rerun for this audit and do not establish full package completion.

The failure bundle now retains registers and shaders, but not raw referenced
texture bytes, vertex/index ranges or initial attachment contents. It cannot
reproduce the whole failing draw independently yet.

## What the failed draw actually requests

Decoded from `diagnostics/draw-127686/registers.bin` using the pinned SDK fetch
bitfields (`xenos.h`). These are valid texture constants; shader-use analysis is
still required to establish which are consumed. The execution error independently
confirms that format 22 was requested.

| Fetch | Format | Physical base | Dimensions | Layout |
| --- | --- | --- | --- | --- |
| 4 | 18 / BC1 | `0x0c058000` | 256×256 | tiled, endian 1, mips 0–3 |
| 11 | 22 / packed depth | `0x0e1b8000` | 1280×720 | tiled, endian 2, base level |
| 12 | 6 / RGBA8 | `0x0e550000` | 1280×720 | tiled, endian 2, base level |
| 13 | 6 / RGBA8 | `0x0e550000` | 1280×720 | tiled, endian 2, base level |

The signature report records fetch 0 only and reports format 20 for this draw.
It therefore cannot explain the format-22 resource dependency. Screen-sized
depth and color are consistent with a depth-dependent composition/effect pass;
calling it a shadow map or gameplay pass is **not established** by these facts.

Source/data hashes and decoded facts are retained in
`out/audits/metal-rescope-20261115/evidence.json`.

## Remaining gaps demonstrated by current source

| Area | What changed / what remains | Evidence |
| --- | --- | --- |
| Guest textures | RGBA8 upload exists, but the production fetch guard still rejects nonplanar linear textures. The linear loader test calls the loader directly and bypasses that guard. | `src/native_metal_draw.mm:433`; `tools/native-metal-rgba8-guest-test.mm:81-118` |
| Texture validity | RGBA8 with all-zero base bytes is rejected as having "no genuine bytes". Zero bytes are valid texels, and nonzero bytes do not prove a valid producer. Content is not ownership evidence. | draw `:82-101` |
| Texture cache | Cache key omits pitch, packed-mip state, mip range, dimension and device; freshness hash reads only the base allocation. Mip-only updates or changed layout can reuse stale content. | draw `:74-113` |
| Resolve selection | Draw selection checks exact base/dimensions/format/endian/dirty status, but not demonstrated fetched-region coverage. Depth resolves do not publish a sampled depth resource into the color-only selection model. | draw `:436-438`; guest `:434-481` |
| EDRAM | General draw-written ownership transfer is still absent. `ClearedEdram` explicitly tracks known clears; writes invalidate knowledge and `Read` rejects MSAA/depth. | `src/native_metal_edram.h:7-9,25-59` |
| Attachments/clears | MRT remains rejected, target allocation is still narrow, partial ClearF still fails. These were included in packages marked Done. Actual use by the title remains to be demonstrated. | `src/native_metal_guest.mm:276,508-512,555-560` |
| Depth-only drawing | No-color draws are dispatched to a restricted stencil-only path. The general draw entry requires a color target. Translating a pixel-stage-absent shader does not prove arbitrary depth-only rendering. | guest `:231-242`; draw `:321,1070-1083` |
| Query fast path | Query accumulation adds `result.passing_samples`, but deferred draws neither attach the visibility buffer nor read its count. Query activity is not passed into draw scheduling. This needs a fast-path test; the reviewed census has no query commands, so it is not an established title-background cause. | guest `:286-298,686-719`; draw `:883,1045-1048` |
| Classifier/census | Classifier examines only fetch 0 and has restrictions inconsistent with executor behavior. Signatures omit active resource slots, producer generation, depth, masks, raster and resolve state. It is not a full requirements inventory. | `src/native_metal_classifier.mm`; `src/native_metal_classifier.h:15-56` |
| Test reliability | Topology/binding checks use `assert`. Actual generated Release compile flags include `-DNDEBUG`; those assertions are removed. Successful process exit cannot verify their stated invariants. | `tools/native-metal-topology-binding-test.mm:120-323`; generated `build.ninja` compile rule |

There are useful implemented improvements, including canonical translation keys,
alpha-test constants, masks, MSAA PSO state, sparse binding work and RGBA8 byte
upload tests. This audit does not retract those improvements; it retracts the
claim that the entire original scope is complete.

## Background hypotheses and the measurement that separates them

These are investigation priorities, not confirmed causes. Do not change culling,
depth or texture state globally to test a theory in production.

1. **The background draw is submitted but produces no surviving coverage.**
   Prediction: its genuine VS output and raster/depth/stencil tests account for
   zero surviving samples, before texture/color effects. Measure post-VS bounds,
   primitive coverage and passing samples using the actual state. Compare against
   a captured working-renderer draw at the same point in the trace.
2. **The draw samples the wrong/stale/incomplete resource.** Prediction: geometry
   survives, but producer identity, layout, mips, descriptors or sampled values
   differ. Compare referenced bytes/views and sampled values at fixed probes;
   include all active fetch slots and alias generations.
3. **Valid background writes are lost at an alias/resolve boundary.** Prediction:
   the source attachment contains its contribution, then a transfer or resolve
   loses/overwrites it. Track last writers and surviving destination regions,
   including EDRAM overlap and MSAA sample selection.
4. **A later pass/presentation hides the contribution.** Prediction: resolved
   scene content is correct before composition, but blend/depth/aspect/producer
   selection changes it before the displayed drawable. Check ordered destination
   writes and the exact texture generation consumed by presentation.

The existing early screenshots and final failure bundle do not separate these
hypotheses. Keep the user-reported missing background as the symptom until the
first divergent dependency is measured.

## Revised implementation work packages

The earlier no-serial-rerun direction remains. Prepare code and offline tests
first; **do not launch another game during this scoping/implementation batch**.
Use existing captures where complete; mark missing fixtures honestly. Runtime
claims stay unverified until the eventual planned integration capture.

| Package / priority | Concrete scope | Required acceptance evidence |
| --- | --- | --- |
| R0 / first | Repair test credibility and completion accounting. Replace Release-elided assertions with always-active checks. Map every claim to the production entry point, input fixture and measured output. Reopen unimplemented parts of W01/W03–W11. | A deliberately broken invariant makes the affected test exit nonzero in the actual Release configuration. Loader tests and full draw tests are labeled separately. |
| R1 / first | Complete bounded resource/pass diagnostics. Inventory shader-referenced fetches for both stages, sampler overrides, attachments, masks, samples, raster/depth state, resolve regions and producer generations. Snapshot bounded failed-draw inputs and pre/post dependency state with checked writes. | Offline multi-slot case reports the format-22 dependency at slot 11; receipt can restore all required inputs or names missing ones. Counters distinguish encoded MSAA enum from actual sample count. |
| R2 / core | Complete texture production/coherence, covering linear and tiled RGBA8/R8/BC, layout-complete cache identity, mip freshness, signed/gamma rules and region-valid resolve consumption. Replace all-zero heuristics with explicit ownership/initialization evidence. | Real `ExecuteDraw` accepts valid linear RGBA8 and valid all-zero data when initialized; rejects unknown ownership independently of byte values; mip-only and pitch/layout changes cannot return stale textures. |
| R3 / core | Implement the depth resource family end to end: D24S8 and separately D24FS8 conversion, tiled/endian layouts, depth/stencil packing, resolve sample semantics, resource registration/coverage, R32Float views, fetch swizzle and multi-slot consumer bindings. Include packed-depth reads as RGBA8 where guest semantics require them. | SDK-derived numeric depth conversion at endpoints and interior values, correct stencil exclusion/packed reads, sampled values under actual translated instructions, partial resolve coverage and freshness. No raw integer-to-float reinterpretation. |
| R4 / core | Complete draw-written EDRAM ownership and attachment preservation across aliases, formats and MSAA. Finish partial clears and depth-only rendering; map color formats/MRT requirements explicitly instead of calling them implemented. | Patterned surviving writes across overlapping targets and sample/layout changes; actual depth-only geometry test; partial clears preserve untouched color/depth/stencil. MRT is implemented or remains an explicitly open capability with relevance evidence. |
| R5 / correctness | Close fast-path query and asynchronous lifetime invariants. Query counts must come from completed measured work, including depth-only work, not zero deferred results. Unify CPU-write invalidation, resolve generation and presentation ownership. | Production fast-mode query spans several deferred draws/batches and matches measured sample counts; stable readbacks across three in-flight generations; no stale resource after CPU writes or subsequent resolves. |
| R6 / symptom closure | Build an ordered title-background dependency fixture and a scene-specific comparison plan. Locate the first divergence through R1 measurements; implement only its demonstrated missing runtime contract after checking SDK semantics. | Same recorded title point, authentic state and inputs; quantified coverage/sample/resource/destination-write evidence; actual background capture submitted to the user. Fine acceptance is the user's decision. |

R0/R1 establish trustworthy evidence. R2/R3/R4 are a related resource/attachment
batch, not three excuses to launch intermediate games. R5 can proceed offline
alongside them. R6 is the user-visible closure gate, not a promise that format 22
alone fixes the title. Shared draw/guest files need a single integrator or
serialized patches, as in the original handoff.

## Depth implementation references and limits

Pinned SDK `src/graphics/vulkan/texture_cache.cpp:349-362` maps `k_24_8` through
`DepthUnorm` and `k_24_8_FLOAT` through `DepthFloat`, both to R32 float with RRRR
as the base swizzle. The load conversion, fetch swizzle and sampling semantics
still matter; choosing `MTLPixelFormatR32Float` is only one step.
Active NativeX `src/textures.cpp:72-76` additionally recognizes depth words read
as RGBA8. These are two distinct consumer interpretations of shared guest data.
Inspect pinned conversion kernels and render-target ownership before adding a
new Metal special case. SDK/local dependency modifications must stay recorded.

## Next runtime validation, after the batch

Keep `metal-gap-integration` and its existing heavy-scene input trace; no manual
controller input. No new replay or scene route is invented here. Before launch,
prepare bounded title/menu and later-scene capture triggers and record expected
trace markers; initial presents 8/18/28 are not substitutes for those captures.

Acceptance requires separate evidence for title background, Start/menu
transition, first playable scene, and replay completion. Report a milestone only
when its own capture/guest evidence exists. Report unresolved capabilities and
incomplete fixtures before the run, not as completed packages.

No build/test/runtime or visual acceptance was performed in this audit. Source
inspection, retained JSON/logs, generated compile flags and decoded register
constants support the findings above. The exact background mechanism remains
unknown; the next work is R0/R1 and the related production/coherence batch,
rather than a standalone format-22 patch.
