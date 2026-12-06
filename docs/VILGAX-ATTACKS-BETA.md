# Ben 10: Alien Force: Vilgax Attacks (Beta)

> **Status: Dev / Beta Only.** Standard Release builds (`PAPAYA_ENABLE_BETA_GAMES=OFF`) of `Papaya.app` only include verified titles (*Cosmic Destruction*). *Vilgax Attacks* is gated behind Dev builds while a full playthrough and bug pass are in progress. Once verified end-to-end, it will move into Release builds.

*Ben 10: Alien Force: Vilgax Attacks* (Xbox 360, Title ID `445007F1`) runs on the same Papaya Studio Engine V8 foundation as *Cosmic Destruction*, so it shares the ReXGlue `v0.11.0` runtime and Native Metal renderer through a separate `vilgax_attacks` executable.

## Current Progress

| Area | Status | Notes |
| --- | --- | --- |
| ReXGlue arm64 recompilation | Working | Optional `vilgax_attacks` target activates when `-DPAPAYA_ENABLE_BETA_GAMES=ON` and `game_vilgax/default.xex` is present. |
| Native Metal rendering (720p-4K) | Working (Beta) | All 27 XDK D3D hooks matched, half-res deferred lighting, persistent PSO cache, pre-pass texture uploads. |
| Save / Load & Save History | Working | Overlapped save-read fix in `src/vilgax_main.cpp`. Saves go to `~/.local/share/vilgax_attacks` with automatic snapshots. |
| Cheats / Virtual Keyboard | Working | Native macOS text-input prompt (`src/macos_keyboard_ui.mm`) for `XamShowKeyboardUI`. |
| HD Texture Pack Extraction | Working (Beta) | Papaya V8 DXT1/DXT5 extractor pulls 1,974 unique textures (`~/Library/Application Support/Papaya/hd-textures/vilgax_attacks`). |
| Papaya Multi-Game Launcher | Beta | Game switcher and per-game settings profiles in Dev builds. |
| Full Playthrough & Bug Pass | In Progress | Early levels are playable; full campaign, all planets/bosses, high-FPS timing, and minor visual edge cases (like occasional jump shimmer) are still being tested. |

## How to Try It (Dev Build)

You need your own extracted Xbox 360 copy of *Ben 10: Alien Force: Vilgax Attacks*. No game files are included in this repo.

1. Extract your copy into `game_vilgax/` (gitignored) with `default.xex` at the top level alongside the asset folders.
   - Tested `default.xex` SHA-256: `8c86dbc955bbc735152f791c53ccf385cca0cf83c1c938d3f3b76dce3098da06`
2. Reconfigure with beta games enabled and build:
   ```bash
   cmake -B out/build/mac-arm64-release -DPAPAYA_ENABLE_BETA_GAMES=ON
   cmake --build out/build/mac-arm64-release --target cosmic_destruct vilgax_attacks papaya -j8
   ```
3. Package and launch the Dev bundle:
   ```bash
   PAPAYA_DEV=1 ./tools/package-papaya
   ./tools/run-papaya
   ```

To switch back to a clean Release build with verified titles only, reconfigure with `-DPAPAYA_ENABLE_BETA_GAMES=OFF` and run `./tools/package-papaya` without `PAPAYA_DEV=1`.

For architecture details, see [docs/PAPAYA-MULTI-GAME.md](PAPAYA-MULTI-GAME.md).
