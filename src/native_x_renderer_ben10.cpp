// cosmic_destruct - Ben 10: Ultimate Alien - Cosmic Destruction XDK D3D Hooks & Profile

#include "shader_direct_upload.h"
#include "d3d9_direct.h"
#include "d3d9_oracle.h"

#define PAPAYA_TRY_DIRECT_DRAW(call_id)                                              \
  (cosmic_destruct::d3d9::direct_enabled &&                                          \
   cosmic_destruct::d3d9::TryDirectDraw(::native_x_renderer::Call::k##call_id, ctx, base))

#define PAPAYA_TRY_DIRECT_SETTER(call_id)                                            \
  ([&]() -> bool {                                                                   \
    if (!cosmic_destruct::d3d9::direct_enabled) return false;                        \
    using Call = ::native_x_renderer::Call;                                          \
    if constexpr (Call::k##call_id == Call::kSetTexture)                             \
      return cosmic_destruct::d3d9::TryDirectSetTexture(ctx, base);                  \
    else if constexpr (Call::k##call_id == Call::kSetStreamSource)                   \
      return cosmic_destruct::d3d9::TryDirectSetStreamSource(ctx, base);             \
    else if constexpr (Call::k##call_id == Call::kSetIndices)                        \
      return cosmic_destruct::d3d9::TryDirectSetIndices(ctx, base);                  \
    else                                                                             \
      return false;                                                                  \
  }())

#define PAPAYA_TRY_DIRECT_CONST(pixel, ctx, base)                                    \
  (cosmic_destruct::d3d9::direct_enabled                                             \
       ? cosmic_destruct::d3d9::TryDirectConstantUpload((pixel), (ctx), (base))      \
       : cosmic_destruct::UploadConstants<(pixel)>((ctx), (base)))

#define PAPAYA_NOTE_TILING_BEGIN()                                                   \
  if (cosmic_destruct::d3d9::direct_enabled) cosmic_destruct::d3d9::NoteTilingBegin()

#define PAPAYA_NOTE_TILING_END()                                                     \
  if (cosmic_destruct::d3d9::direct_enabled) cosmic_destruct::d3d9::NoteTilingEnd()

#define PAPAYA_NOTE_SHADOW_MUTATION()                                                \
  if (cosmic_destruct::d3d9::direct_enabled) cosmic_destruct::d3d9::NoteShadowMutation()

#define PAPAYA_FLUSH_DIRECT_STATS() \
  if (cosmic_destruct::d3d9::direct_enabled) cosmic_destruct::d3d9::FlushDirectStats()
#define PAPAYA_PRINT_DIRECT_STATS() cosmic_destruct::d3d9::PrintDirectStats()

#define PAPAYA_FINISH_DIRECT_FALLBACK(call_id, saved_dev)                            \
  if (cosmic_destruct::d3d9::direct_enabled)                                         \
    cosmic_destruct::d3d9::FinishDirectDrawFallback(::native_x_renderer::Call::k##call_id, (saved_dev), base)

#define PAPAYA_OBSERVE_ENTRY(call_id) \
  if (cosmic_destruct::d3d9::enabled) [[unlikely]] \
    cosmic_destruct::d3d9::Enter(::native_x_renderer::Call::k##call_id, ctx, base)

#define PAPAYA_TEXTURE_CHECK(call_id) \
  [[maybe_unused]] auto texture_check = [] (const PPCContext& saved, uint8_t* memory) { \
    if constexpr (::native_x_renderer::Call::k##call_id == ::native_x_renderer::Call::kSetTexture) \
      return cosmic_destruct::d3d9::TextureCheck{cosmic_destruct::d3d9::enabled ? memory : nullptr, \
                                                 saved.r3.u32, saved.r4.u32}; \
    else return false; \
  }(ctx, base)
#define PAPAYA_FAST_CONSTANT_UPLOAD 1
#define PAPAYA_NXR_NAMESPACE cosmic_destruct
#define PAPAYA_NXR_PROFILE_FN GetBen10Profile
#define PAPAYA_NXR_SET_ACTIVE_FN SetBen10HooksActive
#define PAPAYA_NXR_ARE_ACTIVE_FN AreBen10HooksActive
#define PAPAYA_NXR_PRINT_TELEM_FN PrintBen10HookTelemetry

#define PAPAYA_NXR_GAME_NAME "Ben 10: Ultimate Alien - Cosmic Destruction"
#define PAPAYA_NXR_XDK_VERSION "2.0.11164.0"
#define PAPAYA_NXR_UPSCALE_CALLER 0x82433720
#define PAPAYA_NXR_SCENE_CALLER 0x82433720
#define PAPAYA_NXR_POST_FLAGS_DELTA 0
#define PAPAYA_NXR_PRESENT_WAIT_OFFSET 15152

#define PAPAYA_ADDR_BEGIN_TILING 82487218
#define PAPAYA_ADDR_END_TILING 82487880
#define PAPAYA_ADDR_KICK_SEGMENT 824829B8
#define PAPAYA_ADDR_NEW_SEGMENT 82481ED8
#define PAPAYA_ADDR_DRAW_VERTICES_UP 82480B08
#define PAPAYA_ADDR_DRAW_VERTICES 82480B50
#define PAPAYA_ADDR_DRAW_INDEXED_VERTICES 82480F40
#define PAPAYA_ADDR_SET_RENDER_TARGET 82480040
#define PAPAYA_ADDR_SET_DEPTH_STENCIL 82480390
#define PAPAYA_ADDR_RESOLVE 82489AC8
#define PAPAYA_ADDR_CLEAR 82489238
#define PAPAYA_ADDR_CLEAR_F 82489110
#define PAPAYA_ADDR_SET_VIEWPORT 8247FCA8
#define PAPAYA_ADDR_SET_SCISSOR_RECT 8247FF00
#define PAPAYA_ADDR_SET_VERTEX_SHADER 8247B2E8
#define PAPAYA_ADDR_SET_PIXEL_SHADER 8247B128
#define PAPAYA_ADDR_SET_VS_CONST_F 8247AF40
#define PAPAYA_ADDR_SET_PS_CONST_F 8247B018
#define PAPAYA_ADDR_SET_STREAM_SOURCE 8247F700
#define PAPAYA_ADDR_SET_INDICES 8247F8A8
#define PAPAYA_ADDR_SET_TEXTURE 824846E0
#define PAPAYA_ADDR_SET_SAMPLER_STATE 8247F028
#define PAPAYA_ADDR_SWAP 82486A88
#define PAPAYA_ADDR_PRESENT 8248B2F0
#define PAPAYA_ADDR_SUBMIT_WRITEBACK 82482420
#define PAPAYA_ADDR_SUBMIT_PACKET_BUILDER 82481550
#define PAPAYA_ADDR_SUBMIT_RING_KICK 82482010
#define PAPAYA_ADDR_GPU_FENCE_WAIT 82481B50
#define PAPAYA_ADDR_FENCE_POLL 824868B8
#define PAPAYA_FENCE_POLL_RETURN 0x82481BE8u

#include "native_x_renderer_papaya_impl.h"

REX_EXTERN(__imp__sub_8247B4B8);
REX_HOOK_RAW(sub_8247B4B8) {
  PAPAYA_OBSERVE_ENTRY(SetVertexDeclaration);
  __imp__sub_8247B4B8(ctx, base);
}

#ifndef COSMIC_SHADER_UPLOAD_PROBE
REX_EXTERN(__imp__sub_82166B08);
REX_HOOK_RAW(sub_82166B08) {
  if (!native_x_renderer::detail::g_track_shadow_setters &&
      !cosmic_destruct::g_hooks_active.load(std::memory_order_relaxed) &&
      cosmic::metal::GetNativeMetalSettings().direct_shader_upload.Get() &&
      cosmic_destruct::TryDirectShaderUpload(ctx, base, sub_8247B018)) return;
  __imp__sub_82166B08(ctx, base);
}
#else
// Identify the caller before the shared packing routine overwrites the guest LR.
// Leave every guest store, dirty bit update and register side effect intact.
namespace {
struct UploadStats {
  uint64_t calls = 0, same = 0, same_dirty = 0;
};
thread_local UploadStats uploads[4];
thread_local unsigned upload_source = 3;
thread_local uint64_t upload_count = 0;
}  // namespace

REX_EXTERN(__imp__sub_82166B08);
REX_HOOK_RAW(sub_82166B08) {
  const auto saved = upload_source;
  switch (ctx.lr) {
    case 0x8216733C: upload_source = 0; break;  // 821672D8
    case 0x821673BC: upload_source = 1; break;  // 82167358
    case 0x82167464: upload_source = 2; break;  // 821673D8
    default: upload_source = 3; break;
  }
  __imp__sub_82166B08(ctx, base);
  upload_source = saved;
}

void cosmic_destruct::ObserveShaderUpload(const uint8_t* from, const uint8_t* to, uint32_t bytes,
                                          const uint8_t* dirty, uint64_t mask) {
  auto& stats = uploads[upload_source];
  ++stats.calls;
  if (std::memcmp(from, to, bytes) == 0) {
    ++stats.same;
    uint64_t bits;
    std::memcpy(&bits, dirty, sizeof(bits));
    if (mask && (__builtin_bswap64(bits) & mask) == mask) ++stats.same_dirty;
  }
  if (++upload_count % 500000 == 0) {
    for (unsigned i = 0; i < 4; ++i) {
      const auto& row = uploads[i];
      REXLOG_INFO("[SHADER_UPLOAD_PROBE] total={} group={} calls={} same={} same_dirty={}",
                  upload_count, i, row.calls, row.same, row.same_dirty);
    }
  }
}
#endif
