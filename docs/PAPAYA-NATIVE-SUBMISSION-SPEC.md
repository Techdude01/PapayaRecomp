# Papaya native CPU submission

Implementation handoff • Cosmic Destruction first, Vilgax Attacks second • proposed

## Assignment for the next model

Own the first experiment through implementation, replay validation and a keep or reject decision. Reduce CPU work between Papaya shader setup and Native Metal without changing guest-visible behavior. Start with the Cosmic shader packer. Treat direct draw submission and EDRAM as independent follow-ups. Do not enable a speculative shortcut across both games.

Read AGENTS.md, docs/BENCHMARKING.md and docs/VILGAX-ATTACKS-BETA.md. Record HEAD, git status, submodule revisions and existing diffs. At review time HEAD was 185ebbe with local probe work in CMakeLists.txt, src/native_x_renderer_ben10.cpp, src/shader_upload.h and untracked src/indexed_register_probe.cpp. Preserve that work. Check external/rexglue-sdk and external/nativex for reusable code. Keep generated code, traces, assets and reports out of commits. Use uv for standalone Python tools.

## Why this boundary

[Unleashed Recompiled](https://github.com/hedge-dev/UnleashedRecomp/blob/main/UnleashedRecomp/gpu/video.cpp#L7197-L7209) hooks target selection, clears and draws and records typed operations. Apply that idea by identifying a Papaya operation before Xbox packet construction. Keep existing queue ownership, Metal execution and guest synchronization.

The saved Amazon profile in out/cpu-roadmap/producer-current.txt attributed 7.3% of Main XThread samples to sub_82166B08, 6.2% to state gathering and updates and 3.3% to scanning. The packing leaf is part of the 86.8% guest share. These historical samples exclude the Metal worker and cannot predict FPS. Rebaseline if local evidence is missing or code has changed.

## Experiment 1 — shader preparation

### Establish the contract

1. Trace 0x82181578 through 0x821672D8, 0x82167358 and 0x821673D8 to 0x82166B08. Read generated PPC output without editing it. Document arguments, variable branches, source lifetime, temporary writes, return values, touched registers and downstream setters. Distinguish packing from the existing optimized uploads at 0x8247AF40 and 0x8247B018.
2. Reuse COSMIC_SHADER_UPLOAD_PROBE in an isolated Release configuration. Keep COSMIC_INDEXED_REGISTER_PROBE off. Verify the observer actually runs. Its LR buckets are 0x8216733C, 0x821673BC, 0x82167464 and other. Current counters observe eligible aligned one- and four-vector uploads only. Count total packer entries separately. Report per caller, stage and size the eligible calls, identical payloads, identical payloads with all requested dirty bits set, bytes and fallback reasons. Account for thread-local counters and partial reporting intervals.
3. Compare the stable Amazon 1,512-draw section against one lighter scene. Measure packing and setter costs separately using sampled stacks or exclusive timers. An identical destination at upload time does not establish that upstream packing was redundant.

### Build one bounded candidate

Choose the highest-cost verified caller and shape. If source invariance is provable before packing, test reuse with explicit invalidation on every dependency change. Otherwise test direct native packing for a fixed layout, preserving the original setter contract. Avoid pointer-only keys. If there is no material opportunity, document the negative evidence and stop this experiment.

Keep eligibility side-effect free. Unsupported callers, masks, alignment, aliasing, address boundaries or unverified state must execute the original exactly once. Preserve PPC byte order, floating-point bit patterns, load-before-store ordering, dirty masks, device shadow, scratch registers and observable writes. Equal bytes alone cannot justify removing stores or notifications. Make the candidate independently switchable and off by default. Ensure observer-off builds incur no probe work.

### Prove correctness before timing

- Compare original and candidate from identical isolated input snapshots. Run live guest effects once. Compare touched memory, registers, dirty bits and ordered downstream operations. Record the first divergence with caller, draw ordinal and differing field. Reject on any unexplained mismatch.
- Extend existing parity tests for VS and PS, one and four vectors, first and last legal indices, overlapping buffers, changed values at reused addresses, unchanged payload with clear dirty bits, zero masks, signed zero, NaN payloads, unaligned input and alias boundaries. Verify fallback leaves inputs untouched before the original runs.
- Build Release, run relevant register, shader, queue and Metal tests, then exercise the real executable. Verify observer on and off, scene transitions, UI, shadows, lighting and shutdown. Match guest sequence, draw counts, shader IDs, constants and target outputs. Compare aligned captures before presentation effects. Investigate any pixel differences against control repeatability.

### Benchmark and decide

Use tools/run-game run metal-native-1440p-standalone --trace out/run-inputs/amazon/input.trace after checking the profile and trace exist. Follow docs/BENCHMARKING.md for controls. Use identical build flags, warm caches, display settings, replay window and cvars except the candidate toggle. Alternate at least three paired control and candidate runs with probes and detailed timing disabled. Collect separate diagnostic runs with tools/metal-producer or equivalent for attribution.

Report per-run median and p95 frame times, producer running time per matched frame, worker time, queue waits, GPU time where available and candidate coverage. Separate blocked time from running time. Exclude mismatched windows and disclose exclusions. Compare against control-to-control variation. Keep only if correctness passes, CPU savings repeat beyond noise and frame pacing does not regress beyond noise. Otherwise leave the original active and document why. Restore original build settings and verify probe symbols are absent in the normal build.

## Follow-up A — direct indexed draws

Inspect src/native_x_renderer_papaya_impl.h around DrawIndexedVertices, bin selection and packet handling. Reuse COSMIC_INDEXED_REGISTER_PROBE. Historical Amazon c54793 matched predictions for 3,465,917 of 3,500,000 draws but covered only 23% of type-0 packets. The original scanner was authoritative.

Start in observation mode. Predict an ordered register delta plus draw arguments and immutable resource references for one known packet sequence. Compare with StateTracker scan and gather at the same boundary. Include intervening writes, state consumed by the next draw and lifetime through worker retirement. Only bypass fully accounted sequences. Preserve ring pointers, guest device writes, predicates, fences, events, interrupts and readbacks. Fall back before mutation and ensure the next normal gather sees coherent state. Test alternating optimized and fallback draws. Measure packet construction separately from scanning.

## Follow-up B — Metal attachment lifetime

Profile src/native_metal_guest.mm and src/native_metal_edram.h on the worker. ClearedEdram tracks known clear values and physical overlap. Measure updates, uniform reads, tile materializations, resolves and CPU writebacks separately. Inspect existing deferred-clear logic before adding a new path. Only trial a load action where full coverage, no prior reads and alias safety are proven. Preserve subsequent alias invalidation. Test partial clears, depth/stencil, MSAA, target reuse, predicated tiles, sampling and CPU reads. Never globally disable tile tracking.

## Cross-title gate and deliverables

Map Vilgax functions by call graph, data layout and observed effects. Its 27 matched XDK hooks do not establish identical packers. Share verified operations and tests while keeping addresses, offsets and eligibility title-specific. Run an independent Vilgax gameplay replay and UI transition before enabling that title. Missing evidence leaves its existing path active.

Return a scoped diff, reproducible commands, test outcomes, parity and fallback counts, paired timing table, artifact paths under out/ and a decision per title. Explicitly distinguish untested behavior. If runtime access is blocked, finish static work and tests available locally and report the exact missing proof. Do not claim a speedup from sample shares or a successful build.
