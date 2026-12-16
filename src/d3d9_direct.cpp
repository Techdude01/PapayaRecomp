#include "d3d9_direct.h"

#include "d3d9_prediction.h"
#include "native_x_renderer_ben10.h"
#include "shader_upload.h"

#include <native_x_renderer/hooks.h>
#include <rex/logging/log_category.h>

#include <atomic>
#include <bit>
#include <cstring>
#include <unordered_map>
#include <utility>
#include <vector>

namespace cosmic_destruct {

void SetDirectD3D9(bool enabled) { d3d9::SetDirectEnabled(enabled); }

}  // namespace cosmic_destruct

namespace cosmic_destruct::d3d9 {

using D = Ben10DeviceOffsets;

bool direct_enabled = false;

namespace {

// Scratch physical address used for synthetic inline vertex fetch descriptors on direct
// DrawVerticesUP calls; safely inside 512 MiB physical memory and overlaid via Command::copies.
constexpr uint32_t kDirectInlineVa = 0x1FE00000u;

struct DirectStats {
  std::atomic<uint64_t> draw_indexed_hit{0};
  std::atomic<uint64_t> draw_vertices_hit{0};
  std::atomic<uint64_t> draw_up_hit{0};
  std::atomic<uint64_t> fallback_shader{0};
  std::atomic<uint64_t> fallback_tiling_rt{0};
  std::atomic<uint64_t> fallback_clip{0};
  std::atomic<uint64_t> fallback_other{0};
  std::atomic<uint64_t> fallback_uninit{0};
  std::atomic<uint64_t> float_pre_flush{0};
  std::atomic<uint64_t> shader_cache_hit{0};
  std::atomic<uint64_t> shader_cache_learned{0};
  std::atomic<uint64_t> shader_miss_no_vs{0};
  std::atomic<uint64_t> shader_miss_lookup{0};
  std::atomic<uint64_t> shader_learn_skip{0};
  std::atomic<uint64_t> set_texture_hit{0};
  std::atomic<uint64_t> set_texture_fallback{0};
  std::atomic<uint64_t> set_stream_hit{0};
  std::atomic<uint64_t> set_stream_fallback{0};
  std::atomic<uint64_t> set_indices_hit{0};
  std::atomic<uint64_t> set_indices_fallback{0};
  std::atomic<uint64_t> set_const_general_hit{0};
};
DirectStats g_stats;

thread_local bool t_in_tiling = false;
thread_local bool t_force_shadow_sync = true;

constexpr size_t kMaxShaderCacheEntries = 8192;

struct ShaderFlushKey {
  uint64_t strides_lo = 0;
  uint64_t strides_hi = 0;
  uint32_t device = 0;
  uint32_t g0_shader_flags = 0;
  uint32_t vs = 0;
  uint32_t ps = 0;
  uint32_t vdecl = 0;
  uint32_t rt0 = 0;
  uint32_t prev_12876 = 0;
  uint32_t flags_10940 = 0;
  uint32_t reg_10372 = 0;
  uint32_t reg_10528 = 0;
  uint32_t reg_10532 = 0;
  uint32_t reg_10548 = 0;
  uint32_t reg_10556 = 0;
  uint32_t reg_10560 = 0;
  uint32_t reg_10580 = 0;
  uint32_t val_12028 = 0;
  uint32_t val_13712 = 0;
  uint32_t val_13720 = 0;
  uint32_t vs_tag = 0;
  uint32_t ps_tag = 0;
  uint32_t vdecl_tag = 0;
  uint32_t reserved = 0;

  bool operator==(const ShaderFlushKey&) const = default;
};
static_assert(sizeof(ShaderFlushKey) == 2 * sizeof(uint64_t) + 22 * sizeof(uint32_t));

struct ShaderFlushKeyHash {
  size_t operator()(const ShaderFlushKey& k) const noexcept {
    auto mix = [](uint64_t h, uint64_t v) noexcept -> uint64_t {
      h ^= v + 0x9e3779b97f4a7c15ULL + (h << 6) + (h >> 2);
      return h;
    };
    uint64_t h = 0x9e3779b97f4a7c15ULL;
    h = mix(h, k.strides_lo);
    h = mix(h, k.strides_hi);
    h = mix(h, (uint64_t(k.device) << 32) | k.g0_shader_flags);
    h = mix(h, (uint64_t(k.vs) << 32) | k.ps);
    h = mix(h, (uint64_t(k.vdecl) << 32) | k.rt0);
    h = mix(h, (uint64_t(k.prev_12876) << 32) | k.flags_10940);
    h = mix(h, (uint64_t(k.reg_10372) << 32) | k.reg_10528);
    h = mix(h, (uint64_t(k.reg_10532) << 32) | k.reg_10548);
    h = mix(h, (uint64_t(k.reg_10556) << 32) | k.reg_10560);
    h = mix(h, (uint64_t(k.reg_10580) << 32) | k.val_12028);
    h = mix(h, (uint64_t(k.val_13712) << 32) | k.val_13720);
    h = mix(h, (uint64_t(k.vs_tag) << 32) | k.ps_tag);
    h = mix(h, k.vdecl_tag);
    return size_t(h);
  }
};

struct ShaderFlushEntry {
  const void* vs_program = nullptr;
  const void* ps_program = nullptr;
  uint32_t sq_2180 = 0;
  uint32_t sq_2181 = 0;
  uint32_t sq_2182 = 0;
  uint32_t out_10372 = 0;
  uint32_t out_10528 = 0;
  uint32_t out_10532 = 0;
  uint32_t out_10536 = 0;
  uint32_t out_10560 = 0;
  uint32_t out_10580 = 0;
  uint32_t out_12876 = 0;
  uint8_t out_10941 = 0;
  uint8_t out_10942 = 0;
  uint8_t out_10943 = 0;
  uint64_t out_12008 = 0;
  uint64_t out_12016 = 0;
  std::vector<std::pair<uint32_t, uint32_t>> loads;
};

struct PendingShaderLearn {
  bool active = false;
  uint32_t epoch = 0;
  ShaderFlushKey key{};
};

thread_local uint32_t t_cache_epoch = UINT32_MAX;
thread_local std::unordered_map<ShaderFlushKey, ShaderFlushEntry, ShaderFlushKeyHash> t_shader_cache;
thread_local PendingShaderLearn t_pending_learn{};

inline void WriteGuestU32(uint8_t* base, uint32_t guest_addr, uint32_t value) {
  const uint32_t be = std::byteswap(value);
  std::memcpy(rex::memory::GuestPtr<uint8_t*>(base, guest_addr), &be, sizeof(be));
}

inline uint64_t ReadGuestU64(uint8_t* base, uint32_t guest_addr) {
  uint64_t value;
  std::memcpy(&value, rex::memory::GuestPtr<const uint8_t*>(base, guest_addr), sizeof(value));
  return std::byteswap(value);
}

inline void WriteGuestU64(uint8_t* base, uint32_t guest_addr, uint64_t value) {
  const uint64_t be = std::byteswap(value);
  std::memcpy(rex::memory::GuestPtr<uint8_t*>(base, guest_addr), &be, sizeof(be));
}

inline uint8_t ReadGuestU8(uint8_t* base, uint32_t guest_addr) {
  return *rex::memory::GuestPtr<const uint8_t*>(base, guest_addr);
}

inline void WriteGuestU8(uint8_t* base, uint32_t guest_addr, uint8_t value) {
  *rex::memory::GuestPtr<uint8_t*>(base, guest_addr) = value;
}

inline ShaderFlushKey MakeShaderFlushKey(uint8_t* base, uint32_t dev, uint32_t g0_shader_flags,
                                           int up_stride_dw = -1) {
  ShaderFlushKey k{};
  k.device = dev;
  k.g0_shader_flags = g0_shader_flags;
  k.vs = ReadGuestU32(base, dev + D::kVertexShader);
  k.ps = ReadGuestU32(base, dev + D::kPixelShader);
  k.vdecl = ReadGuestU32(base, dev + 11992);
  k.rt0 = ReadGuestU32(base, dev + D::kRenderTargets);
  k.prev_12876 = ReadGuestU32(base, dev + 12876);
  k.flags_10940 = ReadGuestU32(base, dev + D::kFlags);
  k.reg_10372 = ReadGuestU32(base, dev + 10372);
  k.reg_10528 = ReadGuestU32(base, dev + 10528);
  k.reg_10532 = ReadGuestU32(base, dev + 10532);
  k.reg_10548 = ReadGuestU32(base, dev + 10548);
  k.reg_10556 = ReadGuestU32(base, dev + 10556);
  k.reg_10560 = ReadGuestU32(base, dev + 10560);
  k.reg_10580 = ReadGuestU32(base, dev + 10580);
  k.val_12028 = ReadGuestU32(base, dev + 12028);
  k.val_13712 = ReadGuestU32(base, dev + 13712);
  k.val_13720 = ReadGuestU32(base, dev + 13720);
  k.strides_lo = ReadGuestU64(base, dev + D::kVertexBufferStrides);
  if (up_stride_dw >= 0) {
    k.strides_lo = (k.strides_lo & 0x00FFFFFFFFFFFFFFULL) | (uint64_t(uint8_t(up_stride_dw)) << 56);
  }
  k.strides_hi = ReadGuestU64(base, dev + D::kVertexBufferStrides + 8);
  if (k.vs) k.vs_tag = ReadGuestU32(base, k.vs + 32) ^ ReadGuestU32(base, k.vs + 896);
  if (k.ps) k.ps_tag = ReadGuestU32(base, k.ps + 24) ^ ReadGuestU32(base, k.ps + 64);
  if (k.vdecl) k.vdecl_tag = ReadGuestU32(base, k.vdecl + 0) ^ ReadGuestU32(base, k.vdecl + 4);
  return k;
}

inline void ApplyShaderFlushToGuest(uint8_t* base, uint32_t dev, const ShaderFlushEntry& e) {
  WriteGuestU32(base, dev + 10372, e.out_10372);
  WriteGuestU32(base, dev + 10528, e.out_10528);
  WriteGuestU32(base, dev + 10532, e.out_10532);
  WriteGuestU32(base, dev + 10536, e.out_10536);
  WriteGuestU32(base, dev + 10560, e.out_10560);
  WriteGuestU32(base, dev + 10580, e.out_10580);
  WriteGuestU32(base, dev + 12876, e.out_12876);
  WriteGuestU8(base, dev + 10941, e.out_10941);
  WriteGuestU8(base, dev + 10942, e.out_10942);
  WriteGuestU8(base, dev + 10943, e.out_10943);
  WriteGuestU64(base, dev + 12008, e.out_12008);
  WriteGuestU64(base, dev + 12016, e.out_12016);
}

inline bool TryPreFlushFloats(uint8_t* base, uint32_t dev, uint64_t vs_dirty, uint64_t ps_dirty) {
  if ((vs_dirty | ps_dirty) == 0) return false;
  if (!::native_x_renderer::detail::FlushDirectFloatConstants(dev, vs_dirty, ps_dirty, base)) {
    return false;
  }
  if (vs_dirty) WriteGuestU64(base, dev + D::kVsConstantsDirty, 0);
  if (ps_dirty) WriteGuestU64(base, dev + D::kPsConstantsDirty, 0);
  g_stats.float_pre_flush.fetch_add(1, std::memory_order_relaxed);
  return true;
}

}  // namespace

void SetDirectEnabled(bool enabled) {
  direct_enabled = enabled;
  REXLOG_INFO("[DIRECT_D3D9] Enabled={}", enabled);
  if (enabled) {
    static std::atomic<bool> atexit_registered{false};
    if (!atexit_registered.exchange(true)) {
      std::atexit(PrintDirectStats);
    }
  }
}

void NoteTilingBegin() {
  t_in_tiling = true;
  t_force_shadow_sync = true;
}

void NoteTilingEnd() {
  t_in_tiling = false;
  t_force_shadow_sync = true;
}

void NoteShadowMutation() { t_force_shadow_sync = true; }

bool IsInTiling() { return t_in_tiling; }

bool TryDirectDraw(native_x_renderer::Call call, PPCContext& ctx, uint8_t* base) {
  using Call = native_x_renderer::Call;
  t_pending_learn.active = false;
  if (!::native_x_renderer::detail::g_tracker_initialized) {
    g_stats.fallback_uninit.fetch_add(1, std::memory_order_relaxed);
    t_force_shadow_sync = true;
    return false;
  }
  const uint32_t dev = ctx.r3.u32;
  if (!dev) {
    g_stats.fallback_other.fetch_add(1, std::memory_order_relaxed);
    t_force_shadow_sync = true;
    return false;
  }

  const uint64_t vs_dirty = ReadGuestU64(base, dev + D::kVsConstantsDirty);
  const uint64_t ps_dirty = ReadGuestU64(base, dev + D::kPsConstantsDirty);
  const uint64_t g0 = ReadGuestU64(base, dev + D::kGroupDirty0);
  const uint64_t g1 = ReadGuestU64(base, dev + D::kGroupDirty1);
  const uint64_t g2 = ReadGuestU64(base, dev + D::kGroupDirty2);
  const uint64_t tiling_mask = ReadGuestU64(base, dev + 40);

  if ((g0 & tiling_mask) != 0) {
    g_stats.fallback_tiling_rt.fetch_add(1, std::memory_order_relaxed);
    TryPreFlushFloats(base, dev, vs_dirty, ps_dirty);
    t_force_shadow_sync = true;
    return false;
  }
  if ((g2 & (63ULL << 49)) != 0) {
    g_stats.fallback_clip.fetch_add(1, std::memory_order_relaxed);
    TryPreFlushFloats(base, dev, vs_dirty, ps_dirty);
    t_force_shadow_sync = true;
    return false;
  }

  const bool indexed = call == Call::kDrawIndexedVertices;
  const bool up = call == Call::kDrawVerticesUP;
  const uint32_t prim = ctx.r4.u32;
  const uint32_t count = indexed ? ctx.r7.u32 : (up ? ctx.r5.u32 : ctx.r6.u32);
  if (count == 0 || count > 65535u) {
    g_stats.fallback_other.fetch_add(1, std::memory_order_relaxed);
    TryPreFlushFloats(base, dev, vs_dirty, ps_dirty);
    t_force_shadow_sync = true;
    return false;
  }

  native_x_renderer::detail::DirectDrawInput in{};
  in.call = call;
  in.device = dev;
  in.vs_dirty = vs_dirty;
  in.ps_dirty = ps_dirty;
  in.group0_dirty = g0;
  in.group1_dirty = g1;
  in.group2_dirty = g2;
  in.sync_shadow = t_force_shadow_sync;
  in.has_vertex_shader = ReadGuestU32(base, dev + D::kVertexShader) != 0;
  in.has_pixel_shader = ReadGuestU32(base, dev + D::kPixelShader) != 0;

  uint64_t effective_g0 = g0;
  int up_stride_override = -1;

  if (indexed) {
    const uint32_t ib = ReadGuestU32(base, dev + D::kIndexBuffer);
    if (!ib) {
      g_stats.fallback_other.fetch_add(1, std::memory_order_relaxed);
      TryPreFlushFloats(base, dev, vs_dirty, ps_dirty);
      t_force_shadow_sync = true;
      return false;
    }
    const DrawWords dw = Indexed(prim, ctx.r5.u32, ctx.r6.u32, count,
                                 ReadGuestU32(base, ib), ReadGuestU32(base, ib + 24));
    in.indexed = true;
    in.draw_initiator = dw.initiator;
    in.indx_offset = dw.offset;
    in.dma_base = dw.dma_base;
    in.dma_size = dw.dma_size;
  } else if (up) {
    const uint32_t user_ptr = ctx.r6.u32;
    const uint32_t stride = ctx.r7.u32;
    const uint64_t bytes = uint64_t(count) * stride;
    if (!user_ptr || !stride || (stride & 3u) != 0 || (stride >> 2) > 255u || bytes > (1u << 20)) {
      g_stats.fallback_other.fetch_add(1, std::memory_order_relaxed);
      TryPreFlushFloats(base, dev, vs_dirty, ps_dirty);
      t_force_shadow_sync = true;
      return false;
    }
    const uint8_t up_stride_dw = uint8_t(stride >> 2);
    up_stride_override = int(up_stride_dw);
    if (in.has_vertex_shader && up_stride_dw != ReadGuestU8(base, dev + 12008)) {
      effective_g0 |= 0x80000ULL;
    }
    in.group1_dirty = g1 & ~1ULL;
    const DrawWords dw = Vertices(prim, 0, count);
    in.draw_initiator = dw.initiator;
    in.indx_offset = dw.offset;
    in.has_inline = true;
    in.inline_fetch = InlineFetch(kDirectInlineVa, uint32_t(bytes));
    in.inline_phys_addr = in.inline_fetch[4] & ~3u;
    in.inline_src = rex::memory::GuestPtr<const uint8_t*>(base, user_ptr);
    in.inline_bytes = uint32_t(bytes);
  } else {
    const DrawWords dw = Vertices(prim, ctx.r5.u32, count);
    in.draw_initiator = dw.initiator;
    in.indx_offset = dw.offset;
  }

  in.group0_dirty = effective_g0;
  bool shader_hit = false;
  const uint32_t shader_flags = uint32_t(effective_g0 & 0x1E0000ULL);
  if (shader_flags != 0) {
    if (!in.has_vertex_shader) {
      g_stats.fallback_shader.fetch_add(1, std::memory_order_relaxed);
      g_stats.shader_miss_no_vs.fetch_add(1, std::memory_order_relaxed);
      TryPreFlushFloats(base, dev, vs_dirty, ps_dirty);
      t_force_shadow_sync = true;
      return false;
    }
    const uint32_t epoch = ::native_x_renderer::detail::g_tracker_epoch;
    if (t_cache_epoch != epoch) {
      t_shader_cache.clear();
      t_shader_cache.reserve(1024);
      t_cache_epoch = epoch;
    }
    const ShaderFlushKey key = MakeShaderFlushKey(base, dev, shader_flags, up_stride_override);
    auto it = t_shader_cache.find(key);
    if (it == t_shader_cache.end()) {
      t_pending_learn = {true, t_cache_epoch, key};
      g_stats.fallback_shader.fetch_add(1, std::memory_order_relaxed);
      g_stats.shader_miss_lookup.fetch_add(1, std::memory_order_relaxed);
      TryPreFlushFloats(base, dev, vs_dirty, ps_dirty);
      t_force_shadow_sync = true;
      return false;
    }
    const ShaderFlushEntry& entry = it->second;
    if ((in.has_vertex_shader && !entry.vs_program) ||
        (in.has_pixel_shader && !entry.ps_program)) {
      g_stats.fallback_shader.fetch_add(1, std::memory_order_relaxed);
      TryPreFlushFloats(base, dev, vs_dirty, ps_dirty);
      t_force_shadow_sync = true;
      return false;
    }
    ApplyShaderFlushToGuest(base, dev, entry);
    in.has_shader_override = true;
    in.vs_program = entry.vs_program;
    in.ps_program = entry.ps_program;
    in.sq_2180 = entry.sq_2180;
    in.sq_2181 = entry.sq_2181;
    in.sq_2182 = entry.sq_2182;
    in.shader_loads = entry.loads.data();
    in.shader_load_count = uint32_t(entry.loads.size());
    shader_hit = true;
  }

  if (!::native_x_renderer::detail::TryDirectDraw(in, base)) {
    g_stats.fallback_other.fetch_add(1, std::memory_order_relaxed);
    TryPreFlushFloats(base, dev, vs_dirty, ps_dirty);
    t_force_shadow_sync = true;
    return false;
  }

  // Clear XDK dirty masks only after the direct draw succeeds cleanly.
  // DrawVerticesUP (sub_82480670 loc_82480AE0) leaves fetch slot 31 dirty (bit 0) so the next
  // normal draw refreshes stream 0 from the guest shadow instead of keeping the inline fetch.
  WriteGuestU64(base, dev + D::kVsConstantsDirty, 0);
  WriteGuestU64(base, dev + D::kPsConstantsDirty, 0);
  WriteGuestU64(base, dev + D::kGroupDirty0, 0);
  WriteGuestU64(base, dev + D::kGroupDirty1, up ? 1ULL : 0ULL);
  WriteGuestU64(base, dev + D::kGroupDirty2, 0);
  t_force_shadow_sync = false;

  if (shader_hit) g_stats.shader_cache_hit.fetch_add(1, std::memory_order_relaxed);
  if (indexed) g_stats.draw_indexed_hit.fetch_add(1, std::memory_order_relaxed);
  else if (up) g_stats.draw_up_hit.fetch_add(1, std::memory_order_relaxed);
  else g_stats.draw_vertices_hit.fetch_add(1, std::memory_order_relaxed);
  return true;
}

void FinishDirectDrawFallback(native_x_renderer::Call call, uint32_t dev, uint8_t* base) {
  (void)call;
  if (!t_pending_learn.active) return;
  const PendingShaderLearn pending = t_pending_learn;
  t_pending_learn.active = false;
  if (!dev || pending.key.device != dev ||
      pending.epoch != ::native_x_renderer::detail::g_tracker_epoch) {
    g_stats.shader_learn_skip.fetch_add(1, std::memory_order_relaxed);
    return;
  }
  ::native_x_renderer::detail::LearnedShaderFlush learned{};
  if (!::native_x_renderer::detail::CaptureLastShaderFlush(learned)) {
    g_stats.shader_learn_skip.fetch_add(1, std::memory_order_relaxed);
    return;
  }
  if ((pending.key.vs && !learned.vs_program) || (pending.key.ps && !learned.ps_program)) {
    g_stats.shader_learn_skip.fetch_add(1, std::memory_order_relaxed);
    return;
  }
  if (t_shader_cache.size() >= kMaxShaderCacheEntries) {
    g_stats.shader_learn_skip.fetch_add(1, std::memory_order_relaxed);
    return;
  }

  ShaderFlushEntry entry{};
  entry.vs_program = learned.vs_program;
  entry.ps_program = learned.ps_program;
  entry.sq_2180 = learned.sq_2180;
  entry.sq_2181 = learned.sq_2181;
  entry.sq_2182 = learned.sq_2182;
  entry.out_10372 = ReadGuestU32(base, dev + 10372);
  entry.out_10528 = ReadGuestU32(base, dev + 10528);
  entry.out_10532 = ReadGuestU32(base, dev + 10532);
  entry.out_10536 = ReadGuestU32(base, dev + 10536);
  entry.out_10560 = ReadGuestU32(base, dev + 10560);
  entry.out_10580 = ReadGuestU32(base, dev + 10580);
  entry.out_12876 = ReadGuestU32(base, dev + 12876);
  entry.out_10941 = ReadGuestU8(base, dev + 10941);
  entry.out_10942 = ReadGuestU8(base, dev + 10942);
  entry.out_10943 = ReadGuestU8(base, dev + 10943);
  entry.out_12008 = ReadGuestU64(base, dev + 12008);
  entry.out_12016 = ReadGuestU64(base, dev + 12016);
  entry.loads = std::move(learned.loads);

  auto [it, inserted] = t_shader_cache.emplace(pending.key, std::move(entry));
  if (inserted) g_stats.shader_cache_learned.fetch_add(1, std::memory_order_relaxed);
  else g_stats.shader_learn_skip.fetch_add(1, std::memory_order_relaxed);
}

bool TryDirectSetTexture(PPCContext& ctx, uint8_t* base) {
  const uint32_t dev = ctx.r3.u32;
  const uint32_t slot = ctx.r4.u32;
  const uint32_t tex = ctx.r5.u32;
  const uint64_t dirty_bit = ctx.r6.u64;
  if (!dev || slot >= 26u) {
    g_stats.set_texture_fallback.fetch_add(1, std::memory_order_relaxed);
    return false;
  }
  const uint32_t old_tex = ReadGuestU32(base, dev + D::kTextures + 4 * slot);
  const uint32_t fence = ReadGuestU32(base, dev + D::kFenceCounter);
  if (old_tex != 0 && fence == 0) {
    g_stats.set_texture_fallback.fetch_add(1, std::memory_order_relaxed);
    return false;
  }

  const uint32_t fetch_addr = dev + D::kFetchConstants + 24 * slot;
  if (tex != 0) {
    Fetch old_fetch{};
    Fetch desc{};
    for (unsigned i = 0; i < 6; ++i) {
      old_fetch[i] = ReadGuestU32(base, fetch_addr + 4 * i);
      desc[i] = ReadGuestU32(base, tex + 28 + 4 * i);
    }
    const uint8_t min_lod = ReadGuestU8(base, dev + 12126 + slot);
    const uint8_t max_lod = ReadGuestU8(base, dev + 12152 + slot);
    const Fetch merged = BindTexture(old_fetch, desc, min_lod, max_lod);
    for (unsigned i = 0; i < 6; ++i) {
      WriteGuestU32(base, fetch_addr + 4 * i, merged[i]);
    }
    WriteGuestU64(base, dev + D::kGroupDirty1, ReadGuestU64(base, dev + D::kGroupDirty1) | dirty_bit);
  } else {
    WriteGuestU32(base, fetch_addr, ReadGuestU32(base, fetch_addr) & ~3u);
  }

  WriteGuestU32(base, dev + D::kTextures + 4 * slot, tex);
  if (old_tex != 0) WriteGuestU32(base, old_tex + 8, fence);
  g_stats.set_texture_hit.fetch_add(1, std::memory_order_relaxed);
  return true;
}

bool TryDirectSetStreamSource(PPCContext& ctx, uint8_t* base) {
  const uint32_t dev = ctx.r3.u32;
  const uint32_t stream = ctx.r4.u32;
  const uint32_t vb = ctx.r5.u32;
  const uint32_t offset = ctx.r6.u32;
  const uint32_t stride = ctx.r7.u32;
  const uint64_t dirty_bit = ctx.r8.u64;
  if (!dev || stream >= 16u) {
    g_stats.set_stream_fallback.fetch_add(1, std::memory_order_relaxed);
    return false;
  }
  const uint32_t old_vb = ReadGuestU32(base, dev + D::kVertexBuffers + 4 * stream);
  const uint32_t fence = ReadGuestU32(base, dev + D::kFenceCounter);
  if (old_vb != 0 && fence == 0) {
    g_stats.set_stream_fallback.fetch_add(1, std::memory_order_relaxed);
    return false;
  }

  if (vb != 0) {
    const uint32_t vb_addr = ReadGuestU32(base, vb + 24) + offset;
    const uint32_t vb_size = ReadGuestU32(base, vb + 28) - offset;
    const uint32_t slot_addr = dev + D::kFetchConstants + 4 * (190 - 2 * stream);
    WriteGuestU32(base, slot_addr, Physical(vb_addr));
    WriteGuestU32(base, slot_addr + 4, vb_size);
    WriteGuestU64(base, dev + D::kGroupDirty1, ReadGuestU64(base, dev + D::kGroupDirty1) | dirty_bit);
  }

  WriteGuestU32(base, dev + D::kVertexBuffers + 4 * stream, vb);
  WriteGuestU8(base, dev + D::kVertexBufferStrides + stream, uint8_t((stride >> 2) & 0xFFu));
  const uint32_t stride_dw = (stride >> 2) & 0x3FFFFFFFu;
  if (stride_dw != 0 && stride_dw != ReadGuestU8(base, dev + 12008 + stream)) {
    WriteGuestU64(base, dev + D::kGroupDirty0, ReadGuestU64(base, dev + D::kGroupDirty0) | 0x80000ULL);
  }
  if (old_vb != 0) WriteGuestU32(base, old_vb + 8, fence);
  g_stats.set_stream_hit.fetch_add(1, std::memory_order_relaxed);
  return true;
}

bool TryDirectSetIndices(PPCContext& ctx, uint8_t* base) {
  const uint32_t dev = ctx.r3.u32;
  const uint32_t ib = ctx.r4.u32;
  if (!dev) {
    g_stats.set_indices_fallback.fetch_add(1, std::memory_order_relaxed);
    return false;
  }
  const uint32_t old_ib = ReadGuestU32(base, dev + D::kIndexBuffer);
  const uint32_t fence = ReadGuestU32(base, dev + D::kFenceCounter);
  if (old_ib != 0 && fence == 0) {
    g_stats.set_indices_fallback.fetch_add(1, std::memory_order_relaxed);
    return false;
  }
  if (old_ib != 0) WriteGuestU32(base, old_ib + 8, fence);
  WriteGuestU32(base, dev + D::kIndexBuffer, ib);
  g_stats.set_indices_hit.fetch_add(1, std::memory_order_relaxed);
  return true;
}

bool TryDirectConstantUpload(bool pixel, PPCContext& ctx, uint8_t* base) {
  if (pixel ? UploadConstants<true>(ctx, base) : UploadConstants<false>(ctx, base)) {
    return true;
  }
  const uint32_t dev = ctx.r3.u32;
  const uint32_t index = ctx.r4.u32;
  const uint32_t src = ctx.r5.u32;
  const uint64_t count = ctx.r6.u64;
  const uint64_t dirty_mask = ctx.r7.u64;
  if (!dev || !src || count == 0 || count > 256 || index > 256 - count || dev >= 0x7FFF0000u) {
    return false;
  }
  const uint32_t bytes = uint32_t(count * 16);
  if (src > 0xFFFFFFFFu - bytes || (src < 0xE0000000u && uint64_t(src) + bytes > 0xE0000000u)) {
    return false;
  }
  const uint32_t bank = pixel ? D::kPsFloatConstants : D::kVsFloatConstants;
  const uint32_t dirty = pixel ? D::kPsConstantsDirty : D::kVsConstantsDirty;
  const uint32_t dst_addr = dev + bank + 16 * index;
  if (dst_addr + bytes > src && src + bytes > dst_addr) {
    return false;  // Overlapping copy: preserve exact guest vector ordering.
  }
  std::memcpy(rex::memory::GuestPtr<uint8_t*>(base, dst_addr),
              rex::memory::GuestPtr<const uint8_t*>(base, src), bytes);
  WriteGuestU64(base, dev + dirty, ReadGuestU64(base, dev + dirty) | dirty_mask);
  g_stats.set_const_general_hit.fetch_add(1, std::memory_order_relaxed);
  return true;
}

void PrintDirectStats() {
  if (!direct_enabled) return;
  REXLOG_INFO("=== Direct D3D9 Bypass Telemetry ===");
  REXLOG_INFO("  Draws direct hit: indexed={} vertices={} up={}",
              g_stats.draw_indexed_hit.load(), g_stats.draw_vertices_hit.load(),
              g_stats.draw_up_hit.load());
  REXLOG_INFO("  Draws fallback: shader={} tiling_rt={} clip={} other={} uninit={} float_pre_flush={} shader_cache_hit={} shader_learned={} shader_no_vs={} shader_miss={} shader_learn_skip={}",
              g_stats.fallback_shader.load(), g_stats.fallback_tiling_rt.load(),
              g_stats.fallback_clip.load(), g_stats.fallback_other.load(),
              g_stats.fallback_uninit.load(), g_stats.float_pre_flush.load(),
              g_stats.shader_cache_hit.load(), g_stats.shader_cache_learned.load(),
              g_stats.shader_miss_no_vs.load(), g_stats.shader_miss_lookup.load(),
              g_stats.shader_learn_skip.load());
  REXLOG_INFO("  Setters direct hit/fallback: tex={}/{} stream={}/{} ib={}/{} const_gen={}",
              g_stats.set_texture_hit.load(), g_stats.set_texture_fallback.load(),
              g_stats.set_stream_hit.load(), g_stats.set_stream_fallback.load(),
              g_stats.set_indices_hit.load(), g_stats.set_indices_fallback.load(),
              g_stats.set_const_general_hit.load());
  REXLOG_INFO("====================================");
}

}  // namespace cosmic_destruct::d3d9
