# Native Metal gameplay CPU optimization specification

Status: implementation handoff. Complete the offline gate before one combined
runtime verification. This document does not launch a game or claim savings.

## Objective and accepted scope

Reduce the sustained CPU cost entering gameplay while preserving the now-fixed
menu background, full-height scene, original guest logic, texture updates,
resolve ordering, MSAA, and completion-fenced resource lifetimes.

The user requested offline implementation and verification first, followed by
one run testing the combined changes. Do not launch intermediate games after
each package. Use existing authentic captures and offline Metal command buffers
for development. Offline GPU tests are permitted; they are not game launches.

Do not substitute framebuffer content, skip draws, suppress unsupported-feature
errors, mask the problem with a frame cap, or revive old rendering workarounds.
Preserve the current invalid-fetch compatibility behavior and stencil, winding,
and tiled-window corrections. Do not make unrelated NativeX or guest changes.

## Evidence to preserve

Saved diagnostic control:
`out/runs/20261115T144011Z-metal-title-hold-check-a766ab`.

Use frames **4040–4439**, not a startup-versus-gameplay average. Original records
are in `diagnostics/frame-timing.jsonl`; derived summaries are
`last-400-cpu-analysis.json` and `last-100-cpu-analysis.json`.

| Window | Interval | Draws/frame | Texture CPU |
|---|---:|---:|---:|
| 4090–4289 | ~8.3 ms | 7 | ~0.58 ms |
| 4303–4311 | ~42 ms | ~265 | ~11 ms |
| 4314–4339 | ~58 ms | ~290 | ~24 ms |
| Final 100 frames | 57.11 ms mean | 283.94 | 23.28 ms |

Final-100 draw CPU is 50.77 ms, shader scope 0.35 ms, GPU execution 9.80 ms,
and time outside the executor 2.87 ms. Roughly 27 ms remains in Draw outside
the existing texture/shader child scopes. Inclusive scopes overlap.

Transient shader work is separate: 25.66 ms at 4299, 68.22 ms at 4302,
29.40 ms at 4312, and 86.67 ms at 4313. Do not mistake these for sustained cost.

The control exited before capture completion. Its completed frames support
diagnosis, not a clean accepted performance benchmark. Preserve its receipts,
build identity, configuration, replay trace, and failure status unchanged.

## Review of the external analysis

Accept the identified targets: full-content texture verification each batch,
uncached R8 conversion/upload, per-draw index allocation, CPU scratch allocation,
signature aggregation, and append-only ownership intervals.

The following statements are hypotheses or require correction:

- Logs do not establish which additional textures caused the second step, their
  total byte footprint, or how much was hashing versus conversion/upload. Add
  attribution; do not claim 20–40 MB or a specific R8 cause as measured fact.
- The existing hash uses a scalar dependent multiply/XOR over 64-bit words plus
  tail bytes. It is not entirely a byte-at-a-time FNV loop. XXH3 is a candidate,
  but throughput and millisecond savings must be measured locally.
- `GuestExecutor::InvalidateRange` currently only invalidates resolved textures;
  no caller was found in the reviewed integration. A dirty flag without a real
  guest-write observer cannot justify reusing a guest texture indefinitely.
- Partial/strided hashes are prohibited. Dirty flags plus a fast hash do not
  guarantee correctness if the dirty notification itself misses a write.
- Thirty-two fetch constants do not bound all descriptor arrays to 32 entries:
  signed/unsigned views, vertex/pixel stages, and sampler bindings matter.
- Signature extraction occurs outside the current Draw timing scope. Measure
  it explicitly; do not automatically charge it to the ~27 ms Draw residual.
- Removing all history would lose useful failure context. Keep a bounded cheap
  recent-command ring while making full aggregation optional.
- Estimated savings in Gemini's response are not acceptance criteria and may
  overlap. Do not add them together or promise a target FPS.

## Work packages — offline first

Implement sequentially in dependency order. Changes share draw/guest/submission
files; finish and review each package before editing the next. Record actual
test commands, fixture paths, outputs, and limitations in an execution checklist.

### P01 — Attribution and offline measurement foundation

Files: `src/native_metal_timing.h`, `src/native_metal_draw.mm`,
`src/native_metal_guest.mm`, `src/native_metal_classifier.mm`, relevant tools.

Add CPU scopes with documented nesting for signature tracking, index
decode/conversion, texture lookup/verification, texture decode, texture upload,
descriptor/sampler preparation, vertex copy, constants/root packing, and Metal
state/draw encoding. Avoid broad binding scopes silently swallowing texture
child costs. Count shader cache hits/misses separately from compilation.

Add per-frame counters for:

- Guest texture hits, verification hits, hash calls and bytes by base/mip range,
  decode bytes, upload bytes, and R8 decode/upload calls.
- Unique texture identities and format/size buckets; changed identities versus
  merely rebound textures. Keep collection bounded; no per-draw JSON in play.
- Index decoded/converted bytes, new Metal allocations, ring growth/wrap,
  scratch capacity growth, ownership interval count/high-water mark.
- Draw count, primitive/count totals, required texture identities, and shader
  identities sufficient to identify a matched gameplay workload cheaply.

Aggregate at frame boundaries. Preserve existing metric names and support old
JSONL records. New metrics must remain diagnostic-only observations and must
not force readbacks, waits, or extra command-buffer boundaries. Add a small
schema/aggregation test and an offline replay mode producing these counters.

### P02 — Correct full-content verification, then safe invalidation

Files: `src/native_metal_draw.mm`, `src/native_metal_guest.{h,mm}` and the
demonstrated write-notification seam; inspect pinned ReXGlue before adding one.

1. Audit the full guest texture footprint using the SDK layout helpers. Include
   actual per-mip offsets, base/mip allocations, packed tails, row padding where
   relevant, and bounds. Do not hash repeated mip origins while missing later
   mip bytes. Normalize physical addresses and use wide arithmetic for bounds.
2. Replace scalar hashing with the existing XXH3 dependency over the complete
   verified footprint. Preserve exact layout identity, byte counts and content
   change detection. Measure old/new hashing offline on the same captured bytes.
3. Audit guest CPU stores, physical/virtual aliases, inline copies, GPU guest-RAM
   writes and resolves. Document the actual observer and publication/ordering
   guarantees. CPU and GPU producers need distinct generations; never inspect
   in-flight GPU writeback as though it were completed CPU memory.
4. Enable reuse without hashing only for ranges whose writes are reliably
   observed. Any untracked range retains complete hash verification. A missing
   observer is an explicitly supported conservative fallback, not permission to
   assume the texture is immutable. Adding a no-op `InvalidateRange` caller is
   not a completed invalidation implementation.
5. Mid-batch writes must invalidate a previously verified entry before the next
   consumer. An entry's batch ID alone is not proof that its bytes cannot change.
   Keep GPU-resident resolve producers authoritative when valid.

Tests: unchanged reuse, base mutation, last-mip-only mutation, packed-tail
mutation, alias write, overlap edges, identity/layout change, resolve-to-fetch,
CPU overwrite after resolve, and mid-batch update after an earlier draw.
Include an untracked direct-memory mutation test exercising the fallback.

### P03 — Persistent R8 cache with dynamic-data safety

File: `src/native_metal_draw.mm`; build on P02 rather than a parallel cache policy.

Cache tiled and linear unsigned R8 guest textures by complete identity,
including base/mip addresses, pitch, dimensions, endian/layout/mip state and
device. Keep swizzle/view identity separate from raw decoded content.
Avoid repeated Untile/replaceRegion for unchanged data. Do not share a mutable
texture version with an in-flight command buffer that still needs older bytes.

The three-plane video path is dynamic: preserve independent planes and frame
updates; do not route it through an immutable assumption. Cache reuse must not
freeze video, HUD masks, or font data. Unsupported layouts remain explicit.

Tests: asymmetric tiled and padded linear R8; two addresses with the same size;
unchanged repeated draws; changed data within/between batches; per-plane video
updates; and two queued consumers requiring distinct content versions.

### P04 — Completion-fenced indices and reusable CPU scratch

Files: `src/native_metal_submission.h`, `src/native_metal_draw.mm`.

Move DMA index decoding and quad/fan conversion into per-in-flight-bank index
storage. Return buffer plus byte offset and bind that offset correctly through
the IR runtime. Preserve raw-byte endian decoding, index masks/base/min/max,
topology, ordering, and any supported restart semantics. Do not infer support
for unimplemented restart/topology modes.

Only recycle after the bank's completion fence. Handle alignment, capacity
growth, multiple draws, synchronous diagnostics, error exits, and ring wrap.
Never overwrite already encoded offsets when growing; retain old backing
allocations or copy safely before further submission. No per-draw commit/wait.

Replace per-draw descriptor/sampler/resource scratch allocation and fetch-slot
maps with retained-capacity or safely bounded storage. Derive bounds from
translated binding metadata, including both stages and signed variants. Check
overflow explicitly; no truncated resource lists or silently omitted bindings.
Define ARC ownership/lifetime for Objective-C objects in reusable containers.

Tests: authentic 504-index fixture; supported 16/32-bit endian combinations;
quad/fan/list/strip/line paths already supported; sparse and signed/unsigned
bindings; multiple devices/executors as applicable; growth/wrap; and more than
three submissions with fences proving old index/constant bytes remain intact.
Use offline rendered/readback invariants, not only equality of packed arrays.

### P05 — Bounded ownership and economical diagnostics

Files: `src/native_metal_draw.mm`, `src/native_metal_classifier.{h,mm}`,
`src/native_metal_guest.mm`.

Replace duplicate append-only ownership ranges with a bounded representation
of known byte coverage (coalesced intervals or a suitable range structure).
Retain distinctions needed by the existing ownership contract; this tracks
known bytes, not permission to fabricate a CPU producer. Partial removal must
split intervals correctly. Check overflow and 512 MB bounds. Identical repeated
registration must not increase storage indefinitely.

Scope state to device/executor lifetime where needed. Reset only after pending
users are drained, without invalidating another live executor's evidence.
Tests must cover overlapping/adjacent ranges, gaps, repeated registrations,
partial removal, bounds, lifecycle and unchanged unresolved-memory rejection.

Keep a fixed-capacity recent-command ring in fast playback. Make full signature
aggregation and all-32-fetch expansion opt-in diagnostics; do not serialize a
large lifetime histogram on every Present. Preserve failing-command receipt,
guest command totals, and enough sequence/shader/surface context for diagnosis.
Failure detail can be expanded from the failing authentic command. Tests must
show bounded memory across a long repeated offline stream, ring wrap/order,
and correct failure evidence when bulk aggregation is disabled.

### P06 — Optional shader fast lookup, after larger costs

File: `src/native_metal_shader.cpp`. This is low priority (~0.35 ms/frame).

Use the canonical translation cache as authority. If adding a first-level raw
state key, audit every input read by canonical key construction, including
program identity/stage, dynamic register counts, relevant registers, compiler
configuration/cvars, device/vendor assumptions, and pixel-stage elision.
Do not use Gemini's proposed register list without checking completeness.
Do not weaken guest shader identity validation on a cache hit.

Test state alternation, identical bytes with changed supplied identity, pixel
elision, interpolator/clip/MSAA/alpha variants and cache namespace isolation.
If benefit is negligible, record P06 as deferred; it is not needed to ship P02–P05.

## Offline gate — all required before a game launch

Maintain a checklist with P01–P05 completed or explicitly blocked, P06 completed
or deferred, exact commands, artifacts and results. A blocked correctness
contract is not a completed package.

1. Build through CMake: `cmake --build out/build/mac-arm64-release --target
   cosmic_destruct <affected-test-targets> -j6`. Wire new tools through CMake;
   never compile ad hoc. Ensure release-build checks actually execute (no
   assert-only acceptance tests compiled out by NDEBUG).
2. Run the new focused tests above and all existing affected native Metal
   texture/RGBA8/depth, index/topology/binding, state, color/MSAA, stencil/query,
   EDRAM/resolve/guest, replay, presentation/backend and title regression tools.
   Read each tool's usage and record its authentic fixture arguments; a usage
   exit is not a pass. An old unrelated failing fixture must be investigated
   and reported rather than counted as green.
3. Use existing captured bytes for deterministic baseline/candidate offline
   texture and index replays. Report cache hits, hashed/decoded/uploaded bytes,
   allocations and CPU timing. Do not invent the live second-step texture set;
   the old log did not record it. New counters will identify it in the final run.
4. Exercise dynamic mutations and overlapping in-flight frames with content
   readback invariants. Test conservative fallback without write notifications.
5. Run `python3 -m unittest discover -s tools/tests -p test_run_game.py` if the
   runner/profile/schema changes; run `git diff --check`. Preserve unrelated
   working-tree edits, SDK pins and notices. Do not add game assets or generated
   PPC code to tracked files.
6. Record a source/build identity and offline-gate receipt. Confirm no normal
   playback code enables white-fragment controls, one-frame scene probes,
   per-draw disk dumps, verification readbacks or per-command stalls.

## One combined runtime verification after the offline gate

Prepare a named `tools/run-game` diagnostic profile derived from the reviewed
`metal-title-hold-check` configuration, with **all accepted P01–P05 changes**.
Keep the exact saved trace bytes (record SHA-256), time replay clock, Native
Metal backend, 1× scale, 120 Hz refresh, window/output settings, audio and guest
configuration matched to the saved diagnostic control. Preserve the 25-second
neutral-prefix provenance; no manual controller input. Disable scene probes and
bulk signature aggregation; enable lightweight new frame counters.

Keep the mandatory finite hidden-run timer. Allow enough time for the complete
trace and at least 100 stable gameplay presents after its relevant transition.
Use normal managed termination; distinguish timeout, guest exit, trace completion
and target attainment. Do not leave a 10,000-present target known to exceed the
chosen timer and then report the resulting invalid capture as full success.
Visible/windowed interactive jobs remain unlimited; do not add a finite timer
to them. Do not start a second runner or manually press buttons.

Before launch: inspect `tools/run-game plan <profile>`, verify game data through
the runner, record build/config/replay deltas and prepare title/menu plus
gameplay captures. The user reviews fine visual fidelity; automated checks can
reject gross black, cropped or corrupt frames.

After this single run:

- Check actual menu background, Start/menu progression, full-frame playable
  scene, dynamic textures/video/HUD, depth/shadow resource updates, replay
  completion and absence of unsupported/error receipts. Do not call merely
  nonblack pixels a fine-fidelity pass.
- Analyze the same transition and final stable workload. Time-clock inputs and
  changed renderer speed can change the frame at which actions occur: use trace
  markers, shader/primitive/texture identities and draw counts to align phases.
  Frame 4040 in the candidate is not automatically frame 4040 of the control.
- Report separately: transition compilation spikes, sustained texture cost,
  residual draw setup, GPU execution, waits, allocations and ownership growth.
  Identify which resources entered at the second step using new counters.
- Compare against the saved control as a **saved diagnostic comparison**, not
  a matched fresh A/B. The control's early exit and missing fine counters limit
  claims. A live performance improvement is only established for matched
  workloads; no exact savings or 30–60 FPS promise follows from offline tests.
- Reject stale content, missing draws, reordered resolves, lifetime errors,
  silent unsupported states, or unbounded interval/descriptor growth regardless
  of speed. If timing does not improve, use the new attribution to choose the
  next change; do not launch another speculative fix/run cycle automatically.

The runtime gate closes only when its recorded progression/correctness evidence
passes, the user has reviewed required visuals, and remaining performance or
measurement limitations are explicitly documented.
