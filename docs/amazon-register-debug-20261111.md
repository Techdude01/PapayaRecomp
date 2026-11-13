# Amazon lazy register-debug candidate — 2026-11-11

**REJECT against the saved A.** Candidate-only B measured 12.8206 ms mean,
versus the saved control's 12.5286 ms: 0.2920 ms slower. No useful gain was
established. `gpu_lazy_register_debug` remains false by default. Neither the
tree early-Z flag nor the rejected ARM64 wait hint was enabled.

Per the user's instruction, **no new A was run**. The reference remains
`out/runs/20261111T234445Z-amazon-spin-control-15ae14` until the baseline actually
changes. This preference is recorded in AGENTS.md.

| Metric | Saved A | Register-debug B |
| --- | ---: | ---: |
| Mean | 12.5286 ms | 12.8206 ms |
| Median | 12.3880 ms | 13.2335 ms |
| p95 | 17.3088 ms | 17.6039 ms |
| p99 | 22.3058 ms | 20.7836 ms |
| Captured rows | 1800 contiguous | 1800 contiguous |
| Draws/frame | 1512 | 1512 |
| Failed/compiling/undrawn draws | 0 | 0 |

## Change and validation

`CommandProcessor::WriteRegister` still stores the volatile register value and
executes all existing register side effects. An opt-in diagnostic helper checks
the live GPU logger level before requesting metadata. GPU debug output still
includes unknown-register diagnostics when enabled, including after runtime
log-level changes. No guest branch, draw, upload, shader or signal was skipped.

The `register_debug_test` target exercises the actual helper and actual
RegisterFile with known and unknown indices while cycling info/debug/off/debug
levels, in both original and lazy modes. It passed. The game and GPU-plugin
targets built; all 36 runner tests passed. The runner verifies
`[GPU_REGISTER_DEBUG] lazy_metadata=true` in B's own log.

Candidate patch: `patches/rexglue-lazy-register-debug-20261111.patch`.
SHA-256: `0cee353f2c0c1eb3b07ad4e54cba52a981dda09453629cc25f5d733a9bcd03f0`.
SDK pin/licensing record: [rexglue-pin.md](rexglue-pin.md).

## Saved-baseline comparison and limits

Before editing, all four build inputs matched the saved A's hashes exactly.
The rebuilt candidate changed `librexgpu-xenos.dylib` and
`librexruntime.dylib`; the executable and Vulkan loader hashes remained equal.
Packaging-input hashes, game/config/replay/driver hashes, workload settings,
actual output size and present mode match. Builds differ, so the strict
same-build comparator correctly reports INVALID. It was not weakened.

`out/register-debug-gate-20261111/evaluate.py` performs the user-authorized
saved-A comparison separately, validates the recorded pre-change and candidate
build hashes and patch/source identities, and retains the strict result rather
than disguising it as a same-build pair. All checks other than the intended new
candidate setting and rebuilt identity passed. This historical comparison does
not isolate small timing differences from time/build variability; the conclusion
is that this trial did not show an acceptable benefit, not a proven 0.292 ms
causal penalty from the guard itself.

Both runs use the Amazon replay, requested 120 Hz, 720p internal rendering,
actual 2560×1378 output, SMAA, async submission, AC power and diagnostics off.
The observed display modes remain 120.00 Hz. Both retained frames have about
4.53% black pixels and zero near-magenta pixels: gross black/pink checks pass.
Fine rendering acceptance remains human.

## Artifacts and exact run

```sh
cmake --build out/build/mac-arm64-release --target cosmic_destruct register_debug_test -j 6
cmake --build out/build/mac-arm64-release --target rexgpu-xenos -j 6
out/build/mac-arm64-release/register_debug_test
tools/run-game run amazon-register-debug
python3 out/register-debug-gate-20261111/evaluate.py out/runs/20261111T235658Z-amazon-register-debug-a5cb4f
```

- Candidate: `out/runs/20261111T235658Z-amazon-register-debug-a5cb4f/`.
- Result and build/source proofs: `out/register-debug-gate-20261111/`.
- Candidate image: `out/runs/20261111T235658Z-amazon-register-debug-a5cb4f/frame.png`.

No second candidate run, fresh control or follow-up profiling was performed.
Next untested CPU candidate is the compact texture-only specialization path.
