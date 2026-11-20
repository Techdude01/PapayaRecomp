# Carbon assignment: GPU attribution and focused native Metal diffs

## Deliverable and execution boundary

Return exactly one downloadable UTF-8 file named
**carbon-metal-gpu-diffs.txt**, containing findings, dependency-ordered complete
unified diffs (implementation plus offline tests), validation commands/results,
and remaining measurement gaps. If attachments are unavailable, return one plain
text code block with this filename. No ZIP, scattered snippets or fictitious
attachments. Produce code changes, not just an optimization list.

Use the bundled current source, not older handoff line numbers. Read AGENTS.md.
Preserve N01–N05 CPU fixes and all accepted rendering/resolve/invalidation work.
Do not modify guest logic, dependencies or unrelated checkout edits. No commits,
resets, manual compiler recipes, game launch or live benchmark in this assignment.
Offline Metal tests may execute GPU work. If your environment cannot execute,
provide proposed diffs and mark commands NOT RUN; never claim validation.

## Current baseline and timing caveats

New saved run:
out/runs/20261115T195047Z-metal-resolve-verification-f02576.
Previous saved run:
out/runs/20261115T190224Z-metal-resolve-verification-5361d8.

The N01–N05 report describes approximately 1.88 ms reduced Resolve CPU cost,
0.31 ms reduced Clear CPU cost, and 0.98 ms interval improvement in its selected
window. Its GPU means (~5.2 ms) are not the previous final-100 ~9.55 ms values.
Do not compare these as identical windows. The handoff includes independently
computed final-100 aggregates and the original report; use explicit frame IDs,
workload and scope definitions for every comparison.

Candidate final 100 completed frames 8180–8279, directly from JSONL:
interval 10.2267 ms, executor GPU elapsed duration 7.5528 ms, Draw CPU 4.5387 ms,
Resolve CPU 1.1967 ms, Clear CPU 1.9154 ms, outside executor 2.4521 ms.
Presentation output/window size also differs between the saved runs. Do not
attribute interval/GPU changes to CPU patches without matching workload/config.

The GPU metric is elapsed executor command-buffer time, not total GPU active
time. Presentation uses another command buffer on the same queue and is not
included in that metric. Queue gaps/overlap and displayed/coalesced guest
presents matter. CPU encoding timers do not measure GPU pass cost.

NativeX is a mechanism reference, not a matched 180 FPS benchmark. Current
NativeX forces single-sample host attachments and uses its own AA; Metal
preserves guest MSAA, including confirmed 2x scene depth. Older saved NativeX
logs show different actual render extents despite configuration labels.
Do not copy single-sample behavior or approximate depth/coverage to claim a win.

## G01 — Required first diff: GPU work census and timing ownership

Provide bounded, opt-in diagnostics that can identify where GPU time goes:

1. Label guest and presentation command buffers and their render/compute/blit
   encoders: draw attachment group, clear, color resolve, depth resolve, logical
   crop, presentation decode/compose. Default path must avoid per-draw formatting,
   JSON/file output or synchronous waits.
2. Record per-frame encoder counts and break reasons: changed attachments,
   compute resolve, partial clear, full clear, crop, submission, other. Track
   actual target sizes/formats/sample counts, load/store actions, and full versus
   partial clear eligibility. Count actual encoder starts, not guest commands.
3. Record separate executor and presentation completion durations with submission
   identity and frame/present identity. Completion handlers must not modify a
   thread-local active Frame or a Frame reused by a subsequent CPU frame.
   Use bounded completion records with owned lifetime and safe consumption.
   Account for mailbox presents that are coalesced/not displayed. Preserve
   existing in-flight fences and same-queue ordering; do not wait to obtain stats.
4. Add a bounded resolve census containing source identity/generation, rectangle,
   sample selection, output format/endian, destination/coverage/generation,
   pixel count and estimated logical bytes written to texture and guest RAM.
   Label these as logical bytes, not measured DRAM traffic. Track next use or
   overwrite where feasible without a resource-history leak.

Prefer existing Metal instrumentation/SDK seams. Do not invent Apple counter
APIs. Encoder labels plus a supported capture are acceptable; CPU scopes are
not an alternative to unavailable per-pass GPU timestamps. Clearly distinguish
what the patch measures from what needs a later Metal System Trace.

## G02 — Preferred optimization diff: defer proven full clears

Investigate NativeX deferred full clears and implement the smallest compatible
Metal version if supported by the actual command path:

- Recognize whole bound-attachment coverage after authentic tiled expansion,
  including explicit rectangles that truly cover the attachment. Captured tile
  size alone cannot establish whole-attachment coverage. Partial clears stay
  exact rectangle operations.
- Store pending color/depth/stencil clear values and masks by attachment,
  then use loadAction=Clear at the next compatible render pass instead of a
  standalone clear pass followed by Load. Preserve per-aspect untouched data.
- Materialize a pending clear before resolve, shader sampling, alias/inheritance
  consumption, presentation, diagnostics/readback or any other real observer.
  Audit all consumers, including stencil-only execution and logical crop paths.
- Never change contents of an already encoded earlier draw. End a prior active
  render pass at a clear boundary where necessary; a later loadAction applies
  to a newly created pass. Replacement/coalescing of pending clears is allowed
  only when intermediate values are unobserved.
- Preserve EDRAM known-word authority updates at the command's semantic point;
  pending GPU execution does not make guest clear/invalidation bookkeeping optional.
- Handle clear-only frames, resource replacement, failure paths, shutdown and
  diagnostic mode explicitly. Do not leave a clear silently unexecuted where
  an observer requires its result. No unconditional DontCare or memoryless swap.

Keep a diagnostics switch or clear separation allowing this optimization to be
measured independently from G01. Do not require a large rewrite to force it in.
If alias/read seams make a complete correct implementation infeasible from
the bundle, return the exact missing seam and measurement diff rather than an
unsafe partial deferred-clear implementation. Offer a smaller supported patch.

## G03 — Conditional third diff: proven redundant resolve reuse

Only implement if correctness can be established with a complete key and
invalidation/generation contract. Otherwise return census/eligibility diagnostics
and defer elimination until measured.

Repeated destination address alone is insufficient. Key all result-affecting
inputs: source identity/content generation, source rectangle, selected samples,
destination layout/rectangle, format, endian/channel operations, and relevant
CPU/alias/destination writes. Preserve copy-clear side effects separately even
if copy work is redundant. The destination's guest RAM AND GPU texture must
still contain the required bytes before skipping execution.

Do not remove guest RAM scatter, defer CPU-visible memory without a read
coherence seam, or import NativeX unread-overwrite skipping wholesale. A CPU
write-watch does not establish that CPU reads are intercepted. Defer broad
ownership-transfer/lazy-writeback design to another assignment.

## Required focused offline tests

Extend CMake-wired tests using authentic GuestExecutor paths and existing
fixtures. Validate consumer-visible contents and ordering, not only counters.

- Full clear -> draw, full clear -> resolve -> GPU sample, full clear -> CPU
  diagnostic read, and clear with no following draw. Check actual color and
  quantized depth/stencil output; no intermediate CPU wait in the deferred path.
- Partial clear preserves outside pixels. Depth-only and stencil-only preserve
  the other aspect. Test multiple clear values, intervening reads/draws, aliases,
  explicit tiled rectangles, supported 1x/2x/4x sample counts and target changes.
- Compare optimized and unoptimized sequences to an independent expected result;
  require fewer clear encoders where eligible, identical output and unchanged
  required RAM writes. Never count eliminating a guest-required clear as a win.
- If G03 is implemented: unchanged source permits reuse; source draw/clear, CPU
  destination mutation, alias write, rectangle/sample/endian/format changes each
  prevent inappropriate reuse. Verify copy-clear flags still perform clears.
- Telemetry lifetime test: completions from older frames and presentation arrive
  after the CPU advances; stats attach to the proper identity and remain bounded
  across dropped/coalesced presents, reset and destruction.

Build cosmic_destruct and affected tests with the existing CMake build tree.
Run the current 11-suite offline gate, relevant timing/runner Python tests and
git diff --check, using fresh out/metal-gpu-offline-tests/ evidence. Preserve
existing fixtures. Record exact commands/status, missing capabilities and all
NOT RUN checks. A patch passing offline tests is not yet a performance win.

## Required response structure in carbon-metal-gpu-diffs.txt

1. Short ranked findings: source-observed behavior versus inferred GPU costs.
2. G01 complete diff and measurement limits.
3. G02 complete diff/tests or precise blocker plus safe alternative.
4. G03 complete diff/tests only if justified; otherwise exact deferred criteria.
5. Offline results/commands and lifecycle/coherence review.
6. One later combined trace/replay plan, not executed here: same input/config,
   stable matched gameplay, labeled pass costs, sizes/MSAA, attachment traffic,
   resolve counts/bytes and separate presentation timing. Retain phase captures
   for user review. Do not promise 180 FPS or invent per-target savings.

Do not expand into N01–N05 CPU tuning, shader rewrites, threading, AA changes,
new dependencies, or broad render-graph infrastructure. Return a few small,
reviewable diffs with preserved behavior and a clear measurement plan.
