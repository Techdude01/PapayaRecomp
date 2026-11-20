# EDRAM span updates

Replaced per-pixel/per-sample EDRAM clear tracking with physical row-span fills.
The expanded sample rectangle covers exactly the original sample addresses.
Spans split at tile boundaries and depth half-tile boundaries; wrap=false and
partial-tile known-word coverage remain unchanged.

Validation: built cosmic_destruct and native_metal_edram_test through CMake;
the EDRAM test passed, including scalar address comparisons for 1x/2x/4x MSAA,
partial rectangles across tile boundaries, depth alias invalidation and bounds.
Retail game data was verified earlier in this session.

Guest command: `tools/run-game run metal-guest-present-check`.
Candidate: `out/runs/20261114T021429Z-metal-guest-present-check-102a7b`.
Previous diagnostic: `out/runs/20261114T021121Z-metal-guest-present-check-8f418a`.
Both summaries below use `tools/metal-timing-summary <run> --skip 40`.

| Mean CPU wall scope | Previous | Candidate |
|---|---:|---:|
| Clear | 27.960 ms | 6.472 ms |
| Draw | 20.572 ms | 8.699 ms |
| Resolve | 27.570 ms | 16.829 ms |
| Guest Present interval | 101.868 ms | 58.815 ms |
| Guest Present cadence | 9.817 FPS | 17.002 FPS |

Candidate completed the bounded guest diagnostic with no unsupported command.
This is a startup diagnostic comparison, not a clean gameplay A/B acceptance.
The next measured costs are resolve/readback and per-command GPU waits. Fine
visual fidelity is unverified and remains for human review.
