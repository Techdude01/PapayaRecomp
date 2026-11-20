# Milestone 3: authentic Metal command seam — incomplete

**Continuation:** the first depth resolve now passes narrowly. Current evidence,
conversion tests and next color-resolve blocker are recorded in
[Metal depth resolve](metal-depth-resolve-20261113.md). The text below preserves
the original seam milestone and its then-current limitations.

## Execution-proven slice

NativeX's `CommandQueue` capture now accepts an init-only external consumer,
before `Device::Create`, Diligent resources or `DrawPath` initialization.
`src/native_metal_guest.{h,mm}` executes authentic captured startup commands.
`src/native_metal_backend.{h,mm}` supplies the already-tested device, queue and
window ownership; `ClearPresent` is not used by the guest executor.

The explicit `metal-guest-startup` profile retains the original guest and hooks.
ReXGlue's existing Xenos command processor still initializes its Vulkan backend
and executes synchronization packets. This is **not a Vulkan-free runtime**;
it is a native Metal guest-operation executor without Diligent guest rendering.
No free Diligent Metal implementation is assumed or added.

Observed command order:

1. BeginTiling: two tiles, extent 1280×720.
2. ClearF: flags `0x3f`, RGBA8 color and D24S8 depth/stencil, 2× MSAA.
   Native Metal completed both clear encoders. Diagnostic hardware color
   resolve/readback contains 3,686,400 zero bytes, matching the guest black clear.
3. Resolve: depth source, flags `0x14`, destination fetch format 22 (`k_24_8`),
   source surface height 384. Executor reports failure and aborts before the
   command is consumed or subsequent GPU progress can be acknowledged.

First remaining contract: **sample-selected D24S8 depth resolve to packed guest
texture**. This precedes any guest shader draw. D32FloatS8 storage suffices for
observed endpoint clears, not packed D24S8 resolve conversion. Depth/stencil
readback itself has not been validated. No live VS/PS, vertex/index buffers,
constants, samplers, textures, blend or guest frame presentation is proven.
Milestone-1 compilation remains available but is not connected yet. No replay
images or captured post-VS geometry are fed into the guest executor.

## Reproduce (root CMake only)

```sh
cmake -S . -B out/build/mac-arm64-release
cmake --build out/build/mac-arm64-release --target cosmic_destruct native_metal_guest_test native_metal_backend_test -j 6
out/build/mac-arm64-release/native_metal_guest_test out/milestone3/<new-test-directory>
out/build/mac-arm64-release/native_metal_backend_test
python3 -m unittest discover -s tools/tests
tools/run-game run metal-guest-startup
tools/run-game run vulkan-default-regression
```

Final rebuilt-source evidence: `out/runs/20261113T175918Z-metal-guest-startup-fc9fae/`.
Earlier identical guest clear/resolve evidence: `out/runs/20261113T175723Z-metal-guest-startup-b3b09a/`.
The expected unsupported-contract run returns failure, never milestone success.
Run-owned commands, source copies/deltas, build hashes, game verification,
logs and clear readback are retained. Tests cover native MSAA color clear
readback, unsupported partial clears/queries/depth quantization and permanent
failure after an unsupported resolve. Lifecycle tests still pass separately.
73 Python tests pass.

Nonbenchmark default-Vulkan regression:
`out/runs/20261113T175500Z-vulkan-default-regression-b6d201/`.
Replay completed, 60 contiguous captured intervals (7309–7368), 286–287 draws
per frame, no drawn mismatches, failed draws or compiling draws. KosmicKrisp
identity verified. `tools/run-game summary` rechecks as valid after correcting
its benchmark-only rejection of full attribution on diagnostic profiles.
Timings are not performance evidence. Accepted FXAA/AA scratch/vertex batching,
Vulkan/KosmicKrisp defaults and FSR policy are unchanged.

Earlier default-Vulkan no-replay attempt timed out because its interval start
marker requires replay completion; retained under
`out/runs/20261113T175235Z-vulkan-default-regression-555a8e/`. Do not count it as
passed. Early Metal runs lacked archived runtime logs; the runner now archives
run-created logs even when no replay observer stem is detected.

## Boundaries and unverified assumptions

- Metal execution is synchronous on the guest render thread, before hook return;
  the existing signal gate is retained. General resource reuse/invalidation,
  asynchronous submission and query results are not implemented.
- Tiling/clears are narrowly validated. Partial clears, nonendpoint D24 depth,
  other formats and all remaining command types fail explicitly.
- Fine visual acceptance remains human-owned. No full native Metal guest frame
  exists to judge. The Vulkan regression is mechanism evidence, not renewed
  human visual acceptance.
- No commits, uploads, dependency revision changes or edits to the old project.
