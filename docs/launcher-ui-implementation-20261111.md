# Launcher UI preview

Current checkpoint (2026-11-12): normal app launches now open these settings
pages by default. The user verified the app opens and reaches the game. SDK
resize/offscreen support is recorded at `6195936`; the model, validation,
platform integration and app hooks are checkpointed together. The sections
below record the earlier preview and its validation history; their opt-in and
pending-verification statements describe that earlier stage.

Implemented the pre-launch Play, Video and Game Files pages using the existing
SDK ImGui presentation and async startup gate. This is the step-2 preview, not
the in-game panel or Return to Launcher implementation.

Use `tools/run-game run launcher`. Existing play/replay/benchmark profiles remain
direct-start; the application launcher cvar is opt-in while runtime acceptance
is pending. The launcher profile removes inherited product-video CLI overrides
and supplies the repository game root as an editable hint. Missing or invalid
data may still open this UI, but never pass Play verification.

Settings are stored outside the bundle in Application Support/cosmicR/config.toml,
or a sibling cosmicR-data/config.toml when portable.txt is beside the app. Existing
SDK-resolved guest-save paths are preserved. The prepared-folder picker is native
NSOpenPanel; assets are not imported, patched or copied. Both app and CLI verification
use docs/supported-hashes.json for exact SHA-1/SHA-256 and required-folder metadata.

Play re-verifies asynchronously, saves valid preferences, applies startup cvar
choices, adjusts the existing window through the recorded SDK resize extension,
then defers guest startup until after the current UI frame. The launcher dialog
is removed before NativeX handoff. The managed launcher enables Metal HUD
capability at process creation, then applies the checkbox through
CAMetalLayer.developerHUDProperties (mode main/disabled). The preference is
reapplied to the active layer after NativeX handoff, and inactive layers are
disabled. Normal direct-play and hidden benchmark HUD policies are unchanged.
The internal capability marker is removed from other runner profiles and does
not count as a user override. Explicit external HUD settings retain their lock.
Direct launcher starts outside the managed profile retain the next-start label.
No in-game settings panel is implemented yet.

Offline validation passed: full cosmic_destruct build, launcher_test with the
actual supported game directory, product_settings_test, and 28 Python tooling
tests. The launcher test covers verify-without-launch, revalidation on Play,
duplicate Play, cancellation, stale validation, failed preparation/save, wrong
XEX, and headless drawing of all three pages. These tests construct no game window
or guest. Native folder selection, visual layout, resize/fullscreen and the
launcher-to-guest handoff require interactive verification.

First authorized UI preview: out/runs/20261111T155439Z-launcher-dec36a.
The launcher was opened visibly and left running, with Play controlled by the human.
The user accepted the overall launcher appearance and reached the game, then
closed it. They reported the HUD checkbox did not appear to enable the HUD.

Offline follow-up: the saved HUD value was true, but Prepare did not apply it
to the presentation layer. The original UI also scaled the SDK's 10 px debug
font instead of loading launcher fonts at their intended sizes. It now uses
16 px Avenir Next Regular, 14 px helper text and 26 px Avenir Next Condensed
Demi Bold headings, read from macOS with a built-in fallback. No fonts are
redistributed. Settings use aligned two-column rows, a 720 px maximum content
column, consistent spacing and a fixed footer; Play is the primary lime action.
The launcher fills its existing window instead of a floating rounded card.
Save is disabled when there are no unsaved changes. Canned hero copy and
space-padded summary text were removed.

Validation: full build, product_settings_test, launcher_test against the verified
game directory, launcher_hud_test, 29 Python tests and shell syntax checks pass.
The HUD test checks enable/disable, property preservation, child-layer selection
and root-layer handoff without a game/window. Headless launcher drawing covers
all three pages at 1280x800 and 800x600. CPU-rasterized previews of the actual
ImGui draw lists are in out/launcher-offline-preview (generate by setting
COSMIC_LAUNCHER_PREVIEW when running launcher_test). These are layout diagnostics,
not game captures or a human fidelity verdict. No game was launched for this
follow-up. Actual HUD visibility still requires the user's next visual check.

Apple API reference: [Customizing Metal Performance HUD](https://developer.apple.com/documentation/xcode/customizing-metal-performance-hud).
