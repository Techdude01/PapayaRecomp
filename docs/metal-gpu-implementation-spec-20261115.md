# Native Metal GPU attribution and full-clear deferral implementation spec

## Decision

Implement attribution at the actual cosmicR renderer seams, then a separately
switchable, conservative full-clear deferral candidate. Resolve elimination is
diagnostics-only until complete coherence/generation evidence exists.

The supplied carbon_metal_gpu_attribution_and_diffs.txt is design input, not an
applicable patch. It explicitly reports no source access and no execution. Its
src/gpu/metal paths, carbon::gpu::metal namespace, executor command APIs and
tests/gpu/metal layout do not exist in this checkout. Do not create an alternate
renderer to accommodate that diff or apply its guessed integration hunks.

Read AGENTS.md. Preserve the completed N01–N05 CPU fixes and accepted rendering,
guest MSAA, quantized depth/stencil, RAM scatter, coverage, aliases, invalidation,
write-watch rearming, and submission ordering. No guest patches, dependencies,
resets, unrelated cleanup or commits. This phase is offline only; do not launch
the game or run live benchmarks while implementing.

## Current cost breakdown and limits

Saved candidate: out/runs/20261115T195047Z-metal-resolve-verification-f02576.
Use final completed frames 8180–8279 unless explicitly selecting another matched
window. Direct JSONL means:

| Cost | Mean ms | What this establishes |
|---|---:|---|
| Guest present interval | 10.2267 | About 97.8 guest FPS by reciprocal mean |
| Draw CPU, inclusive | 4.5387 | Encoding plus child CPU work |
| Clear CPU, inclusive | 1.9154 | Includes bookkeeping, not GPU clear time |
| Resolve CPU, inclusive | 1.1967 | Includes bookkeeping, not GPU resolve time |
| Outside executor CPU interval | 2.4521 | Not assigned to a GPU stage |
| Executor GPU buffer elapsed | 7.5528 | Overlaps CPU; excludes separate presentation |
| Presentation GPU | Unknown | Must be measured independently |
| Per-pass raster/clear/resolve GPU | Unknown | Requires supported GPU attribution |

CPU scopes are inclusive; do not add children twice. Do not add the 7.55 ms GPU
span to the 10.23 ms interval. Elapsed buffer time is not proof of active shader
time or memory bandwidth. The separate N01–N05 report window (~11.12 ms interval,
~5.16 ms GPU) must not be mixed with these final-100 figures.

There is no measured per-target GPU saving from Carbon. Full-clear deferral
could remove standalone passes and attachment stores/reloads when eligible,
but neither eligibility volume nor cost is currently established. Resolve
census identifies potential redundant work; it does not justify skipping it.
180 FPS is 5.56 ms/frame and is not promised by these changes.

## P0: real integration points and scope

- src/native_metal_submission.h: SubmissionBatch::EndRender, Prepare, Flush,
  Drain, BatchCommand and FinishBatchCommand.
- src/native_metal_guest.mm: GuestExecutor::Impl, command dispatch, Target,
  TiledSurface, ResolveColor, ResolveDepth, present and diagnostic consumers.
- src/native_metal_draw.mm: actual encoder creation/reuse, stencil-only path,
  resolved sampling and logical crop preparation.
- src/native_metal_color_ops.mm: FillRect and color resolve encoders.
- src/native_metal_depth_resolve.mm: depth resolve/readback encoders.
- src/native_metal_backend.mm: presentation submission and drawable callbacks.
- src/cosmic_destruct_app.h: presenter mailbox scheduling and cvar wiring.
- src/native_metal_timing.h, tools/native-metal-*-test.*, CMakeLists.txt,
  tools/metal-timing-summary and relevant tools/tests: telemetry/build consumers.

Inspect current source before editing; another agent may have changed it.
If introducing a helper, keep it narrow and in the current cosmic::metal module.
Do not add a second command/texture abstraction or general render graph.

## P1: bounded GPU census and asynchronous timing

Add an opt-in diagnostics switch independent of clear optimization. Default-off
must avoid record allocation, per-draw formatting, locks and JSON/I/O. Place
fixed labels at actual command-buffer/encoder creation sites when enabled.

Count encoder starts by type/role and break reason, with attachment identities,
actual dimensions/formats/sample counts and per-aspect load/store actions.
Do not equate command count with encoder count. Record full-clear eligibility
and partial/masked-clear reasons using the existing semantic rectangle.

Measure guest and presentation command buffers separately. Each completion
record needs immutable submission/frame/present identity, session/reset epoch,
timestamps/status and a bounded owned destination. Driver callbacks must never
write thread-local active timing or reused CPU Frame slots. Old-session records
must not contaminate a new session after reset. Guard all concurrent accesses
consistently; Carbon writes record fields outside the mutex used for disposition
updates, which is not a sufficient synchronization design.

Capture weak/shared lifetime-safe state rather than raw this. Bound outstanding
records as well as completed history, with overflow counters. A vector cap on
inflight_presents alone does not bound separately allocated callback records.
Do not wait for completion merely to gather telemetry; keep current fences.

Record guest presentation disposition accurately:

- Requested -> coalesced before submission, failed/dropped, or submitted.
- Submitted is not displayed. GPU completion is not displayed either.
- Mark displayed only using existing drawable presented evidence; allow unknown
  or unavailable status. Associate later events by identity, not current frame.
- Preserve lifecycle/reset semantics even if completion precedes presentation.

Export bounded diagnostics at a safe boundary; Carbon's SnapshotFrames helper
alone is not usable run evidence. Extend summary tooling without assuming one
presentation per guest frame or summing overlapping GPU spans. No invented Metal
counter API. Per-encoder labels/census and separate buffer timing are the first
deliverable; actual per-pass GPU duration remains a later trace task.

## P2: minimal exact full-clear deferral

Add an independent default-off candidate switch. Reuse the executor's actual
attachment lifetime and existing clear data; avoid Carbon's generic synthetic
ClearCommand layer.

Eligibility must use actual guest clear semantics after existing TiledSurface
handling and bounds checks. A full clear covers the whole bound attachment and
all required channels/bits for each selected aspect. Do NOT expand a rectangle
to EDRAM tile boundaries or intersect with the draw viewport/scissor to invent
a larger clear. Carbon's ComputeAuthenticExpandedClearRect is not established
guest behavior. Partial, masked and uncertain cases retain existing execution.

Audit existing kClear full/partial classification against actual expanded
attachment extents. An explicitly supplied full rectangle can qualify; a
captured per-tile rectangle smaller than the actual texture cannot qualify by
changing its meaning. Preserve unaffected attachments and aspects.

At the original command boundary, close any prior relevant render encoder and
update guest EDRAM authority/invalidation exactly as today. Store pending clear
values per owned attachment and per color/depth/stencil aspect. Coalesce only
unobserved replacement values. At the next compatible newly opened render pass,
consume pending aspects into loadAction=Clear; untouched aspects remain Load.
Do not modify a descriptor for a pass whose draws are already encoded.

Materialize pending values before any actual observer: resolve, texture sample,
alias/inheritance transfer, crop/blit, diagnostics/readback, presentation and
resource replacement. Include both normal and stencil-only draw paths. Prefer
conservative materialization at uncertain alias boundaries. A pointer match is
not proof of no EDRAM overlap across different pitches/MSAA/depth lane mappings.

Clear-only frames, flush, reset, switch disable and shutdown require explicit
policy. Start by materializing unresolved pending clears before commit/flush,
so existing synchronization semantics remain intact. This may reduce possible
savings but avoids hidden state crossing submissions initially.

Materialization must return and propagate failures. Do not use a void callback
that drops allocation/encoding errors or clears a pending entry before successful
encoding. Preserve source clear-after-copy ordering and exact selected aspect
behavior; never let a deferred clear erase a later draw or a resolve snapshot.

Use existing quantization/value conversion rather than synthetic depth rules.
Keep strong texture ownership and bounded pending storage; on capacity pressure,
materialize safely with errors propagated. Do not erase pending rendering on
Reset unless its work was already preserved or the entire executor is failing.

## P3: resolve diagnostics only

Record bounded source/destination identity, source write generation, rectangles,
sample choice, pitch/layout, format/endian/channel operations, coverage and
estimated logical texture/RAM output bytes. Track CPU/alias writes where truly
observable. Unknown generations/reads remain explicitly unknown.

Do not call a matching resource address a redundant resolve. Carbon's proposed
key omits destination pitch/layout and other operations, and its history does
not establish complete CPU/alias invalidation. Its EndFrame marks unresolved
next-use as end-of-frame, which must not imply the resource is dead or unread
across frames. Evidence-ring eviction must not change rendering decisions.

No resolve skipping, ownership transfer, dropped scatter or lazy CPU visibility
in this phase. CPU write callbacks do not prove CPU read interception.

## Offline validation gate

Extend existing native_metal_* CMake targets or wire one narrowly scoped target
through existing build conventions. No fabricated src/gpu/metal paths, GTest
dependency or pytest tests/timing command. Use the actual configured tree:
out/build/mac-arm64-release. Locate existing Python tools/tests by name.

Required tests run real GuestExecutor/Metal paths, not only Carbon's simulated
pixel vectors:

1. Candidate off/on full clear -> real draw, clear -> resolve -> GPU sample,
   clear -> readback, clear-only frame and flush. Compare actual pixels and
   quantized depth/stencil against independent expected values. Inspect counts
   for eliminated standalone passes where eligible.
2. Partial rectangles, explicit full rectangles, captured tile versus whole
   attachment dimensions, aspect subsets, repeated values, changing reference
   values, intervening observations and changing attachments.
3. 1x/2x/4x where supported; alias/inheritance and clear-after-copy ordering;
   no extra covered pixels or stale resource contents. Preserve guest RAM scatter
   and actual SDK CPU mutation invalidation tests.
4. Telemetry completions after frame advance/reset/destruction; out-of-order
   callbacks, queue overflow, disabled diagnostics, coalesced/submitted/displayed
   presents and presentation callback after GPU completion. Prove bounded storage
   and session identity. Pure helper tests can supplement real GPU tests.
5. Encoding/materialization failure must propagate without losing pending work
   or leaving an encoder open. Do not fake successful allocation.

Build cosmic_destruct and affected suites, then run the existing 11-suite native
Metal gate, relevant runner/timing Python checks and git diff --check. Use fresh
out/metal-gpu-offline-tests/ logs, authentic fixture paths and exact exit codes.
Missing GPU access/fixtures are BLOCKED or NOT RUN, not passed.

Deliver separate attribution and candidate diffs plus an implementation report.
If returning via Carbon, put all code/tests/results in one UTF-8
carbon-metal-gpu-implementation-results.txt. Explicitly identify unfinished seams.
Stop after the offline gate; no gameplay performance claims yet.

## Later verification, separate execution

Preserve the established replay and profile configuration. After offline success,
plan one combined diagnostic candidate run against saved f02576, retaining the
clear candidate switch and labels. Inspect stable heavy-gameplay windows by
workload and phase, not raw frame number alone. Lock actual drawable dimensions,
guest/render sizes, MSAA, cap and trace identity. Treat changed dimensions or
instrumentation as comparison limitations.

Collect a short labeled Metal System Trace in that run if supported, rather
than Carbon's proposed four-run A/B/overhead/trace campaign. Additional live
runs require a concrete unresolved question. Existing saved control reuse remains
the default. Diagnostic trace timing is not a clean benchmark acceptance result.

Report measured eligible full clears, standalone passes avoided, resulting
load/store actions, actual per-pass trace costs where available, executor GPU
elapsed, separate presentation timing and CPU interval. Required rendering and
memory invariants stay intact; retain phase captures for user review.
