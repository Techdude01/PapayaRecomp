# Cosmic-Recompi follow-up spec

Use ExtremestoneGG’s Windows port as evidence for diagnosing guest failures and frame cadence in cosmicR. The first implementation is a failure-only diagnostic for invalid indirect guest calls. Follow it with stock-game checks for the reported crashes and a measurement of guest frame cadence if a slowdown reproduces.

## Source baseline

- Original repo [ExtremestoneGG/Cosmic-Recompi](https://github.com/ExtremestoneGG/Cosmic-Recompi), with a local checkout at `out/Cosmic-Recompi/` for reference.
- Reviewed `main` at `a99e9eaf3549a97985d27db799a4a2b6ce1c5382` and Alpha 4 at `678af274db525b46332ccb7516227b75b15cde18`.
- Both projects accept the same `default.xex` SHA-256, `4e8c3b121081ce26fd3ec61f28e935951a755d7015ae42e23a2c7899b730dd89`. The hash establishes XEX identity. Their optional importer can still change the assets presented to the guest.
- Apply cosmicR’s existing guest preservation, provenance, licensing, and run policies in `AGENTS.md`. Treat the checkout as read-only evidence. Record the exact revision, path, license, and verification for any source incorporated.

## Bug fixes and diagnostics

### P0. Capture context at an invalid indirect call

**Problem.** `InvalidFunctionTrap` in `external/rexglue-sdk/src/system/function_dispatcher.cpp` reports the target address. A zero target gives little information about the caller. ExtremestoneGG’s `HOTFIX.md` documents that failure when dying at the first boss and `native-rex/src/invalid_dispatch_diagnostics.h` shows the context their Windows build collects. Their separate missing entry at `0x8210BB88` is already registered by `codegen/unregistered_entry_points.toml`.

**Implementation.** Extend the pinned dispatcher’s existing trap on macOS arm64. Read `PPCContext` directly and log the target, LR, CTR, guest SP, and `r3`, `r4`, `r11`, `r12` in hex before the fatal diagnostic. Keep the fatal path and original target message. Preserve successful dispatch behavior and keep diagnostic work off the successful path. Inspect the current ReXGlue logging, guest-memory, and dispatch tests before choosing the implementation seam.

- Inspect up to 64 big-endian guest stack words starting at SP. Log only aligned executable guest address candidates with their offsets. Use loaded executable ranges where safely available. Label matches as candidates.
- Read through an existing fault-safe memory facility if one is available. Use a bounded, checked read and handle missing runtime/base, guest address overflow, unreadable mappings, and partial reads. Emit an unavailable message when evidence cannot be collected, then continue to the existing fatal path. The telemetry `ReadGuestU32` helper dereferences guest memory directly and is unsuitable for a crash-path stack probe.
- The required deliverable is the guest context. Native backtrace collection is optional if the pinned SDK already exposes a suitable crash-path facility.

**Acceptance.** Add one focused regression test for the failure path. Exercise a null indirect target and an unregistered nonzero target through the real runtime path, using subprocesses where needed to assert the fatal exit. Verify that a readable synthetic stack decodes big-endian candidates at the right offsets and that invalid or protected memory leaves the original fatal report intact. Check a known valid call for normal execution without the failure diagnostic. Build the app and, when runtime execution is available, use a managed smoke or replay profile to confirm gameplay still reaches its prior milestone. Report the test command and runtime evidence separately.

### P1. Reproduce the stock-game failures on Mac

| Case | Action and evidence |
| --- | --- |
| First-boss death | From a stock checkpoint, enter the fight, let Ben die, and exercise the resulting restart or reload. If an invalid call occurs, use LR and the guest stack candidates to identify the call site and inspect the original PPC before proposing a fix. Record the level, checkpoint, input, target, and outcome. The Windows null call is an open report. |
| Vreedle battle-to-story transition | Play the stock encounter through the transition and check for missing weapons/effects, failed callbacks, and successful progression. Alpha 4 reproduced a callback-table overwrite with All Aliens and Hero Time enabled. `tools/apply_callback_capacity.py` in the reference checkout identifies the table offsets and functions, including the allocator at `0x8215ED50`. `tools/apply_game_integration.py` identifies the DB File Heap path at `0x821ADC40`. Change guest behavior only if the original contract and a stock failure are established. |
| First lever in Paris | Reach and activate the first lever with stock assets. If a null animation-resource read occurs, check the requested key, type and bank. Their modified bank omitted type-7 key `E8E2CE3D` (`idle_01` in `g_boid_m.xbx`). Their conversion timing follows `0x8219ED50` because the streamed initializer `0x82231288` expects precomputed start/end values. Use this evidence if our failure matches. |

For each case, report **reproduced**, **did not reproduce on the recorded route**, or **untested**, with the artifact path or the missing checkpoint/input. A test route that reaches the area without exercising the trigger leaves the case untested. Keep stock assets and existing user progress intact by using a disposable save or a recorded route.

## Performance

### P2. Attribute a reproduced cadence problem

ExtremestoneGG’s GPU Test 5 adds passive timing at the `0x8248B2F0` frame hook after `VdSwap` and separately records guest vblank. It documents an apparent 15 FPS symptom. The cause remains open. See the reference checkout’s `docs/CADENCE_DIAGNOSTICS.md` and `tools/apply_game_integration.py` at `a99e9ea`.

1. Start with the existing NativeX hook in `src/native_x_renderer_ben10.cpp`, ReXGlue guest-frame stats and `MarkVblank`, and the runner’s interval and presentation metrics. Reproduce a slowdown on a stable, repeatable gameplay segment. Preserve the run manifest and input trace.
2. If existing metrics cannot localize it, add opt-in observations for guest submission intervals, guest vblank intervals, and host frame/present intervals. Use a monotonic clock and report sample counts, median, p95, and long-interval counts for the same steady-state window. Use separate run artifacts for capture. Preserve guest refresh, pacing, and presentation behavior during diagnosis.
3. Use correlated logs or stacks to establish whether the delay is in guest work, guest synchronization, or host rendering/presentation. Frequency clustering alone establishes correlation. If the symptom does not reproduce, record the route and settings and close this investigation as unconfirmed for that route.

### P3. Profile before considering performance patches

- **Guest polling at `0x824868B8`.** Their bounded x86 `PAUSE` candidate measured 39.919 vs 38.940 FPS in a fixed 720p scene. Profile this call site on arm64 before designing a change. If it is hot, keep all guest progress reads, loop checks, and deadlines and measure any candidate in a matched run.
- **Resolve and transfer work.** Their `sdk-patches/rex-sdk-local.diff` contains depth source-pitch specialization and a guarded unscaled single-sample RGBA8 direct resolve. NativeX already resolves into host textures and has an overwrite-skip path. Use existing capture and trace evidence to identify specific remaining copies or transfers on the active NativeX route. If measured and actionable, design at the NativeX seam and verify aliasing, invalidation, formats, MSAA, and fallback relevant to the affected operation.
- Use the project’s pinned KosmicKrisp driver and benchmark policy. Confirm matched output resolution and workload, use one clean A/B with cooldown at 120 Hz, and apply the existing 1 ms acceptance and 0.5 ms review thresholds. Treat traced runs as diagnostic. Compare against the native-1440p baseline for 1440p optimization work. Follow the existing 1080p-to-1440p FSR target and human visual acceptance policy.

## Handoff checklist

- Land P0 with one focused test and evidence of the real trap behavior. Run `tools/verify-game` before building or reporting a runtime bug. Use `tools/run-game list` and `tools/run-game plan <profile>` to select a managed run when runtime verification can proceed. Check the current session’s launch status before starting the game. `docs/RUNNING.md` records a prior pause on FSR runtime launches.
- Report P1 per encounter. Identify the first demonstrated guest contract failure and propose the smallest correction if there is one. Attach logs or run IDs without including game assets or saves.
- Record the outcome of P2 and P3 with the profile, exact command, revisions, artifact paths, result, and remaining uncertainties. A performance patch requires a measured bottleneck on the active path.
