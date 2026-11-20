# Metal submission and presentation optimization

Implements the architectural changes in `metal-400fps-optimization-spec-20261114.md`.
The 400 FPS figure is a target, not a verified outcome.

## Source changes

- `SubmissionBatch` retains the render encoder across compatible draws. Compute,
  blit, clear, target changes and submission boundaries close it explicitly.
- Deferred draws snapshot fetched vertex streams directly into a 16 MiB shared
  ring per completion-fenced resource bank. Draw-local fetch descriptors relocate
  addresses into that ring; captured inline data overlays the snapshot without
  modifying guest memory. Three banks consume up to 48 MiB, replacing the
  512 MiB private staging allocation. Ring exhaustion drains the batch; an
  individual draw larger than the ring uses the synchronous path.
- Three resource banks protect constants, descriptors, planar uploads and ring
  bytes from CPU reuse until their GPU submission completes. Async submissions
  use a three-entry semaphore; errors are checked at bank reuse and drain.
- Texture views are cached by base texture, format, mip count and swizzle.
  Resource declarations use stack arrays, descriptor indices use a fixed array,
  and float constants pack directly into mapped buffers.
- Normal fast playback omits draw directories, shader dumps and pruning syscalls.
  Timing rows accumulate in memory and publish every 120 presents, on error or
  destruction. A summary checkpoint accompanies each 120-present publication:
  managed hidden runs use SIGTERM, which does not run C++ destructors. A profile
  requesting 100 timing rows can therefore observe 120 rows before stopping.
- Gamma LUTs are memoized; the drawable pool has three slots. Per-present
  `CATransaction flush` calls are removed. The existing layer configuration
  already disables display synchronization.
- Authoritative resolved textures submit asynchronously before presentation on
  the same Metal queue. Normal fast presentation returns after submission and
  polls errors on subsequent frames. The first three startup oracle frames,
  explicit diagnostic playback, readbacks and CPU fallback retain synchronous
  dependencies. Submission is not counted as proof that a drawable displayed.
- Fast GPU resolves omit the `color_written` bitvector. Resolve coverage remains
  conservative: a bounding box with holes cannot prove initialization. CPU-dirty
  coverage restarts with the next resolved rectangle. Unverified fallback
  presentation continues to fail instead of inventing valid pixels.
- Verification exposed a diagnostic color-resolve writeback bug: unlike depth
  resolve, it ignored the configured guest writer and dereferenced a missing
  memory mapping. Color writeback now honors the writer, uses mapped memory
  when available, and reports an error when neither destination exists. The
  existing writer-only guest test exercises this failure and fix.

## Limits

This does not establish zero total heap allocations per frame. Translation,
texture decoding on cache misses and timing JSON still allocate. Shader and
texture features that were unsupported remain unsupported. Fine visual fidelity
requires the user's verdict; test pixel comparisons establish only their stated
mechanical invariants. Async GPU timestamps are collected when a resource bank
retires, so their timing row can lag the submission frame; they are not a
per-frame GPU latency measurement. Presentation callbacks and guest submission
cadence also describe different stages.

## Verification

Built `cosmic_destruct`, `native_metal_color_test`, `native_metal_present_test`,
`native_metal_timing_test`, `native_metal_guest_test`,
`native_metal_backend_test` and `native_metal_draw_test` through the existing
`out/build/mac-arm64-release` CMake build. All six tests passed with host Metal
access on Apple M3 Pro. The draw test used the existing fixture at
`out/runs/20261113T185914Z-metal-guest-startup-f66590/diagnostics` and includes
an actual deferred repeated-draw comparison against synchronous output.

`tools/run-game run metal-guest-present-check` produced
`out/runs/20261114T032104Z-metal-guest-present-check-d57410` with 120 completed
present commands, 520 draws, verified game files and no unsupported contract.
`tools/metal-timing-summary out/runs/20261114T032104Z-metal-guest-present-check-d57410 --skip 40`
measured 80 intervals: 9.168 ms mean, 8.640 ms median, 109.08 guest presents/s.
Mean inclusive CPU draw/resolve/present times were 4.712/1.051/0.202 ms.
The 400 FPS target was not reached. This startup diagnostic is not a matched
performance benchmark or proof of gameplay/visual correctness.

The user reported that the subsequent unlimited visible run stayed black and
never reached the legal screen/loader. Its result at
`out/runs/20261114T032411Z-metal-guest-startup-visible-c36320` stopped at command
9, before completing any present, with `managed window capture acknowledgement
missing`. The screenshot handshake was incorrectly used by visible playback,
whose runner supplies no screenshot worker. That handshake is now restricted
to hidden managed diagnostics; visible runs proceed without it.
