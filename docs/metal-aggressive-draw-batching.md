# Experimental draw batching

Fast mode now defers initialized color draws to the active submission batch.
Constants and descriptors are immutable per draw. Referenced vertex-fetch ranges
are snapshotted into staging buffers and copied, in command order, into a private
512 MiB GPU guest address space. This preserves guest addresses without keeping
temporary CPU guest-memory overlays live during deferred execution. Video planes
use distinct textures while draws are pending. This first version allocates
per draw rather than pooling; memory cost and allocation churn remain targets.

Visibility counting is disabled for pending draws. Clear-word provenance is
conservatively invalidated without fabricating a sample count. Undefined target
coverage checks and explicit evidence mode remain synchronous. Readbacks and
presentation/tiling boundaries drain the batch and surface GPU errors. Stencil
draws still submit synchronously, but before/after depth readbacks run only in
evidence mode; depth writes remain disabled by their Metal state.

Built cosmic_destruct/native_metal_stencil_test via CMake. The authentic captured
stencil regression passed with evidence explicitly enabled. Its diagnostic writer
callback is now honored for depth resolves. The earlier focused clear/readback
batch ordering GPU test also passed.

Guest command: `tools/run-game run metal-guest-present-check`.
Candidate: `out/runs/20261114T022227Z-metal-guest-present-check-6ecdc7`.
Previous clear-only batch: `out/runs/20261114T021714Z-metal-guest-present-check-cb4ca0`.
Both use verified retail game data and `tools/metal-timing-summary <run> --skip 40`.

| Startup diagnostic | Clear-only batch | Aggressive draw batch |
|---|---:|---:|
| Mean guest Present interval | 63.164 ms | 53.873 ms |
| Median guest Present interval | 58.297 ms | 46.050 ms |
| Guest Present cadence | 15.832 FPS | 18.562 FPS |
| Mean GPU wait | 14.420 ms | 10.675 ms |

Candidate completed the bounded diagnostic without a reported unsupported command.
This is startup evidence, not clean gameplay performance acceptance. Fine visual
fidelity remains unverified. Next measured target: resolve/readback (~15.7 ms).
