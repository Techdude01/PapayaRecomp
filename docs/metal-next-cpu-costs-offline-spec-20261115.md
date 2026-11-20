# Next Metal CPU costs: offline implementation specification

## Objective and scope

Reduce redundant CPU work in resolves and EDRAM clear tracking while preserving
the accepted rendering and the completed tiled depth-resolve fix. Start with
demonstrated repeated work, add attribution for uncertain costs, and finish the
offline gate before one later matched replay. This document does not authorize
a game launch as part of implementation.

Carbon's response is a proposal, not a validated patch: every command was NOT
RUN. Adapt its diffs to the current checkout; do not apply them blindly.
Preserve unrelated edits, captured guest arguments, pinned dependencies, and
guest logic. No new dependencies, manual compiler invocations, commits, resets,
or cleanup of previous artifacts.

## Baseline and evidence

Saved diagnostic baseline:
`out/runs/20261115T190224Z-metal-resolve-verification-5361d8`.
Final completed gameplay frames 7580–7679, approximately 285.51 draws/frame:

| Scope | Mean ms | Interpretation |
|---|---:|---|
| Present interval | 12.4469 | Approximately 80.34 FPS from reciprocal mean |
| Draw | 4.6173 | Inclusive CPU scope |
| Resolve | 2.9618 | Inclusive CPU scope, 16 calls/frame |
| Clear | 2.1652 | Inclusive CPU scope, 8 calls/frame |
| Outside executor | 2.5820 | Separate attribution target |
| GPU execution | 9.5509 | Overlaps CPU; do not add to interval |
| RectClear | 0.0826 | Child of clear/resolve operations |

The recurring 0x0e8e8000 depth fallback is fixed: full 720-row coverage, zero
recurring CPU decode/upload bytes, no pending-GPU fallback synchronization and
no synchronous flushes in this window. These invariants must remain true for
this matched workload; legitimate dynamic CPU textures elsewhere still need
fallbacks. User accepted the baseline visuals.

Code inspection confirms two full `max_element` scans over each depth offset
table on each resolve. Three tables contain 1,048,576, 921,600 and 921,600
entries: approximately 5.78 million entries scanned/frame. Color already caches
its maximum offset. Ownership registration rebuilds a sorted interval vector
even for already-covered ranges. EDRAM tracking still scans known flags while
updating row spans, including spans inside entirely known tiles.

The 17,670,400 span-word counter is work across all EDRAM update call sites,
not proof that all those words or all Clear time belong to one function. Likewise,
unattributed Resolve/Clear time is not proven to be write-watch or state creation.
Treat Carbon's remaining rankings as hypotheses until child timers establish them.

## N01: attribution and observability

Files: src/native_metal_timing.h, src/native_metal_guest.mm and existing timing tests.

- Add bounded scopes distinguishing depth offset-table lookup/build,
  MarkGuestWrite, write-watch arming, ownership registration, EDRAM updates,
  and clear target validation/setup. A single bookkeeping bucket is insufficient
  to decide whether SDK write-watch work is the next target.
- Instrument EDRAM updates in clear and resolve-clear paths, as well as existing
  draw tracking where appropriate. Preserve parent versus child relationships.
- Keep siblings non-overlapping. Close setup scopes before GPU encoding calls;
  cover every attachment and full/partial clear branch, including failure exits.
  Avoid an RAII scope that is stopped on the first attachment and silently
  leaves later attachment setup untimed.
- Keep timing names/schema and summary consumers consistent. Do not reorder
  enums in ways that break existing aggregate loops. Test schema and scope
  behavior; creating a Scope once is not evidence of runtime non-overlap.
- Add lightweight counts for depth offset builds/scans and stencil-view/state
  creations if needed to prove reuse. No per-draw strings or disk writes.

Do not infer allocation absence solely from existing instrumented Metal counters:
those counters may omit view, descriptor and state creation.

## N02: cache depth offset maxima (first implementation target)

File: src/native_metal_guest.mm, ResolveDepth.

- Store offsets and their maximum together, keyed by all existing layout inputs
  (destination x/y, pitch, width, height). Calculate the maximum while building
  the table. On a hit, reuse it without scanning the table again.
- Use that exact maximum for pending guest-write tracking and CPU write-watch
  arming. Keep both operations; do not shorten their range.
- Validate the full tiled footprint with 64-bit arithmetic before encoding or
  mutating producer coverage: base + maximum offset + word size must fit guest
  memory. Empty/invalid rectangles must never reach max-element or allocation.
- Preserve offset contents, endian scatter, selected sample, source rectangle,
  diagnostic path, and required guest RAM writes.
- Repeated layouts should have one initial build and no full-table scans on
  hits. A changed destination point or pitch must use a correctly distinct entry.

Tests must compare actual tiled guest output and watched range against an
independent reference, including nonzero destination offsets, padded pitch,
lower rows, and a near-end-of-memory rejection. Repeated resolve must preserve
fresh depth/stencil values; coverage-only assertions are insufficient.

## N03: ownership interval registration fast path

File: src/native_metal_draw.mm, RegisterGuestMemoryRange.

- Keep sorted, merged half-open intervals under the existing mutex.
- If one existing interval completely contains the registration, return without
  allocating/rebuilding the vector. Preserve per-frame ownership count/highwater
  observation even on this early return.
- Merge overlaps/adjacency correctly. The smallest safe change is a containment
  fast path before the existing merge; an in-place rewrite is optional only with
  equivalent tests and a demonstrated need.
- Preserve zero size, physical bounds clipping, unregister/split behavior and
  all provenance semantics. Registration does not replace CPU write notification.

Tests: duplicate, nested, touching, bridging several intervals, disjoint insert,
unregister and re-register, zero size, and upper physical boundary. Verify
ownership queries and counts against a simple independent interval oracle.

## N04: reduce redundant EDRAM flag scans (second major target)

Files: src/native_metal_edram.h and tools/native-metal-edram-test.cpp.

- For a row span in a tile whose known count is zero, marking it known adds n
  words without scanning flags. For a completely known tile, marking known adds
  zero; invalidating removes n without scanning flags. Mixed tiles still require
  exact counting. Use a named words-per-tile constant, not new magic numbers.
- Always update clear values, including overwriting already-known words with a
  different value or zero. Preserve exact flags/counts and physical authority.
- Row-span shortcuts do not mean a whole tile may be overwritten when only
  part is covered. Preserve depth half-tile swaps, aliases, MSAA and wrap=false.
- `std::count` alone is not a demonstrated optimization. The important change
  is eliminating provably unnecessary scans; do not claim vectorization or
  performance gains without measurement.

Add deterministic tests forcing empty -> full -> partial -> full -> empty
transitions, repeated clear with changed RGBA, partial known/unknown row spans,
depth aliases and physical boundary clipping. Run the existing scalar oracle
over every physical known flag/value and tile count. Keep work counter semantics
consistent; use a separate scan counter if measuring removed scans.

## N05: scoped resource/state reuse (smaller target)

Implement only after N02–N04 pass, keeping these changes independently reviewable.

Depth stencil aspect views:

- Own a lazily created X32_Stencil8 view beside its exact parent attachment in
  GuestExecutor. Strong ownership must follow attachment/executor lifetime.
- Update all target lookup users if introducing TargetEntry; do not leave any
  conversion assuming the map still holds a bare MTLTexture.
- Validate supplied cached views (device, parent, format and compatible extent/
  sample type), keep fallback creation for existing standalone helper callers.
  No unbounded global cache keyed by raw texture pointers.
- Tests must actually recreate/change the parent attachment and verify fresh
  contents. Carbon's repeated-resolve snippet does not replace a texture despite
  its comment. Add invalid cached-view rejection and repeated use tests.

Clear pipeline/depth-stencil state reuse:

- Correct GetRectPipeline cache key to cover device, pixel format, sample count
  and color/depth shader mode. Cache immutable depth-stencil state by device and
  depth/stencil write enables. Dynamic stencil reference/depth values stay dynamic.
- State/view caches need explicit ownership, concurrency, failure handling and
  lifecycle/size reasoning. Carbon's global cache cardinality statement is not a
  universal bound on devices/formats. Prefer existing backend/device lifetime
  where practical; do not introduce stale device-address reuse.
- Validate/create state before opening an encoder, or cleanly end it on error.
  Do not leave an encoder open when state allocation fails.
- Test 1x/2x/4x where supported, color/depth formats, depth-only/stencil-only/both,
  changing reference values, subrectangle preservation and cached re-entry.

RectClear currently totals only ~0.083 ms, so do not promise a large gain from
state caching. It also fixes incomplete pipeline cache keying. Do not merge
passes, reorder clear/resolve commands, or change load/store actions in this task.

## Deferred targets

- Write-watch elision: inspect the actual pinned SDK callback/fault/rearm
  implementation first (locate via configured CMake SDK paths). Carbon lacked
  this implementation. Preserve arming after every resolve until a measured,
  lifecycle-correct alternative is separately specified and tested with repeated
  CPU mutation -> invalidate -> resolve -> mutation cycles.
- GPU pass/resolve/MSAA bandwidth work: GPU time is already 9.55 ms; CPU-only
  reductions cannot establish 180 FPS (~5.56 ms/frame). Attribute GPU passes
  before changing architecture.
- Outside-executor ~2.58 ms and smaller hashing/shader/index costs are separate
  follow-ups. Do not widen this patch series to pursue them speculatively.

## Offline gate, delivery and stop condition

Build cosmic_destruct and affected test targets through
out/build/mac-arm64-release using CMake. Run new/affected tests first, then the
ten existing suites listed in out/edram-followup-tests/offline-gate.json plus
native_metal_color_test and relevant existing runner/timing Python tests.
Reuse authentic fixtures with fresh out/metal-next-cpu-costs-tests/ outputs.
Missing fixtures or GPU access must be reported BLOCKED/NOT RUN, never passed.
Run git diff --check. Record exact commands, exit codes, logs and fixture paths.

Deliver independent assignment-only diffs, an implementation/results report,
and new metrics definitions. If returning through Carbon, package findings,
diffs and results in one UTF-8 carbon-metal-next-costs-offline-results.txt.
Every unexecuted command must say NOT RUN. No game launch during this gate.

Carbon's supplied diffs contain incomplete/stale hunks (including the depth
resolve function signature), limited cache tests and no new EDRAM-specific diff.
Compile and strengthen them rather than treating the response as finished code.

## Later single replay verification (after gate, separate execution)

Use tools/run-game plan metal-resolve-verification, then the existing saved
input trace/config with one candidate run. Compare with 5361d8 final 100 frames
and heavy-transition-relative +41..+140. Check driver, scale, cap, presentation
extent, replay identity, workload and valid_capture before attributing differences.
Do not rerun the saved control or change the cap to manufacture improvement.

Measure interval and GPU execution independently; compare Resolve, Clear,
specific new child scopes and reuse/build counters. Require no regression in
depth producer coverage, CPU mutation invalidation, zero recurring conversion/
fallback sync for the baseline resource, or steady-state scratch/allocation
behavior. Report cache memory growth separately. Retain title/menu and gameplay
captures for user review. Accept >=1 ms matched frame-interval improvement;
flag >=0.5 ms for user review. Instrumented timings remain diagnostic evidence,
not a guarantee of a clean benchmark win.
