#pragma once

#include <atomic>
#include <climits>
#include <cstdint>
#include <string>

#include <rex/setting.h>
#include <rex/settings_registry.h>
#include <rex/types.h>
#if __has_include("gpu/xenos/xenos_settings.h")
#include "gpu/xenos/xenos_settings.h"
#define COSMIC_HAS_XENOS_SETTINGS 1
#endif

namespace cosmic::metal {

class NativeMetalSettings final : public rex::SettingOwner {
 public:
  NativeMetalSettings() : rex::SettingOwner("native_metal") {}

  // --- [App-Override: Visual / Asset] (changes app/renderer output on top of the game) ---
  REX_SETTING(std::string, texture_pack_dir, "",
              "[App-Override] Directory containing HD replacement <hash16>.dds (DX10 BC7) textures");
  REX_SETTING(std::string, texture_extra_pack_dir, "",
              "[App-Override] Optional secondary directory for extra HD replacement <hash16>.dds textures");
  REX_SETTING(std::string, texture_dump_dir, "",
              "[App-Override] Directory to dump unique decoded 2D guest textures as <hash16>.png");
  REX_SETTING(bool, half_res_lights, true,
              "[App-Override] Render deferred point-light accumulation pass at native 1x resolution when upscaling");
  REX_SETTING(bool, depth_aware_lights, true,
              "[App-Override] Reconstruct Balanced point lighting using full-resolution scene depth");
  REX_SETTING(bool, native_small_targets, false,
              "[App-Override] Keep small offscreen render targets (320x180) at native 1x resolution");
  REX_SETTING(rex::u32, shadow_scale, 0,
              "[App-Override] Shadow map (1024x1024 depth) scale override (0=auto up to 2x, 1=1x, 2=2x, 3=3x)");
  REX_SETTING(rex::u32, msaa, 0,
              "[App-Override] Native Metal MSAA override (0=auto, 1=1x, 2=2x, 4=4x)");
  REX_SETTING(bool, fxaa, false,
              "[App-Override] Apply FXAA 3.11 post-process anti-aliasing in PresentQuad");
  REX_SETTING(rex::u32, anisotropy, 16,
              "[App-Override] Forced anisotropic filtering level for linear mipmapped textures (0=guest, 1..16)");
  REX_SETTING(bool, metalfx, false,
              "[App-Override] Use Apple MetalFX Spatial Scaler (MTLFXSpatialScaler) in PresentQuad when upscaling to display/1440p");
  REX_SETTING(bool, metalfx_temporal, false,
              "[App-Override] Use Apple MetalFX Temporal Scaler (MTLFXTemporalScaler) with depth, Halton jitter, and camera motion vectors when MetalFX is enabled");
  REX_SETTING(rex::u32, cas_sharpness, 0,
              "[App-Override] Contrast Adaptive Sharpening strength in PresentQuad (0=off, 1..100)");
  REX_SETTING(bool, r8_upscale, true,
              "[App-Override] Upscale eligible k_8 (R8) UI/font textures 4x on GPU when render_scale > 1");

  // --- [App / Host] (architecture & disk cache) ---
  REX_SETTING(bool, standalone, false,
              "[App] Run Native Metal standalone without Xenos graphics driver");
  REX_SETTING(std::string, shader_cache_dir, "",
              "[App] Persistent disk cache for converted Metal shader libraries (empty = ~/Library/Caches/Papaya/metal_shaders)");

  // --- [App / Perf Plumbing] (internal Metal submission/memory/resolve optimizations) ---
  REX_SETTING(rex::u32, pacing_depth, 3,
              "[Perf] Maximum presentation command buffers in flight before AcquirePacing blocks (1..3)");
  REX_SETTING(bool, separate_present_queue, false,
              "[Experimental] Present async snapshots on a dedicated Metal command queue");
  REX_SETTING(bool, private_guest_textures, true,
              "[Perf] Upload static guest textures into MTLStorageModePrivate memory");
  REX_SETTING(bool, trust_dxt_write_watch, true,
              "[Perf] Trust physical memory write-watch invalidation for DXT textures");
  REX_SETTING(bool, direct_shader_upload, false,
              "[Perf] Fuse aligned Cosmic single-stage and dual-stage shader constant uploads");
  REX_SETTING(bool, vertex_write_watch_shadow, false,
              "[Diagnostic] Compare vertex write-watch predictions against ring bytes");
  REX_SETTING(bool, vertex_write_watch_fast_path, false,
              "[Diagnostic] Reuse watched vertex uploads without comparing clean bytes");
  REX_SETTING(bool, direct_state_cache, false,
              "[Experimental] Cache static vertex/index buffers in write-watched slabs and skip unchanged draw state/constants via dirty-register tracking");
  REX_SETTING(bool, memory_optimizations, false,
              "[Perf] Test bounded resolve offset caching, indexed memory ownership, and lean depth uploads");
  REX_SETTING(bool, compact_resolves, true,
              "[Perf] Use compact resolve regions when possible");
  REX_SETTING(bool, discard_before_full_clear, true,
              "[Perf] Discard render target contents before full clears");
  REX_SETTING(bool, compressed_resolves, true,
              "[Perf] Keep resolved textures in GPU-compressed storage");
  REX_SETTING(bool, defer_tiled_ram_scatter, true,
              "[Perf] Defer tiled resolve RAM scatter until needed");
  REX_SETTING(bool, swizzle_rb_resolves, true,
              "[Perf] Swizzle R/B channels on GPU during color resolves");
  REX_SETTING(bool, blit_depth_resolves, true,
              "[Perf] Use Metal blit encoder for compatible depth resolves");
  REX_SETTING(bool, mid_frame_kickoff, false,
              "[Perf] Kick off mid-frame command buffers");
  REX_SETTING(bool, small_constant_ring, false,
              "[Perf] Use smaller constant ring buffer size");
  REX_SETTING(bool, native_retirement, false,
              "[Perf] Retire guest GPU fences natively on the Metal executor");
  REX_SETTING(bool, elide_resolve_clear_materialization, true,
              "[Perf] Skip redundant EDRAM-alias and overwritten full-depth clear materializations before Resolve");
  REX_SETTING(rex::u32, retirement_delay_us, 0,
              "[Diagnostic] Delay guest fence publication after Metal completion, in microseconds");

  // --- [Diagnostic / Capture / Probe] (traces, probes, telemetry) ---
  REX_SETTING(bool, capture_gameplay_frame, false,
              "[Diag] Capture a GPU frame trace on the first gameplay frame");
  REX_SETTING(rex::u32, capture_gpu_frame_index, 0,
              "[Diag] Specific present frame index to capture into gameplay.gputrace (0=auto steady gameplay >=200 draws)");
  REX_SETTING(bool, capture_device, false,
              "[Diag] Capture at MTLDevice scope instead of MTLCommandQueue scope");
  REX_SETTING(bool, present_nearest, false,
              "[Diag] Use nearest-neighbor sampling in PresentQuad to expose upstream 720p fallbacks");
  REX_SETTING(bool, debug_unreplaced_magenta, false,
              "[Diag] Replace un-replaced HD-eligible 2D guest textures with solid magenta to verify replacement coverage");
  REX_SETTING(bool, hd_pack_sync, false,
              "[Diag] Synchronously load HD replacement textures on first encounter for deterministic verification");
  REX_SETTING(std::string, upscale_audit_path, "",
              "[Diag] Write JSON audit of render targets, resolves, present pass, texture hits/misses, viewports/scissors, and sampler LOD");
  REX_SETTING(rex::u32, scene_probe_frame, UINT32_MAX,
              "[Diag] Frame index to start scene probe capture");
  REX_SETTING(bool, scene_probe_require_depth, true,
              "[Diag] Require a depth surface before starting scene probe");
  REX_SETTING(bool, timing_trace, false,
              "[Diag] Enable detailed Native Metal timing trace");
  REX_SETTING(bool, observe_submissions, false,
              "[Diag] Log Native Metal submission cadence diagnostics");
};

inline std::atomic<uint32_t>& CommittedRetirementSeqAtomic() {
  static std::atomic<uint32_t> s_seq{0};
  return s_seq;
}
inline void RecordCommittedRetirementSeq(uint32_t seq) {
  CommittedRetirementSeqAtomic().store(seq, std::memory_order_release);
}
inline uint32_t LastCommittedRetirementSeq() {
  return CommittedRetirementSeqAtomic().load(std::memory_order_acquire);
}

inline NativeMetalSettings& GetNativeMetalSettings() {
  static NativeMetalSettings s_settings;
  return s_settings;
}

inline void RegisterNativeMetalSettings(rex::SettingsRegistry& registry) {
  static bool s_registered = false;
  if (s_registered) return;
  s_registered = true;
  auto& settings = GetNativeMetalSettings();
  (void)registry.Register(settings);
  for (rex::SettingBase* setting : settings.GetOwnedSettings()) {
    const std::string& full_name = setting->GetName();
    constexpr std::string_view kPrefix = "native_metal.";
    if (full_name.starts_with(kPrefix)) {
      std::string legacy = "native_metal_";
      legacy.append(full_name.substr(kPrefix.size()));
      registry.AddAlias(legacy, full_name);
    }
  }
}

inline bool GetXenosBoolSetting(std::string_view full_name, bool fallback) {
  auto found = REX_SETTINGS().Find(full_name);
  if (found.has_value() && found.value()) {
    const std::string text = found.value()->GetText();
    if (text == "true" || text == "1") return true;
    if (text == "false" || text == "0") return false;
  }
  return fallback;
}

#if defined(COSMIC_HAS_XENOS_SETTINGS)
// Unregistered XenosSettings instance for SDK helpers (DXBCShaderTranslator,
// draw_state::GetHostViewport) that require a const XenosSettings& without
// colliding with the active graphics driver's registered "gpu.xenos" owner.
class StandaloneXenosSettings final : public rex::gpu::XenosSettings {
 public:
  StandaloneXenosSettings() : rex::gpu::XenosSettings() {}
};

inline const rex::gpu::XenosSettings& GetXenosSettingsForMetal() {
  static StandaloneXenosSettings s_xenos_settings;
  return s_xenos_settings;
}
#endif

}  // namespace cosmic::metal
