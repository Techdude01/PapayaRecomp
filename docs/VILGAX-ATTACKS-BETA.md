# Ben 10: Alien Force — Vilgax Attacks (Beta)

> **Status: Dev / Beta Only** — Standard **Release** builds (`PAPAYA_ENABLE_BETA_GAMES=OFF`) of `Papaya.app` only expose verified titles (*Cosmic Destruction*). *Vilgax Attacks* is available in **Dev builds** while a full playthrough and bug verification pass are in progress. Once verified end-to-end, it will be promoted to Release builds.

*Ben 10: Alien Force — Vilgax Attacks* (Xbox 360, Title ID `445007F1`) shares the Papaya Studio Engine V8 lineage with *Cosmic Destruction*, allowing it to reuse cosmicR's ReXGlue `v0.11.0` + Native Metal renderer stack through a thin per-game target (`vilgax_attacks`).

## Current Progress

| Area | Status | Notes |
| --- | --- | --- |
| **ReXGlue arm64 recompilation** | Working | Optional CMake target `vilgax_attacks` activates automatically when `game_vilgax/default.xex` is present. |
| **Native Metal rendering (720p–4K)** | Working (Beta) | Shared XDK D3D hook table (27/27 hooks matched), half-res deferred lighting, persistent PSO cache, pre-pass texture uploads. |
| **Save / Load & Save History** | Working | Overlapped save-read fix in `src/vilgax_main.cpp`; saves stored in `~/.local/share/vilgax_attacks` with automatic snapshots. |
| **Cheats / Virtual Keyboard (`XamShowKeyboardUI`)** | Working | Native macOS `NSAlert` text-input prompt (`src/macos_keyboard_ui.mm`) for both games under standalone Native Metal. |
| **HD Texture Pack Extraction** | Working (Beta) | Papaya V8 DXT1/DXT5 extractor supports *Vilgax Attacks* (`1,974` unique textures extracted; stored per-game under `~/Library/Application Support/Papaya/hd-textures/vilgax_attacks`). |
| **Papaya Multi-Game Launcher (`Papaya.app`)** | Beta | Optional unified launcher with game switcher and per-game profiles (`tools/package-papaya`, `tools/run-papaya`). |
| **Full Playthrough & Bug Audit** | In Progress | Early levels verified; full campaign, all planets/bosses, high-FPS physics/cutscene timing, and minor visual edge cases (e.g. occasional jump shimmer) are still being playtested. |

## How to Try It (Opt-In)

You must supply your own extracted Xbox 360 copy of *Ben 10: Alien Force — Vilgax Attacks*. No game files are included in this repository.

1. Extract your Xbox 360 copy into `game_vilgax/` (gitignored) so `game_vilgax/default.xex` sits at the top level alongside the asset folders.
   - Tested `default.xex` SHA-256: `8c86dbc955bbc735152f791c53ccf385cca0cf83c1c938d3f3b76dce3098da06`
2. Reconfigure with beta games enabled and build:
   ```bash
   cmake -B out/build/mac-arm64-release -DPAPAYA_ENABLE_BETA_GAMES=ON
   cmake --build out/build/mac-arm64-release --target cosmic_destruct vilgax_attacks papaya -j8
   ```
3. Package and launch the **Dev** multi-game bundle:
   ```bash
   PAPAYA_DEV=1 ./tools/package-papaya
   ./tools/run-papaya
   ```
   *(To return to a clean Release build exposing verified titles only, reconfigure with `-DPAPAYA_ENABLE_BETA_GAMES=OFF` and run `./tools/package-papaya` without `PAPAYA_DEV=1`.)*

For shared architecture and multi-game design details, see [docs/PAPAYA-MULTI-GAME.md](PAPAYA-MULTI-GAME.md).
