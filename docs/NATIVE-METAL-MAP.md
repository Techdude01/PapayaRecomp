# Native Metal & Settings Code Map

Quick-lookup index for the largest Native Metal files and the settings/launcher wiring chain. Check this map before reading whole source files.

## 1. Large File Index

### `src/native_metal_draw.mm` (4,248 lines) — Draw & Texture Execution
- **L57–140:** `PsoBinaryArchiveCache` (`MTLBinaryArchive` pipeline disk cache).
- **L153–460:** `CachedGuestTex` / `TexKey`, guest texture footprint hashing (`HashGuestTextureFootprint`), and physical write-watch range registration (`RegisterGuestMemoryRange`).
- **L462–575:** `UpscaleAuditState` (`--native_metal.upscale_audit_path` telemetry).
- **L1040–1165:** `UpscaleR8UiTexture4x` (4× compute upscaler for eligible `k_8` / `R8` UI & font textures + mipmap generation).
- **L1200–1758:** `GuestTexture` — decodes `k_8`, `k_8_8_8_8`, `k_DXT1`, `k_DXT4_5`, depth textures; resolves DX10 BC7 `<hash16>.dds` HD pack overrides (`texture_pack_dir`, `texture_extra_pack_dir`); handles `k_8` 4× upscaling.
- **L1759–1912:** `PrepareResolvedSampling` & `LoadGuestTexture` — crops and views GPU-resident resolved surfaces at host `render_scale`.
- **L1913–3684:** `ExecuteDraw` — draw-slot ring (`s_ring_scratch`), sampler/anisotropy/LOD-bias setup, shader translation & PSO lookup, deferred clear merging, vertex/index upload, and Metal render command encoding.
- **L3685–4248:** `ExecuteStencilDraw` — stencil-only / depth-stencil draw path.

### `src/native_metal_guest.mm` (2,785 lines) — Guest Command Executor & EDRAM Resolves
- **L42–135:** `GuestExecutor::Impl` write-watch application (`ApplyCpuWrites`) and `.gputrace` frame capture control (`AdvanceGpuCapture`).
- **L136–161:** `SurfaceScale` — special scaling rules:
  - `1024×1024` depth shadow maps: `shadow_scale` override (`0` = auto up to `2×`, `1.5×` at `1.5×` render scale).
  - `320×180` offscreen targets: `1×` when `native_small_targets = true`, else `render_scale`.
- **L167–316:** `UpsampleLighting` & `PrepareHalfResLightPass` — `depth_aware_lights` slope-aware bilateral depth reconstruction shader and half-res depth/color pass setup.
- **L319–480:** `ExportCensus`, `FlushTiming`, `WriteResult`, `WriteTiming` (`gpu-census.jsonl`, timing JSON).
- **L622–958:** GPU-resident `ResolvedTexture` table, `InvalidateResolvedCpuWrite`, `ArmResolvedWriteWatch`, `RetainResolved` / `RetainResolvedDepth`.
- **L959–1249:** `Draw` — routes stencil draws vs color draws and handles **Balanced lighting (`half_res_lights`)** interception on deferred point-light pixel shader hashes:
  - `0xcb6752c391db721f`
  - `0x3cc2a52f0a5cb063`
- **L1250–1875:** `ResolveColor` & `ResolveDepth` — GPU color/depth resolves, R/B swizzling, compressed resolves, and deferred guest RAM scatter.

### `src/native_metal_backend.mm` (1,558 lines) — Presentation, Scaling & Post-Processing
- **L156–332:** `Backend::Impl` ring slots (`kSlotCount`) and frame-pacing credits (`AcquirePacing`, `ReleasePacing`).
- **L333–478:** `Backend::Initialize`, `Backend::Resize`, `Backend::ClearPresent`.
- **L479–1558:** `Backend::PresentQuad` — MetalFX Spatial (`MTLFXSpatialScaler`) & Temporal (`MTLFXTemporalScaler`), FXAA 3.11 luma-edge shader, 5-tap FidelityFX CAS sharpening, gamma/swizzle, and `CAMetalLayer` drawable presentation.

### `src/cosmic_destruct_app.h` (1,894 lines) — App Lifecycle, Config & Presentation Loop
- **L56–131:** `CosmicSettings` (`cosmic.*` settings owner, `high_fps_fixes`, `launcher`, `capture_frame_path`, etc.).
- **L185–280:** Legacy setting aliases and default KBM bindings (`kDefaultKbmBinds`).
- **L412–610:** `OnConfigurePaths` / startup flow, `ApplySavedConfigDirect()` call, MetalFX Spatial `1080p -> 4K` defaults, and `metal_guest_` configuration.
- **L800–1060:** Guest-present & UI-present dispatch into `metal_backend_.PresentQuad(...)` and PPM frame capture hooks.
- **L1416–1640:** `ApplySavedConfigDirect()` — maps `~/Library/Application Support/cosmicR/config.toml` launcher preferences onto ReXGlue settings at `SettingLayer::kFile` without clobbering CLI/env overrides.

---

## 2. Settings & Launcher Wiring Checklist (8-File Chain)

When adding or modifying a user-facing setting, update every layer in order:

1. **Runtime cvar definition:** `src/native_metal_settings.h` (or `CosmicSettings` in `src/cosmic_destruct_app.h`).
2. **Typed product schema & definitions:** `src/product_settings.h` (`Field`, `Values`, `Definitions()`).
3. **Persistence, TOML/JSON serialization & CLI args:** `src/product_settings.cpp` (`Definitions`, equality, JSON dump/parse, `BuildLaunchArguments`).
4. **CLI/env lock detection & `kFile` helper:** `src/settings_launch_overrides.cpp` (`ApplySavedLaunchFlag`, `ExplicitLaunchLocks`).
5. **Launcher host baseline & locked fields:** `src/launcher_host.cpp`.
6. **ImGui fallback launcher UI:** `src/launcher_view.cpp`.
7. **WebKit HTML/JS launcher UI:** `src/launcher_webview.mm` (JSON state payload, JS controls, message handler).
8. **Direct-launch config bridge:** `ApplySavedConfigDirect()` in `src/cosmic_destruct_app.h`.

Verify every change with:
```sh
cmake --build out/build/mac-arm64-release --target product_settings_test
./out/build/mac-arm64-release/product_settings_test
```
