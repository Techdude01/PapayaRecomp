# Visual Enhancements, High-FPS Fixes, HD Texture Packs & Save Time-Travel

This guide covers the Native Metal visual quality enhancements, >60 Hz gameplay timing fixes, custom BC7 HD texture packs, and save-state time-travel tools in **cosmicR**.

---

## 1. Native Metal Visual Enhancements

All settings below are enabled by default and can be overridden via CLI flags or `config.toml`:

| Setting | Default | Description |
| :--- | :--- | :--- |
| `--native_metal.anisotropy` | `16` | Forces anisotropic filtering (`0` = guest default, `1..16`, with trilinear mip promotion and negative `lod_bias` clamping) on linear mipmapped 3D textures while leaving UI, point-sampled, depth, and single-mip render targets untouched. |
| `--native_metal.msaa` | `0` (`auto`) | Hardware MSAA override (`0` = auto: `2×` or `1×` with MetalFX, `1` = off, `2` = `2× MSAA`, `4` = `4× MSAA`), configured via **Anti-Aliasing** in the launcher. |
| `--native_metal.fxaa` | `false` | Enables FXAA 3.11 post-process anti-aliasing in `PresentQuad` (mutually exclusive with hardware MSAA in the launcher's **Anti-Aliasing** selector). |
| `--native_metal.native_small_targets` | `false` | When `false`, scales `320×180` offscreen bloom/glow targets with `nxr.resolution_scale` instead of pinning them to `1×`. |
| `--native_metal.half_res_lights` | `true` | Controlled by **Lighting Quality** in the launcher (`Balanced` = `true` default, `Full` = `false`): renders the deferred point-light volume accumulation pass (`enc[07]`, 46 spheres) at native `1280×720` (`1×`) when upscaling (`>= 2×`) and automatically forces bilinear upsampling onto full-resolution geometry (`+35–38%` FPS in heavy scenes without `2×2`/`3×3` blocking). Set `false` (**Full**) for native-resolution lighting sharpness. |
| `--native_metal.shadow_scale` | `0` | Scales the `1024×1024` depth shadow map (`0` = auto up to `2×` / `2048×2048` at 1440p/4K; `1`, `15` [1.5×], `2`, `3` for explicit overrides). |
| `--native_metal.cas_sharpness` | `0` | Single-pass 5-tap AMD FidelityFX Contrast Adaptive Sharpening in `PresentQuad` (`0` = off, `1..100`, adjustable via launcher slider). |
| `--nxr.resolution_scale` | `0` (`auto`) | `"auto"` resolves from the display/window's physical pixel height (`720p` / `1080p` / `1440p` / `4K`) instead of falling back to `720p`. |

---

## 2. High-FPS (>60 Hz) Gameplay Timing Fixes

*Ben 10: Ultimate Alien — Cosmic Destruction* runs on Papaya Studio's engine + Havok Physics 7.1.0 with variable wall-clock `dt`, so raising `ui.video_mode_refresh_rate` unlocks 120 / 180 / 240 Hz directly. However, two guest subsystems clamp `dt` at `1/60s` and break above 60 FPS:

- **`hkpKeyFrameUtility::applyHardKeyFrame` (`sub_82318698`, 6 call sites):** Clamped `inv_dt` to `60.0`, causing keyframed world objects (bridges, gates, platforms) to move 2×–4× too slowly above 60 Hz and desync from script timers.
- **Camera/entity integrator (`sub_8219FA78`):** Clamped `dt >= 1/60s`, causing integration to run 2×–4× too fast above 60 Hz.

Both are patched via ReXGlue `REX_HOOK_RAW` in `src/high_fps_fixes.cpp` (zero edits to `generated/`) and enabled by default:
```sh
# Disable for A/B comparison against stock guest behavior
--cosmic.high_fps_fixes=false
```

---

## 3. HD Texture Packs (4× AI Upscaled BC7 `.dds`)

cosmicR supports runtime texture dumping and zero-dependency DX10 BC7 `.dds` replacement in `src/native_metal_draw.mm`:

- **One pack works for all resolutions (720p / 1080p / 1440p / 4K):** Every `.dds` contains a full mipmap chain, so Metal automatically samples the mip level matching your output resolution and camera distance (~2–3% GPU cost at 1440p on M3 Pro).
- **Zero overhead when unused:** Both settings default to empty (`""`).

### Where to Put / Share a Texture Pack
- **Recommended user location:** `~/Library/Application Support/cosmicR/textures/` (or any folder passed to `--native_metal.texture_pack_dir=<path>`).
- **Distribution note:** Because upscaled textures are derived from original Xbox 360 game assets, **do not commit or bundle `.dds` packs in this repository**. Users either:
  1. Generate their own pack locally from their own copy of the game using `tools/hd-textures/` (100% self-contained), or
  2. Download a community-hosted pack (e.g. GameBanana / Nexus Mods / Discord / separate mod release) and drop the `<hash16>.dds` files into their textures folder.

### Generating a Pack Locally (Apple Silicon MPS)
See [tools/hd-textures/README.md](../tools/hd-textures/README.md) for full setup. Quick workflow:

```sh
# 1. Dump unique guest textures while playing
./out/build/mac-arm64-release/cosmic_destruct \
  --game_data_root="./game" \
  --native_metal.texture_dump_dir="out/textures/dump"

# 2. 4x upscale on Apple Silicon MPS GPU + pack mipmapped DX10 BC7 .dds
cd tools/hd-textures
uv run python upscale_pack.py \
  --input ../../out/textures/dump \
  --output ../../out/textures/hd-pack \
  --model models/4x-UltraSharp.pth \
  --scale 4 \
  --alpha-preserve

# 3. Play with the HD texture pack active
./out/build/mac-arm64-release/cosmic_destruct \
  --game_data_root="./game" \
  --native_metal.texture_pack_dir="out/textures/hd-pack"
```

---

## 4. Save Time-Travel (`tools/save-timetravel.py`)

Xbox 360 saves live in `~/.local/share/cosmic_destruct/B13EBABEBABEBABE/` (~42 KB total). `tools/save-timetravel.py` maintains a deduplicated snapshot timeline under `~/.local/share/cosmic_destruct/save-history/`:

```sh
# List all saved checkpoints
python3 tools/save-timetravel.py list

# Auto-snapshot every checkpoint written while you play
python3 tools/save-timetravel.py watch

# Manual labeled snapshot of your current live save
python3 tools/save-timetravel.py snapshot --label before-bridge

# Play any snapshot in an isolated sandbox (live save untouched)
python3 tools/save-timetravel.py play <index-or-label> -- \
  --cosmic.launcher=false --game_data_root=./game

# Rewind live save to a snapshot (auto-backs up live save first)
python3 tools/save-timetravel.py restore <index-or-label>
```

---

## 5. Experimental Performance Settings

| Setting | Default | Description |
| :--- | :--- | :--- |
| `--cosmic.direct_d3d9` | `false` | **Experimental** opt-in Direct D3D9 bypass for *Cosmic Destruction* standalone Native Metal (`--cosmic.direct_d3d9=true`). Bypasses XDK PM4 command buffer emission and `NativeXRenderer` packet scanning for hot setters and draws (mutually exclusive with `--cosmic.d3d9_oracle`). See [D3D9-ORACLE.md](D3D9-ORACLE.md) for status and benchmark notes. |
| `--native_metal.direct_state_cache` | `false` | **Experimental** opt-in Phase 2 Metal draw-state and static geometry cache (`--native_metal.direct_state_cache=true`). Enables dirty-register fast-skips (PSO, DSS, viewport/scissor, raster, system constants, float/fetch/sampler caches) plus persistent write-watched Metal slabs for static vertex (64 MiB) and DMA index (16 MiB) buffers. Pair with `--cosmic.direct_d3d9=true`. See [D3D9-ORACLE.md](D3D9-ORACLE.md) for benchmark notes. |
