GEMINI EXECUTION SPEC — RESIDENCY CPU COST + TIMING REPAIR
2026-11-16 | cosmicR | offline first, then one matched replay

Read AGENTS.md, docs/metal-cpu-gpu-review-20261116.md and the actual current files before editing. Preserve guest logic, fixed render scale, MSAA, CPU write observation, GPU-resident resolves, shader borrowing and unrelated working-tree changes. No SDK edits or broad renderer rewrite.

WHY / SAVED EVIDENCE
- 720p baseline 91a0df -> candidate fc7144: tail interval 6.790 -> 6.418 ms, but draw CPU barely changes (3.129 -> 3.116 ms).
- Shader borrowing saves ~0.24 ms/frame. Preserve it.
- Residency/binding grows ~0.429 -> 0.766 ms at 720p, ~0.437 -> 0.756 ms at 1440p. Skipping driver calls alone does not establish a speedup.
- 1440p candidate 4f8827 and repeat bead58 use the same binary but yield 10.232 and 10.886 ms. Do not claim a stable 1440p speedup.
- GPU 24–26 ms is an overlapping command-buffer execution envelope. Raw census shows 99/99 adjacent pairs overlap, with ~10–11 ms completion spacing. It is not exclusive GPU work per frame or a 40 FPS ceiling.
- New gap sums exceed outside_executor_ms by ~0.05–0.06 ms/frame; clamping hides the imbalance. The serialization timer starts after JSON dump and misses its main cost.

P1 — FIX RESIDENCY TRACKING OVERHEAD FIRST
Files: src/native_metal_submission.h, src/native_metal_draw.mm; existing state/draw/census tests.
1. Inspect DeclaredResidency::IsCovered and Record: both linearly scan up to 128 entries. Establish a focused offline comparison exercising real resource lists / repeated draws, including saturation. Measure tracking CPU work; avoid unstable wall-time assertions in correctness tests.
2. Replace duplicate scans with a single bounded exact lookup/update, preferably fixed-capacity open addressing. A hit requires resource identity AND complete usage/stage coverage. Hash collisions must compare identity. Escalation must declare the required usage/stage union. On saturation, conservatively issue the Metal declaration. No per-draw heap allocation, unbounded table or suppression across encoders.
3. Keep profitable PSO/DSS/viewport/scissor equality checks and borrowed shader handles. Keep per-draw buffers/offsets current. Reset residency on every encoder boundary through SubmissionBatch::EndRender and creation; retain submission-owned state.
4. If a bounded lookup still loses to direct declarations, allow a narrow residency-dedup switch so direct declarations can be measured while retaining state dedup. Do not invent savings from skip counters.
5. Regression checks: unchanged/changed resources, usage/stage escalation, collisions/saturation, A->B->A state, encoder restart, two independent submissions, and framebuffer equivalence against direct declarations. Preserve native 2x alternating-texel tests and authentic command replay.

P2 — REPAIR CPU TIMING OWNERSHIP
Files: src/native_metal_guest.mm, src/native_metal_timing.h, timing summary and Python tests.
1. Close current-frame evidence/operation scopes before WriteTiming resets frame_timing. Ensure scope destruction cannot charge the previous Present/evidence work into the next frame. Inspect all early-return/failure paths.
2. Measure actual JSON construction, dump, append and optional flush. Define the frame owning serialization cost; avoid assigning previous-frame cost as current-frame work without labeling it. Keep original interval semantics comparable or emit a separate explicitly defined wall cadence; version changed semantics.
3. Emit a signed accounting balance / over-accounted duration. Retain a nonnegative convenience residual only alongside the signed diagnostic. Zero from clamping must never imply perfect accounting.
4. Gaps remain elapsed time, including guest work, scheduling and pacing—not automatically active CPU. CPU invalidation callbacks stay atomic-only, drained by executor owner.
5. Tests use injected timestamps or a pure helper: first frame, Present boundary, reset, command gaps, serialization, failure and concurrent notification drains. Prove each interval is charged exactly once and signed imbalance remains observable.

P3 — CORRECT GPU METRIC MEANING, PREPARE REAL ATTRIBUTION
Files: timing/submission/census and summary consumers/tests.
1. Expose executor_command_buffer_envelope_ms with explicit semantics; keep/version legacy gpu_execution_ms for compatibility. Do not silently reinterpret historical files.
2. Use original submission/frame IDs for asynchronous results; record the frame in which results were observed separately. Do not equate the ring-reclaim CPU frame to the submitted guest frame.
3. From recorded start/end timestamps, report completion spacing, overlap and envelope union over a window. Unit-test overlapping buffers (e.g. [0,25], [10,35], [20,45]): summed spans 75, union45, completion spacing10 ms. Union is not hardware busy time. Presentation IDs are separate from guest frame IDs; do not join them by equal integer ID.
4. Do not infer per-pass GPU cost from encoder counts/labels. Prepare the existing Metal System Trace/export workflow for later draw / color resolve / depth resolve / presentation attribution. No new profiler framework or speculative MSAA changes. Do not launch an extra traced run in this task.

OFFLINE GATE — BEFORE GAME LAUNCH
- Build app and affected targets through CMake out/build/mac-arm64-release. Follow existing complete target definitions; no manual C++ compilation.
- Run affected timing, state, census, draw, authentic draw replay, resolve sampling and write-watch suites, plus the established native gate. Real invocations/fixture paths are in out/native-1440p-offline-tests/gate-results.json and current CPU results. Use fresh output directories; zero CTest-discovered tests is not success.
- Run relevant Python timing/runner suites and git diff --check. Preserve 1x and true-2x correctness. Do not fabricate shader microcode.

SINGLE VERIFICATION RUN — AFTER OFFLINE GATE PASSES
User authorizes one hidden saved-trace run for this priority:
  tools/run-game plan metal-edram-180-verification
  tools/run-game run metal-edram-180-verification
Keep 1x / 180 Hz, the existing saved input trace and all other renderer settings. Compare against latest same-series saved candidate:
  out/runs/20261116T123821Z-metal-edram-180-verification-fc7144
Also retain the original 91a0df comparison for context. Record exact source/build/config delta. No second 1440p run or trace run here.

Evaluate transition-aligned workload windows AND final matching 100 frames, with draws/primitives, interval/FPS, draw parent, resource_residency_bind, shader parent, texture hash, waits, signed accounting balance and residency probe/saturation counts. Keep positive presentation / valid_capture and phase captures. Do not sum inclusive children into parents. Require zero recurring decode/upload/fallback sync. Fine visual judgment stays with the user.

Report measured gains honestly: >=1 ms meets the existing acceptance threshold; >=0.5 ms flag for review; smaller or inconsistent gains remain unproven. If residency change regresses, revert ONLY that experiment, preserve timing correctness fixes and report it. Do not launch more runs to chase noise.

DELIVERABLE
Save ONE actual UTF-8 file: carbon-metal-residency-timing-results.txt in repo root. Include exact changes/diffs, commands + exit codes, offline evidence, saved-run comparison, metric definitions, remaining uncertainty and next GPU attribution action. Attach that TXT or provide its local path; no zip and no fenced-chat-only substitute. Preserve original run artifacts.
