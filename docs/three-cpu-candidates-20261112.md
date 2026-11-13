# Three CPU candidates at a 180 FPS cap

At the end of individual screening all three candidates were **default-off**.
The user subsequently accepted AA reuse plus vertex batching together; see
[the combined result and acceptance](aa-vertex-combo-20261112.md).
None of the individual candidates met the required 1 ms mean
gain or the 0.5 ms review threshold. Descriptor filtering avoided no binds,
despite a similar apparent timing improvement; the small differences in this
series should therefore not be interpreted as established optimization gains.

## Results

One refreshed clean control was necessary because the previous 180 FPS run
included CPU sampling, and earlier saved controls used 120 FPS. That control
was reused for each candidate. No further A runs, candidate timing repeats,
stacking of changes or follow-up profiler captures were performed.

| Run | Mean | Median | p95 | p99 | Mean reduction from control |
| --- | ---: | ---: | ---: | ---: | ---: |
| Control, all three off | 9.6252 ms | 8.5359 ms | 16.4589 ms | 17.0018 ms | — |
| 1. AA scratch reuse | 9.3150 ms | 8.4660 ms | 16.1707 ms | 16.8872 ms | 0.3102 ms |
| 2. Vertex request batching | 9.2451 ms | 8.4540 ms | 16.1801 ms | 16.9920 ms | 0.3801 ms |
| 3. Exact descriptor-bind filtering | 9.2496 ms | 8.4442 ms | 16.1461 ms | 16.8091 ms | 0.3756 ms |

These are single candidate-only comparisons against one saved control, not
repeated trials or confidence intervals. Do not add the observed reductions
together or infer that enabling all three would produce a combined gain.

Each successful run has 1800 contiguous captured frames, 285–287 draws/frame
(candidate 2's minimum is recorded in its own summary), no failed/compiling
draws and no drawn-count mismatches. The strict runner comparator reports
REJECT with zero comparison issues for each pair: build identity, packaged
config, game, driver, replay and workload settings match; exactly one registered
candidate switch changes. Normal managed cooldowns were enforced.

User-requested guest cap: 180 FPS. Runtime swap logs reach 180.2–180.3/s in
lighter sections, demonstrating the higher cap. The hardware display remained
120 Hz, with immediate Vulkan presentation; display refresh and guest cap are
separate measurements. Actual rendering is 2560x1440 internal from a 1280x720
guest, with 2560x1378 actual client output. FXAA, KosmicKrisp, async submission,
compact texture specialization, system-constant caching, 1536 MB reserve,
continue-bound-clears and redundant-resolve elision stayed fixed. Tree early-Z,
viewport/scissor filtering, full attribution, heap diagnostics, CPU sampling
and Instruments tracing were off.

## Candidate mechanisms

### 1. AA scratch reuse

`native_x_renderer_aa_scratch_cache=false` by default. The enabled path uses
an eight-entry bounded LRU for the AA-owned 2D default-usage shader-resource
input textures. Width, height and format form the key; the remaining resource
descriptor fields are fixed at the creation site. Every input copy, resource
transition and AA pass is retained. Allocation failure does not evict a valid
entry; ownership survives eviction through normal Diligent references. Cache
state clears on AA initialization.

The mechanism worked: the last aggregate records 49661 requests, just two
creations, 49659 hits, zero evictions and zero failures. FXAA still runs six
times/frame. The observed end-to-end reduction is below the acceptance rule.

### 2. Within-draw vertex request batching

`native_x_renderer_batch_vertex_requests=false` by default. The SDK already
sorts and coalesces multi-range requests, and NativeX already has an upload-ahead
window. This candidate only gathers one draw's used vertex fetch ranges into
a fixed stack array and delegates them to the existing SDK `RequestRanges`.
It introduces no page-validity memo or skip across guest-write/signal boundaries.
Single-range calls retain the SDK fast path. Invalid inputs and failed batch
requests fall back to the original individual requests; inline data restoration
and converted-index handling keep their original position after vertex requests.

At frame 9000 the candidate reports 340 ranges through 287 request calls,
versus the control-style 340 calls. No fallback failures were recorded.
This modest reduction did not meet either timing threshold.

### 3. Exact descriptor-bind filtering

`native_x_renderer_filter_descriptor_bindings=false` by default. NativeX
already filters unchanged resource commits, and Diligent checks dynamic offsets.
This candidate tests the remaining recording boundary: an exact repeated
`vkCmdBindDescriptorSets` call, including bind point, layout, first set, set
handles and every dynamic offset. The bounded memo bypasses oversized calls
and invalidates on command-buffer reset, external recording and pipeline changes.
It does not skip resource transitions, descriptor updates or draws.

The last aggregate records 1692723 bind requests and **zero skipped binds**.
There was no redundant work for this filter to remove in the measured path.
Its small apparent timing reduction is not evidence for this optimization and
also cautions against treating the similar reductions of candidates 1/2 as
proven benefits from a single saved-control comparison.

## Commands and artifacts

```
cmake --build out/build/mac-arm64-release --target cosmic_destruct native_aa_scratch_test native_vertex_request_test native_dynamic_state_test -j 6
out/build/mac-arm64-release/native_aa_scratch_test
out/build/mac-arm64-release/native_vertex_request_test
out/build/mac-arm64-release/native_dynamic_state_test
python3 -m unittest discover -s tools/tests -p 'test_*.py'
tools/run-game run amazon-next-control-180
tools/run-game run amazon-next-aa-scratch-180
tools/run-game run amazon-next-vertex-batch-180
tools/run-game run amazon-next-descriptor-bind-180
```

All three focused tests and all 37 Python tests passed. The tests cover actual
cache policy ownership/eviction/failure behavior, vertex request coverage and
failure fallback, and the actual Vulkan recording boundary with stubbed driver
entry points, including changed offsets, resets, external invalidation,
pipeline changes, oversized descriptor binds and disabled behavior. Runner
tests verify isolation and the explicit higher cap.

Runs under `out/runs/`:

- Control: `20261113T030342Z-amazon-next-control-180-fa521b`.
- Candidate 1: `20261113T030537Z-amazon-next-aa-scratch-180-8cc5b8`.
- Candidate 2: `20261113T030748Z-amazon-next-vertex-batch-180-73cdae`.
- Candidate 3: `20261113T031225Z-amazon-next-descriptor-bind-180-35c586`.

An earlier candidate-3 launch attempt,
`20261113T030924Z-amazon-next-descriptor-bind-180-dc87c3`, terminated with
runner exit 143 during launch preparation. It has no game receipt, interval
data or performance result. Its artifacts and top-level launch log are retained;
the cause of termination is unknown. The unchanged-build retry above completed.

`out/cpu-three-candidates-20261112/evaluate.py` invokes the existing strict
comparator and established gross image helper. Results are retained as each
candidate's `candidate-verdict.json`, with PNG captures in each run. All images
passed only the gross black/pink checks. Fine visual acceptance remains with
the user; no fine-fidelity verdict is claimed here.

Imported-source changes are preserved in
`patches/nativex-three-cpu-candidates-20261112.patch` (SHA-256
`42524d447986f93193f0657ecf224a12d6bcb1ebf65a537d3ac9f121e55e8826`).
It was generated against the exact pre-task working sources saved under
`out/cpu-three-candidates-20261112/before/`, rather than folding in earlier
unrelated edits. `git apply --reverse --check` passed. Current source hashes
and the build log are retained beside those snapshots. Dependency pins and
existing upstream license notices are unchanged.

The normal app's three new switches stay false, the reserve stays 1536 MB,
and the tree flag stays false. The named candidate profiles intentionally
retain their explicit experimental switches for reproducibility.
