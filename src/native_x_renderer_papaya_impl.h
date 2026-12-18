// cosmic_destruct - Ben 10 XDK D3D Hooks & Profile Implementation

#include "native_x_renderer_ben10.h"
// Shared Papaya XDK D3D hook implementation included by per-game TUs.
#include "native_metal_settings.h"
#include "native_metal_fence.h"

#include <rex/logging/log_category.h>
#include <rex/kernel/object/kernel_thread.h>
#include <rex/ppc/context.h>
#include <rex/ppc/hook.h>

#include <native_x_renderer/hooks.h>
#include <native_x_renderer/native_x_renderer.h>
#include "renderer.h"

#include <atomic>
#include <cstring>
#include <mutex>
#include <vector>

namespace PAPAYA_NXR_NAMESPACE {
using cosmic_destruct::Ben10DeviceOffsets;
using cosmic_destruct::ReadGuestU32;

static std::atomic<bool> g_hooks_active{false};

struct HookTelemetry {
  std::atomic<uint64_t> tiling_begin{0}, tiling_end{0};
  std::atomic<uint64_t> kick_segment{0};
  std::atomic<uint64_t> new_segment{0};
  std::atomic<uint64_t> draw_indexed_up{0};
  std::atomic<uint64_t> draw_vertices{0};
  std::atomic<uint64_t> draw_indexed{0};
  std::atomic<uint64_t> set_render_target{0};
  std::atomic<uint64_t> set_depth_stencil{0};
  std::atomic<uint64_t> resolve{0};
  std::atomic<uint64_t> clear{0};
  std::atomic<uint64_t> clear_f{0};
  std::atomic<uint64_t> set_viewport{0};
  std::atomic<uint64_t> set_scissor{0};
  std::atomic<uint64_t> set_vertex_shader{0};
  std::atomic<uint64_t> set_pixel_shader{0};
  std::atomic<uint64_t> set_vs_constant_f{0};
  std::atomic<uint64_t> set_ps_constant_f{0};
  std::atomic<uint64_t> set_stream_source{0};
  std::atomic<uint64_t> set_indices{0};
  std::atomic<uint64_t> set_texture{0};
  std::atomic<uint64_t> set_sampler_state{0};
  std::atomic<uint64_t> swap{0};
  std::atomic<uint64_t> present{0};
  std::atomic<uint64_t> retirement_built{0};
  std::atomic<uint64_t> segment_submits{0};
  std::atomic<uint64_t> segment_submits_with_retirement{0};
  std::atomic<uint64_t> segment_submits_nested{0};
  std::atomic<uint64_t> segment_ring_wraps{0};
};

static HookTelemetry g_telemetry;

inline uint32_t GuestVaToPhys(uint32_t va) {
  return (va & 0x1FFFFFFFu) + ((((va >> 20) & 0xFFFu) + 512u) & 0x1000u);
}

inline void WriteGuestU32(uint8_t* base, uint32_t guest_addr, uint32_t value) {
  uint32_t be = __builtin_bswap32(value);
  std::memcpy(rex::memory::GuestPtr<uint8_t*>(base, guest_addr), &be, sizeof(be));
}

struct PendingRetirement {
  uint32_t pkt1_va = 0;
  uint32_t pkt1_phys = 0;
  uint32_t pkt2_va = 0;
  uint32_t pkt2_phys = 0;
  uint32_t progress_dest_raw = 0;
  uint32_t progress_val = 0;
  uint32_t seq_dest_raw = 0;
  uint32_t seq_val = 0;
  uint32_t caller_lr = 0;
};

static std::mutex g_retirement_mutex;
static std::vector<PendingRetirement> g_pending_retirements;
static std::atomic<uint64_t> g_next_submit_id{0};
static std::atomic<uint32_t> g_last_ring_wptr{0};
static std::atomic<uint32_t> g_segment_kick_epoch{0};
static thread_local uint32_t g_nxr_hook_depth = 0;
static thread_local bool g_in_present_body = false;

const native_x_renderer::Profile& PAPAYA_NXR_PROFILE_FN() {
  static const native_x_renderer::Profile profile = [] {
    native_x_renderer::Profile p;
    p.game = PAPAYA_NXR_GAME_NAME;
    p.xdk_version = PAPAYA_NXR_XDK_VERSION;
    p.output_width = 1280;
    p.output_height = 720;
    // FSR 3.1 auto-views (D119): caller of the finished-scene resolve. Telemetry shows
    // 82433720 is the dominant whole-surface caller (8637 vs ~150 each for tile resolves
    // 82487A14/824879E4 which carry srcRect). Verify via startup log.
    p.upscale_resolve_caller = PAPAYA_NXR_UPSCALE_CALLER;
    // Scene copy caller (D41/D65): same dominant caller; without this the renderer
    // logs "antialiasing: off, the game's profile names no scene resolve" (renderer.cpp:2446).
    p.scene_resolve_caller = PAPAYA_NXR_SCENE_CALLER;

    // Device layout offsets
    p.device.vs_constants_dirty = Ben10DeviceOffsets::kVsConstantsDirty;
    p.device.ps_constants_dirty = Ben10DeviceOffsets::kPsConstantsDirty;
    p.device.fetch_constants_dirty = Ben10DeviceOffsets::kGroupDirty1;  // +24
    p.device.fetch_dirty_slot0_bit = 63;
    p.device.command_buffer_write = Ben10DeviceOffsets::kCommandBufferWrite;
    p.device.fetch_constants = Ben10DeviceOffsets::kFetchConstants;
    p.device.vs_float_constants = Ben10DeviceOffsets::kVsFloatConstants;
    p.device.ps_float_constants = Ben10DeviceOffsets::kPsFloatConstants;
    p.device.bool_loop_constants = Ben10DeviceOffsets::kBoolLoopConstants;

    // Register groups (8 contiguous banks in Ben 10 XDK shadow)
    p.device.register_groups[0] = {Ben10DeviceOffsets::kRegGroup2000, 0x2000, 19};
    p.device.register_groups[1] = {Ben10DeviceOffsets::kRegGroup2100, 0x2100, 21};
    p.device.register_groups[2] = {Ben10DeviceOffsets::kRegGroup2180, 0x2180, 5};
    p.device.register_groups[3] = {Ben10DeviceOffsets::kRegGroup2200, 0x2200, 12};
    p.device.register_groups[4] = {Ben10DeviceOffsets::kRegGroup2280, 0x2280, 21};
    p.device.register_groups[5] = {Ben10DeviceOffsets::kRegGroup2300, 0x2300, 38};
    p.device.register_groups[6] = {Ben10DeviceOffsets::kRegGroup2380, 0x2380, 8};
    p.device.register_groups[7] = {Ben10DeviceOffsets::kBoolLoopConstants, 0x4900, 1};

    p.device.fence_counter = Ben10DeviceOffsets::kFenceCounter;
    p.device.write_back_block = Ben10DeviceOffsets::kWriteBackBlock;
    p.device.flags = Ben10DeviceOffsets::kFlags;
    p.device.index_buffer = (Ben10DeviceOffsets::kIndexBuffer + PAPAYA_NXR_POST_FLAGS_DELTA);
    p.device.render_targets = (Ben10DeviceOffsets::kRenderTargets + PAPAYA_NXR_POST_FLAGS_DELTA);
    p.device.depth_stencil = (Ben10DeviceOffsets::kDepthStencil + PAPAYA_NXR_POST_FLAGS_DELTA);
    p.device.vertex_buffers = (Ben10DeviceOffsets::kVertexBuffers + PAPAYA_NXR_POST_FLAGS_DELTA);
    p.device.textures = (Ben10DeviceOffsets::kTextures + PAPAYA_NXR_POST_FLAGS_DELTA);
    p.device.viewport = (Ben10DeviceOffsets::kViewport + PAPAYA_NXR_POST_FLAGS_DELTA);
    p.device.pixel_shader = (Ben10DeviceOffsets::kPixelShader + PAPAYA_NXR_POST_FLAGS_DELTA);
    p.device.vertex_shader = (Ben10DeviceOffsets::kVertexShader + PAPAYA_NXR_POST_FLAGS_DELTA);
    p.device.inline_draw_end = native_x_renderer::kUnknown;

    // Object layout offsets
    // sub_824846E0 reads the texture fetch words at +28, +32, ..., +48.
    p.objects.texture_fetch = 28;
    p.objects.surface_info = 24;
    p.objects.surface_color_depth_info = 28;
    p.objects.surface_size = 36;
    p.objects.surface_width_minus_one = {18, 14};
    p.objects.surface_height_minus_one = {3, 15};
    p.objects.buffer_address = 24;
    p.objects.buffer_size = 28;

    return p;
  }();
  return profile;
}

void PAPAYA_NXR_SET_ACTIVE_FN(bool active) {
  g_hooks_active.store(active, std::memory_order_relaxed);
  REXLOG_INFO("[BEN10_D3D_HOOKS] Active state set to: {}", active);
  if (active) {
    static std::atomic<bool> atexit_registered{false};
    if (!atexit_registered.exchange(true)) {
      std::atexit(PAPAYA_NXR_PRINT_TELEM_FN);
    }
  }
}

bool PAPAYA_NXR_ARE_ACTIVE_FN() {
  return g_hooks_active.load(std::memory_order_relaxed);
}

void PAPAYA_NXR_PRINT_TELEM_FN() {
  REXLOG_INFO("=== Ben 10 D3D Interception Telemetry ===");
  REXLOG_INFO("  DrawVerticesUP        (0x82480B08): {}", g_telemetry.draw_indexed_up.load());
  REXLOG_INFO("  DrawVertices          (0x82480B50): {}", g_telemetry.draw_vertices.load());
  REXLOG_INFO("  DrawIndexedVertices   (0x82480F40): {}", g_telemetry.draw_indexed.load());
  REXLOG_INFO("  SetRenderTarget       (0x82480040): {}", g_telemetry.set_render_target.load());
  REXLOG_INFO("  SetDepthStencilSurface(0x82480390): {}", g_telemetry.set_depth_stencil.load());
  REXLOG_INFO("  Resolve               (0x82489AC8): {}", g_telemetry.resolve.load());
  REXLOG_INFO("  Clear                 (0x82489238): {}", g_telemetry.clear.load());
  REXLOG_INFO("  ClearF                (0x82489110): {}", g_telemetry.clear_f.load());
  REXLOG_INFO("  SetViewport           (0x8247FCA8): {}", g_telemetry.set_viewport.load());
  REXLOG_INFO("  SetScissorRect        (0x8247FF00): {}", g_telemetry.set_scissor.load());
  REXLOG_INFO("  SetVertexShader       (0x8247B2E8): {}", g_telemetry.set_vertex_shader.load());
  REXLOG_INFO("  SetPixelShader        (0x8247B128): {}", g_telemetry.set_pixel_shader.load());
  REXLOG_INFO("  SetVSConstantF        (0x8247AF40): {}", g_telemetry.set_vs_constant_f.load());
  REXLOG_INFO("  SetPSConstantF        (0x8247B018): {}", g_telemetry.set_ps_constant_f.load());
  REXLOG_INFO("  SetStreamSource       (0x8247F700): {}", g_telemetry.set_stream_source.load());
  REXLOG_INFO("  SetIndices            (0x8247F8A8): {}", g_telemetry.set_indices.load());
  REXLOG_INFO("  SetTexture            (0x824846E0): {}", g_telemetry.set_texture.load());
  REXLOG_INFO("  SetSamplerState       (0x8247F028): {}", g_telemetry.set_sampler_state.load());
  REXLOG_INFO("  Swap/Flush            (0x82486A88): {}", g_telemetry.swap.load());
  REXLOG_INFO("  Present               (0x8248B2F0): {}", g_telemetry.present.load());
  REXLOG_INFO("=========================================");
#ifdef PAPAYA_PRINT_DIRECT_STATS
  PAPAYA_PRINT_DIRECT_STATS();
#endif
}

}  // namespace PAPAYA_NXR_NAMESPACE

using namespace PAPAYA_NXR_NAMESPACE;
using cosmic_destruct::Ben10DeviceOffsets;
using cosmic_destruct::ReadGuestU32;

#define PAPAYA_CONCAT_IMPL(a, b) a##b
#define PAPAYA_CONCAT(a, b) PAPAYA_CONCAT_IMPL(a, b)
#define PAPAYA_SUB(addr) PAPAYA_CONCAT(sub_, addr)
#define PAPAYA_IMP_SUB(addr) PAPAYA_CONCAT(__imp__sub_, addr)

#ifndef PAPAYA_OBSERVE_ENTRY
#define PAPAYA_OBSERVE_ENTRY(call_id) ((void)0)
#define PAPAYA_TEXTURE_CHECK(call_id) ((void)0)
#endif
#ifndef PAPAYA_TRY_DIRECT_DRAW
#define PAPAYA_TRY_DIRECT_DRAW(call_id) false
#define PAPAYA_TRY_DIRECT_SETTER(call_id) false
#define PAPAYA_TRY_DIRECT_CONST(pixel, ctx, base) cosmic_destruct::UploadConstants<(pixel)>((ctx), (base))
#define PAPAYA_NOTE_TILING_BEGIN() ((void)0)
#define PAPAYA_NOTE_TILING_END() ((void)0)
#define PAPAYA_NOTE_SHADOW_MUTATION() ((void)0)
#define PAPAYA_FLUSH_DIRECT_STATS() ((void)0)
#define PAPAYA_PRINT_DIRECT_STATS() ((void)0)
#define PAPAYA_FINISH_DIRECT_FALLBACK(call_id, saved_dev) ((void)0)
#endif

#define BEN10_TELEM_HOOK(address, name, telemetry_counter, on_enter_action)        \
  REX_EXTERN(PAPAYA_IMP_SUB(address));                                             \
  REX_HOOK_RAW(PAPAYA_SUB(address)) {                                                    \
    const bool telem_active = g_hooks_active.load(std::memory_order_relaxed);       \
    if (telem_active) {                                                            \
      uint64_t count = telemetry_counter.fetch_add(1, std::memory_order_relaxed);  \
      on_enter_action;                                                             \
    }                                                                              \
    PAPAYA_IMP_SUB(address)(ctx, base);                                               \
  }

// Hook dispatcher bridging Ben 10 D3D calls to NativeXRenderer while preserving original PPC guest execution
#define BEN10_NXR_HOOK(address, call_id, telemetry_counter, on_enter_action)       \
  REX_EXTERN(PAPAYA_IMP_SUB(address));                                             \
  REX_HOOK_RAW(PAPAYA_SUB(address)) {                                                    \
    PAPAYA_OBSERVE_ENTRY(call_id);                                                  \
    const bool nxr_active = ::native_x_renderer::detail::g_hooks_active;           \
    const bool telem_active = g_hooks_active.load(std::memory_order_relaxed);       \
    if (!nxr_active && !telem_active) [[likely]] {                                 \
      PAPAYA_IMP_SUB(address)(ctx, base);                                             \
      return;                                                                      \
    }                                                                              \
    if (telem_active) {                                                            \
      uint64_t count = telemetry_counter.fetch_add(1, std::memory_order_relaxed);  \
      on_enter_action;                                                             \
    }                                                                              \
    uint32_t direct_saved_dev = 0;                                                  \
    if (nxr_active) {                                                              \
      if constexpr (::native_x_renderer::Call::k##call_id == ::native_x_renderer::Call::kDrawIndexedVertices || \
                    ::native_x_renderer::Call::k##call_id == ::native_x_renderer::Call::kDrawVertices || \
                    ::native_x_renderer::Call::k##call_id == ::native_x_renderer::Call::kDrawVerticesUP) { \
        direct_saved_dev = ctx.r3.u32;                                             \
        if (g_nxr_hook_depth == 0 && PAPAYA_TRY_DIRECT_DRAW(call_id)) return;       \
      } else if constexpr (::native_x_renderer::Call::k##call_id == ::native_x_renderer::Call::kBeginTiling) { \
        PAPAYA_NOTE_TILING_BEGIN();                                                 \
      } else {                                                                      \
        PAPAYA_NOTE_SHADOW_MUTATION();                                              \
      }                                                                             \
      ++g_nxr_hook_depth;                                                          \
      ::native_x_renderer::detail::Enter(::native_x_renderer::Call::k##call_id, ctx, base); \
    }                                                                              \
    PAPAYA_IMP_SUB(address)(ctx, base);                                               \
    if (nxr_active) {                                                              \
      ::native_x_renderer::detail::Leave(::native_x_renderer::Call::k##call_id, ctx, base); \
      if constexpr (::native_x_renderer::Call::k##call_id == ::native_x_renderer::Call::kDrawIndexedVertices || \
                    ::native_x_renderer::Call::k##call_id == ::native_x_renderer::Call::kDrawVertices || \
                    ::native_x_renderer::Call::k##call_id == ::native_x_renderer::Call::kDrawVerticesUP) { \
        if (g_nxr_hook_depth == 1) PAPAYA_FINISH_DIRECT_FALLBACK(call_id, direct_saved_dev); \
      }                                                                             \
      --g_nxr_hook_depth;                                                          \
    }                                                                              \
  }

// Only Cosmic Destruction has verified register and shadow layouts for these setters.
template <::native_x_renderer::Call call>
[[gnu::always_inline]] static inline bool TryConstantUpload(PPCContext& ctx, uint8_t* base) {
#if defined(PAPAYA_FAST_CONSTANT_UPLOAD)
  using Call = ::native_x_renderer::Call;
  static_assert(call == Call::kSetVertexShaderConstantF || call == Call::kSetPixelShaderConstantF);
  return PAPAYA_TRY_DIRECT_CONST(call == Call::kSetPixelShaderConstantF, ctx, base);
#else
  return false;
#endif
}

// Keep setter instrumentation out of ThinLTO's inlined upload
// sites. Pass both flags through so the decision uses one snapshot per call.
#define BEN10_NXR_PURE_SHADOW_HOOK(address, call_id, telemetry_counter, on_enter_action) \
  REX_EXTERN(PAPAYA_IMP_SUB(address));                                                   \
  [[gnu::noinline]] static void Tracked##call_id(PPCContext& ctx, uint8_t* base,         \
                                                 bool full_track, bool telem_active) {    \
    if (telem_active) {                                                                  \
      uint64_t count = telemetry_counter.fetch_add(1, std::memory_order_relaxed);        \
      on_enter_action;                                                                   \
    }                                                                                    \
    if (full_track) {                                                                    \
      ++g_nxr_hook_depth;                                                                \
      ::native_x_renderer::detail::Enter(::native_x_renderer::Call::k##call_id, ctx, base); \
    }                                                                                    \
    PAPAYA_IMP_SUB(address)(ctx, base);                                                  \
    if (full_track) {                                                                    \
      ::native_x_renderer::detail::Leave(::native_x_renderer::Call::k##call_id, ctx, base); \
      --g_nxr_hook_depth;                                                                \
    }                                                                                    \
  }                                                                                       \
  REX_HOOK_RAW(PAPAYA_SUB(address)) {                                                     \
    PAPAYA_OBSERVE_ENTRY(call_id);                                                  \
    const bool full_track = ::native_x_renderer::detail::g_track_shadow_setters;          \
    const bool telem_active = g_hooks_active.load(std::memory_order_relaxed);             \
    if (!full_track && !telem_active) [[likely]] {                                        \
      if (TryConstantUpload<::native_x_renderer::Call::k##call_id>(ctx, base)) return;    \
      PAPAYA_IMP_SUB(address)(ctx, base);                                                 \
      return;                                                                             \
    }                                                                                     \
    Tracked##call_id(ctx, base, full_track, telem_active);                               \
  }

// Fast-path for D3D setters that write the device shadow and almost never emit PM4 packets.
// Checks command_buffer_write before/after the guest call; only invokes StateTracker if packets were written.
#define BEN10_NXR_SETTER_HOOK(address, call_id, telemetry_counter, on_enter_action)      \
  REX_EXTERN(PAPAYA_IMP_SUB(address));                                                   \
  REX_HOOK_RAW(PAPAYA_SUB(address)) {                                                    \
    PAPAYA_TEXTURE_CHECK(call_id);                                                  \
    PAPAYA_OBSERVE_ENTRY(call_id);                                                  \
    const bool nxr_active = ::native_x_renderer::detail::g_hooks_active;                 \
    const bool telem_active = g_hooks_active.load(std::memory_order_relaxed);            \
    if (!nxr_active && !telem_active) [[likely]] {                                       \
      PAPAYA_IMP_SUB(address)(ctx, base);                                                \
      return;                                                                            \
    }                                                                                    \
    if (nxr_active && !::native_x_renderer::detail::g_track_shadow_setters &&            \
        !telem_active && ::native_x_renderer::detail::g_tracker_initialized) [[likely]] { \
      if (g_nxr_hook_depth == 0 && PAPAYA_TRY_DIRECT_SETTER(call_id)) return;            \
      const uint32_t dev = ctx.r3.u32;                                                   \
      const uint32_t wp_before =                                                         \
          ReadGuestU32(base, dev + Ben10DeviceOffsets::kCommandBufferWrite);             \
      const uint32_t kick_before = g_segment_kick_epoch.load(std::memory_order_relaxed); \
      PAPAYA_IMP_SUB(address)(ctx, base);                                                \
      const uint32_t wp_after =                                                          \
          ReadGuestU32(base, dev + Ben10DeviceOffsets::kCommandBufferWrite);             \
      if (wp_after == wp_before &&                                                       \
          g_segment_kick_epoch.load(std::memory_order_relaxed) == kick_before) [[likely]] { \
        return;                                                                          \
      }                                                                                  \
      if (g_nxr_hook_depth == 0) {                                                       \
        ::native_x_renderer::detail::TrackSetterPackets(                                 \
            ::native_x_renderer::Call::k##call_id, dev, wp_before + 4, wp_after + 4, base); \
      }                                                                                  \
      return;                                                                            \
    }                                                                                    \
    if (telem_active) {                                                                  \
      uint64_t count = telemetry_counter.fetch_add(1, std::memory_order_relaxed);        \
      on_enter_action;                                                                   \
    }                                                                                    \
    if (nxr_active) {                                                                    \
      ++g_nxr_hook_depth;                                                                \
      ::native_x_renderer::detail::Enter(::native_x_renderer::Call::k##call_id, ctx, base); \
    }                                                                                    \
    PAPAYA_IMP_SUB(address)(ctx, base);                                                  \
    if (nxr_active) {                                                                    \
      ::native_x_renderer::detail::Leave(::native_x_renderer::Call::k##call_id, ctx, base); \
      --g_nxr_hook_depth;                                                                \
    }                                                                                    \
  }

// 1. DrawIndexedVerticesUP (0x82480670)
BEN10_NXR_HOOK(PAPAYA_ADDR_BEGIN_TILING, BeginTiling, g_telemetry.tiling_begin, {
  if (count < 8 || count % 300 == 0)
    REXLOG_INFO("[NXR_TILE_BEGIN] n={} dev={:08X} flags={:08X} count={} rects={:08X}",
                count + 1, ctx.r3.u32, ctx.r4.u32, ctx.r5.u32, ctx.r6.u32);
})
// EndTiling itself calls Resolve once per tile. Keep those calls top-level for
// the tracker, then close the host tiled pass after the original function.
REX_EXTERN(PAPAYA_IMP_SUB(PAPAYA_ADDR_END_TILING));
REX_HOOK_RAW(PAPAYA_SUB(PAPAYA_ADDR_END_TILING)) {
  const bool active = ::native_x_renderer::detail::g_hooks_active;
  auto saved = ctx;
  if (g_hooks_active.load(std::memory_order_relaxed)) {
    auto count = g_telemetry.tiling_end.fetch_add(1, std::memory_order_relaxed);
    if (count < 8 || count % 300 == 0)
      REXLOG_INFO("[NXR_TILE_END] n={} dev={:08X} flags={:08X} rects={:08X} dest={:08X}",
                  count + 1, ctx.r3.u32, ctx.r4.u32, ctx.r5.u32, ctx.r6.u32);
  }
  PAPAYA_IMP_SUB(PAPAYA_ADDR_END_TILING)(ctx, base);
  if (active) {
    // The guest already performed its destination resolves above.
    saved.r6.u32 = 0;
    ::native_x_renderer::detail::Enter(::native_x_renderer::Call::kEndTiling, saved, base);
    ::native_x_renderer::detail::Leave(::native_x_renderer::Call::kEndTiling, saved, base);
    PAPAYA_NOTE_TILING_END();
  }
}
// Draw calls invoke this on crossing device+56; it flushes the old segment
// and returns the new device+48 write pointer.
REX_EXTERN(PAPAYA_IMP_SUB(PAPAYA_ADDR_KICK_SEGMENT));
REX_HOOK_RAW(PAPAYA_SUB(PAPAYA_ADDR_KICK_SEGMENT)) {
  const bool nxr_active = ::native_x_renderer::detail::g_hooks_active;
  const bool telem_active = g_hooks_active.load(std::memory_order_relaxed);
  if (!nxr_active && !telem_active) [[likely]] {
    PAPAYA_IMP_SUB(PAPAYA_ADDR_KICK_SEGMENT)(ctx, base);
    return;
  }
  g_segment_kick_epoch.fetch_add(1, std::memory_order_relaxed);
  if (telem_active) {
    uint64_t count = g_telemetry.kick_segment.fetch_add(1, std::memory_order_relaxed);
    if (count < 5) REXLOG_INFO("[D3D_HOOK] KickSegment #{} dev={:08X}", count + 1, ctx.r3.u32);
  }
  if (nxr_active) {
    ++g_nxr_hook_depth;
    ::native_x_renderer::detail::Enter(::native_x_renderer::Call::kKickSegment, ctx, base);
  }
  PAPAYA_IMP_SUB(PAPAYA_ADDR_KICK_SEGMENT)(ctx, base);
  if (nxr_active) {
    ::native_x_renderer::detail::Leave(::native_x_renderer::Call::kKickSegment, ctx, base);
    --g_nxr_hook_depth;
  }
}
// Allocates the segment and updates the device's write pointer and limits.
REX_EXTERN(PAPAYA_IMP_SUB(PAPAYA_ADDR_NEW_SEGMENT));
REX_HOOK_RAW(PAPAYA_SUB(PAPAYA_ADDR_NEW_SEGMENT)) {
  const bool nxr_active = ::native_x_renderer::detail::g_hooks_active;
  const bool telem_active = g_hooks_active.load(std::memory_order_relaxed);
  if (!nxr_active && !telem_active) [[likely]] {
    PAPAYA_IMP_SUB(PAPAYA_ADDR_NEW_SEGMENT)(ctx, base);
    return;
  }
  g_segment_kick_epoch.fetch_add(1, std::memory_order_relaxed);
  if (telem_active) {
    uint64_t count = g_telemetry.new_segment.fetch_add(1, std::memory_order_relaxed);
    if (count < 5) REXLOG_INFO("[D3D_HOOK] NewSegment #{} dev={:08X} dwords={}", count + 1, ctx.r3.u32, ctx.r4.u32);
  }
  if (nxr_active) {
    ++g_nxr_hook_depth;
    ::native_x_renderer::detail::Enter(::native_x_renderer::Call::kNewSegment, ctx, base);
  }
  PAPAYA_IMP_SUB(PAPAYA_ADDR_NEW_SEGMENT)(ctx, base);
  if (nxr_active) {
    ::native_x_renderer::detail::Leave(::native_x_renderer::Call::kNewSegment, ctx, base);
    --g_nxr_hook_depth;
  }
}

// 82480670 begins an inline draw and returns a buffer; 82480B08 copies the
// caller's vertices into it and commits the command buffer afterwards.
BEN10_NXR_HOOK(PAPAYA_ADDR_DRAW_VERTICES_UP, DrawVerticesUP, g_telemetry.draw_indexed_up, {
  if (count < 10 || (count % 500 == 0)) {
    uint32_t dev = ctx.r3.u32;
    uint32_t vs = ReadGuestU32(base, dev + (Ben10DeviceOffsets::kVertexShader + PAPAYA_NXR_POST_FLAGS_DELTA));
    uint32_t ps = ReadGuestU32(base, dev + (Ben10DeviceOffsets::kPixelShader + PAPAYA_NXR_POST_FLAGS_DELTA));
    REXLOG_INFO("[D3D_HOOK] DrawVerticesUP #{} prim={} count={} dev={:08X} vs={:08X} ps={:08X}",
                count + 1, ctx.r4.u32, ctx.r5.u32, dev, vs, ps);
  }
})

// 2. DrawVertices (0x82480B50)
BEN10_NXR_HOOK(PAPAYA_ADDR_DRAW_VERTICES, DrawVertices, g_telemetry.draw_vertices, {
  if (count < 10 || (count % 500 == 0)) {
    uint32_t dev = ctx.r3.u32;
    uint32_t vs = ReadGuestU32(base, dev + (Ben10DeviceOffsets::kVertexShader + PAPAYA_NXR_POST_FLAGS_DELTA));
    uint32_t ps = ReadGuestU32(base, dev + (Ben10DeviceOffsets::kPixelShader + PAPAYA_NXR_POST_FLAGS_DELTA));
    REXLOG_INFO("[D3D_HOOK] DrawVertices #{} prim={} count={} dev={:08X} vs={:08X} ps={:08X}",
                count + 1, ctx.r4.u32, ctx.r5.u32, dev, vs, ps);
  }
})

// 3. DrawIndexedVertices (0x82480F40)
BEN10_NXR_HOOK(PAPAYA_ADDR_DRAW_INDEXED_VERTICES, DrawIndexedVertices, g_telemetry.draw_indexed, {
  if (count < 10 || (count % 500 == 0)) {
    uint32_t dev = ctx.r3.u32;
    uint32_t vs = ReadGuestU32(base, dev + (Ben10DeviceOffsets::kVertexShader + PAPAYA_NXR_POST_FLAGS_DELTA));
    uint32_t ps = ReadGuestU32(base, dev + (Ben10DeviceOffsets::kPixelShader + PAPAYA_NXR_POST_FLAGS_DELTA));
    REXLOG_INFO("[D3D_HOOK] DrawIndexed #{} prim={} count={} dev={:08X} vs={:08X} ps={:08X}",
                count + 1, ctx.r4.u32, ctx.r5.u32, dev, vs, ps);
  }
})

// 4. SetRenderTarget (0x82480040) — infrequent (~10/frame) and may write window/scissor packets across a segment kick.
BEN10_NXR_HOOK(PAPAYA_ADDR_SET_RENDER_TARGET, SetRenderTarget, g_telemetry.set_render_target, {
  if (count < 10 || (count % 500 == 0)) {
    REXLOG_INFO("[D3D_HOOK] SetRenderTarget #{} dev={:08X} idx={} surface={:08X}",
                count + 1, ctx.r3.u32, ctx.r4.u32, ctx.r5.u32);
  }
})

// 5. SetDepthStencilSurface (0x82480390) — infrequent and may write packets across a segment kick.
BEN10_NXR_HOOK(PAPAYA_ADDR_SET_DEPTH_STENCIL, SetDepthStencilSurface, g_telemetry.set_depth_stencil, {
  if (count < 10 || (count % 500 == 0)) {
    REXLOG_INFO("[D3D_HOOK] SetDepthStencil #{} dev={:08X} surface={:08X}",
                count + 1, ctx.r3.u32, ctx.r4.u32);
  }
})

// 6. Resolve (0x82489AC8)
BEN10_NXR_HOOK(PAPAYA_ADDR_RESOLVE, Resolve, g_telemetry.resolve, {
  if (count < 10 || (count % 500 == 0)) {
    REXLOG_INFO("[D3D_HOOK] Resolve #{} dev={:08X} flags={:08X} destTex={:08X} caller={:08X} srcRect={:08X} destPoint={:08X}",
                count + 1, ctx.r3.u32, ctx.r4.u32, ctx.r6.u32, uint32_t(ctx.lr), ctx.r5.u32, ctx.r7.u32);
  }
})

// 6b. Clear / ClearF — required so host shadow/depth targets are cleared (XDK RECTLIST clears are
// otherwise unmatched and never become ExecuteClear). Same defect class as missing intermediate
// depth sync on Xenos: stale shadow depth → dim lights / sticky Ben ground light.
// Clear(dev, count, rects, flags, D3DCOLOR, Z=f1, stencil) converts color and calls ClearF.
BEN10_NXR_HOOK(PAPAYA_ADDR_CLEAR, Clear, g_telemetry.clear, {
  if (count < 20 || (count % 300 == 0)) {
    REXLOG_INFO("[D3D_HOOK] Clear #{} dev={:08X} count={} rects={:08X} flags={:08X} z={}",
                count + 1, ctx.r3.u32, ctx.r4.u32, ctx.r5.u32, ctx.r6.u32, ctx.f1.f64);
  }
})
// ClearF(dev, flags, rect, float4* color, Z=f1, stencil) — CaptureClear runs on Enter.
BEN10_NXR_HOOK(PAPAYA_ADDR_CLEAR_F, ClearF, g_telemetry.clear_f, {
  if (count < 20 || (count % 300 == 0)) {
    REXLOG_INFO("[D3D_HOOK] ClearF #{} dev={:08X} flags={:08X} rect={:08X} color={:08X} z={}",
                count + 1, ctx.r3.u32, ctx.r4.u32, ctx.r5.u32, ctx.r6.u32, ctx.f1.f64);
  }
})

// 7. SetViewport (0x8247FCA8) — infrequent and writes scissor/viewport packets that may cross a segment kick.
BEN10_NXR_HOOK(PAPAYA_ADDR_SET_VIEWPORT, SetViewport, g_telemetry.set_viewport, {
  if (count < 10 || (count % 1000 == 0)) {
    REXLOG_INFO("[D3D_HOOK] SetViewport #{} dev={:08X} vp_ptr={:08X}",
                count + 1, ctx.r3.u32, ctx.r4.u32);
  }
})

// 8. SetScissorRect (0x8247FF00) — infrequent and writes scissor packets that may cross a segment kick.
BEN10_NXR_HOOK(PAPAYA_ADDR_SET_SCISSOR_RECT, SetScissorRect, g_telemetry.set_scissor, {
  if (count < 10 || (count % 1000 == 0)) {
    REXLOG_INFO("[D3D_HOOK] SetScissorRect #{} dev={:08X} rect_ptr={:08X}",
                count + 1, ctx.r3.u32, ctx.r4.u32);
  }
})

// 9. SetVertexShader (0x8247B2E8)
BEN10_NXR_SETTER_HOOK(PAPAYA_ADDR_SET_VERTEX_SHADER, SetVertexShader, g_telemetry.set_vertex_shader, {
  if (count < 10) {
    REXLOG_INFO("[D3D_HOOK] SetVertexShader #{} dev={:08X} shader={:08X}",
                count + 1, ctx.r3.u32, ctx.r4.u32);
  }
})

// 10. SetPixelShader (0x8247B128)
BEN10_NXR_SETTER_HOOK(PAPAYA_ADDR_SET_PIXEL_SHADER, SetPixelShader, g_telemetry.set_pixel_shader, {
  if (count < 10) {
    REXLOG_INFO("[D3D_HOOK] SetPixelShader #{} dev={:08X} shader={:08X}",
                count + 1, ctx.r3.u32, ctx.r4.u32);
  }
})

// 11. SetVertexShaderConstantF (0x8247AF40)
BEN10_NXR_PURE_SHADOW_HOOK(PAPAYA_ADDR_SET_VS_CONST_F, SetVertexShaderConstantF, g_telemetry.set_vs_constant_f, {
  if (count < 10) {
    REXLOG_INFO("[D3D_HOOK] SetVSConstantF #{} dev={:08X} start={} count={}",
                count + 1, ctx.r3.u32, ctx.r4.u32, ctx.r6.u32);
  }
})

// 12. SetPixelShaderConstantF (0x8247B018)
BEN10_NXR_PURE_SHADOW_HOOK(PAPAYA_ADDR_SET_PS_CONST_F, SetPixelShaderConstantF, g_telemetry.set_ps_constant_f, {
  if (count < 10) {
    REXLOG_INFO("[D3D_HOOK] SetPSConstantF #{} dev={:08X} start={} count={}",
                count + 1, ctx.r3.u32, ctx.r4.u32, ctx.r6.u32);
  }
})

// 13. SetStreamSource (0x8247F700)
BEN10_NXR_SETTER_HOOK(PAPAYA_ADDR_SET_STREAM_SOURCE, SetStreamSource, g_telemetry.set_stream_source, {
  if (count < 10 || (count % 500 == 0)) {
    REXLOG_INFO("[D3D_HOOK] SetStreamSource #{} dev={:08X} stream={} buf={:08X} stride={}",
                count + 1, ctx.r3.u32, ctx.r4.u32, ctx.r5.u32, ctx.r7.u32);
  }
})

// 14. SetIndices (0x8247F8A8)
BEN10_NXR_SETTER_HOOK(PAPAYA_ADDR_SET_INDICES, SetIndices, g_telemetry.set_indices, {
  if (count < 10 || (count % 500 == 0)) {
    REXLOG_INFO("[D3D_HOOK] SetIndices #{} dev={:08X} ib={:08X}",
                count + 1, ctx.r3.u32, ctx.r4.u32);
  }
})

// 15. SetTexture (0x824846E0)
BEN10_NXR_SETTER_HOOK(PAPAYA_ADDR_SET_TEXTURE, SetTexture, g_telemetry.set_texture, {
  if (count < 10) {
    REXLOG_INFO("[D3D_HOOK] SetTexture #{} dev={:08X} sampler={} tex={:08X}",
                count + 1, ctx.r3.u32, ctx.r4.u32, ctx.r5.u32);
  }
})

// 16. SetSamplerState (0x8247F028) - State tracked via dirty masks/shadow, no NXR hook needed
BEN10_TELEM_HOOK(PAPAYA_ADDR_SET_SAMPLER_STATE, SetSamplerState, g_telemetry.set_sampler_state, {
  if (count < 5) {
    REXLOG_INFO("[D3D_HOOK] SetSamplerState #{} dev={:08X} sampler={} type={} val={:08X}",
                count + 1, ctx.r3.u32, ctx.r4.u32, ctx.r5.u32, ctx.r6.u32);
  }
})

// 17. Swap / Flush (0x82486A88)
#ifdef PAPAYA_ADDR_SWAP
BEN10_NXR_HOOK(PAPAYA_ADDR_SWAP, Swap, g_telemetry.swap, {
  if (count < 5 || (count % 150 == 0)) {
    REXLOG_INFO("[D3D_HOOK] Swap/Flush #{} dev={:08X} mode={}",
                count + 1, ctx.r3.u32, ctx.r4.u32);
  }
})
#endif

// 18. Present (0x8248B2F0) - calls VdSwap (0x82648594)
REX_EXTERN(PAPAYA_IMP_SUB(PAPAYA_ADDR_PRESENT));
REX_HOOK_RAW(PAPAYA_SUB(PAPAYA_ADDR_PRESENT)) {
  const bool nxr_active = ::native_x_renderer::detail::g_hooks_active;
  const bool telem_active = g_hooks_active.load(std::memory_order_relaxed);
  const bool observe = cosmic::metal::GetNativeMetalSettings().observe_submissions.Get();
  if (!nxr_active && !telem_active && !observe) [[likely]] {
    PAPAYA_IMP_SUB(PAPAYA_ADDR_PRESENT)(ctx, base);
    return;
  }
  PAPAYA_FLUSH_DIRECT_STATS();
  uint64_t count = g_telemetry.present.fetch_add(1, std::memory_order_relaxed);
  if (telem_active && (count < 5 || (count % 150 == 0))) {
    REXLOG_INFO("[D3D_HOOK] Present #{} dev={:08X} frontTexture={:08X} presentationArgs={:08X}",
                count + 1, ctx.r3.u32, ctx.r4.u32, ctx.r5.u32);
    if (count % 300 == 0 && count > 0) {
      PAPAYA_NXR_PRINT_TELEM_FN();
    }
  }
  const uint32_t dev = ctx.r3.u32;
  if (observe && (count < 10 || (count % 200 == 0))) {
    const uint32_t wb = ReadGuestU32(base, dev + Ben10DeviceOffsets::kWriteBackBlock);
    const uint32_t wb_seq = wb ? ReadGuestU32(base, wb) : 0;
    const uint32_t wait_target = ReadGuestU32(base, dev + PAPAYA_NXR_PRESENT_WAIT_OFFSET);
    const uint32_t next_seq = ReadGuestU32(base, dev + Ben10DeviceOffsets::kFenceCounter);
    REXLOG_INFO("[SUBMIT_TRACE] PresentEnter #{} wb_seq={:08X} prev_wait_target={:08X} next_seq={:08X}",
                count + 1, wb_seq, wait_target, next_seq);
  }
  if (nxr_active) {
    ++g_nxr_hook_depth;
    ::native_x_renderer::detail::Enter(::native_x_renderer::Call::kPresent, ctx, base);
  }
  g_in_present_body = true;
  PAPAYA_IMP_SUB(PAPAYA_ADDR_PRESENT)(ctx, base);
  g_in_present_body = false;
  if (observe && (count < 10 || (count % 200 == 0))) {
    const uint32_t wb = ReadGuestU32(base, dev + Ben10DeviceOffsets::kWriteBackBlock);
    const uint32_t wb_seq = wb ? ReadGuestU32(base, wb) : 0;
    const uint32_t new_target = ReadGuestU32(base, dev + PAPAYA_NXR_PRESENT_WAIT_OFFSET);
    REXLOG_INFO("[SUBMIT_TRACE] PresentLeave #{} wb_seq={:08X} new_wait_target={:08X} submits={}",
                count + 1, wb_seq, new_target, g_next_submit_id.load(std::memory_order_relaxed));
  }
  if (nxr_active) {
    ::native_x_renderer::detail::Leave(::native_x_renderer::Call::kPresent, ctx, base);
    --g_nxr_hook_depth;
    PAPAYA_NOTE_SHADOW_MUTATION();
  }
}

// 19. Two-write retirement packet builder (0x82482420)
REX_EXTERN(PAPAYA_IMP_SUB(PAPAYA_ADDR_SUBMIT_WRITEBACK));
REX_HOOK_RAW(PAPAYA_SUB(PAPAYA_ADDR_SUBMIT_WRITEBACK)) {
  const auto& settings = cosmic::metal::GetNativeMetalSettings();
  const bool observe = settings.observe_submissions.Get();
  const bool standalone = settings.standalone.Get();
  const bool native_retire = settings.native_retirement.Get() || standalone;
  if ((!observe && !native_retire) || !::native_x_renderer::detail::g_hooks_active) [[likely]] {
    PAPAYA_IMP_SUB(PAPAYA_ADDR_SUBMIT_WRITEBACK)(ctx, base);
    return;
  }
  const uint32_t dev = ctx.r3.u32;
  const uint32_t start_wp = ctx.r4.u32;
  const uint32_t caller_lr = static_cast<uint32_t>(ctx.lr);
  PAPAYA_IMP_SUB(PAPAYA_ADDR_SUBMIT_WRITEBACK)(ctx, base);
  const uint8_t flags10941 = *rex::memory::GuestPtr<const uint8_t*>(base, dev + 10941);
  if ((flags10941 & 0x2) != 0) return;  // CPU-direct software/paused path

  const uint32_t pkt1_va = start_wp + 12;
  const uint32_t pkt2_va = start_wp + 28;
  const uint32_t hdr1 = ReadGuestU32(base, pkt1_va);
  const uint32_t init1 = ReadGuestU32(base, pkt1_va + 4);
  const uint32_t hdr2 = ReadGuestU32(base, pkt2_va);
  const uint32_t init2 = ReadGuestU32(base, pkt2_va + 4);
  if (hdr1 != 0xC0025800u || init1 != 0x00000003u ||
      hdr2 != 0xC0025800u || init2 != 0x00000003u) {
    REXLOG_WARN("[SUBMIT_TRACE] Unexpected retirement packet layout at {:08X}: hdr1={:08X} hdr2={:08X}",
                start_wp, hdr1, hdr2);
    return;
  }
  PendingRetirement rec;
  rec.pkt1_va = pkt1_va;
  rec.pkt1_phys = GuestVaToPhys(pkt1_va);
  rec.pkt2_va = pkt2_va;
  rec.pkt2_phys = GuestVaToPhys(pkt2_va);
  rec.progress_dest_raw = ReadGuestU32(base, pkt1_va + 8);
  rec.progress_val = ReadGuestU32(base, pkt1_va + 12);
  rec.seq_dest_raw = ReadGuestU32(base, pkt2_va + 8);
  rec.seq_val = ReadGuestU32(base, pkt2_va + 12);
  rec.caller_lr = caller_lr;
  g_telemetry.retirement_built.fetch_add(1, std::memory_order_relaxed);
  std::lock_guard<std::mutex> lock(g_retirement_mutex);
  if (g_pending_retirements.size() > 256) {
    g_pending_retirements.erase(g_pending_retirements.begin());
  }
  g_pending_retirements.push_back(rec);
}

namespace {
std::mutex g_submit_scan_mutex;
uint32_t g_standalone_scratch_addr = 0u;
uint32_t g_standalone_scratch_umsk = 0xFFu;
uint64_t g_standalone_bin_mask = ~0ull;
uint64_t g_standalone_bin_select = ~0ull;
}  // namespace

// 20a. Direct ring-buffer packet writer (0x82481550): used by sub_8248EDE8 to emit
// PM4_SET_BIN_SELECT_LO directly into the primary ring buffer for predicated tiling replays.
REX_EXTERN(PAPAYA_IMP_SUB(PAPAYA_ADDR_SUBMIT_PACKET_BUILDER));
REX_HOOK_RAW(PAPAYA_SUB(PAPAYA_ADDR_SUBMIT_PACKET_BUILDER)) {
  const bool standalone = cosmic::metal::GetNativeMetalSettings().standalone.Get();
  if (standalone && ::native_x_renderer::detail::g_hooks_active) {
    const uint32_t dwords_va = ctx.r4.u32;
    const uint32_t count_dw = ctx.r5.u32;
    if (dwords_va != 0 && count_dw > 0 && count_dw <= 4096u) {
      std::lock_guard<std::mutex> lock(g_submit_scan_mutex);
      uint32_t pos = 0;
      while (pos < count_dw) {
        const uint32_t pkt = ReadGuestU32(base, dwords_va + pos * 4u);
        const uint32_t type = pkt >> 30;
        if (type == 2u) {
          ++pos;
          continue;
        }
        if (type == 0u) {
          const uint32_t count = ((pkt >> 16) & 0x3FFFu) + 1u;
          const uint32_t base_reg = pkt & 0x7FFFu;
          const bool one_reg = (pkt & 0x8000u) != 0;
          if (pos + 1u + count > count_dw) break;
          const uint32_t max_reg = one_reg ? base_reg : (base_reg + count - 1u);
          if (base_reg <= 0x576u && max_reg >= 0x575u) {
            for (uint32_t j = 0; j < count; ++j) {
              const uint32_t reg = one_reg ? base_reg : (base_reg + j);
              if (reg == 0x575u) {
                g_standalone_scratch_umsk = ReadGuestU32(base, dwords_va + (pos + 1u + j) * 4u);
              } else if (reg == 0x576u) {
                g_standalone_scratch_addr = ReadGuestU32(base, dwords_va + (pos + 1u + j) * 4u);
              }
            }
          }
          pos += 1u + count;
          continue;
        }
        if (type == 3u) {
          const uint32_t count = ((pkt >> 16) & 0x3FFFu) + 1u;
          const uint32_t opcode = (pkt >> 8) & 0x7Fu;
          if (pos + 1u + count > count_dw) break;
          if (opcode == 0x60u && count >= 1u) {
            const uint32_t val = ReadGuestU32(base, dwords_va + (pos + 1u) * 4u);
            g_standalone_bin_mask = (g_standalone_bin_mask & 0xFFFFFFFF00000000ull) | val;
          } else if (opcode == 0x61u && count >= 1u) {
            const uint32_t val = ReadGuestU32(base, dwords_va + (pos + 1u) * 4u);
            g_standalone_bin_mask =
                (g_standalone_bin_mask & 0xFFFFFFFFull) | (static_cast<uint64_t>(val) << 32);
          } else if (opcode == 0x62u && count >= 1u) {
            const uint32_t val = ReadGuestU32(base, dwords_va + (pos + 1u) * 4u);
            g_standalone_bin_select = (g_standalone_bin_select & 0xFFFFFFFF00000000ull) | val;
          } else if (opcode == 0x63u && count >= 1u) {
            const uint32_t val = ReadGuestU32(base, dwords_va + (pos + 1u) * 4u);
            g_standalone_bin_select =
                (g_standalone_bin_select & 0xFFFFFFFFull) | (static_cast<uint64_t>(val) << 32);
          } else if (opcode == 0x50u && count >= 2u) {
            const uint64_t hi = ReadGuestU32(base, dwords_va + (pos + 1u) * 4u);
            const uint64_t lo = ReadGuestU32(base, dwords_va + (pos + 2u) * 4u);
            g_standalone_bin_mask = (hi << 32) | lo;
          } else if (opcode == 0x51u && count >= 2u) {
            const uint64_t hi = ReadGuestU32(base, dwords_va + (pos + 1u) * 4u);
            const uint64_t lo = ReadGuestU32(base, dwords_va + (pos + 2u) * 4u);
            g_standalone_bin_select = (hi << 32) | lo;
          }
          pos += 1u + count;
          continue;
        }
        break;
      }
    }
  }
  PAPAYA_IMP_SUB(PAPAYA_ADDR_SUBMIT_PACKET_BUILDER)(ctx, base);
}

// 20. Segment ring submitter (0x82482010)
REX_EXTERN(PAPAYA_IMP_SUB(PAPAYA_ADDR_SUBMIT_RING_KICK));
REX_HOOK_RAW(PAPAYA_SUB(PAPAYA_ADDR_SUBMIT_RING_KICK)) {
  const auto& settings = cosmic::metal::GetNativeMetalSettings();
  const bool observe = settings.observe_submissions.Get();
  const bool standalone = settings.standalone.Get();
  const bool native_retire = settings.native_retirement.Get() || standalone;
  if ((!observe && !native_retire) || !::native_x_renderer::detail::g_hooks_active) [[likely]] {
    PAPAYA_IMP_SUB(PAPAYA_ADDR_SUBMIT_RING_KICK)(ctx, base);
    return;
  }
  const uint32_t dev = ctx.r3.u32;
  const uint32_t entries_va = ctx.r4.u32;
  const uint32_t entry_count = ctx.r5.u32;
  const uint32_t caller_lr = static_cast<uint32_t>(ctx.lr);
  const uint8_t flags10941 = *rex::memory::GuestPtr<const uint8_t*>(base, dev + 10941);
  if ((flags10941 & 0x2) == 0 && entry_count > 0) {
    std::lock_guard<std::mutex> submit_lock(g_submit_scan_mutex);
    const uint32_t ring_wptr = ReadGuestU32(base, dev + 10956);
    const uint32_t prev_wptr = g_last_ring_wptr.exchange(ring_wptr, std::memory_order_relaxed);
    const bool wrapped = (ring_wptr < prev_wptr);
    if (wrapped) {
      g_telemetry.segment_ring_wraps.fetch_add(1, std::memory_order_relaxed);
    }
    const bool nested = (g_nxr_hook_depth > 0);
    if (nested) {
      g_telemetry.segment_submits_nested.fetch_add(1, std::memory_order_relaxed);
    }
    for (uint32_t i = 0; i < entry_count; ++i) {
      const uint32_t word0 = ReadGuestU32(base, entries_va + i * 8);
      const uint32_t dwords = word0 & 0x00FFFFFFu;
      const uint32_t ib_phys = ReadGuestU32(base, entries_va + i * 8 + 4);
      if (dwords == 0) continue;
      const uint32_t ib_end = ib_phys + dwords * 4u;
      const uint64_t sub_idx = g_telemetry.segment_submits.fetch_add(1, std::memory_order_relaxed) + 1;

      std::vector<PendingRetirement> matched;
      {
        std::lock_guard<std::mutex> lock(g_retirement_mutex);
        for (auto it = g_pending_retirements.begin(); it != g_pending_retirements.end();) {
          if (it->pkt1_phys >= ib_phys && it->pkt2_phys + 16u <= ib_end) {
            matched.push_back(*it);
            it = g_pending_retirements.erase(it);
          } else {
            ++it;
          }
        }
      }

      // In standalone mode, scan the submitted indirect buffer (and nested IBs) for guest-visible
      // GPU sync/writeback packets: SCRATCH_REG0..7 (0x578..0x57F), PM4_WAIT_REG_MEM (0x3C),
      // PM4_INTERRUPT (0x54), EVENT_WRITE_SHD (0x58), EVENT_WRITE_EXT (0x5A).
      std::vector<uint32_t> counter_dests;
      std::vector<uint32_t> extent_dests;
      using SyncAction = native_x_renderer::renderer::SubmitRetirementInfo::SyncAction;
      std::vector<SyncAction> sync_actions;
      if (standalone && ib_phys < 0x20000000u && dwords <= (0x20000000u - ib_phys) / 4u) {
        const uint32_t dev_scratch_va = ReadGuestU32(base, dev + 10900);
        const uint32_t fallback_scratch_phys = dev_scratch_va ? GuestVaToPhys(dev_scratch_va) : 0u;
        auto swap_for_endian = [](uint32_t value, uint32_t endian_bits) -> uint32_t {
          switch (endian_bits & 3u) {
            case 2u: return __builtin_bswap32(value);
            case 1u: return ((value & 0x00FF00FFu) << 8) | ((value & 0xFF00FF00u) >> 8);
            default: return value;
          }
        };
        auto scan_ib = [&](auto&& self, uint32_t cur_phys, uint32_t cur_dwords, uint32_t depth) -> void {
          if (depth >= 8u || cur_phys >= 0x20000000u || cur_dwords == 0 ||
              cur_dwords > (0x20000000u - cur_phys) / 4u) {
            return;
          }
          const uint32_t cur_va = 0xA0000000u + cur_phys;
          uint32_t pos = 0;
          while (pos < cur_dwords) {
            const uint32_t pkt = ReadGuestU32(base, cur_va + pos * 4u);
            const uint32_t type = pkt >> 30;
            if (type == 2u) {
              ++pos;  // Type2 NOP
              continue;
            }
            if (type == 0u) {
              const uint32_t count = ((pkt >> 16) & 0x3FFFu) + 1u;
              const uint32_t base_reg = pkt & 0x7FFFu;
              const bool one_reg = (pkt & 0x8000u) != 0;
              if (pos + 1u + count > cur_dwords) break;
              const uint32_t max_reg = one_reg ? base_reg : (base_reg + count - 1u);
              if (base_reg <= 0x57Fu && max_reg >= 0x575u) {
                for (uint32_t j = 0; j < count; ++j) {
                  const uint32_t reg = one_reg ? base_reg : (base_reg + j);
                  if (reg == 0x575u) {  // SCRATCH_UMSK
                    g_standalone_scratch_umsk = ReadGuestU32(base, cur_va + (pos + 1u + j) * 4u);
                  } else if (reg == 0x576u) {  // SCRATCH_ADDR
                    g_standalone_scratch_addr = ReadGuestU32(base, cur_va + (pos + 1u + j) * 4u);
                  } else if (reg >= 0x578u && reg <= 0x57Fu) {  // SCRATCH_REG0..7
                    const uint32_t sidx = reg - 0x578u;
                    uint32_t saddr =
                        g_standalone_scratch_addr ? g_standalone_scratch_addr : fallback_scratch_phys;
                    if (saddr && ((g_standalone_scratch_umsk & (1u << sidx)) != 0)) {
                      const uint32_t val = ReadGuestU32(base, cur_va + (pos + 1u + j) * 4u);
                      sync_actions.push_back({SyncAction::Kind::kWrite32,
                                              (saddr & 0x1FFFFFFFu) + sidx * 4u,
                                              __builtin_bswap32(val), 0u, 0u});
                    }
                  }
                }
              }
              pos += 1u + count;
              continue;
            }
            if (type == 3u) {
              const uint32_t count = ((pkt >> 16) & 0x3FFFu) + 1u;
              const uint32_t opcode = (pkt >> 8) & 0x7Fu;
              if (pos + 1u + count > cur_dwords) break;
              if ((pkt & 1u) != 0u &&
                  ((g_standalone_bin_select & g_standalone_bin_mask) == 0ull || opcode == 0x64u)) {
                pos += 1u + count;
                continue;
              }
              if (opcode == 0x60u && count >= 1u) {  // PM4_SET_BIN_MASK_LO
                const uint32_t val = ReadGuestU32(base, cur_va + (pos + 1u) * 4u);
                g_standalone_bin_mask = (g_standalone_bin_mask & 0xFFFFFFFF00000000ull) | val;
              } else if (opcode == 0x61u && count >= 1u) {  // PM4_SET_BIN_MASK_HI
                const uint32_t val = ReadGuestU32(base, cur_va + (pos + 1u) * 4u);
                g_standalone_bin_mask =
                    (g_standalone_bin_mask & 0xFFFFFFFFull) | (static_cast<uint64_t>(val) << 32);
              } else if (opcode == 0x62u && count >= 1u) {  // PM4_SET_BIN_SELECT_LO
                const uint32_t val = ReadGuestU32(base, cur_va + (pos + 1u) * 4u);
                g_standalone_bin_select = (g_standalone_bin_select & 0xFFFFFFFF00000000ull) | val;
              } else if (opcode == 0x63u && count >= 1u) {  // PM4_SET_BIN_SELECT_HI
                const uint32_t val = ReadGuestU32(base, cur_va + (pos + 1u) * 4u);
                g_standalone_bin_select =
                    (g_standalone_bin_select & 0xFFFFFFFFull) | (static_cast<uint64_t>(val) << 32);
              } else if (opcode == 0x50u && count >= 2u) {  // PM4_SET_BIN_MASK
                const uint64_t hi = ReadGuestU32(base, cur_va + (pos + 1u) * 4u);
                const uint64_t lo = ReadGuestU32(base, cur_va + (pos + 2u) * 4u);
                g_standalone_bin_mask = (hi << 32) | lo;
              } else if (opcode == 0x51u && count >= 2u) {  // PM4_SET_BIN_SELECT
                const uint64_t hi = ReadGuestU32(base, cur_va + (pos + 1u) * 4u);
                const uint64_t lo = ReadGuestU32(base, cur_va + (pos + 2u) * 4u);
                g_standalone_bin_select = (hi << 32) | lo;
              } else if ((opcode == 0x3Fu || opcode == 0x04u) && count >= 2u) {
                // PM4_INDIRECT_BUFFER / PM4_INDIRECT_BUFFER_PFD
                const uint32_t sub_ptr = ReadGuestU32(base, cur_va + (pos + 1u) * 4u) & 0x1FFFFFFFu;
                const uint32_t sub_len = ReadGuestU32(base, cur_va + (pos + 2u) * 4u) & 0xFFFFFu;
                self(self, sub_ptr, sub_len, depth + 1u);
              } else if (opcode == 0x3Cu && count >= 5u) {  // PM4_WAIT_REG_MEM
                const uint32_t wait_info = ReadGuestU32(base, cur_va + (pos + 1u) * 4u);
                if (wait_info & 0x10u) {  // memory wait
                  const uint32_t poll_raw = ReadGuestU32(base, cur_va + (pos + 2u) * 4u);
                  const uint32_t ref = ReadGuestU32(base, cur_va + (pos + 3u) * 4u);
                  const uint32_t mask = ReadGuestU32(base, cur_va + (pos + 4u) * 4u);
                  sync_actions.push_back(
                      {SyncAction::Kind::kWaitMem, poll_raw, ref, mask, wait_info & 0x7u});
                }
              } else if (opcode == 0x54u && count >= 1u) {  // PM4_INTERRUPT
                sync_actions.push_back({SyncAction::Kind::kInterrupt,
                                        ReadGuestU32(base, cur_va + (pos + 1u) * 4u), 0u, 0u, 0u});
              } else if (opcode == 0x58u && count >= 3u) {  // PM4_EVENT_WRITE_SHD
                const uint32_t init = ReadGuestU32(base, cur_va + (pos + 1u) * 4u);
                const uint32_t dest_raw = ReadGuestU32(base, cur_va + (pos + 2u) * 4u);
                const uint32_t val = ReadGuestU32(base, cur_va + (pos + 3u) * 4u);
                if (init & 0x80000000u) {
                  counter_dests.push_back(dest_raw);
                } else {
                  sync_actions.push_back({SyncAction::Kind::kWrite32, dest_raw & ~3u,
                                          swap_for_endian(val, dest_raw & 3u), 0u, 0u});
                }
              } else if (opcode == 0x5Au && count >= 2u) {  // PM4_EVENT_WRITE_EXT
                extent_dests.push_back(ReadGuestU32(base, cur_va + (pos + 2u) * 4u));
              } else if (opcode == 0x3Du || opcode == 0x3Eu || opcode == 0x5Bu) {
                static std::atomic<uint32_t> warn_count{0};
                if (warn_count.fetch_add(1, std::memory_order_relaxed) < 16) {
                  REXLOG_WARN("[METAL_STANDALONE] Unhandled guest-memory PM4 opcode={:02X} count={} ib={:08X}+{:X}",
                              opcode, count, cur_phys, pos * 4u);
                }
              } else if (opcode == 0x45u && count >= 6u) {  // PM4_COND_WRITE
                const uint32_t info = ReadGuestU32(base, cur_va + (pos + 1u) * 4u);
                if (info & 0x100u) {
                  static std::atomic<uint32_t> cond_warn{0};
                  if (cond_warn.fetch_add(1, std::memory_order_relaxed) < 16) {
                    REXLOG_WARN("[METAL_STANDALONE] Unhandled memory-writing PM4_COND_WRITE info={:08X} ib={:08X}+{:X}",
                                info, cur_phys, pos * 4u);
                  }
                }
              }
              pos += 1u + count;
              continue;
            }
            break;
          }
        };
        scan_ib(scan_ib, ib_phys, dwords, 0u);
      }

      if (matched.empty()) {
        if (standalone && (!counter_dests.empty() || !extent_dests.empty() || !sync_actions.empty())) {
          const uint64_t submit_id = g_next_submit_id.fetch_add(1, std::memory_order_relaxed) + 1;
          native_x_renderer::renderer::SubmitRetirementInfo info;
          info.submit_id = submit_id;
          info.ib_phys_addr = ib_phys;
          info.ib_dwords = dwords;
          info.ring_wptr = ring_wptr;
          info.caller_lr = caller_lr;
          info.has_retirement = false;
          info.native_publish = true;
          info.nested = nested;
          info.counter_dests = std::move(counter_dests);
          info.extent_dests = std::move(extent_dests);
          info.sync_actions = std::move(sync_actions);
          native_x_renderer::renderer::CaptureSubmitRetirement(info);
        } else if (observe && (sub_idx <= 25 || (sub_idx % 500 == 0))) {
          REXLOG_INFO("[SUBMIT_TRACE] submit={} ib={:08X} dwords={} wptr={:04X} wrap={} nested={} in_present={} caller={:08X} retirement=none",
                      sub_idx, ib_phys, dwords, ring_wptr, wrapped, nested, g_in_present_body, caller_lr);
        }
        continue;
      }
      for (size_t mi = 0; mi < matched.size(); ++mi) {
        const auto& rec = matched[mi];
        const uint32_t h1 = ReadGuestU32(base, rec.pkt1_va);
        const uint32_t h2 = ReadGuestU32(base, rec.pkt2_va);
        if (h1 != 0xC0025800u || h2 != 0xC0025800u) {
          REXLOG_WARN("[SUBMIT_TRACE] Retirement packet mutated before submit: va={:08X} h1={:08X} h2={:08X}",
                      rec.pkt1_va, h1, h2);
          continue;
        }
        const uint64_t submit_id = g_next_submit_id.fetch_add(1, std::memory_order_relaxed) + 1;
        g_telemetry.segment_submits_with_retirement.fetch_add(1, std::memory_order_relaxed);
        if (native_retire && !standalone) {
          WriteGuestU32(base, rec.pkt1_va, 0xC0021000u);
          WriteGuestU32(base, rec.pkt2_va, 0xC0021000u);
        }
        native_x_renderer::renderer::SubmitRetirementInfo info;
        info.submit_id = submit_id;
        info.progress_dest_raw = rec.progress_dest_raw;
        info.progress_val = rec.progress_val;
        info.seq_dest_raw = rec.seq_dest_raw;
        info.seq_val = rec.seq_val;
        info.ib_phys_addr = ib_phys;
        info.ib_dwords = dwords;
        info.ring_wptr = ring_wptr;
        info.caller_lr = caller_lr;
        info.has_retirement = true;
        info.native_publish = native_retire;
        info.nested = nested;
        if (mi + 1 == matched.size() && standalone) {
          info.counter_dests = std::move(counter_dests);
          info.extent_dests = std::move(extent_dests);
          info.sync_actions = std::move(sync_actions);
        }
        native_x_renderer::renderer::CaptureSubmitRetirement(info);
        if (observe && (submit_id <= 25 || wrapped || (submit_id % 500 == 0))) {
          REXLOG_INFO("[SUBMIT_TRACE] submit_id={} ib={:08X} dwords={} wptr={:04X} wrap={} nested={} in_present={} seq_dest={:08X} seq={:08X} prog_dest={:08X} prog={:08X} native_owner={}",
                      submit_id, ib_phys, dwords, ring_wptr, wrapped, nested, g_in_present_body,
                      rec.seq_dest_raw, rec.seq_val, rec.progress_dest_raw, rec.progress_val, native_retire);
        }
      }
    }
  }
  PAPAYA_IMP_SUB(PAPAYA_ADDR_SUBMIT_RING_KICK)(ctx, base);
}

#if defined(PAPAYA_ADDR_FENCE_POLL)
namespace {
thread_local uint32_t g_fence_wait_dev = 0;
thread_local uint32_t g_fence_wait_target = 0;
}  // namespace

// Park only at the verified back edge of the fence loop, after the guest
// has had the opportunity to kick a segment. Other users of the timeout
// helper must run normally. r31 and r30 hold the device and target here.
REX_EXTERN(PAPAYA_IMP_SUB(PAPAYA_ADDR_FENCE_POLL));
REX_HOOK_RAW(PAPAYA_SUB(PAPAYA_ADDR_FENCE_POLL)) {
  if (ctx.lr == PAPAYA_FENCE_POLL_RETURN && ::native_x_renderer::detail::g_hooks_active &&
      cosmic::metal::GetNativeMetalSettings().standalone.Get()) {
    // ReleaseTitleHandles closes the executor before the SDK stops guest
    // threads. A pending fence may never advance. Raw hooks lack the stop
    // check in GuestToHostThunk, so honor it here on the verified retry edge.
    if (ctx.stop_requested && ctx.stop_requested->load(std::memory_order_acquire)) {
      rex::kernel::KernelThread::CheckStop();
    }
    const uint32_t dev = g_fence_wait_dev ? g_fence_wait_dev : ctx.r31.u32;
    const uint32_t target = g_fence_wait_target ? g_fence_wait_target : ctx.r30.u32;
    const uint32_t wb = ReadGuestU32(base, dev + Ben10DeviceOffsets::kWriteBackBlock);
    if (wb && !(wb & 3u) && target) {
      const uint32_t next = ReadGuestU32(base, dev + Ben10DeviceOffsets::kFenceCounter);
      // A kick inside the guest waiter may have queued a new retirement
      // after the entry hook ran. Flush it before parking the producer.
      const uint32_t committed = cosmic::metal::LastCommittedRetirementSeq();
      if (!committed || cosmic::metal::FenceWriteback::Pending(next, target, committed)) {
        native_x_renderer::renderer::WakeExecutor();
      }
      auto* word = rex::memory::GuestPtr<uint32_t*>(base, wb);
      cosmic::metal::guest_fence_writeback.WaitForProgress(*word, next, target);
    }
  }
  PAPAYA_IMP_SUB(PAPAYA_ADDR_FENCE_POLL)(ctx, base);
}
#endif

// 21. Guest GPU fence waiter (0x82481B50):
// - On BlockUntilIdle (target == next_seq outside Present, e.g. Bink/level teardown),
//   drain in-flight Metal CBs after the guest wait so shared_guest_memory is never freed
//   while the GPU is still reading it (0 calls/frame during steady-state gameplay).
// - Wake the executor for pending coalesced fences even without diagnostic delay.
REX_EXTERN(PAPAYA_IMP_SUB(PAPAYA_ADDR_GPU_FENCE_WAIT));
REX_HOOK_RAW(PAPAYA_SUB(PAPAYA_ADDR_GPU_FENCE_WAIT)) {
  bool block_until_idle = false;
#if defined(PAPAYA_ADDR_FENCE_POLL)
  const uint32_t prev_fence_dev = g_fence_wait_dev;
  const uint32_t prev_fence_target = g_fence_wait_target;
  g_fence_wait_dev = ctx.r3.u32;
  g_fence_wait_target = ctx.r4.u32;
#endif
  if (cosmic::metal::GetNativeMetalSettings().standalone.Get() &&
      ::native_x_renderer::detail::g_hooks_active) {
    const uint32_t dev = ctx.r3.u32;
    const uint32_t target = ctx.r4.u32;
    if (dev != 0 && target != 0) {
      const uint32_t next_seq = ReadGuestU32(base, dev + Ben10DeviceOffsets::kFenceCounter);
      if (!g_in_present_body && target == next_seq) {
        block_until_idle = true;
      }
#if !defined(PAPAYA_ADDR_FENCE_POLL)
      // Other titles have no verified post-kick hook. Request an idle
      // flush at entry and leave their guest poll loops untouched.
      const uint32_t committed = cosmic::metal::LastCommittedRetirementSeq();
      if (!committed || cosmic::metal::FenceWriteback::Pending(next_seq, target, committed)) {
        native_x_renderer::renderer::WakeExecutor();
      }
#endif
    }
  }
  PAPAYA_IMP_SUB(PAPAYA_ADDR_GPU_FENCE_WAIT)(ctx, base);
#if defined(PAPAYA_ADDR_FENCE_POLL)
  g_fence_wait_dev = prev_fence_dev;
  g_fence_wait_target = prev_fence_target;
#endif
  if (block_until_idle) {
    native_x_renderer::renderer::WaitGpuIdle();
  }
}
