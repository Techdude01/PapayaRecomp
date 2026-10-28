# Transfer profiling attempt — 2026-10-28

V3 replay job `d39e557d9f7f45f8afd6b65c4a47c003` completed through frame 4500. Both cleanup flags are true. Audit frames 4000–4499 are present (500 rows). Existing baseline was reused, with experimental attachment retention and transfer-scope reuse OFF. Guest refresh remains 90 Hz.

Added deferred timestamps around `PerformTransfersAndResolveClears`, without ending rendering scopes. Query resets occur outside rendering before deferred execution; results are collected after submission completion without normal-path blocking. Queries are bounded to 512 pairs/frame. Final instrumentation requires `gpu_profile_transfer_timestamps=true` plus frame audit; it defaults OFF and the staged plugin has been rebuilt with that gate. The recorded experiment preceded this gate and had profiling enabled by audit alone.

Result: all 498 returned profile rows reported zero batch elapsed time. 192 rows reached the pair limit, so those frames also have incomplete batch coverage. The last two audit rows had no returned profile samples. Calls include empty batches; batch count is not transfer-pass count. **These samples cannot rank GPU transfer costs, establish that transfers are free, or justify pruning copies.**

Whole-frame telemetry still reports GPU 13.319 ms, swap interval 13.355 ms, 535.516 draws, 47.332 main scopes and 31 transfer scopes/frame. No performance improvement is claimed. This experiment does not independently establish the hardware origin of the whole-frame timestamps.

Vendored MoltenVK `Commands/MVKCommandBuffer.mm` documents deferred pipeline-stage timestamp sampling. `GPUObjects/MVKQueryPool.mm::finishQueries` also assigns one completion timestamp to multiple queries when no Metal counter buffer exists. Either mechanism is relevant to the observed limitation; which applies to loaded MoltenVK 1.4.1 is unverified. Do not infer that vendored source exactly matches that binary.

Official CMake builds passed and the replay exercised the deferred command path. No rendering optimization was applied and no image-based acceptance was used. Evidence, CSV, receipts, config, log, binary hashes, extracted samples and QA reference frame are under `out/transfer-profile-20261028/`.

Next: use native Metal profiling to attribute encoder/pass costs. `xcrun xctrace` is unavailable with the active `/Library/Developer/CommandLineTools` installation; full Xcode is required. Keep generic discard/copy pruning deferred until useful cost and lifetime evidence exists.
