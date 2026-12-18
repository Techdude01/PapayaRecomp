# Papaya changelog

## 1.2.0 — December 17, 2026

### Cosmic Destruction on Apple silicon

- Reduced CPU work for common draw calls and shader updates. The launcher now enables the optimized Metal rendering path by default.
- Moved presentation to a separate Metal queue so waiting for a display frame can overlap rendering.
- Fixed a shutdown delay that could leave the game waiting for GPU work after the renderer stopped accepting commands.
- Moved launcher-session logs to `~/Library/Logs/Papaya/` so playing the game leaves the signed app bundle intact.
- Isolated automated input replays from live controllers, keyboards and mice. Manual play still uses normal input.

### Verification

Two menu shutdown tests reached GPU cleanup in 124 ms and 155 ms with no guest thread timeouts. The longer replay remained at the start screen, so in-game shutdown still needs verification.
