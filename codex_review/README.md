# Optional Codex FPS review

Gemini can ignore this folder while continuing the current authorized work.
This is one advisory review pass for later reference, not an active task list,
an approval gate, or a replacement for the user's instructions. Pick up only
what helps after checking the current code and results.

The user called this the “codex_fps_review” folder; its actual location is
`codex_review/`. No active specs, runtime code, runner configuration, or jobs
were changed by this review. Prepared 2026-10-27 from local sources and saved
CSVs; no new game runs, builds, tests, or visual acceptance were performed.

- [Findings and evidence snapshot](STATE.md)
- [Suggested GPU follow-up steps](GPU_PASSES_SPEC.md)
- [Benchmark and FPS protocol updates](CODEX_FPS_SPEC.md)
- [Async-submit configuration checks](ASYNC_SUBMIT_AB_SPEC.md)
- [Later integration checklist](gpu-optimization-integration-spec.md)
- [Storage audit and proposed cleanup](CLEANUP_SPEC.md)
- [Executed cleanup results](CLEANUP_RESULT.md)
- [Presenter repaint implementation and runtime results](PRESENTER_REPAINT_RESULT.md)
- [Frame-rate cap audit and v3 recording](FRAME_RATE_CAP_AUDIT.md)
- [User frame-rate observations and gameplay priority](FRAME_RATE_OBSERVATIONS.md)
- [V3 replay, periodic frames and subsequent attribution](V3_REPLAY_RESULT.md)
- [Presenter retest at 90 Hz using the saved v3 baseline](PRESENTER_90HZ_V3_RESULT.md)
- [Option C attachment-retention candidate and results](ATTACHMENT_RETENTION_RESULT.md)
- [Transfer-to-guest scope reuse candidate and results](TRANSFER_SCOPE_REUSE_RESULT.md)
- [Transfer profiling attempt and timestamp limitations](TRANSFER_PROFILE_RESULT.md)
- [KosmicKrisp driver trial versus the saved baseline](KOSMICKRISP_TRIAL_RESULT.md)
- [KosmicKrisp rendering defect](KOSMICKRISP_RENDERING_DEFECT.md)
- [KosmicKrisp 1440p diagnostic](KOSMICKRISP_1440P_RESULT.md)

The original review was documentation-only. The later cleanup linked above
was separately requested by the user and records the files actually removed.

These are companion amendments to the source documents linked inside each
file, rather than duplicated copies of their historical sections.
