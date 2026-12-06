# Papaya Multi-Game Architecture

**Papaya** (named after Papaya Studio) is the multi-game umbrella for running multiple Xbox 360 Papaya Studio titles on Apple Silicon using the shared ReXGlue `v0.11.0` + Native Metal stack originally built for *cosmicR*.

## Why separate game binaries inside one project

ReXGlue compiles each Xbox 360 `default.xex` into static C++ functions (`sub_82xxxxxx`, `kPPCImageConfig`, `PPCFuncMappings`, import tables). Two recompiled titles cannot be linked into the same executable without global symbol collisions.

Instead, Papaya shares **one** runtime/renderer/tooling core across **one executable per game**:

- **Shared libraries (compiled once):**
  - `cosmic_native_metal` + `cosmic_metal_shader` (Native Metal renderer, shader conversion, MetalFX, EDRAM/depth/resolve)
  - `native_x_renderer` + `rex::sdk` (`librexruntime.dylib`)
  - `cosmic_settings_runtime`, `cosmic_save_history`, `cosmic_launcher`
  - `CosmicDestructApp` (`src/cosmic_destruct_app.h`), parameterized by `papaya::GameDescriptor` (`src/papaya_game.h`)
- **Per-game targets (thin entrypoints + optional guest-address hooks):**
  - `cosmic_destruct` (`src/main.cpp` + `high_fps_fixes.cpp` + `native_x_renderer_ben10.cpp`, game folder `game/`, saves `~/.local/share/cosmic_destruct`)
  - `vilgax_attacks` (`src/vilgax_main.cpp`, optional target activated when `game_vilgax/default.xex` exists, saves `~/.local/share/vilgax_attacks`)

## Rollout Phases

### Phase 1 — Shared seam & optional target (Complete)
- Introduce `papaya::GameDescriptor` and `papaya::GameHooks` in `src/papaya_game.h`.
- Parameterize `CosmicDestructApp` and `ResolveGameDataRoot` by game descriptor without changing `cosmic_destruct` behavior or touching `cosmic_launcher`.
- Add optional `vilgax_attacks` CMake target (`codegen/vilgax_attacks_manifest.toml`, `src/vilgax_main.cpp`, gitignored `/game_vilgax/`).

### Phase 2 — *Vilgax Attacks* bring-up (Beta — playable, full playthrough in progress)
- `game_vilgax/default.xex` (`445007F1`, SHA-256 `8c86dbc955bbc735152f791c53ccf385cca0cf83c1c938d3f3b76dce3098da06`) recompiles cleanly via `vilgax_attacks_codegen`.
- All 27 XDK D3D hooks matched (`src/native_x_renderer_vilgax.{h,cpp}`), overlapped save-read compatibility hook added (`src/vilgax_main.cpp`), native macOS keyboard prompt wired (`src/macos_keyboard_ui.mm`), and Papaya V8 HD texture extraction updated.
- See [VILGAX-ATTACKS-BETA.md](VILGAX-ATTACKS-BETA.md) for current beta status, known gaps, and opt-in build steps.

### Phase 3 — Papaya multi-game launcher & `Papaya.app` (Beta — opt-in)
- Unified dark launcher UI with game switcher and per-game profiles (`src/papaya_launcher.mm`, `src/papaya_catalog.h`, `tools/package-papaya`).
- Keeps `cosmicR` save paths (`~/.local/share/cosmic_destruct`) and existing user configs intact; will remain opt-in beta until full *Vilgax Attacks* playthrough verification is complete.
