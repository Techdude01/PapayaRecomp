# Cosmic Destruction direct D3D9 oracle

Phase 0 runs the normal XDK and NativeXRenderer path. It leaves the Metal queue, retirement, and presentation behavior intact. The setting defaults off. The launch hook is only installed for Cosmic Destruction with standalone Metal.

The local NativeXRenderer checkout needs the producer observer in `tools/nativex-d3d9-oracle.patch`. It is already applied in this workspace. The patch is relative to that checkout, on top of the compact recorder and NXPC capture changes.

## Reproduce the check

```sh
clang++ -std=c++23 -Wall -Wextra -Werror tools/d3d9-prediction-test.cpp -o out/d3d9-prediction-test
out/d3d9-prediction-test
cmake --build out/build/mac-arm64-release --target cosmic_destruct -j 6
tools/run-game run metal-native-1440p-standalone --trace out/run-inputs/amazon-ampfibian/input.trace --no-window-capture --cvar cosmic.d3d9_oracle=true
tools/verify-d3d9-oracle out/runs/<run-directory>
```

The final command is the parity gate. The game continues after mismatches to collect evidence. A successful game exit alone says nothing about parity. The verifier checks the recorded route, frame IDs, draw counts and coverage, and fails on any mismatch. The diagnostic workload perturbs timing. Keep these runs out of FPS comparisons.

## What is compared

- The reference register file applies the actual captured draw and present deltas in publication order, before Metal changes live registers.
- Predictions use the original draw arguments, pre-call masks, setter inputs, shader literal tables, device shadows and bound resources. They never use parsed PM4 register values. Indexed calls check the offset, DMA base, DMA size and initiator. Inline calls check the staging descriptor, copy length, address and vertex contents.
- Each draw checks 148 scalar and clip-plane words, 2,048 float words, 192 fetch words, and 40 Boolean and loop words. Texture descriptor merging is checked immediately after the setter, before later sampler updates. The binding checks include observed shader, declaration, index, vertex and texture pointers, plus the five surface slots.
- The XDK still produces parts of the input state, particularly the post-flush device shadow, shader configuration and inline allocation. A pass does not establish that the guest can skip those updates. Shader bindings are checked by pointer, not by a second shader translator. Resource lifetime, fence writeback, interrupt ordering and image parity remain separate checks before a bypass.

## Evidence

Each line of `diagnostics/d3d9-oracle.jsonl` is either a mismatch sample or a per-present aggregate. Category pairs hold comparison and error counts. Detailed examples are limited to twelve per category. Totals include every comparison. The producer may reach more presents than the final executor timing checkpoint. The verifier aligns the complete timing prefix and includes all remaining producer-side mismatches in the verdict.

The executor counts draws before each present. At shutdown the summary may include part of the next frame. The verifier bounds that difference by the next recorded producer frame and requires exact draw counts for every completed frame.

## Phase 1: Direct D3D9 Bypass (Experimental)

`--cosmic.direct_d3d9=true` (default `false`) enables the opt-in **experimental** direct D3D9 intercept path for Cosmic Destruction standalone Native Metal (mutually exclusive with `cosmic.d3d9_oracle`; *Vilgax Attacks* is untouched). It requires `tools/nativex-direct-d3d9.patch` applied to the local `NativeXRenderer` checkout.

When enabled, direct hooks bypass XDK PM4 ring emission and `NativeXRenderer::StateTracker::ScanPackets` for hot setters (`SetTexture`, `SetStreamSource`, `SetIndices`, `SetVertexShaderConstantF`, `SetPixelShaderConstantF`) and draw calls (`DrawIndexedVertices`, `DrawVertices`, `DrawVerticesUP`, backed by a `ShaderFlushCache` for `0x1E0000` shader flushes).

Verification on `amazon-ampfibian` (run `d8bdf4`, B-only standalone 1440p):
- `99.67%` direct draw hit rate (`7,309,137` direct hits, `278` cold shader-learn fallbacks, `23,734` clip fallbacks, `0` `other`, `0` learn skips) and `100%` setter hit rate (`tex=79.5M`, `stream=27.8M`, `ib=9.9M`, `const_gen=7.1M`).
- Heavy AmpFibian (`draws_deferred >= 1650`, `n=1476`): `outside_executor_ms` dropped `2.575 -> 1.636 ms` (`-36.5%`), median `interval_ms` improved `6.744 -> 6.373 ms` (`calls.draw == total_draws` exact parity), while mean interval remained `6.882 ms` due to `present` / GPU overlap.
- Offline unit tests (`tools/d3d9-direct-test.cpp`, `tools/d3d9-prediction-test.cpp`) pass with `-Wall -Wextra -Werror`.

This option remains **experimental** pending cooldown-matched A/B FPS sign-off and visual acceptance review before promotion to default.

## Phase 2: Direct Dirty-State & Static Geometry Cache (Experimental)

`--native_metal.direct_state_cache=true` (default `false`) enables the opt-in **experimental** Phase 2 Metal executor fast path, designed to pair with `--cosmic.direct_d3d9=true` (`amazon-ampfibian` runs below were captured prior to gating behind this flag).

When enabled, it adds:
- `ApplyRecordTracked` dirty-register generation and float-constant block tracking (`reg_dirty`), fast-skipping unchanged PSO, DSS, viewport/scissor, raster, boolean/loop, fetch, sampler, and base/VS/PS `MSLSystemConstants` state.
- Synthetic inline-copy tracking (`is_synthetic_inline`) for `DrawVerticesUP` so synthetic inline payloads do not trigger guest texture cache invalidation, plus selective scalar shadow flushing in `RecordDirectDraw`.
- Write-watch-backed persistent Metal slabs for static vertex streams (64 MiB) and static DMA index buffers (16 MiB) with `VertexWriteWatch::IsDynamic()` filtering so per-frame dynamic buffers stay on the ring without `mprotect` churn.

Verification on `amazon-ampfibian` (run `2ad753`, B-only standalone 1440p vs `f800e2` / `5f0fd7`):
- Heavy AmpFibian (`draws_deferred >= 1650`, `n=1527`): `draw` inclusive CPU dropped `4.023 -> 3.131 ms` (`-0.892 ms`, `-22.2%`), `vertex_copy` `0.692 -> 0.181 ms` (`-73.8%`), `index_decode_conversion` `0.226 -> 0.093 ms` (`index_decoded_bytes` `-88.4%`), and `interval_ms` reached `6.646 ms / 150.47 FPS` (median `6.252 ms / 159.94 FPS`).
- Exact `[100:1000]` draw parity (`calls.draw == total_draws == 5424`) and `0` errors.

This option remains **experimental** pending cooldown-matched A/B validation and visual acceptance review.

## Presentation and direct producer follow-up

Async gameplay presentation uses one ordered snapshot queue. Mailbox or `gpu.vsync=false` replaces the newest queued gameplay frame. Vsync does so only at capacity. A worker-owned frame and duration-paced movie jobs cannot be replaced. Only explicit immediate mode disables display synchronization.

The direct producer compares merged texture words and stream descriptors before setting fetch dirty bits. It still stamps old resource fences, even for unchanged bindings. The thread-local shader cache compares the full key, including object tags and strides, on its most recent hit. A tracker epoch change clears the table. At capacity, unlearned keys take the guest fallback. Producer telemetry publishes at guest Present, so another thread reading totals can miss the current partial frame.

The five-second heavy sample in `6e3842` attributed 1,133 of 1,475 Main XThread samples to recompiled PPC leaves and 138 to the RecordDirectDraw subtree. Sampling disturbed frame times. The table uses separate runs without sampling, on the Amazon + AmpFibian 1440p standalone route.

| Run | Heavy frames | Guest FPS | Displayed FPS | Present ms | Fence park ms | Unblocked interval ms |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Historical Phase 2b `2ad753` | 1,527 | 150.47 | 150.36 | 0.789 | 0.429 | 6.196 |
| Presenter only `5a8248` | 1,417 | 139.91 | 137.13 | 0.057 | 0.001 | 7.111 |
| Combined, default sync `5ffd17` | 1,673 | 165.14 | 158.71 | 0.041 | 0.010 | 6.056 |
| Combined, `gpu.vsync=false` `6bfabd` | 1,673 | 165.15 | 158.22 | 0.043 | 0.014 | 6.043 |

Heavy means `draws_deferred >= 1650`. Unblocked also requires present under 0.2 ms and zero fence park. Displayed FPS uses the positive presentation count delta over the corresponding guest intervals. Both combined runs had zero frame errors, zero other draw fallbacks, over 99.66% direct hits, and per-frame equality of `calls.draw` and `counters.total_draws` in [100, 1000). These historical comparisons cannot isolate the producer speedup. The 5.75 ms target remains open.

### Papaya and the separate Metal presentation queue

Papaya enables direct D3D9, direct state caching, direct shader uploads and
the separate presentation queue for Cosmic Destruction. Standalone CLI
launches retain the opt-in defaults. Papaya stores game and shader precache
logs under `~/Library/Logs/Papaya` so they stay outside the signed bundle.
The full NativeXRenderer patch includes register capture and its producer
header. Apply it once against NativeXRenderer revision `4f1c286`.

`--native_metal.separate_present_queue=true` moves asynchronous quad work to
a second Metal queue. The guest queue still snapshots the front buffer. One
Metal event signals snapshot readiness and a second releases the slot after
the quad finishes reading it. Only submitted reads require a return signal.
Both queue configurations support
`--nxr.present_mode=vsync` and `--nxr.present_mode=mailbox` with display sync
enabled. Hold `gpu.vsync=true` when comparing these policies.

Check `METAL_PRESENT` for `separate_queue_submits`, `queued_replacements`,
`pacing_skips`, and `zero_time_callbacks`. Compare positive presentation
timestamps and guest wall time over the same heavy segment. A short
`nextDrawable` wait alone does not establish improved display cadence.

The old Amazon/AmpFibian profile predates dual-stage uploads. CMake skips
profile use with a warning when the watched backend or shader sources are
newer than the profile. This timestamp check cannot verify training flags.
For a dual-stage profile, train current sources with
`native_metal.direct_shader_upload=true`, confirm nonzero dual-stage uploads
in gameplay and merge into a fresh profile path. Use the same queue policy
during training and measurement. Regenerate build files from CMake instead
of reusing old standalone Ninja files.
