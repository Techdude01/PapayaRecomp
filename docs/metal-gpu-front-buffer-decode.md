# GPU front-buffer decoding

The guest validates front-buffer bounds and demonstrated color writes. Presentation
copies the bounded raw guest-memory range into a staging buffer owned by the free
presentation slot. Compute performs pinned ReXGlue `GetTiledOffset2D` addressing
(RGBA8, log2 bytes per texel 2) and all four Xenos endian conversions, writing a
private RGBA8 texture. A render pass in the same command buffer applies swizzle,
gamma, scaling and letterboxing. Slot resources are reused after GPU completion.

This snapshot keeps later guest CPU writes from racing the presentation source;
it does not yet provide direct ownership of resolved attachments. CPU address and
write-provenance validation remains. CPU pixel decoding is retained for startup
capture discovery and the capture reference, rather than normal presentation.

Validation: `cmake --build out/build/mac-arm64-release --target cosmic_destruct -j 6`
and `tools/run-game run metal-guest-present-check`, retail `game/` data profile.
Run `out/runs/20261114T021121Z-metal-guest-present-check-8f418a` completed 105
guest presents (104 positive drawable presentations), no unsupported command.
Startup and video captures compared against CPU composition with one UNORM step
of tolerance. Diagnostic cadence was 11.818 guest presents/second; workload and
capture timing do not establish a clean performance gain. Other endian/layout
combinations are implemented but not individually exercised by this guest run.
Fine visual acceptance remains with the user.
