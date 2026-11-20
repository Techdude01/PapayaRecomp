# GPU color resolves

Fast-mode RGBA8 resolves now encode compute into the active draw/clear batch.
The kernel selects or averages MSAA samples, applies RB swap and UNORM rounding,
writes the resolved private Metal texture, and scatters endian-adjusted words
directly into a no-copy shared guest-memory buffer. Completion still waits before
returning to the guest, preserving immediate CPU visibility without a CPU pixel
readback/vector/scatter/re-upload cycle. Resolve-clears follow the copy in order.
Depth resolves and explicit diagnostic evidence keep the previous readback path.

Offset buffers are cached by the complete destination rectangle/pitch key. This
also replaces a lossy packed cache key and validates the maximum tiled offset
rather than assuming the last texel has the largest address. Provenance coverage
is recorded once per previously written destination region; it remains monotonic.

Validation: CMake build of cosmic_destruct/native_metal_color_test, followed by
the focused GPU test outside the restricted shell sandbox. The test compared
GPU-resident texture output and guest-buffer bytes with ReadColor for selected
samples 0/1, averaging, both endian modes and RB swap; untouched guest bytes and
partial clear/sample preservation also passed.

Guest command: `tools/run-game run metal-guest-present-check` using verified
retail game data. Final run:
`out/runs/20261114T022843Z-metal-guest-present-check-89e2dd`.
The bounded diagnostic completed without a reported unsupported command. With
`tools/metal-timing-summary <run> --skip 40`, guest cadence was 19.331 FPS,
mean interval 51.731 ms, median 49.947 ms, resolve 16.741 ms, CPU writeback child
0.959 ms. Previous CPU round-trip diagnostic
`out/runs/20261114T022227Z-metal-guest-present-check-6ecdc7` measured 18.562 FPS,
53.873 ms mean interval, 46.050 ms median, resolve 15.666 ms and writeback 5.651 ms.
CPU pixel writeback was removed, but total resolve time did not improve in this
comparison. Startup outliers/workload variation prevent performance acceptance.
Fine visual quality and longer gameplay remain unverified. Next targets are
resolve synchronization and direct GPU-resolved front-buffer ownership.
