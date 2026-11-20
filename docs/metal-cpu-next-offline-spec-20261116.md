# Next native Metal CPU costs: offline implementation spec

## Objective and boundary

Implement reviewed CPU hot-path improvements from `carbon-metal-cpu-next-offline-patches.txt`, against the current working tree AFTER native 1440p support. Build and exercise offline fixtures only. Do not launch the game, change guest logic, reduce MSAA, change refresh/cap, modify renderer defaults, or import the supplied diff verbatim. Preserve unrelated changes and the pinned SDK. Read AGENTS.md and the actual current files before editing; pasted line numbers and contexts are stale.

Return ONE actual UTF-8 file named `carbon-metal-cpu-next-offline-results.txt`, containing changed files, exact applicable diffs, commands and exit codes, test evidence, remaining uncertainties, and the next verification command marked NOT RUN. Do not substitute a fenced chat response or claim unexecuted tests passed. If attachments are unavailable, save the file in the workspace and report its path. No zip.

## Evidence and realistic opportunity

Saved 1x, 180 Hz baseline: `out/runs/20261116T040341Z-metal-edram-180-verification-91a0df`. Final 100 frames: 6.7904 ms interval / 147.27 aggregate guest presents/s, 286.63 draws/frame, about 96,574 primitives/frame, valid_capture=true.

| Scope | Mean ms/frame | Interpretation / priority |
| --- | ---: | --- |
| Draw inclusive | 3.129 | Parent: do not add its children again |
| Texture lookup/verification | 0.798 | Includes 0.664 hashing, about 9.97 MB and 120.63 hashes/frame |
| Resource residency/binding | 0.429 | Upper bound on savings from optimizing this measured scope |
| Shader translation/cache | 0.352 | Includes 0.237 cache lookup/copy; remove copying first |
| Vertex copy | 0.282 | Separate, deferred pending attribution |
| Resolve | 0.458 | Preserve GPU-resident path |
| Clear | 0.114 | Preserve lazy/deferred clear behavior |
| EDRAM updates | 0.222 | Cross-parent child; already optimized, do not sum again |
| Outside executor residual | 2.951 | Includes unclassified elapsed time; NOT proven active CPU work |

No recurring texture decode/upload, GPU fallback sync, new instrumented Metal allocation or scratch growth. The shader and binding targets together contain about 0.78 ms, so claimed multi-millisecond savings from those two scopes are unsupported. Treat map changes as a small measured experiment. The 0.664 ms hash cost is only removable after complete invalidation proof. The 2.951 ms residual may contain pacing, waits, guest work, parsing and instrumentation; measure before changing it. Do not translate sums of inclusive CPU/GPU timings into promised FPS.

Native 1440p changes the workload: render scale is now explicit and fixed at startup (1 or 2). Guest layouts/coverage/addresses stay logical; host render targets and retained sampling textures scale. Reuse the 1x baseline only for the same 1x profile. A future 2x candidate requires a saved 2x control with identical input/settings/build provenance.

## Required corrections to Carbon's proposal

- Real seam: `SubmissionBatch::EndRender()` is in `src/native_metal_submission.h`; there is no `BatchSubmission` in draw.mm. Store encoder state with its owning submission, not a function-static/global object.
- Shader translated key currently includes render scale in addition to hashes, canonical modifications and pixel-stage selection. Analyzed key includes hash, shader stage and scale. Keep all fields. Do not revert to Carbon's five-field/stage-blind keys.
- `ResolvedTexture` owns logical crops with shared ownership. Preserve that lifetime model and the host/logical distinction; do not introduce raw CFRelease ownership from older patches.
- CPU write watching IS wired through the application's ReXGlue physical-memory callback. Callback notification uses atomics; this does not itself prove every base/mip/alias write is watched.
- Carbon's proposed test uses invented microcode/APIs and performs no actual draw/state-equivalence assertions. Replace it with authentic fixtures and real consumer-visible checks. Real command header is `commands.h`. Runtime fixture mappings require the established 512 MiB guest-memory layout.
- The supplied CMake hunk is malformed inside `target_link_libraries`. Add a complete independent target following adjacent targets, using their full dependencies/options. Do not add a target unless existing meaningful tests cannot cover the invariant.

## C01 — Account for outside-executor time first

Files: `src/native_metal_guest.mm`, `src/native_metal_timing.h`, timing summary and Python tests as needed.

1. Track executor entry/exit with a per-Impl monotonic timestamp, plus a valid/last-command-was-present flag. Classify elapsed gaps as post-present or inter-command; exclude initialization and final incomplete intervals. Assign boundary gaps consistently to a documented frame.
2. Attribute timing serialization/flush separately. Inspect CURRENT `WriteTiming`: timestamps and frame reset placement govern whether this work is outside a frame interval. Do not assume the old report's serialization placement is still true. Document what remains outside all intervals.
3. CPU notifications may arrive on other threads. Count bytes/calls in relaxed atomics owned by Impl, then exchange/drain at an executor-owned frame boundary. Never write `timing::active`, frame doubles, JSON, or maps from a memory invalidation callback. Preserve existing dirty-page ordering.
4. Report gaps as elapsed time, not active CPU, and retain explicit residual. Nested timing scopes must remain inclusive and schema-documented.
5. Offline tests: injected timestamps or a pure accounting helper; first/last frame handling, post-present reset, multiple command gaps, serialization exclusion, no negative/double-counted durations; concurrent notification counts drained exactly once. No sleep-based timing assertions.

## C02 — Borrow immutable shader-cache results

Files: `src/native_metal_shader.{h,cpp}`, both draw consumers and the GuestExecutor binding-layout probe.

1. Add a borrowed-const result API with documented lifetime; preserve the copying wrapper for callers requiring an owned value. Return a pointer/reference to an immutable entry that remains valid across cache growth for at least its consumer/submission lifetime. No eviction while borrowed; if eviction exists, use a shared handle instead.
2. Update regular draw, stencil-only draw and GuestExecutor's layout probe to consume the borrowed result. Preserve diagnostic artifacts on misses and the established evidence behavior on hits. Reset output on failure; do not expose partially constructed entries.
3. Keep hashes, canonical shader modifications, pixel stage selection AND render scale in translated identity. Preserve stage+scale in analyzed identity. Honor diagnostic shader-identity validation on hits added during the 1440p gate.
4. Container replacement and refcount removal are optional after zero-copy works. Do not hold cache locks across compiler I/O. Protect mutable `DxbcShader` translation internals against simultaneous same-key translations; a stable unique_ptr alone does not make translation thread-safe. Avoid replacing an analyzed entry another thread is using.
5. Offline tests with authentic captured ucode: repeated hit returns stable identity; insert enough variants to grow the cache; old result remains valid; copying wrapper agrees; register modification/stage/1x-vs-2x variants do not alias; bad identity fails; error result is null. Existing native draw 2x test must retain all host-pixel detail. Use concurrency tests only if the API promises concurrent callers.
6. Emit zero-copy hits so a later replay can prove the hot consumers adopted the API. Expected opportunity is a fraction of the observed 0.352 ms parent, not its entire duration.

## C03 — Deduplicate encoder state within its actual lifetime

Files: `src/native_metal_submission.h`, `src/native_metal_draw.mm`; inspect clear, stencil, resolve, crop and diagnostic paths before editing.

1. Own state inside SubmissionBatch (or an encoder-owned helper). Reset on every EndRender and every new encoder, including failed creation/early return, clear materialization, attachment switches, resolve/crop compute or blit, flush/drain and diagnostic/stencil paths. Raw Objective-C pointer equality is insufficient: addresses can be recycled.
2. Only suppress a call when exact full state is known equal on THIS encoder. Track PSO, DSS (including transition to nil/default), both stencil references, buffer identity+offset+slot+stage, viewport, scissor, winding, cull, blend, bias+slope+clamp and fill mode as applicable. Never compare uninitialized struct padding. Per-draw argument buffers can change even with equal PSO.
3. Residency declarations must cover the UNION of usage and render stages already declared for each resource; resource pointer alone cannot suppress a later broader declaration. A bounded table collision/overflow must issue the declaration conservatively. Do not deduplicate across encoders or retain dead resources solely in an unbounded cache.
4. Batch new declarations only when their usage/stages agree. Preserve resource/view requirements from Metal IR. Keep dynamic argument data and all draw submissions unchanged.
5. Offline A/B framebuffer tests in the same test process, with optimization on/off if needed: repeated identical state; different buffers and offsets; PSO/DSS/scissor/stencil mutation; A->B->A; render encoder restart with equal attachments; clear/resolve/crop/stencil transition; two independent executors/submissions. Assert pixels AND meaningful skip counters; test conservative table saturation and usage escalation. Existing repeated-draw test alone is insufficient.
6. Scope expansion is optional: first optimize PSO/DSS/raster equality; add residency batching only when correctness tests cover it. Do not mix with draw merging or attachment load/store changes.

## C04 — Optional exact hash-map experiments

After C02/C03 pass, convert selected lookup maps independently if useful. Preserve equality and EVERY existing key field including device, host attachment formats, sample count, shader modifications and render scale. Equal keys must have equal hashes. Hashing need not eliminate collisions; equality must distinguish them. Keep device ownership, concurrency, clear/reset behavior and cache bounds. Do not convert every map as a cosmetic task; keep changes attributable.

## C05 — Texture watch optimization remains gated

Do not add an always-false flag or enable unsafe hash skipping as part of this spec. Preserve full-footprint XXH3 verification for unproved ranges. Any follow-up must first demonstrate complete base+mip coverage, CPU physical/virtual aliases, page sharing, repeated watch arming after faults, inline copies, resolves, direct writers, mid-batch writes, and GPU-write/read ordering. No sampling/strided hashes. Existing producer ownership alone is not evidence that later CPU writes are observed. Report hash elimination as DEFERRED unless that proof and regression gate are actually completed.

## Offline gate and deliverables

- Build through the existing CMake tree: `out/build/mac-arm64-release`. Read current target definitions and run each binary with its real arguments; CTest registration is not guaranteed. Do not claim zero tests found is a pass.
- Build app plus affected tests. Run timing, EDRAM, color, resolve sampling, write watch, depth texture, guest, authentic draw replay, scene coverage, title background, state, and native draw tests. Use invocation examples/results in `out/native-1440p-offline-tests/gate-results.json`. Unique output directories are required. Reuse authentic fixture directories recorded there; do not invent shader bytes.
- Native draw test includes true 2560x1440 alternating-texel coverage. Draw replay includes fixed-2x fast-path startup through a 2560x1440 GPU Present source. Resolve sampling includes 1x/2x scale, 1/2/4 MSAA, distinct native depth detail, padded crops and guest scatter guards. Preserve all of these.
- Run relevant Python timing-summary/counter and runner tests. Run `git diff --check`.
- Save `carbon-metal-cpu-next-offline-results.txt` with exact commands/exit codes, changed keys and lifetime/reset decisions, measured skip/zero-copy counters, deferred items and known limitations. Update a concise implementation report. No game run in this phase.

## Subsequent single replay verification — NOT RUN

Only after the offline gate, run the existing saved trace at 1x / 180 Hz with the matched profile `metal-edram-180-verification`; compare its transition-aligned heavy window and final matching 100 frames to saved 91a0df. Keep display-capture validation, replay clock/settings, workloads and phase PNGs. Record source/build delta, report interval and inclusive costs without double-counting, and verify zero recurring decode/upload/fallback sync and unchanged draw/primitive workload. Separate gap attribution from actual savings. Fine visual acceptance belongs to the user. A native-1440p run is a distinct resolution verification (`metal-native-1440p-180-verification`), not a valid CPU A/B against 1x.
