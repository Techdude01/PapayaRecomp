# Latest fixed 720p baseline

User selected on 2026-10-30 after live review of job
`45cec2ac622d4354be547f9eb5482fb8`.

Use archived plugin SHA-256
`0a86a8c17d1803881342f696f1c4b5ee11ac8cd41ec82e3825ebb9594c3ae128`,
with `vulkan_dump_unsigned_depth_columns = true`. This preserves the existing
KosmicKrisp depth-column fix associated with the reported vertical bars.

Baseline: 720p internal, 90 Hz target, VSync off, KosmicKrisp, live input.
The native window is 1280x720 logical points; output may be 2560x1440 on Retina.
Exact configuration: [latest-720p-baseline.toml](latest-720p-baseline.toml).
Artifact/runtime hashes: [latest-720p-baseline.json](latest-720p-baseline.json).

The verified local plugin is preserved under ignored
`out/perf-baselines/latest-fixed-720p-90hz/librexgpu-xenos.dylib`; the original
also remains in the recorded runner route directory. No game assets or binary
artifacts are tracked. The archived plugin's exact source commit is unverified;
this commit records the selected binary baseline, not a reconstruction of its
source or a change to the working SDK. Later experiments must preserve it.

The subsequent requested 120 Hz session changes only the refresh target; it does
not replace this 90 Hz baseline or establish sustained 120 FPS.

## Native 1440p observation — same fixed plugin

User reported **35–40 FPS** during live gameplay in job
`ce4a38c3bec54bcab7b5ea83e7083407`, with native 2560x1440 internal rendering
(scale 2) and a 120 Hz target. The swapchain log confirms 2560x1440 output.
Same plugin SHA-256 `0a86a8c17d1803881342f696f1c4b5ee11ac8cd41ec82e3825ebb9594c3ae128`;
only internal scale changed from the preceding 720p/120 Hz session.
This is a user-observed gameplay range, not a matched benchmark mean or p95.
The original fixed 720p/90 Hz baseline remains preserved.
