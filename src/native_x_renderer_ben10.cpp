// cosmic_destruct - Ben 10 XDK D3D Hooks & Profile Implementation

#include "native_x_renderer_ben10.h"

#include <rex/cvar.h>
#include <rex/hook.h>
#include <rex/logging.h>
#include <rex/ppc/context.h>

#include <native_x_renderer/hooks.h>
#include <native_x_renderer/native_x_renderer.h>

#include <atomic>
#include <cstring>
#include <fmt/format.h>

namespace cosmic_destruct {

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
};

static HookTelemetry g_telemetry;

const native_x_renderer::Profile& GetBen10Profile() {
  static const native_x_renderer::Profile profile = [] {
    native_x_renderer::Profile p;
    p.game = "Ben 10: Ultimate Alien - Cosmic Destruction";
    p.xdk_version = "2.0.11164.0";
    p.output_width = 1280;
    p.output_height = 720;
    // FSR 3.1 auto-views (D119): caller of the finished-scene resolve. Telemetry shows
    // 82433720 is the dominant whole-surface caller (8637 vs ~150 each for tile resolves
    // 82487A14/824879E4 which carry srcRect). Verify via startup log.
    p.upscale_resolve_caller = 0x82433720;
    // Scene copy caller (D41/D65): same dominant caller; without this the renderer
    // logs "antialiasing: off, the game's profile names no scene resolve" (renderer.cpp:2446).
    p.scene_resolve_caller = 0x82433720;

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
    p.device.index_buffer = Ben10DeviceOffsets::kIndexBuffer;
    p.device.render_targets = Ben10DeviceOffsets::kRenderTargets;
    p.device.depth_stencil = Ben10DeviceOffsets::kDepthStencil;
    p.device.vertex_buffers = Ben10DeviceOffsets::kVertexBuffers;
    p.device.textures = Ben10DeviceOffsets::kTextures;
    p.device.viewport = Ben10DeviceOffsets::kViewport;
    p.device.pixel_shader = Ben10DeviceOffsets::kPixelShader;
    p.device.vertex_shader = Ben10DeviceOffsets::kVertexShader;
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

void SetBen10HooksActive(bool active) {
  g_hooks_active.store(active, std::memory_order_relaxed);
  REXLOG_INFO("[BEN10_D3D_HOOKS] Active state set to: {}", active);
  if (active) {
    static std::atomic<bool> atexit_registered{false};
    if (!atexit_registered.exchange(true)) {
      std::atexit(PrintBen10HookTelemetry);
    }
  }
}

bool AreBen10HooksActive() {
  return g_hooks_active.load(std::memory_order_relaxed);
}

void PrintBen10HookTelemetry() {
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
}

}  // namespace cosmic_destruct

using namespace cosmic_destruct;

#define BEN10_TELEM_HOOK(address, name, telemetry_counter, on_enter_action)        \
  REX_EXTERN(__imp__sub_##address);                                                \
  REX_HOOK_RAW(sub_##address) {                                                    \
    const bool telem_active = g_hooks_active.load(std::memory_order_relaxed);       \
    if (telem_active) {                                                            \
      uint64_t count = telemetry_counter.fetch_add(1, std::memory_order_relaxed);  \
      on_enter_action;                                                             \
    }                                                                              \
    __imp__sub_##address(ctx, base);                                               \
  }

// Hook dispatcher bridging Ben 10 D3D calls to NativeXRenderer while preserving original PPC guest execution
#define BEN10_NXR_HOOK(address, call_id, telemetry_counter, on_enter_action)       \
  REX_EXTERN(__imp__sub_##address);                                                \
  REX_HOOK_RAW(sub_##address) {                                                    \
    const bool nxr_active = ::native_x_renderer::detail::g_hooks_active;           \
    const bool telem_active = g_hooks_active.load(std::memory_order_relaxed);       \
    if (!nxr_active && !telem_active) [[likely]] {                                 \
      __imp__sub_##address(ctx, base);                                             \
      return;                                                                      \
    }                                                                              \
    if (telem_active) {                                                            \
      uint64_t count = telemetry_counter.fetch_add(1, std::memory_order_relaxed);  \
      on_enter_action;                                                             \
    }                                                                              \
    if (nxr_active) {                                                              \
      ::native_x_renderer::detail::Enter(::native_x_renderer::Call::k##call_id, ctx, base); \
    }                                                                              \
    __imp__sub_##address(ctx, base);                                               \
    if (nxr_active) {                                                              \
      ::native_x_renderer::detail::Leave(::native_x_renderer::Call::k##call_id, ctx, base); \
    }                                                                              \
  }

// 1. DrawIndexedVerticesUP (0x82480670)
BEN10_NXR_HOOK(82487218, BeginTiling, g_telemetry.tiling_begin, {
  if (count < 8 || count % 300 == 0)
    REXLOG_INFO("[NXR_TILE_BEGIN] n={} dev={:08X} flags={:08X} count={} rects={:08X}",
                count + 1, ctx.r3.u32, ctx.r4.u32, ctx.r5.u32, ctx.r6.u32);
})
// EndTiling itself calls Resolve once per tile. Keep those calls top-level for
// the tracker, then close the host tiled pass after the original function.
REX_EXTERN(__imp__sub_82487880);
REX_HOOK_RAW(sub_82487880) {
  const bool active = ::native_x_renderer::detail::g_hooks_active;
  auto saved = ctx;
  if (g_hooks_active.load(std::memory_order_relaxed)) {
    auto count = g_telemetry.tiling_end.fetch_add(1, std::memory_order_relaxed);
    if (count < 8 || count % 300 == 0)
      REXLOG_INFO("[NXR_TILE_END] n={} dev={:08X} flags={:08X} rects={:08X} dest={:08X}",
                  count + 1, ctx.r3.u32, ctx.r4.u32, ctx.r5.u32, ctx.r6.u32);
  }
  __imp__sub_82487880(ctx, base);
  if (active) {
    // The guest already performed its destination resolves above.
    saved.r6.u32 = 0;
    ::native_x_renderer::detail::Enter(::native_x_renderer::Call::kEndTiling, saved, base);
    ::native_x_renderer::detail::Leave(::native_x_renderer::Call::kEndTiling, saved, base);
  }
}
// Draw calls invoke this on crossing device+56; it flushes the old segment
// and returns the new device+48 write pointer.
BEN10_NXR_HOOK(824829B8, KickSegment, g_telemetry.kick_segment, {
  if (count < 5) REXLOG_INFO("[D3D_HOOK] KickSegment #{} dev={:08X}", count + 1, ctx.r3.u32);
})
// Allocates the segment and updates the device's write pointer and limits.
BEN10_NXR_HOOK(82481ED8, NewSegment, g_telemetry.new_segment, {
  if (count < 5) REXLOG_INFO("[D3D_HOOK] NewSegment #{} dev={:08X} dwords={}", count + 1, ctx.r3.u32, ctx.r4.u32);
})

// 82480670 begins an inline draw and returns a buffer; 82480B08 copies the
// caller's vertices into it and commits the command buffer afterwards.
BEN10_NXR_HOOK(82480B08, DrawVerticesUP, g_telemetry.draw_indexed_up, {
  if (count < 10 || (count % 500 == 0)) {
    uint32_t dev = ctx.r3.u32;
    uint32_t vs = ReadGuestU32(base, dev + Ben10DeviceOffsets::kVertexShader);
    uint32_t ps = ReadGuestU32(base, dev + Ben10DeviceOffsets::kPixelShader);
    REXLOG_INFO("[D3D_HOOK] DrawVerticesUP #{} prim={} count={} dev={:08X} vs={:08X} ps={:08X}",
                count + 1, ctx.r4.u32, ctx.r5.u32, dev, vs, ps);
  }
})

// 2. DrawVertices (0x82480B50)
BEN10_NXR_HOOK(82480B50, DrawVertices, g_telemetry.draw_vertices, {
  if (count < 10 || (count % 500 == 0)) {
    uint32_t dev = ctx.r3.u32;
    uint32_t vs = ReadGuestU32(base, dev + Ben10DeviceOffsets::kVertexShader);
    uint32_t ps = ReadGuestU32(base, dev + Ben10DeviceOffsets::kPixelShader);
    REXLOG_INFO("[D3D_HOOK] DrawVertices #{} prim={} count={} dev={:08X} vs={:08X} ps={:08X}",
                count + 1, ctx.r4.u32, ctx.r5.u32, dev, vs, ps);
  }
})

// 3. DrawIndexedVertices (0x82480F40)
BEN10_NXR_HOOK(82480F40, DrawIndexedVertices, g_telemetry.draw_indexed, {
  if (count < 10 || (count % 500 == 0)) {
    uint32_t dev = ctx.r3.u32;
    uint32_t vs = ReadGuestU32(base, dev + Ben10DeviceOffsets::kVertexShader);
    uint32_t ps = ReadGuestU32(base, dev + Ben10DeviceOffsets::kPixelShader);
    REXLOG_INFO("[D3D_HOOK] DrawIndexed #{} prim={} count={} dev={:08X} vs={:08X} ps={:08X}",
                count + 1, ctx.r4.u32, ctx.r5.u32, dev, vs, ps);
  }
})

// 4. SetRenderTarget (0x82480040)
BEN10_NXR_HOOK(82480040, SetRenderTarget, g_telemetry.set_render_target, {
  if (count < 10 || (count % 500 == 0)) {
    REXLOG_INFO("[D3D_HOOK] SetRenderTarget #{} dev={:08X} idx={} surface={:08X}",
                count + 1, ctx.r3.u32, ctx.r4.u32, ctx.r5.u32);
  }
})

// 5. SetDepthStencilSurface (0x82480390)
BEN10_NXR_HOOK(82480390, SetDepthStencilSurface, g_telemetry.set_depth_stencil, {
  if (count < 10 || (count % 500 == 0)) {
    REXLOG_INFO("[D3D_HOOK] SetDepthStencil #{} dev={:08X} surface={:08X}",
                count + 1, ctx.r3.u32, ctx.r4.u32);
  }
})

// 6. Resolve (0x82489AC8)
BEN10_NXR_HOOK(82489AC8, Resolve, g_telemetry.resolve, {
  if (count < 10 || (count % 500 == 0)) {
    REXLOG_INFO("[D3D_HOOK] Resolve #{} dev={:08X} flags={:08X} destTex={:08X} caller={:08X} srcRect={:08X} destPoint={:08X}",
                count + 1, ctx.r3.u32, ctx.r4.u32, ctx.r6.u32, uint32_t(ctx.lr), ctx.r5.u32, ctx.r7.u32);
  }
})

// 6b. Clear / ClearF — required so host shadow/depth targets are cleared (XDK RECTLIST clears are
// otherwise unmatched and never become ExecuteClear). Same defect class as missing intermediate
// depth sync on Xenos: stale shadow depth → dim lights / sticky Ben ground light.
// Clear(dev, count, rects, flags, D3DCOLOR, Z=f1, stencil) converts color and calls ClearF.
BEN10_NXR_HOOK(82489238, Clear, g_telemetry.clear, {
  if (count < 20 || (count % 300 == 0)) {
    REXLOG_INFO("[D3D_HOOK] Clear #{} dev={:08X} count={} rects={:08X} flags={:08X} z={}",
                count + 1, ctx.r3.u32, ctx.r4.u32, ctx.r5.u32, ctx.r6.u32, ctx.f1.f64);
  }
})
// ClearF(dev, flags, rect, float4* color, Z=f1, stencil) — CaptureClear runs on Enter.
BEN10_NXR_HOOK(82489110, ClearF, g_telemetry.clear_f, {
  if (count < 20 || (count % 300 == 0)) {
    REXLOG_INFO("[D3D_HOOK] ClearF #{} dev={:08X} flags={:08X} rect={:08X} color={:08X} z={}",
                count + 1, ctx.r3.u32, ctx.r4.u32, ctx.r5.u32, ctx.r6.u32, ctx.f1.f64);
  }
})

// 7. SetViewport (0x8247FCA8)
BEN10_NXR_HOOK(8247FCA8, SetViewport, g_telemetry.set_viewport, {
  if (count < 10 || (count % 1000 == 0)) {
    REXLOG_INFO("[D3D_HOOK] SetViewport #{} dev={:08X} vp_ptr={:08X}",
                count + 1, ctx.r3.u32, ctx.r4.u32);
  }
})

// 8. SetScissorRect (0x8247FF00)
BEN10_NXR_HOOK(8247FF00, SetScissorRect, g_telemetry.set_scissor, {
  if (count < 10 || (count % 1000 == 0)) {
    REXLOG_INFO("[D3D_HOOK] SetScissorRect #{} dev={:08X} rect_ptr={:08X}",
                count + 1, ctx.r3.u32, ctx.r4.u32);
  }
})

// 9. SetVertexShader (0x8247B2E8)
BEN10_NXR_HOOK(8247B2E8, SetVertexShader, g_telemetry.set_vertex_shader, {
  if (count < 10) {
    REXLOG_INFO("[D3D_HOOK] SetVertexShader #{} dev={:08X} shader={:08X}",
                count + 1, ctx.r3.u32, ctx.r4.u32);
  }
})

// 10. SetPixelShader (0x8247B128)
BEN10_NXR_HOOK(8247B128, SetPixelShader, g_telemetry.set_pixel_shader, {
  if (count < 10) {
    REXLOG_INFO("[D3D_HOOK] SetPixelShader #{} dev={:08X} shader={:08X}",
                count + 1, ctx.r3.u32, ctx.r4.u32);
  }
})

// 11. SetVertexShaderConstantF (0x8247AF40)
BEN10_NXR_HOOK(8247AF40, SetVertexShaderConstantF, g_telemetry.set_vs_constant_f, {
  if (count < 10) {
    REXLOG_INFO("[D3D_HOOK] SetVSConstantF #{} dev={:08X} start={} count={}",
                count + 1, ctx.r3.u32, ctx.r4.u32, ctx.r6.u32);
  }
})

// 12. SetPixelShaderConstantF (0x8247B018)
BEN10_NXR_HOOK(8247B018, SetPixelShaderConstantF, g_telemetry.set_ps_constant_f, {
  if (count < 10) {
    REXLOG_INFO("[D3D_HOOK] SetPSConstantF #{} dev={:08X} start={} count={}",
                count + 1, ctx.r3.u32, ctx.r4.u32, ctx.r6.u32);
  }
})

// 13. SetStreamSource (0x8247F700)
BEN10_NXR_HOOK(8247F700, SetStreamSource, g_telemetry.set_stream_source, {
  if (count < 10 || (count % 500 == 0)) {
    REXLOG_INFO("[D3D_HOOK] SetStreamSource #{} dev={:08X} stream={} buf={:08X} stride={}",
                count + 1, ctx.r3.u32, ctx.r4.u32, ctx.r5.u32, ctx.r7.u32);
  }
})

// 14. SetIndices (0x8247F8A8)
BEN10_NXR_HOOK(8247F8A8, SetIndices, g_telemetry.set_indices, {
  if (count < 10 || (count % 500 == 0)) {
    REXLOG_INFO("[D3D_HOOK] SetIndices #{} dev={:08X} ib={:08X}",
                count + 1, ctx.r3.u32, ctx.r4.u32);
  }
})

// 15. SetTexture (0x824846E0)
BEN10_NXR_HOOK(824846E0, SetTexture, g_telemetry.set_texture, {
  if (count < 10) {
    REXLOG_INFO("[D3D_HOOK] SetTexture #{} dev={:08X} sampler={} tex={:08X}",
                count + 1, ctx.r3.u32, ctx.r4.u32, ctx.r5.u32);
  }
})

// 16. SetSamplerState (0x8247F028) - State tracked via dirty masks/shadow, no NXR hook needed
BEN10_TELEM_HOOK(8247F028, SetSamplerState, g_telemetry.set_sampler_state, {
  if (count < 5) {
    REXLOG_INFO("[D3D_HOOK] SetSamplerState #{} dev={:08X} sampler={} type={} val={:08X}",
                count + 1, ctx.r3.u32, ctx.r4.u32, ctx.r5.u32, ctx.r6.u32);
  }
})

// 17. Swap / Flush (0x82486A88)
BEN10_NXR_HOOK(82486A88, Swap, g_telemetry.swap, {
  if (count < 5 || (count % 150 == 0)) {
    REXLOG_INFO("[D3D_HOOK] Swap/Flush #{} dev={:08X} mode={}",
                count + 1, ctx.r3.u32, ctx.r4.u32);
  }
})

// 18. Present (0x8248B2F0) - calls VdSwap (0x82648594)
BEN10_NXR_HOOK(8248B2F0, Present, g_telemetry.present, {
  if (count < 5 || (count % 150 == 0)) {
    REXLOG_INFO("[D3D_HOOK] Present #{} dev={:08X} frontTexture={:08X} presentationArgs={:08X}",
                count + 1, ctx.r3.u32, ctx.r4.u32, ctx.r5.u32);
    if (count % 300 == 0 && count > 0) {
      PrintBen10HookTelemetry();
    }
  }
})
