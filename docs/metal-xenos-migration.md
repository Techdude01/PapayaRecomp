# Native Metal without the Xenos command processor

## Target

Run the original, statically recompiled *Cosmic Destruction* Xbox 360 executable on macOS arm64 with Native Metal owning drawing, presentation, and GPU-visible synchronization. Keep ReXGlue for guest execution services, including the kernel, memory, audio, input, and storage. The existing Metal path with the null Xenos driver is the comparison path during development.

The first milestone is a complete recorded gameplay route with no Xenos driver or command-processor worker. Release-level completion requires an end-to-end playthrough and coverage of cutscenes, transitions, save and reload, and shutdown on the standalone Metal path. Performance is a separate result measured after correctness.

## Evidence

| Finding | Evidence |
| --- | --- |
| Metal already renders the title screen and gameplay with `gpu.driver=null`. That driver still runs the Xenos command processor. | [Completed replay](../out/xenos-sync-audit/route-dgyv1r_w/process.log#L250), [gameplay capture](../out/xenos-sync-audit/route-dgyv1r_w/gameplay.png) |
| `gpu.driver=none` fails during SDK initialization because `TitleApp` requires the Xenos graphics family. The external executor also requires Xenos’s signal-gate interface. | [Startup error](../out/xenos-sync-audit/none-k2hl1hz4/process.log#L27), `external/rexglue-sdk/src/app/title_app.cpp`, `external/nativex/NativeXRenderer/src/renderer.cpp` |
| Withholding only the second write of the observed retirement pair stalled the main guest thread inside D3D `Present`. The thread repeatedly called the guest wait routine. The control continued presenting. | [Withheld sequence write](../out/xenos-sync-audit/fence-retirement/wrapped-offset/withhold-sequence-6y6ie4pm/process.log#L94), [main thread sample](../out/xenos-sync-audit/fence-retirement/wrapped-offset/withhold-sequence-6y6ie4pm/threads.txt#L255), [control](../out/xenos-sync-audit/fence-retirement/wrapped-offset/control-w_hftbv5/process.log#L132) |
| The completed route also executed interrupt, wait, conditional-write, and render-extent packets. An early trace distinguished coherency-register waits, other register waits, and memory waits. | [Packet counts](../out/xenos-sync-audit/route-dgyv1r_w/process.log#L251), [wait and conditional-write details](../out/xenos-sync-audit/null-nx4005hf/process.log#L40) |
| Metal’s XDK depth sample counter writeback passed covered and culled hardware tests. The audited route emitted no `EVENT_WRITE_ZPD` packets, and the Ben 10 query hook remains unverified. | `src/native_metal_guest.mm`, `tools/native-metal-query-test.mm`, [packet counts](../out/xenos-sync-audit/route-dgyv1r_w/process.log#L251) |

The logs and captures are local artifacts under ignored `out/`. Packet counts identify what the processor executed. Use the guest’s producers and consumers to determine which effects the native implementation must reproduce. The tests establish a dependency on retirement sequence writes and do not establish that the observed route covers every title behavior.

## Implementation steps

### 1. Capture work at submission

Start with the existing hook map in [`src/native_x_renderer_ben10.cpp`](../src/native_x_renderer_ben10.cpp). `Present` (`0x8248B2F0`) calls the original guest body before handing the captured call to NativeX. That body can wait in `0x82481B50` and `0x824868B8` before the hook returns. Treat segment submission and frame presentation as separate boundaries.

Trace the segment lifecycle across `KickSegment` (`0x824829B8`), `NewSegment` (`0x82481ED8`), the retirement packet builder (`0x82482420`), and the submitter (`0x82482010`). The submitter publishes the ring write pointer. Determine how to capture the work associated with each submission while its state and command buffer are still valid, including segment changes nested within another D3D call. Reuse NativeX’s command capture where it preserves ordering. Payloads observed in the trace are sample values from a particular run.

**Pass when** an opt-in observation run correlates each tracked submit, its queued Metal work, and the corresponding current Xenos completion. Check for missing or duplicate capture on nested hooks, ring wrap, and repeated submissions. Show a trace where the work needed by a blocked `Present` is available before that call returns.

### 2. Publish retirement from actual Metal completion

Move the retirement pair to a native publisher for the proven submission path. For the observed pair, the first write carries segment progress and the second carries the sequence value the guest polls. Preserve address translation, the destination’s byte order, and the write order. Track a host submission identity independently of the guest sequence so wrap and repeated guest values work correctly. Keep the resources and guest-memory inputs needed by a submission valid until Metal is finished with them.

Distinguish enqueued work, GPU completion, and guest visibility. Reuse the Metal submission code in [`src/native_metal_submission.h`](../src/native_metal_submission.h). For commands that produce CPU-visible results, publish retirement after the required writeback is visible. Settle the order relative to ring read-pointer writeback and resource reuse. Define failure and teardown behavior so pending submissions can be drained or cancelled without falsely signaling success.

Start with a diagnostic that compares native candidate values and timing with Xenos. In the opt-in hybrid test, transfer ownership of only the proven retirement writes and leave the remaining synchronization classes with Xenos. Require a single publisher for each guest-visible word during that test.

**Pass when** the Metal publisher releases the same retirement values and the recorded replay reaches controllable gameplay without a duplicate Xenos publication of those values. Test delayed completion and confirm the guest cannot retire work early. Verify that a failure reports a cause and does not silently advance a sequence.

### 3. Transfer the other guest-visible GPU behaviors

- Map interrupt origins, destination CPUs, and ordering. Cover submission and swap interrupts, the vblank source, and GPU counter writes observed around swap. Reuse ReXGlue’s guest interrupt facilities where they match the contract.
- Trace the CPU or GPU consumers of register and memory waits, conditional writes, and render-extent writes. Implement the behavior those consumers depend on at the nearest D3D or submission boundary. Preserve memory visibility and register values until their last consumer has been accounted for.
- Map real query issue calls when there is title evidence. Reuse Metal’s tested sample-counter writeback and validate address, format, ordering, and single-writer ownership with an actual query path or a representative guest capture.
- Verify present pacing, gamma, GPU-written guest memory, and startup or shutdown paths that currently read graphics-driver state. Use evidence to choose which data must be materialized in guest RAM and when.

**Pass when** each required effect has a documented producer, consumer, native owner, and runtime check. Run the control and candidate on the same recorded workload after transferring each class. Treat unrecognized guest-visible operations as explicit bring-up failures until their semantics are understood.

### 4. Run the standalone path

Introduce an opt-in startup mode that selects the SDK’s no-driver path when standalone Metal is requested. Decouple NativeX external-executor startup from `SetSignalGate` and `SetHostRendering` for this mode only after native replacements are in place. Make the renderer lifecycle and failure mode explicit. End-of-run evidence must establish that no Xenos driver or command-processor worker was instantiated and no fallback rendered the game. An accepted command-line flag by itself proves only configuration.

**First milestone** is the `heavy-scene-title-hold` input trace completing with Metal presenting the expected controllable level and with Xenos absent. Keep a frame capture and the launch identity, configuration, guest progress, and completion logs. Use the existing [`tools/run-game`](../tools/run-game) workflow and extend it where needed to verify the standalone driver selection. The current Xenos-based control keeps its required GPU arguments.

### 5. Validate coverage and measure performance

Complete an end-to-end playthrough and replay representative recorded workloads, including the Amazon route. Cover video playback, scene changes, save creation, reload, and a clean exit. Check for hangs, gross rendering failures, unsupported guest operations, and resource growth. For fine visual comparisons, use the game’s current rendering path or console references and let the user judge acceptance.

After both paths pass correctness, compare the standalone candidate with the Metal plus null Xenos control under matched conditions. Match the Mac, replay, internal resolution, frame target, graphics settings, warm caches, and analysis window. Use [`docs/BENCHMARKING.md`](BENCHMARKING.md) for A/B procedure and distinguish guest submission cadence, displayed cadence, and GPU activity. Report any measured gain or regression with the run evidence. Keep the new path opt-in until the release criteria pass.

## If progress stalls

Capture the first guest wait or unsupported operation and identify the expected producer, destination, and ordering dependency. Pair the failure with a working control and preserve the smallest relevant runtime trace. A subsequent step is justified when it either implements the missing behavior or narrows which actor must supply it.
