# Gemini Neon handoff prompt

```text
Work in the cosmicR repository. Read AGENTS.md and docs/metal-xenos-migration.md first. Implement the Native Metal migration there, starting at Step 1 and continuing through the next verified milestone or a concrete blocker. Work directly and do not delegate.

Goal: run the original statically recompiled Xbox 360 game on Apple Silicon with Native Metal and no Xenos driver or command-processor worker. Keep ReXGlue for kernel, memory, audio, input, and other Xbox services. The comparison path is Native Metal with gpu.driver=null, which still runs the Xenos processor. The first milestone is a completed heavy-scene-title-hold gameplay replay with the Xenos processor demonstrably absent.

Start at command-buffer submission. A negative control that withheld the retirement sequence write froze the guest inside D3D Present (0x8248B2F0). The main thread waited in 0x82481B50 and 0x824868B8 while the original Present body was still running. The current hook hands the captured call to NativeX only after the guest body returns. See the linked negative-control log and thread sample in the spec. Trace the segment submitter at 0x82482010 and the two-write retirement builder at 0x82482420, using the existing KickSegment and NewSegment hooks and the NativeX state tracker as context.

First demonstrate the correct mapping from a guest segment to captured Metal work before Present can wait. Then implement native publication of the retirement pair after the corresponding GPU work and required guest-visible writeback complete. Validate against Xenos in an opt-in experiment, with one owner per guest-visible write. Cover ring wrap, nested submits, and repeated sequence values. The spec gives the subsequent steps for interrupts, waits, writebacks, and no-driver startup.

Preserve the guest’s logic and user changes. Use the pinned SDK and existing NativeX/Metal code before adding new runtime layers. Keep unsupported behavior explicit. Preserve real draws and synchronization. Do not forge completion, skip guest waits, remove required GPU work, or alter the default path before hardware proof. Keep game data, generated code, private paths, and evidence out of commits. Keep experimental evidence in ignored out/ and leave the external archive read-only.

Build with the existing mac-arm64-release preset and run the original guest on real Metal. A successful build or unit test is insufficient to claim gameplay. Link the exact replay, configuration, logs, and screenshots for each claimed result. If blocked, report the precise guest wait or unsupported operation, the expected producer, and what the working control did. Report speedup only from a matched A/B run following docs/BENCHMARKING.md.
```
