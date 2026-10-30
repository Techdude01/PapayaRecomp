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
