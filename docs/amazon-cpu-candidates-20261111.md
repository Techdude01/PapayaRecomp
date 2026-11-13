# Amazon CPU candidates — 2026-11-11

Recommendation: first test the existing ARM64 queue-wait switch, then remove
debug-only register metadata work from the ordinary write path. The next new
renderer candidate is a compact texture-only specialization path. Broader
resource caching and command batching need more targeted evidence first.

This is analysis of the saved captures and current source. No renderer/runtime
code changed, no benchmark launched, and no gain is claimed in this step.
`native_x_renderer_early_z_with_alpha` remains disabled.

## Evidence quality changes the ranking

Companion: [profiling report](amazon-profiler-20261111.md). The focused Metal
trace established approximately 35.33% application GPU-active duty and 4.604 ms
mean active union per interior Metal frame group. That leaves CPU production,
encoding and synchronization as real investigations; it does not turn the
remaining interval into a measured CPU budget.

The corrected CPU sample is
`out/runs/20261111T222641Z-amazon-attribution-720p-02371a/cpu-sample.txt`.
It has 902 observations per relevant thread. A tree-aware aggregation preserves
parent/child structure and assigns each observation once per category, avoiding
nested inclusive double counting. Every processed thread's leaf counts sum to
902, with no child-count violations. Categories can overlap and are not summed.

| Thread / stack category | Observations | Meaning |
| --- | ---: | --- |
| GPU Commands: NativeX consumption-gate wait | 607/902 | Waiting for renderer consumption; not 607 samples of removable guest work |
| GPU Commands: OS yield, including that gate | 650/902 | Scheduler-yield path, not GPU shader time |
| GPU Commands: register decoding/write paths | 182/902 | Actual host command-processing candidate |
| NativeXRenderer: OS yield | 193/902 | Empty-queue spin/handoff behavior |
| NativeXRenderer: condition wait | 58/902 | Idle/backpressure observation |
| NativeXRenderer: instrumentation on stack | 281/902 | Diagnostic overhead; exclude as a gameplay optimization target |
| NativeXRenderer: shader specialization | 24/902 | Concrete lookup path, but no millisecond saving inferred |
| NativeXRenderer: driver draw encoding | 75/902 | Includes real draw work; not all redundant |
| NativeXSubmit: worker condition wait | 902/902 | No evidence for another submit worker |

These are sampled stack observations, including blocked threads, **not CPU
utilization percentages or frame-time shares**. The earlier uninstrumented but
CLI-qualified sample and corrected Game Performance CPU samples independently
contain specialization, encoding, register writes and scheduler yields. Their
settings/collection differences preclude a timing comparison.

Aggregation script: `out/amazon-cpu-candidates-20261111.py`; output:
corrected CPU run `cpu-candidate-stack-analysis.json`.

### The largest mutex hotspot is the profiler itself

In `external/nativex/NativeXRenderer/src/attribution.cpp`, `Scope::Begin` checks
whether a thread's totals need flushing **before** returning for an inactive
scope. `FlushCpu` locks `output_mutex`, flushes the stream and resets `totals`
to frame zero. Outside the selected frame window, Begin returns without setting
the totals to the current frame. Repeated inactive scopes can therefore keep
locking/flushing. `SetFrame` also flushes without preserving an inactive-frame
marker. `ThreadId` is called for each emitted stage row.

The sample's profiler locks and file flushing are not evidence that production
draw/resource locks dominate. Fix this measurement path before another full
scope capture: flush only nonempty accumulated totals on a real frame change,
preserve the thread's frame marker outside the active window, and retain final
active-frame flushing. Cache the thread ID rather than querying it per row.
Validate no output for inactive scopes, exactly one record set for active-frame
transitions, complete final records, and concurrent producer/consumer progress.
This improves diagnostics; ordinary profiles already disable attribution, so
it must not be sold as a gameplay performance gain. Existing scope CPU numbers
also exceed wall numbers in places and cannot support absolute budgets.

## 1. Existing ARM64 queue-wait policy — first experiment

**Tested and rejected:** [one matched A/B](amazon-spin-wait-ab-20261111.md)
measured 12.5286 → 13.1802 ms mean, a 0.6516 ms regression. Keep the default
false and move to candidate 2; do not repeat this experiment without new evidence.

Source: `external/nativex/NativeXRenderer/src/commands.cpp:16–33,121–143,158–175`.
The `native_x_renderer_arm64_spin_hint` flag defaults false. Its false path uses
`std::this_thread::yield()` within up to 4096 producer/gate spins and 1024
consumer spins. True uses the ARM64 `yield` instruction. The recorded profiles
did not request true. Exact enabled state should be logged/confirmed in a trial.

**Prediction:** if OS scheduler handoffs delay short producer/consumer bursts,
the hardware-hint policy reduces those handoffs and improves clean frame
intervals while all guest gates still complete. If the producer genuinely has
no work, or earlier condition-variable sleeping is worse, throughput will not
improve; reject it rather than increasing spin counts until it looks faster.

This is the smallest test because the switch already exists. Keep both spin
limits, all memory ordering, the wake-at target, signal gates and the existing
condition-variable predicate loop. Do not remove waits. Verify startup/shutdown,
empty queue, full queue, gate notification and unchanged draw completion. It may
change scheduling and power behavior; a stack count is not a gain estimate.

## 2. Gate register metadata behind enabled debug logging — first new code

**Implemented behind a default-off flag; rejected against saved A:**
[candidate-only result](amazon-register-debug-20261111.md) measured
12.5286 → 12.8206 ms mean. No new A was run, per the user's saved-control policy.
Proceed to candidate 3 rather than repeating this trial without new evidence.

Source: `external/rexglue-sdk/src/graphics/command_processor.cpp:358–375` and
`register_file.cpp:23–37`. Every in-range write stores its volatile value, then
calls `GetRegisterInfo(index)` solely to decide whether to emit an unknown-register
debug message. `GetRegisterInfo` is a switch generated from the register table.
It is **not** a linear scan, but the lookup still executes when debug output is
disabled. Its leaf frame has 65 observations in the corrected GPU Commands sample.
The logging macro's `should_log` check occurs inside the subsequent macro and
therefore cannot guard the preceding metadata call
(`include/rex/logging/macros.h:18–23`).

Move that metadata validity check into an enabled-debug diagnostic path using
the GPU category's existing logger-level check. Preserve unknown-register
messages when debug logging is enabled. Do not cache a mutable logging level
without its existing invalidation/change mechanism.

**Prediction:** with debug off, metadata lookup disappears from ordinary
register-write stacks, while register values and all side effects remain exact.
Test known/unknown/extended writes, debug-on diagnostics, scratch writeback,
COHER dirty handling and gamma writes. Keep volatile writes, endian conversion,
signal ordering and Vulkan texture/constant invalidation untouched. This is
runtime plumbing, not a PPC rewrite. Its likely scope is limited; no ≥1 ms
promise follows from 65 observations.

## 3. Compact texture-only specialization — targeted renderer change

The corrected run reports only specialization mask 1. That mask uses exactly
25 system words: resolution flags, signs and swizzles
(`spirv_patch.h:35–49`, `spirv_patch.cpp:525–544`). Nevertheless,
`draw.cpp:1152–1160` constructs a zeroed 348-word key and unconditionally copies
192 fetch words. `shaders.cpp:288–307` then copies/normalizes the large key and
searches the general variant map. A ready specialization can also require a
second pipeline lookup (`draw.cpp:1195–1207`).

Give mask 1 a compact 25-word entry path keyed by shader identity and exact
used texture words. Avoid constructing/copying fetch and float portions that
this mask cannot consume. Retain the generic path for other masks, unsupported
shaders, shader/pipeline creation failure and compiling-variant fallback. Keep
the variant cap and ownership/lifetime rules. Do not disable specialization by
default merely to lower the CPU timer: it trades CPU lookup work for GPU work.

This differs from the previously unsuccessful sparse-cache switch, which still
accepts an already-constructed 348-word input. Test exact equivalence against
the old path using captured shader variants and mutations of used/unused words;
check different shaders, masks, failures and pipeline readiness independently.

**Prediction:** key construction and normalization work falls with identical
specialized shaders and completed draws. An optional specialization-off trial
could establish the whole-path CPU/GPU tradeoff before implementing the compact
path, but is a separate experiment, not evidence that the compact path wins.

## 4. Texture-view reuse across alternating fetches — conditional

There are 6675 resource-scope calls per frame, covering views and samplers.
`textures.h:139–151` has one kept view per fetch slot/dimension/sign and a
128-entry sampler front cache. Alternating exact fetch contents in the same
slot can evict useful results (`textures.cpp:129–162`). A small bounded
associative view memo could preserve both without a full lookup.

First count actual `FindView` calls and repeated exact keys. The existing
`miss_gen` category combines explicit bumps with scope counts and is not a
clean cache-miss rate. No current capture proves how many misses such a memo
would eliminate. Preserve resolve generation/last-write checks, guest texture
invalidation, dimension/sign, packed-depth creation, guest-read notifications
and resource lifetime. Never make a cache hit suppress required uploads.

Do not simply repeat the old compact-sampler experiment. `ApplyInvalidations`
already has an atomic no-pending fast return (`targets.cpp:362–367`), so the
resource path does not acquire its invalidation mutex on every empty check.

## 5. Bounded command-publication batching — later architecture experiment

NativeX publishes and acknowledges one snapshot command at a time
(`commands.cpp:89–102,183–190`; `renderer.cpp:2458–2469`). This is a real
difference from Unleashed's bulk queue, but NativeX already packages a draw's
state into a command: it is not sending all state setters as separate queue
messages. The scope counters record about 1542 captured commands/frame for
1512 draws, not tens of thousands of independent state messages.

Only investigate publication/acknowledgement batching if remaining atomic and
wakeup costs are significant after the simpler wait-policy test. Keep a strict
maximum batch and flush before guest signal waits, present, frame end, queries
and memory/resource reuse. Preserve command order and make shutdown drain its
tail. Never wait for an unpublished batch. No current sample establishes a
1 ms opportunity in the atomics themselves.

## What is deprioritized

- Another render/submission thread: workers already exist; submit is mostly idle.
- `PipelineCache::FindSet` hashing as the presumed main culprit: the current-set
  equality fast path already precedes hashing (`pipelines.cpp:255–259`), and
  it appears only once in the corrected sample. Binding preparation is broader
  than this lookup.
- An extra same-PSO cache at the NativeX call site: Diligent already early-outs
  for the same PSO (`DeviceContextBase.hpp:800–824`, Vulkan context `278–282`).
- Blind constant-buffer compare-before-copy: bool/loop constants already compare,
  and the source records frequent fetch changes. A new compare could cost more
  than the upload (`draw.cpp:1300–1313`).
- Removing the guest polling loop or signal gates: sampled waiting is not
  permission to change guest behavior. The guest ARM64 ISB polling hook and the
  NativeX host queue's OS-yield policy are separate mechanisms.

## Decision gate

Keep diagnostics off for candidate timing. Use the same Amazon replay, pinned
driver, actual internal/output dimensions, build identity, 120 Hz setup and
normal cooldown. Test one selected change at a time. Report mean/median/p95/p99,
workload completeness and human visual evidence. Accept ≥1 ms; flag ≥0.5 ms
for review. If a candidate misses the useful threshold, do not repeat it merely
because its function still appears in a stack.
