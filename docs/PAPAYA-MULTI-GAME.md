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

### Phase 2 — *Vilgax Attacks* bring-up (Once ISO is extracted)
1. Extract the Xbox 360 ISO into `game_vilgax/` so `game_vilgax/default.xex` sits at the top level alongside the asset folders (e.g. `extract-xiso -d game_vilgax <vilgax.iso>`).
2. Reconfigure CMake (`vilgax_attacks` activates automatically) and run `vilgax_attacks_codegen` to generate `generated/vilgax_attacks/`.
3. Build `vilgax_attacks` and launch directly with standalone Native Metal (`--cosmic.backend=metal --cosmic.metal_guest=true --nxr.enabled=true`).
4. Iterate on any missing jump-table/thunk entry points in `codegen/vilgax_attacks_*.toml` and any render-pass classification differences in `native_metal_classifier.mm`.
5. Record the verified `default.xex` SHA-1/SHA-256 and required asset folders for game validation.

### Phase 3 — Papaya multi-game launcher & `Papaya.app`
Once both games boot and render cleanly:
- Add a clean game selector to the launcher UI (Cosmic Destruction / Vilgax Attacks) backed by per-game folder verification and per-game settings profiles.
- Package a single `Papaya.app` bundle containing the launcher host and both game executables (`cosmic_destruct` and `vilgax_attacks`), launching the selected title seamlessly.
- Keep `cosmicR` save paths (`~/.local/share/cosmic_destruct`) and existing user configs intact.
