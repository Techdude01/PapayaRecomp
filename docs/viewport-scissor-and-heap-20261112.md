# Viewport/scissor filtering and dynamic heap measurements

Decision: leave `native_x_renderer_filter_viewport_scissor=false` and keep
4 MB dynamic heap pages. One candidate-only run showed no useful gain against
the saved 1536 MB control. This is a historical comparison with build differences,
not an isolated same-build A/B performance verdict.

## Runtime evidence

Saved control: `out/runs/20261113T023210Z-amazon-1440p-reserve512-bbe0e8`.
Despite its historical name, its manifest confirms a 1536 MB reserve.
Candidate: `out/runs/20261113T024126Z-amazon-viewport-scissor-d55c6b`.
Command: `tools/run-game run amazon-viewport-scissor`.

Both use the same Amazon replay hash, game hash, pinned KosmicKrisp driver,
FXAA, native scale 2, 2560x1378 actual client output, requested 120 Hz,
60 settling frames and 600 captured frames. The candidate's display inventory
independently confirms 120 Hz. The captured draw means were 286.668 and 286.593;
both have zero failed draws, compiling draws or drawn-count mismatches.
The tree early-Z flag stays false. Continue-bound-clears, redundant-resolve
elision and the 1536 MB reserve remain unchanged.

| Frame interval | Saved control | Candidate |
| --- | ---: | ---: |
| Mean | 8.9436 ms | 9.0663 ms |
| Median | 8.5301 ms | 8.5238 ms |
| p95 | 12.6497 ms | 13.8901 ms |
| p99 | 16.1481 ms | 16.8179 ms |

The mean difference is +0.1227 ms; no gain was established. Both captures pass
the existing gross black/pink sanity helper; fine visual acceptance belongs to
the user. Candidate capture: the run's `frame.png`.

The strict runner comparator remains INVALID because build identity differs
and B enables both filtering and lightweight heap counters. A separate audit
is retained at `out/viewport-scissor-20261112/evaluate.py`, with its result in
the candidate's `saved-baseline-comparison.json`. It checks matching settings,
driver, input, game, dimensions and workload. It also remains INVALID because
the SDK runtime changed in addition to the expected host rebuild. NativeX is
statically linked into the host (`CMakeLists.txt`). The Xenos plugin and Vulkan
loader hashes stayed equal.
The runtime difference is retained as an attribution limitation rather than
whitelisted away. No fresh A or repeated candidate run was performed.

## Implementation and validation

The default-off renderer cvar configures Diligent's Vulkan command buffer.
Only an exact single viewport/scissor update at index zero is memoized.
Other updates forward and invalidate the memo. Command-buffer Reset and
InvalidateState clear it; graphics-pipeline changes conservatively invalidate
scissors because some pipelines use static scissors. The disabled path forwards
all commands. This covers clears, resolves and draw paths at the common Vulkan
recording boundary. It does not skip draws or alter guest logic.

`tools/native-dynamic-state-test.cpp` stubs the Vulkan entry points at that
actual boundary and verifies filtering, changed depth/offset, command-buffer
reset, external invalidation, partial updates, pipeline changes and disabled
behavior. Build and test passed:

```
cmake --build out/build/mac-arm64-release --target cosmic_destruct native_dynamic_state_test -j 6
out/build/mac-arm64-release/native_dynamic_state_test
python3 -m unittest discover -s tools/tests -p 'test_*.py'
```

All 36 Python runner tests passed. The candidate profile checks the effective
filter policy in its startup log. The managed run verified the game files,
packaged the build and stopped only its owned hidden process.

## Dynamic heap result

`native_x_renderer_dynamic_heap_diagnostics` defaults false. For this run it
collects master-block acquisition count/time, first-attempt failures requiring
recovery, final failures, peak pool occupancy, and 600-frame page-use totals.
It adds two clock reads per page acquisition and infrequent aggregate logs;
timings are therefore lightly instrumented. Ordinary launches leave it off.

The dynamic manager allocates and maps one persistent 256 MB backing buffer
at creation. Subsequent master blocks are suballocations of that buffer, not
fresh Vulkan device-memory allocations.

At the last aggregate (6600 frame releases):

- 6600 acquisitions, 3.931015 ms cumulative acquisition time.
- Zero slow-path acquisitions and zero final failures.
- Peak global pool occupancy: 12 MiB out of 256 MiB.
- Latest 600-frame window: 600 blocks, maximum one block per frame.
- Latest window: 242957584 used bytes total, approximately 395.4 KiB/frame.
- Acquisition time from releases 6000 to 6600: 0.367487 ms total,
  approximately 0.0006125 ms/frame.

Aggregate windows are context-frame windows, not precisely the benchmark's
6040–6639 renderer-frame interval. Zero waits holds through the recorded 6600
acquisitions, and the stable windows surrounding capture have the same page
demand. The final 39 capture frames are not covered by the last periodic heap
aggregate. These data provide no reason to increase pages to 8 or 16 MB for
this scene; other workloads remain unmeasured.

Filtering does remove calls: the last two state aggregates show 20400 skipped
viewport commands out of 25500 requests (80%), and 2700 skipped scissor
commands out of 12000 requests (22.5%). Removing those calls did not establish
an end-to-end frame-time improvement. Both new switches remain default-off.
