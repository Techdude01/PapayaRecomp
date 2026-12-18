# Native Metal & Settings Code Map

Quick-lookup index for the largest Native Metal files, extracted modules, D3D9 oracle/bypass files, and the settings/launcher wiring chain. Check this map before reading whole source files.

## 1. Core Renderer & App File Index

### `src/native_metal_draw.mm` (4,040 lines) — Draw & Texture Execution
- Guest texture footprint hashing (`HashGuestTextureFootprint`), `CachedGuestTex` / `TexKey`, and physical write-watch range registration (`RegisterGuestMemoryRange`).
- `GuestTexture`, `PrepareResolvedSampling`, and `LoadGuestTexture` — decodes Xenos formats, resolves HD pack overrides, and crops/views GPU-resident resolved surfaces at host `render_scale`.
- `DecodeDmaIndices` / `DecodeDmaIndicesFast`, `ExecuteDraw` (draw-slot ring, sampler/anisotropy/LOD-bias setup, shader translation & PSO lookup, deferred clear merging, vertex/index upload, Metal encoding), and `ExecuteStencilDraw`.

**Extracted from `native_metal_draw.mm`:**
- `src/native_metal_pso_cache.h` (42 lines) / `src/native_metal_pso_cache.mm` (130 lines) — `PsoBinaryArchiveCache` (`MTLBinaryArchive` disk cache, `WarmupPsoBinaryArchive`, `FlushPsoBinaryArchive`).
- `src/native_metal_upscale_audit.h` (108 lines) / `src/native_metal_upscale_audit.cpp` (171 lines) — `UpscaleAuditState` (`--native_metal.upscale_audit_path` telemetry, pure C++).
- `src/native_metal_hd_pack.h` (72 lines) / `src/native_metal_hd_pack.mm` (437 lines) — BC/PNG decode helpers, DX10 BC7 `<hash16>.dds` loader, and `HdPackAsyncLoader`.
- `src/native_metal_index_decode.h` (13 lines) / `src/native_metal_index_decode.cpp` (108 lines) — pure C++ `DecodeDmaIndexData`.
- `src/native_metal_tex_upscale.h` (18 lines) / `src/native_metal_tex_upscale.mm` (128 lines) — `UpscaleR8UiTexture4x` (4× compute upscaler for eligible `k_8` / `R8` UI & font textures + mipmap generation).

### `src/native_metal_guest.mm` (2,660 lines) — Guest Command Executor & EDRAM Resolves
- **Extracted:** `src/native_metal_guest_helpers.h` (188 lines) / `src/native_metal_guest_helpers.mm` (183 lines) — `ScalarDirtyBit`, `BuildScalarDirtyMask`, `MarkRegisterRangeDirty`, `ApplyRecordTracked`, `Halton`, `Invert4x4`, `Mul4x4ColMajor`, `SwapForEndian`, `ComputeShadowMapScale`, `ComputeSurfaceScale`, `ComputeEffectiveMaxMsaaEnum`, `ComputeEffectiveSurface`, and half-res shader strings.
- `GuestExecutor::Impl` write-watch application (`ApplyCpuWrites`), `.gputrace` frame capture control (`AdvanceGpuCapture`), and register dirty-range tracking (`MarkRegisterRangeDirty`, `ApplyRecordTracked`).
- `SurfaceScale` — special scaling rules (`1024×1024` depth shadow maps via `shadow_scale`; `320×180` offscreen targets at `1×` when `native_small_targets = true`).
- `UpsampleLighting` & `PrepareHalfResLightPass` — `depth_aware_lights` bilateral depth reconstruction and half-res depth/color pass setup.
- `ExportCensus`, `FlushTiming`, `WriteResult`, `WriteTiming` (`gpu-census.jsonl`, timing JSON).
- GPU-resident `ResolvedTexture` table, `InvalidateResolvedCpuWrite`, `ArmResolvedWriteWatch`, `RetainResolved` / `RetainResolvedDepth`.
- `Draw` — routes stencil vs color draws and handles **Balanced lighting (`half_res_lights`)** interception on deferred point-light pixel shader hashes (`0xcb6752c391db721f`, `0x3cc2a52f0a5cb063`).
- `ResolveColor` & `ResolveDepth` — GPU color/depth resolves, R/B swizzling, compressed resolves, and deferred guest RAM scatter.

### `src/native_metal_backend.mm` (1,706 lines) — Presentation, Scaling & Post-Processing
- `Backend::Impl` ring slots (`kSlotCount`), event-synchronized dedicated presentation queue, and frame-pacing credits (`AcquirePacing`, `ReleasePacing`).
- `Backend::Initialize`, `Backend::Resize`, `Backend::ClearPresent`.
- `Backend::PresentQuad` — MetalFX Spatial (`MTLFXSpatialScaler`) & Temporal (`MTLFXTemporalScaler`), FXAA 3.11 luma-edge shader, 5-tap FidelityFX CAS sharpening, gamma/swizzle, and `CAMetalLayer` drawable presentation.
- **Extracted:** `src/native_metal_present_shaders.h` (232 lines) — `TemporalMvParams`, `kPresentQuadMsl`, and `kTemporalMvMsl`.

### `src/launcher_webview.mm` (737 lines) — WebKit Launcher UI
- **Extracted:** `src/launcher_html.inc` (707 lines) — `kLauncherHtml` raw string literal.
- **Extracted:** `src/launcher_hd_scan.h` (22 lines) / `src/launcher_hd_scan.cpp` (38 lines) — pure C++ `HdUiState` and `ScanHdTextureCounts`.

### `src/cosmic_destruct_app.h` (227 lines) / `src/cosmic_destruct_app.cpp` (1,869 lines) — App Lifecycle, Config & Presentation Loop
- `CosmicSettings` (`cosmic.*` settings owner, `high_fps_fixes`, `launcher`, `capture_frame_path`, etc.).
- Legacy setting aliases and default KBM bindings (`kDefaultKbmBinds`).
- `OnConfigurePaths` / startup flow, `ApplySavedConfigDirect()` call, MetalFX Spatial `1080p -> 4K` defaults, and `metal_guest_` configuration.
- Guest-present & UI-present dispatch into `metal_backend_.PresentQuad(...)` and PPM frame capture hooks.
- `ApplySavedConfigDirect()` — maps `~/Library/Application Support/cosmicR/config.toml` launcher preferences onto ReXGlue settings at `SettingLayer::kFile` without clobbering CLI/env overrides.

### Additional Active Renderer & Direct D3D9 Files
- `src/native_metal_msl_translator.cpp` (1,786 lines) — Direct Xenos microcode → Metal Shading Language (MSL) translator.
- `src/native_metal_oracle.mm` (898 lines) — Native Metal oracle/timing telemetry export.
- `src/d3d9_direct.cpp` (646 lines) — Experimental Phase 1–2 direct D3D9 intercept bypass (`--cosmic.direct_d3d9`).
- `src/d3d9_oracle.cpp` (363 lines) — Experimental Phase 0 direct D3D9 parity oracle (`--cosmic.d3d9_oracle`, verified via `tools/verify-d3d9-oracle`).
- `src/native_metal_recipes.inc` (275 lines) — PSO/shader recipe definitions.
- `src/native_metal_warmup_impl.h` (219 lines) — Shared pipeline warmup implementation.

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
