# Native Save States and Time Travel

Architecture proposal · 2026-10-14 · macOS arm64 / AOT PPC runtime

## Decision

**Gameplay quicksave is a no-go with the current runtime.** The memory diagnostic tool and existing serializers do not capture a resumable game. Implement a narrowly scoped, pre-entry launch checkpoint first; enable menu/gameplay save/load only after an explicit AOT continuation ABI and complete subsystem snapshot contracts are proven. Build rewind on that validated save/load foundation.

This preserves original PPC behavior and static recompilation. It requires neither a JIT/interpreter nor saving native C++ stacks. A suspended host thread, a RAM dump, and a register dump are each insufficient to resume an arbitrary recompiled call chain.

## Implementation status — 2026-10-15

An opt-in experimental AOT continuation binding now runs through stock
`XThread::Execute()` for a suspended guest thread whose root entry is present
in a registered continuation module. It parks only at generated step boundaries,
copies the `PPCContext` back to `ThreadState`, validates a submitted logical
continuation plus accessible guest-stack bytes before restoring, reinitializes
host FP controls, and returns through normal thread exit only on `Completed`.
The ordinary `FunctionDispatcher` path remains the default and is not used as a
fallback by this experimental binding. Its fixture is built from real PPC
instruction bytes using the production disassembler, `BuilderContext`, and
`DispatchInstruction`; the tested subset is compared with ordinary
`FunctionNode::emitCpp()` output.
It derives independent ascending-GPR spill layouts for the caller and callee;
both localize `r14` and `r17` with distinct values. The runner validates legal
PCs and spill counts before stepping, and rejects malformed frame return chains
before execution.
The current continuation emitter accepts the fixture-validated integer subset
`MFLR`, `MR`, `NOP`, `LI`, `LIS`, `ADDI`, `ADDIS`, `ADD`, `SUBF`, `OR`, `ORI`,
`ORIS`, `XOR`, `XORI`, `XORIS`, `AND`, `ANDC`, `NOT`, `DIVWU`, `MULLW`, `CLRLWI`,
`SLW`, `RLWINM`, `RLWIMI`, `CMPWI`, `CMPLW`, `CMPLWI`, `LBZ`, `LBZU`, `STB`, `STBX`,
`EXTSB`, `CNTLZW`, `TWLLEI`, `STW`, `STWU`, `STD`, `LWZ`, `LWZX`, `LD`, `MTLR`, and `MTCTR`, plus
resolved direct `BL`, internal `B`, `BDNZ`, `BEQ`, `BNE`, `BLT`, `BGE`, `BGT`,
`BLE`, `BLR`, `BCTRL`, `STH`, `LHZ`, `CMPW`, and `TWI`. Resolved direct tail branches use logical frame
replacement. `MTCTR`/`BCTRL` requests are dispatched through the existing live
function table synchronously; the XThread does not publish a checkpoint until
that callback returns. Explicitly contracted returning and nonreturning import
calls are supported, including returning import tail calls that resume the
logical caller. The tail-call flag was introduced in codec schema 5; explicit
per-child return disposition followed in schema 6. The current continuation
ABI is version 6 and the current codec schema is 7. A fixture-validated
guarded terminal direct call records the
caller at the call instruction, preserves LR as the guest return address, and
allows the registered callee to execute, but rejects its attempted PPC return
before changing the frame stack. An opt-in
`aot_continuation_terminal_calls` config entry must name the aligned call PC,
resolved callee, and required `r4`; preflight rejects target mismatches, live
fallthrough, imports, and contracts outside the requested graph. This is an
experimental per-call contract, not evidence that the Cosmic callsite or a
gameplay thread can yet be saved. Production `XThread::Save` remains
fail-closed.
The latest isolated Cosmic preflight applies the guarded contract at
`0x82460D60 -> 0x82460B40`, evidence-supported returning contracts for the RTL
string/TLS/process-type imports, a nonreturning bugcheck contract, and a
temporary returning `NtAllocateVirtualMemory` call-out. It advances through the
newly fixture-validated integer operations, then fails closed at
`0x82476A80`, a call to `RtlRaiseException`. That import has both handled
returning cases and a debug-break/unwind TODO path, so a general returning
contract is not established. All added game-specific contracts remain only in
temporary manifests; no Cosmic root or callsite is enabled in project config.

Unresolved/external calls, other indirect control-flow forms, jump tables,
C++ exception metadata, filtered SEH scopes, unsupported opcodes, and functions
that need unspillable non-GPR or special state fail preflight. A narrow
finally-only subset is now supported with logical-frame cleanup callbacks; it
still rejects finally scopes covering synchronous `bl`/`bctrl` calls because
the frame currently stores the resume PC rather than the call-origin PC. This
remains a deliberately narrow experimental subset; passing its fixture does
not imply arbitrary PPC function coverage.
Controlled tests now cover both a synthetic nested-call fixture and a temporary
authentic XEX PPC leaf (`0x820E0288`) run through stock `XThread::Execute`. The
XEX test parks at a generated instruction boundary, encodes the logical
continuation, restores test guest-memory bytes and stack/context, then completes
with output equal to uninterrupted execution. This is a same-process controlled
continuation, not a complete runtime save: the codec is not a game state file,
and the temporary test explicitly snapshots only the guest memory it uses.
General game builds do not currently enable or select continuation roots. The
experimental binding requires an explicitly suspended guest thread without XAPI
startup, APCs, or startup mutants. It claims one session for one thread and
freezes its registered step table before execution; a second binding and
post-claim registration fail. Registry registration, freeze, state creation and
each execution slice share a reader/writer lock. Its APC-queue rejection checks
use the kernel APC spinlock at startup and safe points. For a thread bound to
this experiment, `XThread::Suspend` and `XThread::Terminate` return
`NOT_IMPLEMENTED` without changing guest state. Cooperative session resume and
cancellation are the only supported control paths. The experiment does not
coordinate scheduler waits, kernel callbacks, GPU, audio, input, or full guest
memory. `XThread::Save` and `KernelState::Save` continue to fail explicitly for
live guest threads. Cosmic roots remain blocked by unsupported SEH/logical
unwind metadata. No game or Catacombs state has been saved or restored.

Update — actual game-thread entry paths (2026-10-15): historical runtime logs
show the main PPC thread starts at `0x82472178`; ordinary game-created PPC
threads use `xapi_startup=0x82479EA0` and supply a separate guest callback
address. A fresh isolated codegen preflight rooted at `0x82479EA0` was rejected
because its callback trampoline has one SEH scope (`[0x82479EC8,0x82479EE8)`),
filter `0x82479EFC`, inline handler `0x82479EF4`, frame size `0x80`, and restore
helper `0x8245CFBC`. The filter delegates to generated function
`sub_82473E78`; no exception path was exercised. The trampoline invokes its
callback through `bctrl`, while the experimental runner currently handles
indirect calls synchronously on the host. Consequently, allowing this root
alone would not preserve a persistent nested guest callback or provide its
logical return frames. Main and ordinary worker roots therefore remain
unavailable. Safe progress requires an explicit nested PPC frame/callout ABI
and validated guest exception-unwind semantics; do not bypass the preflight
gate. Production thread and kernel save APIs remain fail-closed.

Update — generated finally-only cleanup (2026-10-15): the continuation emitter
now emits per-function unwind callbacks for scopes with `filter == 0`, restoring
localized PPC GPRs from logical spill slots, setting the guest establisher `r12`,
running only handlers whose try range contains the saved PPC PC, then calling
the register-restore helper. The callback invokes guest cleanup functions behind
a contained SEH/C++ boundary. If a cleanup fails, the runner discards remaining
logical frames without attempting more cleanup and still exits fail-closed.
Filtered `__except` scopes and synchronous calls inside a finally scope remain
preflight errors; native Windows behavior is not compiled or executed on this
Mac. The synthetic generated-source fixture compiles and runs the emitted
callback, covering both try-range boundaries, nonzero frame-size/establisher
calculation, and cleanup failure propagation.
The continuation ABI was bumped to version 5 for the changed unwind callback
contract. Release builds of `aot_continuation_tests`, `rexglue`, `unit_tests`, and
`kernel_state_save_tests` passed; focused `[seh]` passes **81 assertions / 7
cases**, full continuation suite passes **1,681 / 77**, SDK unit suite passes
**1,001 / 221** (4 existing BitStream skips), and kernel-state suite passes
**554 / 56** (2 environment-gated XEX skips).
This does not make the filtered `0x82479EA0` XAPI trampoline or Cosmic roots
eligible and does not enable game or Catacombs save/load.

Update — rechecked real Cosmic main root (2026-10-15): the freshly built
codegen, run with an isolated manifest and read-only XEX input, rejects
`0x82472178` at its filtered scope `[0x82472194,0x82472320)` (`filter=0x82472330`,
inline handler `0x8247232c`, frame size `0x1f0`, restore helper `0x8245cfb8`).
Generated PPC shows the filter calls `sub_82473E78`, which reads a global object
and vtable and performs an indirect call; its filter decision cannot safely be
replaced with a constant or a finally-only cleanup. Separately,
`RtlRaiseException_entry` in the SDK still has an unwinding TODO and debug-breaks
for exception codes outside its known thread-name/C++ cases. These are
codegen/static-source observations only; no game exception was raised at
runtime. This confirms the next work is guest exception dispatch with preserved
fault PC/context and live filter calls, not broader finally-only admission.

Update — registered indirect continuation callees (2026-10-15): the opt-in
runner now treats an indirect guest target as a logical PPC frame when the
target exactly matches a registered continuation function entry. A focused
fixture parks with caller and child frames, encodes/decodes the checkpoint,
and resumes through the caller. A second fixture exercises the same checkpoint
round-trip through stock `XThread::Execute`, including a second safe boundary
before thread completion. A tail-call fixture also proves frame replacement
preserves the return to the logical caller. Unregistered targets retain live dispatch.
This does not make the `0x82479EA0` XAPI trampoline eligible: its SEH-protected
callback cannot yet be represented or unwound. No game thread or gameplay
state was saved.

Update — observed worker roots (2026-10-15): historical runtime logs show
`ExCreateThread` invoking `0x824EE840` with guest context `0x4005CEC0`; related
starts `0x824EE870`, `0x824EE8A0`, and `0x824EE8D0` share that context.
Generated-code inspection shows these roots are short wrappers that call a
method from the context object's vtable. An isolated real-XEX codegen preflight
for `0x824EE840` succeeded and emitted 12 continuation PCs including its
indirect call, so it is eligible as a function root. The actual vtable target
was not captured, and stock XThread still rejects binding when XAPI startup is
present; this is not a game-thread restore. Another observed worker root,
`0x82248C68`, is not currently eligible: its reachable graph hits
`NtSetEvent` without a continuation contract. That call was left unsupported
because event signaling must be coordinated with kernel event/wait state.

Legacy object-table restore now preflights the capacity/count payload before
resizing or reading through the assert-only `ByteStream` API. It rejects
truncated input, allocation failure, and attempts to shrink a live table; the
kernel restore path propagates this failure and rewinds to the record start.
`KernelState::Restore` bounds the legacy prefix and preflights every supported
event, file, semaphore, and symbolic-link record's serialized framing and
primitive fields before applying the handle table. It also verifies that every
positive incoming handle-table slot is bound by exactly one supported object
record and that each serialized handle refers to a positive slot. Nonzero
guest-thread counts, unsupported object tags at any record index, malformed
supported records, zero-handle objects, and orphaned/duplicate/misaligned
handle bindings therefore fail before object-table mutation. This is not fully transactional restore:
file reopening, host resource creation, and other semantic/runtime failures can
still occur after application starts and leave partial state.

Update — test-only nested SEH unwind proof (2026-10-15): a focused continuation
fixture now parks after pushing a child logical frame, encodes/decodes and
restores at the callee entry, then raises a deterministic `SehException`.
Because the production continuation runner has no serialized exception/unwind
contract, this fixture keeps cleanup dispatch outside the runner and verifies
the expected callee-to-caller order against the ordinary generated-SEH cleanup
pattern in `function_graph.cpp`: reverse-order finally handlers followed by
each frame's register restore helper. Normal yield runs no cleanup, and the
throwing state is not encodable as a checkpoint. Focused tests pass 44
assertions; the full continuation suite passes 1,512 assertions / 70 cases,
the SDK unit suite passes 967 assertions / 220 cases (4 existing bitstream
skips), and kernel save-state tests pass 554 assertions / 56 cases (2 existing
environment-gated skips). This demonstrates only fixture cleanup ordering; it
does not add production SEH continuation, make Cosmic roots eligible, or enable
gameplay save/load. Production `XThread::Save` / `KernelState::Save` remain
fail-closed for active PPC threads.

Update — pre-entry cross-process harness (2026-10-15): the opt-in integration
test captured 47,743,232 serialized guest-memory bytes plus timestamp and
launch-descriptor fields into an ad hoc `PES1` test record. A fresh tool runtime
restored that record, verified the launch descriptor, rebound two current
process `KPCR::host_stash` context pointers, and left the main PPC entry
suspended. A second `Memory::Save`, before host-pointer rebinding, matched the
47.7 MB captured memory payload byte-for-byte. Capture/restore passed 16/33
assertions; incompatible identity and one-byte-truncated-record checks passed
13/15 assertions. This validates the
test harness's `pre_entry` experiment, not a production state-file API: it does
not serialize/restore `KernelState`, execute/resume PPC after restoration, or
represent a gameplay save. The test re-creates the launch runtime in the new
process, then applies guest memory and selected timestamp state; unsupported
runtime objects remain outside its contract.

The latest rebuilt test reran capture and restore as distinct processes against
the read-only Cosmic XEX: capture passed 85 assertions / 2 cases and restore
passed 102 / 2, writing `/private/tmp/cosmicR-preentry-20261015-2226.state`.
The fresh-process restore again kept entry `0x82472178` suspended. The observed
test harness does not register compiled game PPC modules, so it does not yet
exercise `RebindMemoryFunctionTable`; that restore primitive currently has a
separate unit regression only.

## Evidence and current capability

Audit basis: the working SDK at `external/rexglue-sdk`, based on revision `362cd5623b009ed390b1b3f79c50ec3105627cef` with local changes. The parent repository has no commit yet. References describe the current working files, not a claim that the clean SDK revision has identical behavior. Synthetic fixtures and a temporary authentic-XEX harness have demonstrated an opt-in continuation on stock `XThread::Execute`; no complete runtime or game-state checkpoint has been demonstrated.

| Area | Verified current behavior | Consequence |
| --- | --- | --- |
| Memory diagnostic | [`tools/memory-snapshot`](../external/rexglue-sdk/tools/memory-snapshot) attaches LLDB and calls `LogProtectionSnapshot`; [`xmemory.cpp:465–539`](../external/rexglue-sdk/src/system/xmemory.cpp#L465) reports allocation, physical aliases, host protections and watches. | Useful diagnostics; no memory payload capture, state file or restore. |
| Memory serializer | [`Memory::Save/Restore`](../external/rexglue-sdk/src/system/xmemory.cpp#L842) traverses `v00000000`, `v40000000`, `v80000000`, `v90000000`, the physical heap, and its `vA0000000`, `vC0000000`, and `vE0000000` alias views. [`BaseHeap::Save`](../external/rexglue-sdk/src/system/xmemory.cpp#L1220) writes page metadata and committed bytes, temporarily changing protection. `Memory::Restore` now preflights the full serialized layout and checks allocated page-region bounds across these heaps before mutating any heap; the regular per-page path also reports failed commit/protection calls. | A building block, not an atomic or portable whole-runtime snapshot. Alias views duplicate metadata and shared bytes in this format; alias protection/watch semantics still need an explicit contract, and a host mapping failure during application can leave a partial restore. |
| Host addresses in guest mappings | [`Memory::SetFunction`](../external/rexglue-sdk/src/system/xmemory.cpp#L927) writes native function pointers into mapped function tables; [`XThread::Create`](../external/rexglue-sdk/src/system/xthread.cpp#L421) stores a context pointer in `KPCR::host_stash`. | Raw bytes contain process-specific pointers. Restoring them across ASLR/processes is unsafe without exclusion and rebinding. |
| Threads | [`XThread::Save`](../external/rexglue-sdk/src/system/xthread.cpp#L1196) rejects both guest and host XThreads; `KernelState::Save` checks both the kernel's registered-thread map and object-table inventory before writing bytes, so releasing a handle cannot hide a still-live thread. [`XThread::Restore`](../external/rexglue-sdk/src/system/xthread.cpp#L1209) also rejects before reading state or creating a host thread. The obsolete register-only `ThreadSavedState` layout and copy helpers were removed because they omitted continuation semantics. | No thread is omitted on the assumption that another subsystem will reconstruct it. GPU/audio/dispatch workers need explicit reconstruction contracts; PPC continuation support remains unavailable to stock game execution. |
| Kernel objects | [`KernelState::Save`](../external/rexglue-sdk/src/system/kernel_state.cpp#L1272) propagates unsupported thread/object serialization failures and restores the stream offset. Before writing, it permits only event, file, semaphore, and symbolic-link tags backed by their expected runtime classes; it also rejects every live thread, host-backed/named objects, writable files, invalid handle-table bindings, and unrecorded module registries (including static recompiled-module mappings). Fresh-runtime KernelState tests restore initialized events, semaphores, symbolic links, and a read-only file handle/path/position/completion-event state. [`KernelState::Restore`](../external/rexglue-sdk/src/system/kernel_state.cpp#L1488) rejects targets with existing kernel objects or active kernel registries before table application; it preflights supported record framing and fields, then cross-checks all serialized handles against the incoming table before application. | A limited object-only KernelState record roundtrip works only into a clean tool runtime. Mutants fail closed because ownership depth, abandoned state, and queued waiters are not exposed by the host abstraction. Listener records fail closed because Restore registers them, including listeners whose source registration had already been removed. Save/Restore support for module objects, timers, IO completion, sockets, and other tags is incomplete. Preflight cannot guarantee backing-file reopening or host-resource creation; semantic/runtime failure after application starts can still leave partial state, so Restore remains non-transactional. The internal marker is now `KRN2` and rejects the earlier `KRNL` record layout; it is not yet a whole-runtime state-file envelope with build/profile metadata. |
| GPU | [`CommandProcessor::Save/Restore`](../external/rexglue-sdk/src/graphics/command_processor.cpp#L282) stores only six ring-buffer fields. It now rejects null, unpaused, or undersized streams before mutation. [`GraphicsSystem::Save/Restore`](../external/rexglue-sdk/src/graphics/graphics_system.cpp#L384) preflights the whole eight-word record before writing callback fields, and requires both graphics and command-processor pause flags. [`Pause`](../external/rexglue-sdk/src/graphics/command_processor.cpp#L263) fences the worker, without expressing a complete GPU-device snapshot. | These guards prevent false success and partial stream writes for invalid boundaries; they do not represent registers, EDRAM/render targets, device work, resource coherency, or prove submitted Vulkan work is complete. The graphics serializer remains unsuitable for active gameplay state. |
| Audio | [`AudioSystem::Save/Restore`](../external/rexglue-sdk/src/audio/audio_system.cpp#L297) has a legacy client-descriptor format, but Save rejects a live audio worker or client before writing because XMA registers/contexts, queued work and callback timing are not serialized. Restore accepts only the bounded empty record and refuses replacement of a live subsystem. | No live audio snapshot or restore has been demonstrated. Decoder/mixer progress, queued samples and callback ordering need a versioned contract before active audio can be captured. |
| Files | [`XFile::Save/Restore`](../external/rexglue-sdk/src/system/xfile.cpp#L323) stores path, position, access, synchronous/directory flags, and the auto-reset completion event's signaled state, then reopens the file. Save shares the per-file lock with reads, writes, position changes, and rename, and refuses a file with registered I/O completion ports because their associations are not serialized. Directory handles fail closed because their query pattern/cursor is not stored. A failed reopen clears partial handle bindings. `KernelState::Save` rejects writable/append-capable file handles until a disk-overlay snapshot contract exists; a focused fresh-runtime `KernelState::Save/Restore` roundtrip confirms a read-only file's handle, path, position, and completion-event state are restored. | The reopen uses current backing-file contents and identity; those are not snapshotted. Pending operations, directory iteration, writable overlays and a global capture boundary still need contracts. The enclosing `KRN2` component marker does not yet provide a persistent whole-runtime state file. |
| Time and input | [`clock.cpp`](../external/rexglue-sdk/src/core/clock.cpp#L27) keeps guest clock bases/ticks in host globals; [`input_system.cpp`](../external/rexglue-sdk/src/input/input_system.cpp#L95) maintains host device enumeration/assignment. [`XTimer::SetTimer`](../external/rexglue-sdk/src/system/xtimer.cpp#L40) binds native timers and callbacks to threads. `XboxkrnlModule` owns an active 1 ms host `HighResolutionTimer` that writes `KeTimeStampBundle` export `0x00AD`. `Clock::RuntimeState` captures/restores logical guest time while rebasing the host tick anchor; `XboxkrnlModule::TimestampSnapshotState` combines it with the 24-byte guest bundle. The owner now has a 68-byte canonical little-endian `XTS1` ByteStream codec; pause drains the updater before capture/restore, then restart re-arms it. | RAM alone misses guest-visible time, device state and asynchronous events. A real pre-entry Cosmic run located the bundle's uptime-ms word at `0x3000A010`; active consecutive `Memory::Save` calls differ only within that 4-byte word. With the timer paused, repeated memory captures are byte-identical, and the uptime field advances after state load/restart. The codec rejects truncated and unsupported-version records without advancing the input cursor. The component bytes can be moved between compatible runtimes because the destination resolves its own export; they are not a whole-game state file with title/build metadata. A pre-entry Cosmic census found four host-backed module objects, two XThreads, and no guest XTimer objects. There is still no global guest safe point, complete timer/callback inventory or whole-runtime barrier. Input enumeration/assignment and delivered samples are not captured. Whole-runtime capture must continue to fail closed. |
| Launch boundary | [`PrepareModuleLaunch`](../external/rexglue-sdk/src/system/kernel_state.cpp#L548) creates the main thread with `X_CREATE_SUSPENDED`. [`RexApp::SetupLaunch`](../external/rexglue-sdk/src/ui/rex_app.cpp#L464) prepares it and initializes shader storage before `OnPostLaunchModule` and `Resume`. | A real pre-entry boundary exists for the first slice; its precise hook and state inventory must be fixed. |

## User-visible contract

The eventual feature provides explicit save slots, quicksave/quickload and a bounded rewind timeline. State files are local runtime checkpoints, distinct from the game's own persistent saves. Each slot shows title/build compatibility, checkpoint kind and capture time; thumbnails are optional presentation data.

Initially expose only a developer **launch checkpoint** action. Label its capability `pre_entry`; never advertise it as a gameplay save. A capability query returns available kinds and precise blocking subsystems. Requests at unsupported points fail visibly, without a success notification or a partial file. Later menu/gameplay checkpoints require verified runtime progression to those milestones before availability is claimed.

## State boundary: serialize meaning, rebuild host resources

| Serialize explicitly | Rebuild or rebind on load |
| --- | --- |
| Canonical guest memory contents; allocation/reservation/protection metadata; logical alias mappings. Store physical backing once, not once per alias. | Host virtual mappings and page protections appropriate to the machine's page size; protection reconciliation, watch registrations and dirty tracking. |
| Guest thread IDs, PPC registers, TLS/stack addresses, continuation frames/labels, thread lifecycle and suspend counts; complete scheduler and wait state. | Native threads/fibers, locks, condition variables, native TLS and context pointers. No native stack bytes or function addresses in the format. |
| Stable kernel object IDs/handles and references; event/semaphore/mutant ownership; APC/DPC queues, waits, timer deadlines/periods and callback targets. | Native wait handles, timer instances and callbacks, after all referenced objects and threads exist. |
| Guest clock/tick epoch, frequency/scaling and deterministic event order; input samples already delivered and logical assignment/packet state. | Host clock anchors, physical controller connections and presentation input. Do not serialize OS device pointers. |
| GPU guest registers, ring progress and authoritative GPU-owned data that cannot be reconstructed from RAM, including relevant render-target/EDRAM contents. | Vulkan device objects, queues/fences, pipelines, descriptors, uploads, caches and swapchain. Shader cache may accelerate reconstruction but is not correctness state. |
| Audio client descriptors plus guest-visible decoder state, stream positions and pending callback/event order. | Output devices and drivers; discard stale host output queues, reconstruct decoding and resume against the restored guest clock. |
| VFS logical paths/mount identity, access/position, verified content identities, outstanding logical IO/completions and writable-overlay generation. | OS file descriptors. Reopen only within configured mounts and verify identity before permitting execution. |

Maintain a registry of every host-address-bearing guest range/field, including function tables and `host_stash`. Exclude or canonicalize those bytes and rebuild them after memory restoration. The two observed examples are a minimum inventory, not proof that all host pointers have been found. Cache invalidation alone cannot recover authoritative GPU-only state or omitted execution state.

External writes need timeline semantics. For supported gameplay checkpoints, route guest-writable storage through a versioned overlay; restoring selects the captured generation, and divergent execution creates a new branch. Do not silently roll back arbitrary host files or reissue already completed writes. Reject network sessions and any unmodeled external side effect in the initial supported profile. Ordinary persistent game saves remain governed by an explicit export/commit policy separate from checkpoint creation.

## Container and compatibility

Introduce a new container rather than publishing the legacy `ByteStream` structs as a stable format. Recommendation: fixed-width little-endian fields with explicit lengths and no compiler padding; guest memory payload retains its original byte representation.

- Header: magic, container major/minor, checkpoint kind, capture UUID, parent/timeline UUID, guest tick/frame marker, required feature bits and a bounded chunk directory.
- Compatibility manifest: title/XEX and asset-manifest hashes, generated AOT code identity, continuation ABI version, runtime/SDK revision plus local source/build identity, behavior-affecting configuration, guest memory layout and GPU state schema. A revision alone is insufficient for this dirty SDK tree.
- Chunks: independently versioned memory map/pages, pointer-rebinding manifest, threads/continuations, scheduler/kernel objects, clock/events, VFS/overlay, GPU, audio and input. Directory entries contain type, required/optional flag, offset, encoded/decoded sizes, codec and checksum. Optional screenshot/description chunks never affect correctness.
- Integrity: validate all bounds, overlaps, counts, references, decoded-size budgets and checksums before applying state. Unknown required chunks/features or incompatible schemas fail; unknown optional presentation chunks may be skipped. Checksums detect damage, not authenticity; treat imported files as untrusted data.

Start with exact build/profile compatibility and no migration promises. Reject mismatches with a useful reason before touching a running session. Versioned schemas permit future migrations only when separately implemented and verified. Save to a temporary sibling file, flush it and atomically rename only after every required subsystem succeeds; preserve the previous slot on any failure.

## Safe capture and restore protocol

A runtime-owned coordinator is the sole authority for capture/load. UI requests enqueue work; the UI thread does not suspend arbitrary native threads or serialize while holding subsystem locks.

1. **Preflight:** verify checkpoint kind, subsystem support, memory budget, writable-overlay policy and complete guest object/thread inventory. Permit only one operation at a time; close admission of new guest work and asynchronous callbacks under a capture epoch.
2. **Reach a barrier:** running guests must cooperatively reach compiler/runtime safe points with no unrepresented native guest call frames or host locks held. Represent blocked waits as scheduler state; host workers needed to settle existing work must remain serviceable. Unsupported foreign calls or non-cooperative threads time out and reject the operation.
3. **Quiesce producers:** settle or record every pending IO/APC/DPC/timer/audio completion exactly once, drain graphics command processing and wait for submitted Vulkan work, then materialize required GPU-owned data. Agree on a single guest tick/event cut and freeze guest time. Each subsystem acknowledges the same epoch; a frame boundary alone is insufficient.
4. **Capture immutable state:** reconcile memory aliases/protections and serialize a complete inventory into owned buffers. No guest or host worker may mutate captured state. Release the barrier promptly after the immutable copy; compression and disk IO may continue asynchronously. Report success only after durable container commit.
5. **Restore off to the side:** validate first, then create a fresh runtime/process; recreate the identical launch environment, memory layout and code registrations. Restore canonical memory and logical objects in dependency order, rebind host pointers, restore execution/scheduler and peripheral state, then check object/reference counts and subsystem invariants before allowing callbacks or guest execution.
6. **Publish and resume:** activate the restored session only after all participants succeed; reset host clock anchors, invalidate/rebuild derived GPU caches and output queues, then release participants through one resume barrier. If fresh-runtime staging is unavailable, refuse in-place load until a proven rollback design exists.

Every failure carries the subsystem and checkpoint stage. Capture failure unwinds gates/temporary protections and resumes the original session. Load failure destroys the staged session and preserves the original one. Never drop a guest thread/object to salvage a save; never continue with a partially loaded kernel, mismatched asset, stale pointer or failed file reopen.

## First vertical slice: pre-entry launch checkpoint

Scope: one exact build, asset profile and backend; capture after `PrepareModuleLaunch` and shader storage initialization, immediately before the launch callback/resume sequence. Audit `OnPostLaunchModule` for mutations: either include its effects and capture after it while still suspended, or run it once after restore under a documented invariant. Do not allow a second invocation to duplicate launch side effects.

The slice records the launch recipe, canonical initialized guest memory/allocation map, module registration identity, initial guest objects and a complete initial-thread descriptor (entry point, arguments, stack/TLS/KPCR and suspend state). Admit only the demonstrated object/resource set: no started guest thread, active timer, pending callback/IO, live audio client, submitted guest GPU work or unsupported object. Unexpected activity rejects capture rather than broadening support implicitly.

Load in a fresh process by preparing the same suspended launch, rebuilding host resources and validating the reconstructed object IDs and layout before applying canonical state. Explicitly construct/rebind the initial execution thread from the launch descriptor. `XThread::Restore` now rejects all serialized guest-thread records; launch restoration must use a separately validated suspended-launch descriptor, not a partial `XThread` record. Rebuild function tables and every host pointer field, then enter the original PPC entry point exactly once.

Acceptance gate: repeated fresh-process/ASLR round trips reach the same **already demonstrated** startup milestone as a normal launch; guest memory/object invariants and first execution path agree, with no stale pointer, duplicate thread or callback. This proves launch reconstruction only. It does not prove saving after entry, faster startup, menu support or gameplay quicksave.

## Gated roadmap

| Stage | Required work | Go/no-go evidence |
| --- | --- | --- |
| 0. Inventory and launch slice | Versioned container, strict all-or-nothing errors, pointer inventory/rebinding, launch descriptor and staged fresh-process restore. | Pre-entry acceptance above; unsupported states rejected with original session intact. |
| 1. Resumable AOT execution | Design a versioned continuation ABI in codegen/runtime. Spill live PPC state and represent every active guest call frame, return target and local value affecting future execution as logical frames/labels. Cover nested direct/indirect calls, recursion, fibers, exceptions and guest/host call boundaries; recreate scheduling, waits and lock ownership without native stack snapshots. | Resume multi-thread test programs at safe points inside nested calls and blocked waits across a fresh process; compare subsequent execution traces. Registers plus a PC are insufficient. Stop here if the ABI cannot preserve guest semantics. |
| 2. Complete save/load | Fail-closed kernel serialization, full timer/async/clock contracts, authoritative GPU state, audio/decoder reconstruction, input state and versioned writable storage. Audit every reachable object type and backend. | Repeated saves/loads at verified menus and gameplay milestones, including GPU/IO/audio/wait stress; subsequent guest-visible behavior agrees. Enable only the tested profile and reachable state set. |
| 3. Bounded rewind | Reuse the same coordinator and correctness state; add periodic full checkpoints and page/subsystem deltas under an explicit RAM/time budget. | Rewind restores coherent gameplay repeatedly within measured pause/restore budgets; no dependence on evicted bases, stale GPU data or future side effects. |
| 4. Optional replay precision | Log guest-observed input, time and asynchronous event results/order, plus a deterministic scheduler if replay between checkpoints is required. | Deterministic trace/state checks reach the requested point from a checkpoint. Do not promise frame-exact replay from controller input alone. |

Rewind starts with directly restorable checkpoints; replay is optional. Track dirtiness by canonical backing page, respecting physical aliases, guest subpages versus macOS host pages and existing GPU protection/watch mechanisms. Include allocation/deallocation changes and all non-memory subsystem deltas. Use a full base plus bounded delta chains; evict entire dependencies together. Seeking keeps the guest paused, previews the restored point and resumes into a new branch on release, discarding its future history while preserving storage isolation.

## Validation and performance plan

Implementation must add focused checks at each gate; this proposal itself requires no builds or tests.

- **Integrity/failure:** truncated/oversized/unknown chunks, checksum damage, incompatible AOT/assets/configuration, disk-full/interrupted save, failed resource creation/reopen and injected subsystem failures. Assert no partial success, prior slot loss or mutation of the original session.
- **Memory and execution:** cross-process ASLR, function-table/KPCR rebinding, alias equality and 4 KiB guest versus larger host-page protections; guest object/handle identity and complete thread counts. For later stages include nested calls, indirect returns, timers/APCs, fibers, lock ownership and blocked waits; verify future execution, not only immediate register equality.
- **Subsystem continuity:** GPU readback/render-target correctness and subsequent frames; audio callback/decoder continuity; pending IO completion exactly once; timer phase and guest time; controller disconnect/reconnect; writable-overlay branches. Use original PPC behavior and actual runtime progression as the reference. Save/restore hashes alone cannot prove visible rendering or gameplay.
- **End-to-end:** repeated slot overwrite, launch/save/load cycles and rewind across allocations, scene changes and storage writes; long sessions under pressure. Record exact build/profile, commands, expected invariant, results and next unsupported contract.
- **Measure before setting product budgets:** p50/p95/max barrier pause, immutable-copy time, load-to-resume time, encode/decode/disk time, committed/dirty canonical bytes, GPU readback, state size, rewind history duration and peak memory. Separate pause from background compression and include worst-case dirty scenes. Prefer full copies initially; adopt compression/deltas only after correctness, then choose cadence and capacity from measurements. No performance claim is established by this audit.

**Go/no-go:** the launch slice is a bounded candidate for future implementation, with its restoration gaps called out above. Gameplay save/load remains disabled until stages 1–2 pass; rewind remains disabled until complete save/load is demonstrated. Existing memory snapshots and legacy serializer success are never sufficient evidence to bypass those gates. At publication, this document was a design specification only; see the implementation status update below for subsequent changes.

## Implementation status update — 2026-10-14 late evening EDT

The historical source audit above described the pre-change tree. The first
runtime foundation has since been implemented in the working SDK:

- `XThread::Save` now rejects every guest thread because neither active
  continuations nor suspended launch state can be restored reliably.
- `KernelState::Save` propagates thread/object serialization failures and
  restores the output stream offset rather than emitting a partial success.
- `rex::ppc::AotContinuationRunner` is an experimental, separate ABI prototype
  for explicit AOT steps. Its value-owned state includes PPC registers,
  function/PC/return-PC frames and spills, guest stack bytes, thread ID,
  lifecycle, suspend count, KPCR and TLS addresses. Waiting/exited states reject.
  A test-only codec writes fixed-width little-endian fields for the complete PPC
  context and logical continuation state; it rejects unsupported lifecycle
  states (including `Running`), invalid stack bounds/pointers, truncation and
  trailing data, and decodes transactionally. This format
  is same-build test data without title/build identity or compatibility policy.
  A recursive caller/callee fixture yielded at the deepest of three callee
  activations, encoded/decoded four logical frames plus bounded guest-stack
  memory, resumed through a fresh runner, and matched uninterrupted execution.
  The callee also executes real PPC `stwu r1,-16(r1)` and `lwz r1,0(r1)`
  prologues/epilogues through ReXGlue's production builders. At the checkpoint,
  `r1` is 192 after three 16-byte stack allocations, and each guest backchain
  contains its caller's stack pointer. Restoration resumes with that same stack
  pointer and returns to 240 after all nested activations unwind.
  The recursive activations localize distinct `r14` values (5, 6, 7); caller
  and callee independently localize `r14` and `r17` as native C++ variables.
  Production `AnalyzeContinuationGraph` and `EmitAotContinuationModule` derive
  sorted per-function legal PCs and spill layouts, then emit step functions
  directly from sealed `FunctionNode` blocks. The compiled fixture registers
  and runs those production-emitted functions and keeps recursive values in
  separate frames.
  This verifies two GPR spill slots in one bounded recursive-call fixture, not
  general spill completeness. A test-only fixture also crosses a yield and
  encode/decode boundary inside the `XThread::Create` host-thread wrapper after
  `ThreadState::Bind`. It runs on that XThread's committed guest stack (excluding
  inaccessible guard pages), copies canonical guest-stack bytes at the yield,
  and uses a coordinator condition variable to inspect the checkpoint while the
  worker is parked with no PPC step active. After deliberately diverging the
  live register and stack bytes, it restores the saved context and stack into
  that same worker and completes the original PPC fixture. It then resets the
  test stack and runs the ordinary generated version through the production
  `FunctionDispatcher`, confirming matching `r3`, final `r1`, and guest store.
  This compares the two bounded paths; the normal generated PPC call is not
  paused or serialized. The continuation still uses its experimental step
  runner: game-thread scheduler suspension, kernel callbacks, and the
  production XThread save API do not use this continuation path. The opt-in
  emitter remains separate from normal `FunctionNode::emitCpp()` output.

Focused test results: Debug, Release, and RelWithDebInfo
`aot_continuation_tests` each pass 601 assertions across 7 cases. Its
recursive resume test performs repeated encode/decode into fresh runner state
at bounded instruction slices before matching uninterrupted completion. It
fills and verifies all 32 GPRs, 32 FPRs, and 128 vector registers field-wise
through the test codec. The bound-`XThread` case confirms this controlled guest
context and committed stack can resume on the same bound worker after a
cooperative test-only pause. It then runs the ordinary generated fixture
through the production `FunctionDispatcher` on the same worker and compares its
return value, restored stack pointer, and guest-memory store. This is parity for
the bounded fixture only; it does not suspend and reconstruct an ordinary
running runtime thread. Direct
`kernel_state_save_tests` runs pass 89 assertions across 8 cases in each build
configuration when host guest-memory mapping permission is available. Sandboxed
kernel tests abort before assertions while reserving guest memory
(`xmemory.cpp:147`). CTest discovery in this build directory registers no tests.

The production emitter obtains ordinary PPC instruction bodies through
`Disassemble`, `DispatchInstruction`, and `BuilderContext`; it currently handles
explicit direct calls, `bdnz`, return, and ordinary `mflr`, `li`, `addi`, `add`,
`stw`, `stwu`, `lwz`, and `mtlr` instructions. Preflight creates an
ascending-GPR spill layout for localized `r14` and `r17`. Caller and callee
localize those registers independently and use different values. The emitter
spills every layout register at every ordinary instruction boundary. It
rejects other localized register classes, MMIO tracking, special state, hooks,
and control-flow shapes the continuation step ABI does not yet preserve.

The codec accepts only a suspended continuation state, validates thread and
stack bounds, rejects truncated or oversized spill data before allocating it,
and saves only the guest-owned FPSCR mask. Runtime integration must rebase
FPSCR against the destination thread's host FP control state before resuming.
A second compiled fixture invokes ordinary `FunctionNode::emitCpp()` for the
same PPC bytes; tests compare context registers, LR/CTR, and memory against the
continuation run. A restored deepest recursive activation advances exactly
three guest instructions; the test checks its guest store of 21 before
recursive callers overwrite that location with 33 and 44. This proves parity
only for the bounded fixture. Malformed PC alignment, root-return sentinels,
nested frame return chains, and spill counts are rejected before another step
or guest-memory mutation. It does not demonstrate lowering for general CFGs,
complete live-local spilling, wait-state restoration, a production save-state
format, integration of resumable steps with normal `PPCFunc`/
`FunctionDispatcher` dispatch, or the production `XThread::Save`/`Restore` API.
The opt-in XThread fixture also verifies that a malformed restored stack pointer
is rejected before either its deliberately diverged live PPC register or guest
stack byte is overwritten. This is a validation-order test on the same parked
worker, not cross-thread or cross-process continuation restore.

`Memory::Save/Restore` now includes page-table metadata for physical virtual
aliases `vA0000000`, `vC0000000`, and `vE0000000`, in addition to the physical
heap they share. The direct regression initializes fresh memory, allocates A
and E pages, writes real guest bytes through A/C/E views, saves, resets all
heaps, restores, then checks allocator metadata and those bytes through virtual
and physical aliases. It passes 26 assertions in under one second. A separate
single-A-heap save/restore test passes 23 assertions, and an isolated 4-GiB
low-virtual-heap save completes in under 0.1 seconds.

The earlier >20-second serializer probe is explained by a verified host-page
handling defect: the 4-KiB guest heap tried to query/protect each guest page
separately, while macOS groups them into larger host pages. The first guest-page
protection transition after page zero did not complete in the bounded probe.
Save now temporarily grants access per containing host-page run and restores
protections through the existing `SyncHostPageAccess` logic. It also preserves
the existing interleaved page-entry/data stream order. `PageEntry` used 32-bit
bitfields whose ARM64 layout occupied 16 bytes even though snapshots serialized
only `qword`; a one-entry-size assertion now guarantees its 64-bit fields fit
the serialized word. These changes validate only the standalone memory
serializer. No actual gameplay save/restore or Catacombs round trip has been
tested. There remains no coordinator combining guest memory, kernel
objects/threads, scheduler, graphics, and audio.

The codegen library now contains an opt-in continuation eligibility preflight
(`AnalyzeContinuationGraph`) and emitter (`EmitAotContinuationModule`). They
walk the closed direct-call graph from explicit roots, require sealed
non-import functions, reject C++ exception metadata and any function that
would receive generated SEH wrappers, tail calls, jump tables,
unresolved/external or conflicting calls, configured hooks, malformed or
overlapping instruction blocks, invalid fallthrough/branch PCs, and opcodes
outside the prototype subset. Analysis derives each function's legal PPC PCs
and localized GPR spill layout using the production instruction builders. The
emitter outputs step functions from those sealed block bytes, deterministic
per-entry function names, and a registration function containing each
function's legal PCs and spill count. The recursive test fixture compiles and
runs those emitted functions through the generated registration function,
including guest stack operations, and compares its behavior to ordinary
`FunctionNode::emitCpp()` output. This remains separate
from normal code emission and dispatch; scheduling, `PPCFunc`/`XThread`
integration, save/restore coordination, and gameplay use remain unimplemented.
The same test-only runner now executes on a created guest `XThread` object with
its actual guest stack, TLS/PCR, and bound `ThreadState`, but a test subclass
still overrides `Execute()`; stock XThread dispatch does not yet select the
continuation runner.

Registration is transactional: the runner validates an entire emitted module
and stages its function table before publishing it. A duplicate function ID,
unaligned/duplicate continuation PC, or invalid registration rejects the whole
module without leaving earlier functions installed. Tests exercise a conflict
on the second function and verify the first function remains unavailable.

`AotContinuationRunner::CreateEntryState` now constructs an initial logical
continuation only when the root PC is the registered function entry, thread
identity/lifecycle are valid, the context stack pointer is within the accessible
guest-stack extent, and the supplied stack bytes match that extent. It builds a
temporary state and replaces the destination only after all checks pass. A
focused test verifies rejected entry/stack inputs leave the destination intact.
This prepares a fail-closed XThread integration but does not itself execute
through stock `XThread::Execute()`.

The `AotContinuationState::guest_stack` field in this prototype is only a
bounded owned memory excerpt for the fixture and codec. It is not a substitute
for the full `Memory` snapshot. A future runtime must snapshot guest memory
separately and execute emitted steps against its canonical guest memory base;
it must not pass a stack-only slice as though that represented all PPC-visible
memory. `XThread::Execute()` currently resolves one normal `PPCFunc` and runs
its native call chain to return. No code selects the opt-in continuation
registrar there, and no scheduler requests a continuation boundary from a
running guest thread.

Legacy `ObjectTable` restore now rejects truncated reference-count payloads,
capacities that cannot be represented by the table allocation, shrinking a
live table, negative serialized handle counts, and a missing stream buffer
before changing the table or advancing the stream. This protects the legacy
kernel restore path from these malformed table records, but does not make the
whole kernel restore transactional: failures in later object or thread records
can still follow earlier mutations.

The public kernel, object-table, memory, and base-heap save entry points also
reject null or invalid stream buffers before dereferencing them. Legacy
`ByteStream::Write` remains assertion-based, so bounded capacity checks are
implemented by the specific serializers and coordinators rather than by a
generic write primitive; see the later update for current coverage.

The legacy kernel header parser also checks that its TLS bitmap count/payload,
thread and object counts, and each object type tag fit in the input before
reading. Object/thread counts are bounded by the minimum serialized bytes per
record. `XFile::Restore` now returns failure when the VFS cannot reopen the
saved path and clears the handle bindings installed for that partial object;
its destructor safely handles the no-file failure state. These are fail-closed
improvements to the legacy serializer, not a complete, transactional snapshot
format.

Update — bounded object records (2026-10-15): `ByteStream::CanRead`, `TryRead`,
and `TryReadString` provide non-asserting bounded parsing; failed bounded reads
do not advance the cursor. Object handle restoration validates every requested
slot before installing any reference. Event, notify-listener, file,
symbolic-link, module, semaphore, and mutant restores validate their serialized
tails before using legacy assertion-only reads and rewind their record cursor
when rejecting malformed input. Failed post-base restores clear that partial
object's table bindings. Base object, event, notify-listener, semaphore,
mutant, and object-table serializers preflight record capacity before writing.
This prevents several malformed-input crashes and partial object bindings,
but does not roll back objects restored earlier in the same kernel snapshot.
It does not demonstrate production gameplay save/load/resume.

Update — string record roundtrip (2026-10-15): `ByteStream::Write(std::string)`
and `Write(std::u16string)` now route through their length-prefixed view
representations instead of the generic primitive template. `XSymbolicLink`
uses explicit `string_view` writes for its path/target fields, and a
fresh-runtime kernel record test verifies those strings survive restore. This
does not make the component record format portable across builds or processes.

`BaseHeap::GetSaveSize` now computes page-table and committed-page payload bytes;
each heap validates its own destination before writing, and `Memory::Save`
preflights the aggregate size of all eight serialized heaps before modifying
the output. It rewinds the cursor if a later host-memory operation fails.
`KernelState::Save` similarly checks the fixed record headers before writes.
These checks reject undersized output buffers without assertion-only writes.
They do not pause guest threads while measuring or copying memory, so they are
not a consistent runtime snapshot boundary; caller coordination is still
required.

`KernelState::Save` now rejects a live guest PPC thread before writing any
snapshot bytes because stock thread continuation restoration is unavailable.
`KernelState::Restore` preflights the bounded legacy table/TLS/thread-count
prefix and rejects snapshots with guest threads before applying the object
table. This only protects that known unsupported-thread path; other malformed
records can still fail after earlier runtime components have changed.
The regression suite also verifies that even an opt-in AOT thread parked at a
generated continuation boundary is rejected by `KernelState::Save`; its
fixture codec is test-only and does not make the production thread snapshot
path serializable.
The object table's save and restore paths also hold its existing critical
region while reading or replacing table storage, preventing handle operations
from racing table reallocation and reference-count copying.

Restored XNotify listeners now signal their wait event when the serialized
notification queue is nonempty, matching the runtime queue/wait invariant.
These changes improve fail-closed behavior but do not establish save-state
continuation, concurrency coordination, or gameplay restore.

If a restored user module's backing file cannot be reopened, `UserModule::Restore`
now discards the partially installed handle bindings, releases the module, and
rewinds the record cursor. This is per-object failure cleanup; it cannot undo
allocations or mutations already made by other records in the same kernel load.

Update — bounded object records (2026-10-15): `ByteStream::CanRead`, `TryRead`,
and `TryReadString` provide non-asserting bounded parsing; failed bounded reads
do not advance the cursor. Object handle restoration validates every requested
slot before installing any reference. Event, notify-listener, file,
symbolic-link, module, semaphore, and mutant restores validate their serialized
tails before using legacy assertion-only reads and rewind their record cursor
when rejecting malformed input. Failed post-base restores clear that partial
object's table bindings. Base object, event, notify-listener, semaphore, and
mutant serializers preflight their record size before writing. This prevents
several malformed-input crashes and partial object bindings, but does not roll
back objects restored earlier in the same kernel snapshot. It does not
demonstrate production gameplay save/load/resume.

Update — restore failure cursor (2026-10-15): kernel restore now resets the
input cursor to the call's starting offset when a thread/object factory rejects
a record. This does not undo earlier object-table or runtime mutations. An
unsupported timer record exercises the cursor behavior from a nonzero offset.

Update — kernel object-count preflight (2026-10-15): because current kernel
restore rejects guest-thread records before mutation, it can safely validate
the following object-count field and minimum type-tag payload before applying
the object table. Missing count/type-tag headers now reject with cursor rewind
and no handle-table mutation, verified using a forged but otherwise valid
different table. Payload failures inside later variable-length records can
still happen after earlier state has changed; this is not general transactional
restore.

Update — live handle-table preflight on save (2026-10-15): `KernelState::Save`
now validates that each nonzero handle reference has an object binding and
that no binding remains for a zero/negative reference count before writing.
A regression first applies a malformed but parseable object table directly,
then confirms KernelState Save fails with the output cursor and canary intact.
This detects an already-inconsistent table; it does not close races with
concurrent mutations because there is still no runtime-wide capture barrier.

Update — unrecorded kernel module/notification/fiber/callback/DPC state (2026-10-15):
`KernelState::Save` now rejects while notification listeners, the startup
notification-delivered flag, registered host fiber metadata, title-termination
callbacks, pending DPC entries, or loaded/in-flight user-module state exist.
Object records do not rebuild the listener registry, executable-module
designation, kernel/user-module registries, recompiled-library registry, or
callback registries; fiber entries contain host-fiber state/pointers, and the
DPC list head is host-side state. Registered XThreads are also inventoried
independently of their handles, since a live thread can outlast its table
handle. Termination-callback registration now uses the same kernel critical
region as the save preflight.
Regression tests verify failure leaves output canaries and cursors intact,
including startup delivery after a listener is unregistered. This is fail-closed
behavior, not restoration support for modules, callbacks, profiles, DPCs, or
the whole kernel.

Update — thread registry preflight independent of handles (2026-10-15):
`KernelState::Save` also checks the kernel's registered-thread map directly
before relying on the object table. Releasing a thread handle does not destroy
the thread while an owning host reference remains, so table-only enumeration
could miss a live execution context. A canary test constructs precisely that
state and confirms the save fails without writing.

Update — minimal positive KernelState restore control (2026-10-15):
A minimal KernelState record containing manual-reset and auto-reset events plus
a semaphore now saves in one quiescent tool runtime and restores into a fresh
runtime. The test verifies both event modes/signals and checks the restored
semaphore's previous count. This exposed that `XEvent::Initialize` created a
manual-reset host event without retaining `manual_reset_`. The field is now
assigned during initialization, and Debug, Release, and RelWithDebInfo tests
verify the round trip. This is a kernel-object smoke case, not a PPC
continuation or game save/load demonstration.

Update — object-local file checkpoint (2026-10-15): `XFile::Save` takes its
per-file lock while reading path and position, rejects directory objects whose
enumeration state is absent, and passes a temporary-file round trip through a
fresh `Runtime`. The test verifies the reopened path and 64-bit position. This
does not capture pending I/O or provide a runtime-wide freeze.

Update — all-thread fail-closed inventory (2026-10-15): `KernelState::Save`
now rejects every live `XThread` before writing, including host workers that
were previously omitted under an unverified assumption that GPU/audio/dispatch
subsystems would reconstruct them. No such reconstruction registry is wired to
kernel restore. This conservatively blocks even pre-entry capture when those
workers exist; it does not implement their reconstruction.

Update — restored handle-table consistency (2026-10-15): after kernel object
records are restored, `ObjectTable::ValidateHandleBindings` rejects negative
reference counts and any mismatch between a positive count and a bound object.
A forged table entry that claims a live reference with no object is rejected,
and the input cursor returns to its starting offset. The regression test resets
its in-memory table after rejection because restore still has no rollback
contract: the consistency check occurs after the object-table payload has been
applied. This detects one malformed snapshot shape; it does not make restore
transactional or authorize use of malformed state files.

Update — host-object fail-closed inventory (2026-10-15): `KernelState::Save`
also rejects live host-backed kernel objects before writing. Kernel modules
carry object-table handle references, but the save path previously omitted
host-backed object records and no restore handler reconstructs those modules.
The regression verifies rejection leaves the output cursor and canary unchanged.
This is an explicit no-save result, not host-object restoration.

Update — named-object fail-closed handling (2026-10-15): `XObject::SaveObject`
does not store `name_`, and restoring its handle does not reconstruct the
object-name lookup map. `KernelState::Save` now rejects a named object before
writing instead of returning a snapshot that loses name lookup and name
collision behavior. A test names an object through guest-backed
`X_OBJECT_ATTRIBUTES` and verifies the save fails with its cursor and output
unchanged. Name serialization/restoration remains unimplemented.

Update — active audio fail-closed behavior (2026-10-15): `AudioSystem::Save`
now rejects a running audio worker or any active client before writing. Its
legacy callback descriptors omit XMA registers/contexts, queued decoder work
and callback timing, so they cannot represent a live audio checkpoint. Only an
inactive audio system with no clients can emit the empty record; no active
audio restore has been verified. Restore now performs bounded signature/count
reads, accepts only that empty record, and refuses to replace a live worker or
client without advancing the input cursor. The empty inactive record passes a
single-process test round trip; cross-runtime audio restoration remains
unsupported.

Update — writable-file fail-closed handling (2026-10-15): `KernelState::Save`
rejects an open file with generic-write, write-data, append-data or generic-all
access because the record stores only its path and position, not the file's
contents or a copy-on-write branch. The test uses an explicit writable host
device because the normal game-data mount is read-only. A paired kernel-object
test confirms a read-only file can still be recorded. This is not a whole
runtime checkpoint and does not stage persistent-file effects.

Update — GPU component stream preflight (2026-10-15): the legacy command
processor snapshot stores six ring-buffer words and relies on a worker pause;
the graphics-system record adds two interrupt callback words. Both layers now
reject null, unpaused, or undersized streams before changing fields or stream
position, and the outer component reserves the entire record before writing.
The Vulkan device, submitted work/fence completion, registers and render-target
contents remain outside this record. The edited GPU library builds, but a
dedicated runtime test was not retained after its standalone target required
pulling the graphics plugin's broad private include graph into unit-test code.
This guard is not evidence that graphics state can be saved/restored.

Update — cross-process pre-entry restore experiment (2026-10-15): an opt-in
integration harness captures the actual Cosmic XEX's prepared guest-memory
snapshot (47,743,232 bytes), versioned timestamp participant and launch
identity including PPC `CreationParams`, main/guest type, guest object, thread
ID/handle, stack bounds/allocation/kernel stack, TLS, PCR, process, creation
flags and suspend count, then restores them in a separately launched fresh
process. The destination prepares the same suspended main entry, verifies the
recorded guest layout before applying memory, explicitly rebinds both live
XThreads' guest `KPCR::host_stash` values to the destination PPCContexts,
restores guest clock state, and leaves `xstart` suspended. Capture passed 16
assertions; valid restore passed 30; deliberately mismatched identity and
truncated-file rejection passed 13 and 12 assertions. Both negative paths
stop before the memory-restore call. The complete `[runtime][save]` suite passed 601
assertions across 53 cases, with its opt-in bridge case skipped when no mode is
configured. The temporary `PES1` file is a test-only bridge and is not a
product format. No PPC instruction, GPU work, startup screen, or gameplay was
executed. This verifies only a narrow pre-entry memory/clock restore
experiment; it does not satisfy the AOT continuation blocker, whole-runtime
safe point, or gameplay save-state acceptance gate. The test record has no
checksum or game/build manifest and must not be treated as a supported feature.

Update — real-entry continuation preflight (2026-10-15): the generated Cosmic
`xstart` function has SEH metadata, but the tested configuration sets
`generateExceptionHandlers=false` and emits no lexical SEH wrapper. Analysis
admits that exact configuration while rejecting C++ EH and functions that
would emit SEH wrappers. Duplicate identical call-graph edges for one PPC
instruction coalesce; conflicting targets remain rejected. The fixture now
exercises the accepted integer and branch subset above. The latest AOT suite
passes 800 assertions across 15 cases. A fresh real-XEX preflight moved through
`0x82472188`–`0x824722d8` (NOP, register moves, compares, byte memory
operations, sign extension, count-leading-zeros, rotate/mask, and internal
branches) and fails closed at `0x8247232c`, the return PC after a direct call
to imported `XamLoaderTerminateTitle`. The runtime defines this import as
non-returning and self-terminates the guest thread via `XThread::Terminate`;
the experimental continuation ABI currently has no host-import call/termination
action. Treating it as an ordinary returning call would be incorrect. This is
codegen preflight only: no generated Cosmic continuation was compiled or run,
and no gameplay save/load was demonstrated. A later analyzer pass refines the
first failure to the earlier import call at `0x824721c4` described below.

Update — localized register call-boundary regression (2026-10-15): a focused
fixture showed that continuation-emitted functions could lose PPC registers
localized as native locals. Entry frames initialized locals to zero instead
of the incoming `PPCContext`, and a generated direct-call step did not publish
the caller's localized values before creating the callee frame. The emitter now
loads localized values from `PPCContext` when entering a function and writes
them back at each logical direct call. A two-function PPC fixture verifies both
an incoming entry value and `r14` set by a caller and read by its callee. The
production-emitted source compiled and `aot_continuation_tests` passed 806
assertions across 16 cases. That preflight originally failed closed later at
`0x8247232c`; a subsequent analysis pass reports the first actual import
boundary at `0x824721c4`. This covers only continuation test code; Cosmic still
has no generated/running PPC continuation or gameplay save/load demonstration.

Update — initialized continuation frames and entry-loop preservation
(2026-10-15): function-entry PC alone cannot identify a fresh logical frame,
because a guest branch can return to the same address while the frame is live.
`AotContinuationFrame` now carries `locals_initialized`; generated steps seed
localized registers from `PPCContext` only once and retain them on later visits
to the entry PC. The test checkpoint codec serializes this flag and the AOT
continuation ABI version is now 2. A PPC loop fixture updates `r14` twice while
branching back to its function entry, captures state at the back-edge, restores
through the test codec in a fresh runner, and verifies the final value; entry
live-in and caller-to-callee live-in fixtures also remain covered. Exact build
`cmake --build /private/tmp/cosmicR-aot-build --target aot_continuation_tests
rexglue -j6` passed, and the rebuilt test binary passed **818 assertions / 16
cases** with required macOS memory-mapping access. The real-XEX preflight after
the ABI 2 change first failed at `0x8247232c`; after tightening import
diagnostics, it now reports the earlier direct call at `0x824721c4` to
`__imp__XamLoaderTerminateTitle`, with no continuation call-out contract. This
is a conditional error path; a later call at `0x8247232c` is the function's
normal terminal path. The new diagnostic passes the 818-assertion suite and
preflight again completes Register/Scan/Discover/GapFill/Merge/Validate before
failing closed in Write after 12.1s. None of these fixtures execute Cosmic or
demonstrate gameplay save/load.

### 2026-10-15 update — cooperative AOT self-termination and bridge negatives

- The experimental `XThread::Terminate(exit_code)` path now supports the
  currently bound AOT continuation thread cooperatively: it records the code
  and lets the execution loop exit at its next generated step boundary.
  Terminating another/ordinary host thread through this experimental path
  still fails explicitly. The AOT regression suite passes **827 assertions / 17
  cases**, including a generated-step self-termination check that observes
  guest exit status 42.
- The pre-entry bridge was rerun against the read-only XEX. Capture passed 16
  assertions and wrote a **47,743,232-byte** guest-memory snapshot plus the
  timestamp participant. A fresh process restored it with the main guest entry
  still suspended (30 assertions). Mismatched launch identity and a file
  truncated by one byte were both rejected before guest-memory restore (13 and
  15 assertions). This exposed a test-harness defect: the negative modes used
  to assert a mismatch/truncation without constructing either. The harness now
  makes those two conditions explicit in its dedicated `/private/tmp` file.
- The normal `[runtime][save]` suite passes **532 assertions / 52 cases**;
  its two opt-in XEX integration tests skip when their required environment is
  absent. The four opt-in modes above were run separately and all passed.
- Rebuilt real-XEX continuation preflight still fails closed in `Write` after
  12.0s at `0x824721c4`, direct import `__imp__XamLoaderTerminateTitle`,
  because there is no continuation call-out contract. No generated Cosmic
  continuation was compiled or executed. Neither the AOT fixture checkpoint
  nor the pre-entry bridge is a gameplay save state.

### 2026-10-15 update — cancellation must stop the current AOT slice

- A review of the first self-termination test found it used a one-step slice.
  With a larger slice, the runner could execute a following guest step after
  the active AOT thread requested termination. `AotContinuationRunner::Run`
  now accepts an optional atomic cancellation token and checks it after each
  generated step; the opted-in `XThread` path passes the session token and
  exits immediately with the requested code. Other runner users pay no token
  load because the parameter defaults to null.
- The self-termination fixture now uses a 1,000-step slice and a second-step
  marker. Rebuilt `aot_continuation_tests` and `rexglue`; the suite passes
  **828 assertions / 17 cases**, and the marker confirms PPC did not fall
  through after the request. Rebuilt `kernel_state_save_tests`; `[runtime][save]`
  passes **532 assertions / 52 cases**, 2 opt-in XEX cases skipped.
- A fresh read-only XEX preflight again completes Register/Scan/Discover/
  GapFill/Merge/Validate, then fails closed in Write after 11.6s at
  `0x824721c4` on `__imp__XamLoaderTerminateTitle`; no continuation call-out
  contract exists. Review also confirmed `FunctionDispatcher::Execute` changes
  guest SP and LR around dispatch, so it cannot be used as a direct-BL
  continuation adapter without an explicit ABI-preserving adapter. Keep the
  import unsupported until a value-owned pending-call contract and its
  at-most-once-per-restored-timeline tests exist. No Cosmic continuation or
  gameplay save/load has been demonstrated.

Update — XEX function-boundary probe (2026-10-15): an isolated trace shows
PDATA declares `sub_82460D38` as 44 bytes, ending exactly at return PC
`0x82460D64` after the `bl` at `0x82460D60`. Probing `0x82460D64` as a root
finds no function graph node. Extending the declared extent to include that
word fails because its instruction bytes are unavailable or undecodable. This
does not establish a valid epilogue or prove the child call is non-returning;
do not synthesize a return or weaken preflight validation on this evidence.

Update — Release bugcheck behavior (2026-10-15): Sol's read-only review
confirmed that `sub_82460D38` passes `r4=0` into callback dispatcher
`sub_82460B40`, which preserves the argument and routes to `KeBugCheck` rather
than a normal return. This explains why PDATA ends at the `bl`; it is not a
safe PC after the child call. ReXGlue's `KeBugCheckEx_entry` previously called
`Break()` and then an assertion that compiles away under `NDEBUG`, allowing
guest execution to continue. The entry and wrapper now declare `[[noreturn]]`
and abort if a signal handler consumes the breakpoint. A Release subprocess
test invokes the actual exported guest wrapper and verifies `SIGABRT` (4
assertions per wrapper; 2 cases passed). A live XThread test also verifies a
declared nonreturning AOT call-out that unexpectedly returns fails explicitly
and does not execute PPC fallthrough. Release validation: AOT continuation
tests pass 926 assertions / 23 cases; unit tests pass 959 / 220 (4 existing
skips); kernel save tests pass 532 / 52 (2 opt-in XEX cases skipped). This is a
runtime correctness fix and a continuation-contract regression test, not a
save-state milestone. The existing continuation fixture remains a controlled
proof only; no Cosmic continuation or gameplay save/load has been demonstrated.

Update — indexed byte store and second real-XEX root (2026-10-15): the
continuation subset now includes `STBX` after inspecting the production PPC
builder's indexed-address calculation and byte-store operation. A generated
fixture verifies both the emitted store and a checkpoint boundary immediately
after the write: the byte in guest memory survives codec restore and the PPC
function then returns. Release `aot_continuation_tests` passes 1,420 assertions
across 66 cases; Release `unit_tests` passes 967 assertions across 220 cases
(4 existing skips). A temporary, read-only XEX preflight rooted at
`0x8245A208` advanced past the prior `STBX` failure at `0x8245F0FC`, then
correctly failed closed at `0x82476B18` because that reachable function has SEH
metadata. The requested `XStart` root remains independently rejected at
`0x82472178` for the same unsupported logical-frame unwind capability. No
project root or game-specific contract was enabled, no game was run, and
gameplay save/load remains unavailable.


### Update — authentic generated leaf continuation experiment (2026-10-15)

A temporary XEX-rooted preflight at `0x820E0288` generated a 54-PC continuation function for authentic PPC code with arithmetic, control flow, stack stores, and guest data loads/stores. A temporary harness ran the production-generated step and versioned codec: uninterrupted execution completed in 233 steps; a checkpoint at `0x820E0328` after guest stores was encoded, guest data/stack bytes were deliberately corrupted, then restored from the checkpoint plus guest-memory snapshot; resumed execution completed in the same 233 steps with matching data and checked PPC registers. The encoded continuation was 68,326 bytes.

This validates only a controlled emitted-function continuation plus explicit guest-memory restoration. It is not a live `XThread` snapshot, scheduler/runtime snapshot, or gameplay save state. The main Cosmic roots remain rejected at SEH metadata; production thread save/restore stays unavailable.


### Update — controlled real `XThread` continuation (2026-10-15)

The temporary test now runs the authentic generated XEX helper at `0x820E0288` through stock `XThread::Execute` using the explicit experimental AOT session. It reached the checkpoint at `0x820E0328` after guest stores, encoded the 68,326-byte logical continuation, corrupted live context/stack/test data, restored guest-memory test bytes, decoded and resumed, then completed after 194 checkpoint boundaries with output equal to uninterrupted AOT execution. The focused Release stock-thread continuation suite passed **258 assertions / 12 cases**, including explicit failure of ordinary `XThread::Save` and `KernelState::Save`.

This advances the controlled continuation prototype to a real XThread worker; it is still not ordinary PPC dispatch, a complete guest-memory/kernel/device snapshot, or a Cosmic gameplay save.


The same controlled XThread experiment explicitly attempted ordinary `XThread::Save` while the authentic XEX continuation was parked. It returned false, kept the caller's stream offset at 13, and preserved the sentinel byte. The opt-in continuation codec still resumed successfully afterward. This verifies the current production save path fails closed even for a thread whose experimental continuation is available; the experiment does not integrate that session into `XThread::Save`.

### Update — XStart exception-filter semantics and current test rebuild (2026-10-15)

The generated `XStart` root `0x82472178` remains rejected because its active
PDATA has one `__except` scope. Inspection of generated guest PPC at filter
`0x82472330` shows it can call an indirect handler through the callback object
loaded at guest address `0x82000714` (function at object offset 24, arguments
`r3=10`, `r4=0`), then optionally call another function pointer loaded from
`0x824858A8` with the original filter argument. The inline exception handler at
`0x8247232C` logs and invokes `XamLoaderTerminateTitle`. These control-flow facts
are observed in generated PPC; interpreting `-1`/zero filter returns using
Windows SEH conventions is an inference. They demonstrate that scope ranges
alone are insufficient to restore an active XStart frame. No guest exception
was triggered, and the continuation preflight remains fail-closed.

Fresh Release build of `unit_tests`, `kernel_state_save_tests`,
`aot_continuation_tests`, and `rexglue` completed with
`cmake --build out/build/mac-arm64 --config Release --target unit_tests
kernel_state_save_tests aot_continuation_tests rexglue -j8`. Results:
`unit_tests` 967 assertions/220 cases (four existing skips),
`kernel_state_save_tests` 554/56 (two opt-in XEX integration tests skipped),
and `aot_continuation_tests` 1,420/66. With the required fixed guest-memory
mapping access, the focused continuation-thread filter passes 271 assertions
across 13 cases. These tests verify the prototype and explicit fail-closed
behavior; they do not verify a Cosmic gameplay save.

Two short visible-windowed muted bridge runs reached authentic guest frame 120
with 87,683/921,600 nonblack pixels, Vulkan/MoltenVK initialization, guest draw,
resolve and swap activity. Neither job captured actual macOS window pixels or
the titlebar. They do not close UI bug #002 or validate visible presentation.

### Fresh continuation verification — 2026-10-15 17:04 EDT

A clean out-of-tree arm64 Release configuration and build completed in
`/private/tmp/cosmicR-save-state-build` (840 Ninja actions), targeting
`aot_continuation_tests`, `kernel_state_save_tests`, `unit_tests`, and
`rexglue`. `aot_continuation_tests` passes **1,468 assertions / 69 cases**;
`kernel_state_save_tests` passes **554 / 56** (two environment-gated XEX
tests skipped); `unit_tests` passes **967 / 220** (four existing skips). The
first unprivileged unit run failed only at the required 4 GB guest-arena
reservation; the scoped authorized rerun passed.

The existing authentic-XEX `XThread` harness was replayed successfully against
the freshly rebuilt `librexruntime.dylib` (the harness rpath resolves to the
current SDK output). It resumed guest PC `0x820E0328` after restoring the
68,326-byte continuation and test guest-memory bytes, reached 194 safe
boundaries, restored its guest stack, and produced the same final test data as
uninterrupted execution. It also confirmed ordinary `XThread::Save` rejected
the live PPC worker. This remains a controlled PPC/XThread proof, not a
gameplay save or a general game-thread continuation; the unsupported Cosmic
SEH and kernel callout roots are still fail-closed.

An isolated harness then combined two production-generated functions: the
observed real XEX worker wrapper `0x824EE840` (12 PCs, including its `bctrl`)
and the real helper `0x820E0288`. A controlled guest test object points the
wrapper's vtable slot to that registered helper; this deliberately does not
assert that the live game's vtable uses that target. Through stock
`XThread::Execute`, the helper became a second logical PPC frame with return PC
`0x824EE85C`. The checkpoint was encoded at that boundary, guest bytes and a
stack byte were changed, explicit test memory was restored, and execution
completed after 244 safe boundaries. Result: no fallback dispatcher call,
guest output matched uninterrupted execution, and the restored stack matched
the saved stack plus the callback's first verified `r30` spill. The temporary
CMake harness and generated sources are under `/private/tmp`. This is a
mechanism proof for a real XEX wrapper and a synthetic vtable binding, not a
captured live callback, an XAPI-root restore, or a gameplay save state.

Update — process-local PPC function table rebinding (2026-10-15): after a
guest-memory restore, saved function-table bytes contain stale process-local
native pointers. The experimental `FunctionDispatcher::RebindMemoryFunctionTable`
preflights every registered module/table layout, verifies the complete table
range is committed and currently writable, clears its slots, and republishes
only the destination process's current native registrations. It rejects layout
mismatches before mutation. The caller must already have established a
runtime-wide safe point and verified snapshot/build identity; the helper does
not provide either condition. A cross-memory regression, including a read-only
table rejection with a no-mutation assertion, passes 34 assertions, and the
full SDK unit suite passes 1,001 assertions / 221 cases (four existing
BitStream skips). This helper is not
connected to a product restore flow and does not make live threads, kernel
objects, graphics, audio, or game progress serializable. No gameplay save/load
has been demonstrated.

Update — coordinated multi-thread PPC memory checkpoint (2026-10-15): a focused
stock-`XThread::Execute` test now runs two opt-in PPC workers to their generated
instruction boundaries and waits until both are parked before taking one
shared guest-memory snapshot. It corrupts both live contexts and stack results,
changes the current native function mapping, restores guest RAM, rebinds the
function table, resumes both saved logical continuations, and verifies both
threads finish with the uninterrupted result (`r3=170` and matching guest
stack result). It also verifies `KernelState::Save` rejects the parked-worker
state without partially writing its output stream. Focused result: 132
assertions / 1 case; full AOT suite: 1,644 assertions / 71 cases. This is a coordinated PPC-thread plus guest-memory
prototype only; host runtime threads, KernelState, waiters/timers, device state,
and actual Cosmic game roots remain outside the snapshot contract.

Update — production runner logical-unwind seam (2026-10-15): the nested
continuation fixture now registers cleanup callbacks on the actual
`AotContinuationRunner`. If a generated step throws, it marks the logical
thread `Unwinding`, executes registered callbacks from innermost frame to
outermost, removes those frames, marks the state exited, and rethrows the same
exception. The codec refuses snapshots while callbacks run. Focused SEH test:
42 assertions / 1 case; full AOT suite: 1,642 assertions / 71 cases. This is
not yet generated from `SehExceptionInfo`: continuation analysis still rejects
all SEH metadata, and synchronous native call-outs are not logically unwound.
Therefore this seam does not enable Cosmic continuations or gameplay saves.

Update — Windows exception boundary review (2026-10-15): Windows `seh_filter`
handles selected native fault codes and continues search for the C++ exception
code used by `rex::SehException`. The runner now separates its native
`__try/__except` helper from an outer C++ catch so explicit `SehException`s
also invoke registered logical cleanup on Windows. Native hardware faults keep
the existing filter and re-raise behavior. macOS Release tests pass (focused
SEH: 42 assertions; full AOT: 1,642 assertions / 71 cases), but this change's
Windows branch has not been compiled or run on Windows. It does not enable
generated guest SEH or make any Cosmic/gameplay root eligible.

Follow-up — host/guest exception separation (2026-10-15): continuation-runner
cleanup now catches only `rex::SehException`. A focused regression throws a
`std::runtime_error` from a registered step and confirms guest cleanup is not
run and logical frames are left intact; the nested guest-SEH fixture still
checks cleanup ordering. Release AOT tests pass 48 assertions / 2 focused SEH
cases and 1,648 assertions / 72 total cases. Kernel save-state checks pass 538
assertions (53 pass, 2 environment-gated skips); SDK unit tests pass 1,001
assertions (217 pass, 4 known skips). This validates the experimental runner's
exception boundary, not generated guest exception dispatch or gameplay saves.

Update — opt-in XThread exception containment (2026-10-15): an undispatched
`rex::SehException` from a continuation step now causes `XThread::Execute` to
copy back its canonical context, finish the session as `InvalidState`, and exit
the guest thread as unsuccessful. Escaping SEH from direct imports and
indirect PPC call-outs does the same using the live PPC context; it does not
run guessed cleanup or publish a checkpoint. End-to-end fixtures cover both
the generated-step and indirect-call-out paths. Release AOT tests pass 21
assertions / 2 focused thread-SEH cases and 1,669 assertions / 74 total cases.
This is fail-closed handling while guest SEH dispatch is absent; it does not
make game roots eligible or provide gameplay save/load.

Cross-platform boundary follow-up (2026-10-15): Windows `SEH_RETHROW` raises a
native exception, which a C++ catch cannot receive. Small platform SEH helpers
now surround continuation slices and synchronous PPC call-outs so native
Windows rethrows and POSIX `SehException`s reach the same fail-closed XThread
path; an explicit C++ `SehException` on Windows is handled by the adjacent C++
catch. The focused thread-SEH tests remain 21 assertions / 2 cases and the full
AOT suite passes 1,669 assertions / 74 cases on macOS. Windows is not available
for build/runtime verification here, and guest handler dispatch remains absent.

Unwind provenance hardening (2026-10-15): AOT continuation ABI version 6 and
codec schema 7 store the guest call-site PC separately from the caller's resume
PC. Return-chain validation now requires every suspended caller to carry the
call-site implied by its child return edge, and rejects stale provenance on a
top frame. A returning direct tail-call import clears the caller's old call-site
when it resumes that frame. Fresh generated frames seed their saved GPR spills
from canonical `PPCContext` before the first instruction, so finally cleanup
cannot replace valid context with zero-filled spills after a first-instruction
call-out or fault. Tests cover this return path, malformed/missing provenance,
initial spill emission, and a direct XThread call-out that mutates `r3`, raises
guest SEH, and reaches registered logical cleanup with the current context.
Release validation passes: AOT continuation **1,729 assertions / 80 cases**;
SDK unit tests **1,001 / 221** (four existing skips); kernel `[save]` tests
**538 assertions / 55 cases** (two environment-gated skips). These are runtime
foundation tests only. The actual Cosmic root `0x82472178` remains rejected at
its filtered, guest-state-dependent `__except` handler; no gameplay save/load
is implemented or demonstrated.

Update — pre-cleanup AOT fault envelope and Sol 6.1 review (2026-10-15): the
stepped runner and synchronous XThread call-out path now preserve a bounded,
fixed-storage fault envelope before logical cleanup. It records exception
code/address, guest fault PC, canonical PPC context, logical frame provenance,
and generated GPR spill mappings. It is intentionally outside the checkpoint
state and codec, cannot resume execution, does not contain guest memory, and
does not define the Xbox `EXCEPTION_POINTERS`/PPC `CONTEXT` ABI. Generated
continuation metadata therefore carries its spill-register map. Tests verify
`lwzu` pre-instruction `r4/r7`, call-out-mutated `r3`, cleanup immutability,
host-C++ exception separation, and rejection of the post-unwind state.

Sol's read-only review confirmed that most continuation features are exercised
through controlled fixtures; the authentic `0x820E0288` XEX helper test is not
a gameplay snapshot. `AnalyzeFunction` still rejects filtered `__except`, and
the runtime lacks first-pass guest filter search, handler selection, and
continue-execution behavior. Generated code shows root filter
`0x82472330` forwards `r3` unchanged to `sub_82473E78`, which may perform guest
indirect calls and returns `0` or `-1`. Static generated-code inspection of the
other real guest caller `sub_8245CE18` shows it constructs a two-pointer pair
at `r1+80`: the first pointer targets an 80-byte zeroed record at `r1+96`, and
the second targets a zeroed 2,624-byte block at `r1+176`; it passes the pair in
`r3` to the same helper. The SDK's `X_EXCEPTION_RECORD` is 0x50 bytes, matching
the first allocation. This is strong evidence for an
`EXCEPTION_POINTERS`-shaped filter argument (record pointer, context pointer).
It does not prove the root exception dispatcher constructs or mutates the same
pair, and the Xbox PPC `CONTEXT` field layout and callback object values remain
unverified. Xenia's upstream `PPCContext` definition includes host-owned thread,
memory-base, processor, and kernel-state pointers; it cannot be copied as the
guest's 2,624-byte context record. The runtime needs an explicit guest-context
mapping derived from the Xbox ABI. Do not implement dispatch based on this
evidence alone.

Address correction: `sub_82473E78` loads its first guest global from
`0x82000714`, not `0x80800714`. The earlier pre-entry sample at `0x80800714`
does not establish the actual helper object's value. A later hidden GPU run
sampled the real global at XStart setup: `0x82000714=0x30002000`; the memory
snapshot API reports a committed 4 KiB RW allocation, and its first dword was
zero. Thus the optional first callback branch is inactive at that startup
sample only. Emitted code computes the fallback slot as `0x82785890`; a fresh
run sampled it as zero too. An earlier diagnostic mistakenly sampled unrelated
address `0x824858A8` and saw `0x94A30004`; that value is not evidence about the
filter and is discarded. No exception was triggered, so values and behavior at
a later fault remain unknown. Keep the Cosmic root ineligible.

The temporary generated-code probes were restored and the normal game target
rebuilt. The hidden bridge runs were muted, bounded to 10 seconds, and verified
guest draw/resolve/swap activity with a frame-120 internal capture; they did not
exercise the filtered exception path.

Fresh Release verification after this update: build of
`aot_continuation_tests`, `kernel_state_save_tests`, `unit_tests`, and `rexglue`
passed. After rebuilding the AOT target with focused envelope integration
tests, continuation tests pass **1,781 assertions / 83 cases**; kernel
`[save]` passes **540 / 55** (two environment-gated skips); SDK unit tests pass
**1,001 / 221** (four existing skips). End-to-end Catacombs save/change/load/
resume remains unsupported and untested. Other blockers still include
scheduler/APC/DPC state, XTimer callback rebinding, host-thread reconstruction,
kernel objects, filesystem timeline, GPU submitted work/resources, audio/XMA,
input sampling, and a coordinated transactional snapshot boundary.

### Boundary assessment follow-up — 2026-10-15 22:52 EDT

Generated PPC and preflight metadata rule out a useful adjacent-PC bypass for
current game execution. XStart spans `0x82472178..0x82472334`; its filtered
scope `[0x82472194,0x82472320)` covers almost its complete body. The ordinary
`xapi_startup` trampoline has `[0x82479EC8,0x82479EE8)` around its guest
callback call. Checkpointing outside these ranges means before XStart's
initialization or after a callback returns, not during live gameplay. A
per-frame active-scope check may avoid rejecting unrelated code paths, but it
cannot make these executing game frames safe without implementing guest
exception search/dispatch and context restoration.

### Sol 6.1 architecture verdict — 2026-10-15 22:53 EDT

**A. Demonstrably working.** `AotContinuationRunner` has explicit logical
frames, canonical `PPCContext` snapshots, guest stack copying, spill-map
validation, thread coordination and fail-closed state checks. The two-thread
test parks two fixture-backed `XThread`s simultaneously around a standalone
guest-RAM round trip; it does not snapshot the live game scheduler. The
continuation and save-state test counts are recorded above. `AotFaultEnvelope`
now captures fault PC/context/frame/spill provenance before cleanup for
diagnostics only.
The controlled fixtures and the XEX helper test establish prototype behavior,
not game-thread save/load. `XThread::Save` / `Restore` reject unsupported
threads, and `KernelState::Save` refuses snapshots with threads, modules,
fibers, notifications, or pending DPCs rather than silently omitting state.

**B. Still missing.** Normal generated `PPCFunc` bodies are nested native C++
calls and ordinary labels/gotos, not resumable logical frames; the prototype is
not wired into general code generation or the normal scheduler. There is no
guest first-pass SEH search, filter dispatch, handler selection, continue-
execution, or complete PPC unwind. `__C_specific_handler_entry` is a stub in
`src/kernel/xboxkrnl/xboxkrnl_rtl.cpp`; unsupported `RtlRaiseException_entry`
reaches a debug break in `src/kernel/xboxkrnl/xboxkrnl_debug.cpp`. The object
table serializer preserves handle reference counts, while `KernelState` writes
per-object records through virtual `XObject::Save`; the base implementation
fails closed. Some leaf object types have serializers, but they do not rebuild
the complete kernel registry or host bindings. `GraphicsSystem::Save` and
`CommandProcessor::Save` exist, require a paused processor, and serialize
interrupt callback fields plus command-ring pointers/indices only; they do not
capture GPU registers, EDRAM, resource caches, or outstanding GPU work, and
`KernelState::Save` does not coordinate them. `AudioSystem::Save` succeeds
only with no worker and no active clients; live XMA contexts/queues fail
closed. `XTimer` stores a host timer plus guest routine/argument without a
restore contract. Input sampling and a writable filesystem timeline are not
coordinated or serialized as one snapshot.

One additional blocker is the source context for a filter call. The initial
review found that macOS `src/core/seh_posix.cpp` kept only the signal-derived
exception code and fault address. A follow-up now preserves host `ucontext` PC
as a diagnostic field, but does not map it to guest PPC. Ordinary generated
PPC functions also use native C++ temporaries for guest-register values, so a
copy of their `PPCContext` need not represent the faulting instruction's full
state. The experimental step runner's `AotFaultEnvelope` has logical frame and
spill metadata, but unknown GPR spill maps mark it incomplete and this envelope
is diagnostic-only. Establishing the Xbox record ABI alone is therefore not
enough to execute the real filter safely.

**C. Filter ABI facts and unknowns.** Generated `sub_82472330` forwards its
first PPC argument unchanged in `r3` to `sub_82473E78`; the return travels in
`r3`. That helper loads an object pointer from `guest[0x82000714]`, then a
callback/interface pointer from the first dword of that object; if nonzero, it
loads a method pointer at offset 24 of that pointee. It calls that method
through `ctr` with `r3=10, r4=0`. Its fallback function slot is `0x82785890`;
when nonzero it is
also called through `ctr`, with the original `r3` unchanged. The helper emits
only `0` or `-1`, but the runtime's exception-disposition interpretation is
not established. A separate real PPC caller builds a two-word guest pointer
pair at `r1+80`, pointing to an 0x50-byte exception record and a zeroed
0xA40-byte context block, then passes that pair in `r3` to the helper. That
caller stores its input `r4` at record offset 0, input `r5` at offset 4, and a
saved return address at offset 12; it clears the fallback callback slot before
calling the helper. This is a real guest-generated report path, but its zeroed
context is not evidence of a fault-time OS context. The pair is strong evidence
for an `EXCEPTION_POINTERS`-shaped helper argument, not proof that the root
dispatcher constructs it that way. The Xbox PPC `CONTEXT` field layout,
exception-record producer for the root, handler dispatcher arguments, and
callback state at fault time remain unknown. The native `PPCContext` and the
guest 0xA40 block are different formats; the fiber context only saves selected
nonvolatile registers and is not the missing exception context.

**D. Safest route.** Do not special-case or synthesize the filter result.
First establish the actual guest record/context producer and map the Xbox PPC
context fields from guest code/evidence. Then implement a versioned adapter
from the canonical PPC fault envelope to that guest ABI, and dispatch filters
only through the existing `ResolveIndirectFunction`/`PPCFunc` path with the
correct guest memory base and logical call boundary. Preserve filter return
semantics, nested call-outs, non-continuable exceptions, unwind cleanup, and
thread lifecycle. Add deterministic tests before enabling any production
eligibility.

**E. Smaller boundaries and gameplay blockers.** XStart's filtered range and
the worker callback trampoline cover live game execution, so a nearby PC
outside either scope is not an active-gameplay substitute. Even after this
filter gate, production continuation emission/scheduling, resumable host and
guest threads, timer/APC/DPC rebinding, kernel objects/handles, module and
filesystem state, GPU in-flight work/resources, audio queues, input, and a
transactional quiescence boundary still block authentic Catacombs restore.

**F. Next implementation.** The highest-value step is a test-only, explicit
Xbox PPC exception-context adapter backed by the real producer, not a generic
dispatcher yet. Trace and document the writer/caller of `sub_8245CE18`'s
0xA40-byte block, identify each field the filter reads, and add a golden
guest-memory fixture that invokes the actual generated filter through the
registered PPC dispatcher. Acceptance: exact record/context offsets and
endianness verified from guest writes; nested callback target is validated
before dispatch; return values and caller-visible PPC state match uninterrupted
guest execution; invalid/incomplete ABI data fails closed; normal title
execution remains unchanged. Only then implement first-pass scope search and
handler continuation.

Sol assessed the earlier 25–30% architecture figure as plausible only as a
subjective estimate of groundwork, not a measured completion rate. For the
user-visible Catacombs save/load milestone, completion remains **0%**: no
authentic gameplay state has been saved, changed, restored, and resumed.

### Follow-up: exception-context producer trace — 2026-10-15 23:10 EDT

Scoped inspection of all generated Cosmic recompilation partitions found only
two direct callers of `sub_8245CE18` (at `0x8245CEB8` and the error path inside
`0x82460928`). Both pass small exception/status codes and a constant second
argument, then route into `KeBugCheck` or an error/report path. The helper
zeroes its 0xA40-byte context-sized block before calling `sub_82473E78`; it
does not populate a live PPC exception context. The matching 0x50-byte record
and 0xA40 allocation therefore describe this guest reporting helper, not the
exception dispatcher that must call XStart's filter. They cannot be used as a
golden fixture for the root filter ABI.

The POSIX SEH path now retains the native host PC from signal `ucontext`,
separate from the fault address. ReXGlue also has a POSIX
`arch::ExceptionHandler` that extracts a full host thread context (including
the ARM64 host PC) for MMIO callbacks, but neither is a guest PPC context and
neither is wired to generated SEH or PPC fault dispatch. `ThreadState` exposes
a thread-local canonical `PPCContext`, but it contains no current guest
instruction PC, and ordinary generated PPC is not mapped from host fault PC to
guest instruction address. Thus this new diagnostic evidence still cannot
construct the Xbox PPC `CONTEXT` needed by a filtered guest handler.

This falsifies the earlier proposed immediate step of building a filter ABI
fixture from `sub_8245CE18`: its context payload has the wrong provenance. The
POSIX `SehException` now retains the native host instruction PC extracted from
`ucontext`, and the experimental `AotFaultEnvelope` carries it separately
from `guest_pc`. The existing production-emitted `lwzu` fault test observes
both: nonzero host PC from the actual signal and the expected fixture PPC PC
from its logical frame. This proves the two address domains can be preserved
separately at the experimental runner boundary. It does not prove how to map
arbitrary Cosmic host PCs to PPC instructions or construct Xbox `CONTEXT`.
Production filter dispatch remains rejected; the diagnostic value must not be
used to dispatch filters or restore a thread.

Release build and focused test pass: `aot_continuation_tests` builds, and the
faulting `lwzu` case passes 19 assertions with both PC domains nonzero. The
normal `cosmic_destruct` target also rebuilds and a hidden 10-second bridge run
captures the authentic legal/Havok screen at frame 120, with draw/resolve/swap
activity and verified bridge cleanup. Full AOT and save-state test runs in
the restricted shell initially failed fixed-address runtime initialization;
rerunning in the authorized address-mapping context passes **1,783 AOT
assertions / 83 cases**, **561 save-state assertions / 55 cases** (2
environment-gated skips), and **1,001 SDK unit assertions / 221 cases** (4
existing BitStream skips). No gameplay save/load or guest filter dispatch was
attempted.

Next evidence-bearing slice: run a normal generated Cosmic instruction only
under an explicit test harness that can associate its native fault PC with a
guest PPC PC, then verify which canonical `PPCContext` fields remain valid
when generated code faults. Keep this diagnostic path separate from restore
eligibility until register validity, guest-PC mapping, and exception ABI
semantics are independently established. This is instrumentation evidence,
not an Xbox exception ABI.

### Runtime follow-up: Cosmic root filter wrapper (2026-10-16 00:26 EDT)

Generated PPC inspection narrows the wrapper contract but does not establish
the guest exception-record/context ABI. `sub_82472330` receives the opaque
filter argument in PPC `r3` and forwards it unchanged to `sub_82473E78`. The
shared helper may first invoke an object callback with `r3=10`, `r4=0`; it
then invokes a second global callback indirectly with the original pointer in
`r3`. It returns `-1` only when that callback returns `-1`, and otherwise
returns `0`. The actual global callback target and the memory fields it reads
remain unknown. A `-1` path may require callback edits to a guest context
before resuming, so this observation is insufficient to dispatch or continue
the exception safely.

The scope's handler address `0x8247232C` is not a registered function entry;
it is an internal PPC instruction in `xstart`, at the call to
`XamLoaderTerminateTitle`. A correct handler path would need to restore the
logical `xstart` frame and transfer to that in-function guest PC. The exported
Xbox `__C_specific_handler` is currently a stub and does not implement this
dispatch. The observed worker trampoline has the same constraint: its handler
`0x82479EF4` is an internal PC immediately before the status reload and
`ExTerminateThread` call, while filter `0x82479EFC` is a registered callback
entry. Neither handler address should be invoked as an independent PPC root.

The other candidate exception-pointer producer, `sub_8245CE18`, is an error
reporting path. It builds a local two-pointer record, zeroes a 0xA40-byte
context block, fills only selected exception-record fields, clears the global
filter callback, then calls the shared helper. It does not capture live PPC
registers and cannot serve as a golden exception fixture. Keep root and XAPI
worker continuations fail-closed until the real callback target, live PPC PC,
context ABI, return behavior, and in-function transfer are verified. No
production code changed in this follow-up.

### Fault-envelope provenance hardening (2026-10-16 00:28 EDT)

The AOT diagnostic envelope previously exposed the logical caller's resume PC
as `guest_pc` when a synchronous PPC call-out threw. The callee's precise PPC
fault PC is not tracked by ordinary `PPCFunc` dispatch, so that value was not
the fault location. Added `guest_pc_valid`: faults within an AOT continuation
step retain their exact PPC PC and set it true; escaped synchronous call-outs
set it false and leave `guest_pc` zero. The captured logical frame still
retains the caller's call/resume PC. `complete` is also false for these
call-out envelopes, because the active callee fault PC/frame is missing. The
envelope remains diagnostic only and is not serialized as a save state.

The target builds. Focused Release tests pass: unknown spill-map envelope **13
assertions / 1 case**, production-emitted faulting `lwzu` with both address
domains **20 / 1**, and preserved pre-cleanup PPC context **8 / 1**. The updated
XThread call-out integration test compiles but its restricted-shell run fails
before the tested path because guest fixed-address mapping setup returns
`0xC0000001`. `complete` remains false for that call-out envelope because the
callee frame/guest fault PC is missing. The rebuilt full suite passes in the
authorized mapping context: **1,808 assertions / 86 cases**. No gameplay
save/load or production filter dispatch is enabled.

### Follow-up: live XAPI thread roots and trampoline preflight — 2026-10-16 00:21 EDT

A hidden muted 10-second runtime census recorded actual guest starts before
normal `XThread::Execute` dispatch. The main thread starts at `0x82472178`.
Every observed worker (thread IDs 7–18) uses XAPI trampoline `0x82479EA0`,
with callbacks including `0x82248C68`, `0x822490F0`, `0x8248FF40`,
`0x824B4770`, `0x82354590`, and `0x824EE840/870/8A0`. This is bounded boot
evidence, not a claim about every later worker.

Isolated codegen preflight for the trampoline fails closed with exact metadata:
handler thunk `0x826480C4`, scope table `0x820C2A70`, frame size `0x80`,
restore helper `0x8245CFBC`, protected range `[0x82479EC8,0x82479EE8)`, filter
`0x82479EFC`, inline handler `0x82479EF4`; filtered `__except` dispatch remains
unsupported. The filter entry `0x82479EFC` itself passes experimental AOT
codegen and calls shared helper `0x82473E78`, but this is emission evidence
only: the PPC argument ABI, live fault context, and execution through the
registered PPC dispatcher remain unverified. The worker callback at
`0x824EE840` also passes alone; a more complex worker at `0x82248C68` reaches
uncontracted `NtReleaseSemaphore`, `NtSetEvent`, and
`RtlNtStatusToDosError` imports. No call-out contracts were added.

This rules out treating a worker callback as a root by dropping its XAPI
caller. The caller's filter scope encloses the guest `bctrl`; correct
continuation must preserve that logical frame and dispatch its real filter on
fault. Keep both main and worker paths ineligible until the Xbox filter ABI and
dispatcher behavior are established. Production `XThread::Save` and
`KernelState::Save` remain fail-closed; no gameplay state was saved or loaded.
