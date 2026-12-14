# Papaya native CPU submission (v3)

Implementation handoff • Offline-first iteration, Cosmic Destruction first, Vilgax Attacks second • proposed

## Assignment & current baseline

Own the first experiment through offline parity/microbenchmarking, live replay validation, and a keep or reject decision. Reduce CPU work between Papaya shader setup and Native Metal without changing guest-visible behavior. Start with the Cosmic shader packer (`sub_82166B08`). Treat direct draw submission and EDRAM attachment lifetime as independent follow-ups. Do not enable a speculative shortcut across both games.

Read `AGENTS.md`, `docs/BENCHMARKING.md`, and `docs/VILGAX-ATTACKS-BETA.md`. Record `HEAD`, `git status`, submodule revisions, and existing diffs before making changes. At v3 handoff `HEAD` is `a01bade` (paired with `NativeXRenderer 4f1c286`), where `COSMIC_SHADER_UPLOAD_PROBE`, `COSMIC_INDEXED_REGISTER_PROBE`, `src/indexed_register_probe.cpp`, and `external/nativex/NativeXRenderer/src/register_probe.h` are already committed and `OFF` by default. Preserve that work. Check `external/rexglue-sdk` and `external/nativex` for reusable code. Keep generated code, traces, assets, and offline captures under `out/` out of commits. Use `uv` for standalone Python tools.

## Two-loop workflow (Offline inner loop → Live outer gate)

Iterate in seconds without launching the game, and promote only verified offline winners to full Release builds and live gameplay A/B runs.

### Inner loop (seconds per iteration, zero game launches)
1. **Standalone compiled harness:** Model a compiled parity + microbenchmark harness on `tools/test-shader-upload` — extract real `DEFINE_REX_FUNC(...)` bodies from `generated/default/cosmic_destruct_recomp.*.cpp` without modifying generated code, and compile against `compile_commands.json` flags (stripping `-flto` and `-fprofile*`).
2. **One-shot workload snapshot (optional):** Perform at most one lightweight probe/capture run to dump a gitignored snapshot under `out/offline-bench/` (e.g., static uniform descriptor table at `0x826C5C88` plus per-caller/stage/count/alignment histograms or sampled call records from Amazon and one lighter scene). If live runtime access is unavailable, iterate immediately using synthetic and fuzzed workloads derived from the generated PPC code.
3. **Offline promotion bar:** Require **100% bit-exact parity** (memory, registers, dirty bits, and fallback leaving inputs untouched) **and** a repeatable net win across the workload including dispatch and fallbacks. Use ≥ 0.10 ms estimated producer savings per frame as a prioritization target. Label synthetic projections as provisional. A hot-path ratio alone cannot justify promotion.

### Outer loop (live gameplay gate, only for offline winners)
- Build Release with all probes `OFF` (verify probe symbols are absent in the normal build).
- Exercise the real executable across scene transitions, UI, shadows, lighting, and shutdown, and run `tools/crop-inspect` for gross visual health.
- Run ≥ 3 alternating paired control/candidate runs via `tools/run-game run metal-native-1440p-standalone --trace out/run-inputs/amazon/input.trace` plus `tools/metal-ab` and `tools/metal-producer` per `docs/BENCHMARKING.md` (require ≥ 0.05 ms matched mean gain and no frame-pacing regression beyond noise).

## Why this boundary

[Unleashed Recompiled](https://github.com/hedge-dev/UnleashedRecomp/blob/main/UnleashedRecomp/gpu/video.cpp#L7197-L7209) hooks target selection, clears, and draws to record typed operations. Apply that idea by identifying a Papaya operation before Xbox packet construction while keeping existing queue ownership, Metal execution, and guest synchronization intact.

The saved Amazon profile in `out/cpu-roadmap/producer-current.txt` attributed `7.3%` of Main XThread samples to `sub_82166B08`, `6.2%` to state gathering and updates (`5.7%` `StateTracker::Gather`), and `3.3%` to packet scanning (`2.9%` `StateTracker::ScanPackets`), with `sub_82166B08` inside the `86.8%` guest share. Estimate leaf cost from 0.073 × sampled Main XThread running time per matched frame in that same capture. Wall-clock frame intervals include waits and cannot supply that denominator. Check which thread or GPU stage paces the frame. Rebaseline if local evidence is missing or code changes alter the balance.

## Experiment 1 — shader preparation (`sub_82166B08`)

### Known contract (verified from `generated/default/cosmic_destruct_recomp.98.cpp`)
- `sub_82166B08` indexes a 20-byte-stride uniform metadata table rooted at `0x826C5C88` (`r4 * 20`), reading: `+0` stage (`0` = VS, `3` = PS, `6` = **both VS and PS**), `+4` base constant register, `+8` component offset, `+12` count (`4` → direct 1-vec4, `16` → direct 4-vec4, otherwise scalar packing loop `loc_82166B8C`), and `+16` source pointer (`r29`).
- On the scalar packing path (`loc_82166B8C`), it iterates over up to 4 `-1`-terminated variable IDs (`r4..r7`) into stack buffer `r1 + 96` using `lfs`/`stfs` (invoking `ctx.fpscr.DisableFlushMode()` and `f32 → f64 → f32` roundtrips), then sets `count = 1`.
- It calls `sub_82437540` (device getter), computes the 64-bit dirty bitmask, and calls `sub_8247AF40` (VS) and/or `sub_8247B018` (PS). For stage `6`, it uploads to **both** VS and PS in sequence.
- Still trace `0x82181578` through `0x821672D8`, `0x82167358`, and `0x821673D8` to confirm argument lifetimes, touched registers, and any remaining callers outside those three.

The prologue initializes the scratch vector at **new** SP + 96 from a guest float and three zeros, including on direct paths. The initial load calls `DisableFlushMode()`. A null direct source exits without an upload. Stage 6 fetches the device again between VS and PS.

### Fix the probe blind spot
- `ObserveShaderUpload` in `src/shader_upload.h` currently fires **only after** `UploadConstants` passes alignment (`((src | dev) & 15) == 0`), size (`count == 1 || count == 4`), and bounds checks. Unaligned `r29` pointers and non-`{1,4}` setter calls are invisible to it.
- In an isolated probe build (with `COSMIC_INDEXED_REGISTER_PROBE` off), count total `sub_82166B08` entries separately, broken down by caller LR (`0x8216733C`, `0x821673BC`, `0x82167464`, other), stage (`0` / `3` / `6` / other), count path (`4` / `16` / scalar pack), identical payloads, identical payloads with dirty bits already set, and `UploadConstants` fallback reasons. Account for thread-local counters and partial reporting intervals, and compare the stable Amazon 1,512-draw section against one lighter scene.

Count packer entries separately from setter attempts. Stage 6 contributes two attempts, while early returns contribute none. Record tracked and telemetry dispatches separately because they bypass the fast upload observer. Use the existing packer hook for probe and candidate dispatch to avoid duplicate hook definitions.

### Candidate direction (direct native packing preferred over caching)
- Start with one measured hot caller and shape. Keep setter dispatch intact for the first native packer. If inlining uploads later, mirror `BEN10_NXR_PURE_SHADOW_HOOK` in `src/native_x_renderer_papaya_impl.h`. Route the entire call through the original when `g_track_shadow_setters` or `g_hooks_active` is set. Test each flag independently and together, including observer event order.
- Preserve the prologue’s FP mode and scratch effects. Test both incoming flush modes and subnormals, and compare exit FPSCR and host FP mode. Restore the incoming environment between reference and candidate runs. Only substitute integer copies after demonstrating equivalent conversions.
- Keep stage 6 on the original path initially. If promoted, preserve both device reads and VS-before-PS ordering. Never restart the packer after a VS write. Use the original PS setter at that point if only PS eligibility fails.
- Avoid pointer-only keys or fragile source-invariance caching across arbitrary guest memory writes unless captured workload data proves airtight invalidation and material additional savings.
- Keep eligibility checks side-effect free: unsupported callers, stages, counts, masks, alignment, aliasing, address boundaries, or unverified state must fall back and execute the original `sub_82166B08` exactly once. Preserve PPC byte order, floating-point bit patterns, load-before-store ordering, dirty masks, device shadow, scratch registers, and observable writes. Make the candidate independently switchable and `OFF` by default, with zero probe overhead when disabled.

### Offline parity & microbenchmark harness (iterate here first)
- Extend or clone the `tools/test-shader-upload` pattern to run original `sub_82166B08` (plus `sub_82437540`, `sub_8247AF40`, `sub_8247B018`) vs candidate from identical isolated input snapshots in a fast standalone binary:
  - Cover `count == 4`, `count == 16`, scalar pack (1–4 var IDs, `-1` early termination, varied offsets), stages `0`, `3`, `6` (dual VS+PS), and unknown stages.
  - Cover VS and PS, first and last legal register indices, overlapping source/destination buffers, unaligned `r29`, SDK physical alias boundaries (`0x7fff0000` / `0xe0000000`), zero dirty masks, `-0.0f`, quiet and signaling NaN payloads (explicitly checking whether `lfs`/`stfs` `f32 → f64 → f32` differs from raw 32-bit copy), changed values at reused addresses, unchanged payload with clear dirty bits, and fallback leaving all inputs untouched.
  - Record the first divergence with caller, draw ordinal, and differing memory/register/dirty-bit field; reject on any unexplained mismatch.
- Use generated functions as the correctness oracle. For timing, compare the current packer **with existing fast setter hooks** against the candidate under identical flags. Timing only the unhooked generated setters credits the candidate for optimizations already shipped. Include save/restore helpers, consume results to prevent dead-code elimination, and exclude snapshot resets from timing.
- Microbenchmark the captured call mix (or weighted synthetic distribution across stages and pack counts) for millions of iterations in the same standalone harness, reporting median and p95 ns/call, speedup ratio, fallback rate, and estimated Main XThread ms/frame delta. Sum calls/frame × (control ns/call − candidate ns/call) across mutually exclusive packer buckets and divide by 1,000,000. Count stage 6 once.

### Live gameplay validation & paired A/B gate
- Only after offline parity and offline speedup pass: build Release with probes `OFF`, verify probe symbols are absent, and run `tools/run-game run metal-native-1440p-standalone --trace out/run-inputs/amazon/input.trace` with identical build flags, warm caches, display settings, replay window, and cvars except the candidate toggle.
- Alternate ≥ 3 paired control and candidate runs with probes and detailed timing disabled, plus separate diagnostic runs with `tools/metal-producer` for attribution and `tools/crop-inspect` for gross visual verification.
- Report per-run median and p95 frame times, producer running time per matched frame, worker time, queue waits, GPU envelope time where available, and candidate coverage. Compare aligned draws, constants and rendered frames in separate correctness runs. Keep only if correctness passes, the matched mean **frame interval** improves by ≥ 0.05 ms beyond run noise, and frame pacing does not regress. Report producer CPU savings separately.

## Follow-up A — direct indexed draws (lower priority / ROI-gated)

In `out/cpu-roadmap/producer-current.txt`, `StateTracker::ScanPackets` is `2.9%` (`3.3%` total packet scan) and `StateTracker::Gather` is `5.7%` (`6.2%` total). Because `sub_8248CFC8` covered only `23%` of type-0 packets on historical Amazon runs (even while matching `3,465,917` of `3,500,000` draws), packet coverage alone cannot bound CPU savings. Measure time spent constructing and scanning eligible packets, including the cost of keeping fallback state coherent. Treat this follow-up as **low priority** unless rebaselined profiling after Experiment 1 shows `ScanPackets`/`Gather` dominating.

- **Offline harness first:** Inspect `src/native_x_renderer_papaya_impl.h` around `DrawIndexedVertices`, bin selection, and packet handling. Extend `external/nativex/NativeXRenderer/tests/register_probe.cpp` to replay captured PM4 draw slices offline through `StateTracker::ScanPackets` and `StateTracker::Gather` before touching live submission.
- Verify ordered register deltas, draw arguments, immutable resource references, intervening writes, state consumed by the next draw, lifetime through worker retirement, and alternating optimized/fallback draws. Preserve ring pointers, guest device writes, predicates, fences, events, interrupts, and readbacks, and measure packet construction separately from scanning.

## Follow-up B — Metal attachment lifetime (`ClearedEdram`)

Profile `src/native_metal_guest.mm` and `src/native_metal_edram.h` on the worker; if worker encoding or GPU bandwidth is the active limiter, this follow-up has higher end-to-end frame-time leverage than Follow-up A and is decoupled from Main XThread submission.

- **Offline harness first:** Extend `tools/native-metal-edram-test.cpp` with captured clear/draw/resolve/alias sequences to measure CPU bookkeeping for updates, uniform reads and tile materialization. Measure actual resolves and writebacks separately on the live Metal path.
- Inspect existing deferred-clear logic before adding a new path. Only trial a load action where full coverage, no prior reads, and alias safety are proven offline. Preserve subsequent alias invalidation and test partial clears, depth/stencil, MSAA, target reuse, predicated tiles, sampling, and CPU reads. Never globally disable tile tracking.

## Cross-title gate and deliverables

Map Vilgax Attacks functions by call graph, data layout, and observed effects; its 27 matched XDK hooks do not establish identical packers. Share verified operations, offline test templates, and parity checks while keeping addresses, offsets, and eligibility title-specific. Run an independent Vilgax offline parity suite plus live gameplay replay and UI transition before enabling that title; missing evidence leaves its existing path active.

Return a scoped diff, reproducible offline and live commands, offline parity and microbenchmark results, live paired timing table (for promoted candidates), fallback counts, artifact paths under `out/`, and an explicit keep/reject decision per title. Distinguish untested behavior explicitly. Never claim a speedup from sample shares or a passing build alone.

## Experiment 1 live verdict (REJECT)

- **Offline:** `tools/test-shader-packer` passed 20,000 parity trials + 9 fallbacks (`PackAndUploadShaderConstants` 2.14×–3.38× vs `UploadConstants`-hooked `sub_82166B08`); `tools/test-xdk-fast-leaves` passed 10,000×3 parity trials (2.66×–16.53×).
- **Live (`metal-native-1440p-standalone --no-window-capture`, `out/run-inputs/amazon/input.trace`):** **REJECT**.
  - Controls (`01b8ab`, `53039d`): exact `5400` presents, heavy mean `8.151 / 8.194 ms`, `Fence park 4.989 / 5.332 ms`, `GPU env 5.032 / 5.157 ms`.
  - Combined (`af0414`, `4d72ab`): `5455 / 5040` presents, heavy mean `8.535 / 9.427 ms` (`+0.385 / +1.232 ms`), `GPU env 8.333 / 8.773 ms`.
  - Packer-only bisect (`565a00`): `5465` presents, heavy mean `8.256 ms` (`+0.062 ms`), `Fence park 5.445 ms`, `GPU env 8.220 ms`.
- **Root cause:** Main XThread already parks `5.0–5.4 ms` on the fence waiting on worker/GPU; cutting guest CPU cannot improve `interval_ms`, and candidate runs shifted guest present/GPU overlap. Production hooks reverted; pivot to Follow-up B (`ClearedEdram` / GPU-worker).

