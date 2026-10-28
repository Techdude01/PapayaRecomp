# Suggested additions to the GPU passes spec

Optional companion to
[GPU_PASSES_SPEC.md](../out/fps-next-20261027/GPU_PASSES_SPEC.md).
See [scope](README.md) and [findings](STATE.md). These steps are for later;
they do not interrupt Gemini's current C5 comparison or authorize new runs.

## Step 3b follow-up: harden Option A

1. Verify actual production coverage. Trace `RequestRange`/`RequestRanges` →
   `OnRangeRequested` → `AddSubmissionReadRange`, and inventory all shared-memory
   consumers: shader fetches, indices, transfer/resolve paths, compute,
   memexport, and GPU writes. Establish which bypass this hook. Requested ranges
   can conservatively exceed reads; missing an earlier access is the concern.
2. Add one focused regression through the production decision and command
   recording seam. Force upload A → read A → upload B to the same range within
   one submission. Verify the later upload stays in the main stream, a required
   pass break/order is retained, the real fallback counter increments, and the
   first consumer sees A while the later consumer sees B. Keep existing
   overlap checks, but do not count the simulator as runtime-path coverage.
3. Examine hazards beyond prior reads: earlier GPU writes, earlier in-place
   fallback copies, repeated uploads to the same page, and mixed safe/conflicting
   ranges. Moving a later upload ahead of an earlier write can change the final
   data even when no intervening read was recorded. Test a reachable case or
   document why the production contract excludes it; conservatively fall back
   where safety is unknown.
4. Audit synchronization before, within, and after the prologue, including
   previous submissions, overlapping copies, shader writes, supported shader
   stages, and the shared-memory usage state. Current prologue barriers list
   read accesses and transfer writes; check the missing shader-write access
   against reachable writers. This is an audit question, not a demonstrated
   corruption report. Two surrounding barriers alone do not establish ordering
   among every overlapping operation inside the prologue.
5. Check submission reset, page-granularity overlap/overflow, partial allocation
   failure, noncoherent upload flush, staging lifetime until GPU retirement,
   and synchronization across submission boundaries. Count failed/partial
   upload requests separately from successfully recorded hoists if needed.
6. Use provenance captures spread across 10200, 10500, 10800, and 11001, with
   matching instrumentation and scene. Retain existing captures if their
   identity/configuration can be established. Do not repeat face capture loops
   for an automated visual verdict; the user alone accepts face/body/eye fixes.
7. Complete a matched native 1440p comparison when a reproducible workload is
   available. The 147-versus-435-draw pair is diagnostic only. Resolve replay
   divergence without changing guest timing or gameplay to force a match.

Acceptance evidence: production fallback invariant, actual runtime behavior,
matched captures, valid timing samples, effective config, matching workload,
and cleanup. Zero observed fallbacks alone establishes none of the unexercised
fallback invariants. The source currently defaults hoisting ON; record that
as implementation state, with requested 1440p acceptance still open. This
review makes no default change.

## Step 3c: C5 on top of Option A

- A: async ON, hoist ON, C5 OFF. B: async ON, hoist ON, C5 ON.
- Hold every other setting, binary, cache policy, and instrumentation constant.
  Verify both hoist successes and effective config; do not infer ON from speed.
- Use the current authorized A/B as an initial comparison. If the gain is small
  or noisy, recommend interleaved repeats later; do not silently extend an A/B
  into ABBA after the user limits it.
- Report GPU and CPU wall p50/p95/p99, budget exceedance, main/transfer passes,
  render area, breaks, fallback counts, swap intervals, and workload identity.
- A refresh-capped swap mean may barely move despite useful GPU headroom.
  Credit a repeatable reduction in relevant GPU execution time without requiring
  an impossible doubling of already near-60 FPS throughput.
- At 1440p, compare only within matched native-scale arms. Do not reuse the
  pre-hoist 548M → 196M area values as the new post-hoist result.

Keep C5 experimental if benefit is unresolved. Smaller render area alone is
not acceptance evidence for either speed or correctness.

## Step 5 next: presenter repaint

Promote the existing presenter investigation ahead of C/D, after C5 results.
Re-measure paints per second and per guest publish on today's build; the old
“four paints per frame” observation came from a slower guest workload.

Instrument rejection reasons in `ShouldSkipUnchangedGuestOutputPaint`, then
trace publish, successful present, and serial updates. Distinguish UI work
actually changing from merely having a drawer registered. Preserve required
redraws for new output, resize/swapchain recreation, expose recovery, and UI
updates. Do not treat a hidden capture as proof of visible host behavior.

Add a focused test for the diagnosed contract and measure actual presenter
submissions/paints, skips by reason, new guest publications, CPU cost, and GPU
cost. Report guest swap rate separately. Submission-boundary timestamps may
not isolate presenter work; identify their boundaries before interpreting a
flat `gpu_frame_ms` as no presenter benefit.

Use hidden bounded runs for automated measurement. If visible recovery checks
are still needed, document that gap for a later user-authorized check.

## Later: C, D, transfers, and B

Choose the next item from remaining measured costs, especially at 1440p:

- **C: attachment scope reuse.** Target avoidable framebuffer/attachment-growth
  breaks. Genuine render-to-texture transitions still need their dependencies.
  An active render area's dimensions cannot simply be retroactively enlarged;
  inspect the existing C5 implementation and API constraints before designing
  predeclared bounds or a different scope plan.
- **D: attachment liveness.** Prove a full overwrite before removing a load, or
  no later consumer before removing a store. Include masks, scissor, depth,
  stencil, blending, resolves, aliasing, and later submissions. A draw touching
  an attachment is not proof it overwrites every live sample.
- **R2: transfer passes.** Profile remaining transfer cost. Image views are a
  candidate only after checking format/alias compatibility and guest semantics;
  never substitute a view for an actual data conversion without proof.
- **B: last, if useful.** Recount remaining candidate barriers after hoisting.
  A read-to-read label is not sufficient to remove a dependency carrying earlier
  write visibility or a layout/ownership requirement. Keep #9/#10 and all real
  write dependencies. Implement only with demonstrated benefit and correctness.

Do not carry the original requirement of another 50% pass reduction into every
small follow-up. Judge each candidate by its invariant, remaining measured
cost, repeatable benefit, and risks.
