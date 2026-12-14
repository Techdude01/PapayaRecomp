#pragma once

#include "native_x_renderer_ben10.h"
#include <rex/ppc/context.h>
#include <rex/ppc/vmx.h>
#include <cstring>

namespace cosmic_destruct {

namespace detail {

[[gnu::always_inline]] inline bool SafeGuestSpan(uint32_t addr, uint32_t bytes) noexcept {
  if (bytes == 0) return true;
  if (addr > 0xFFFFFFFFu - bytes) return false;
  if (addr < 0xE0000000u && addr + bytes > 0xE0000000u) return false;
  return true;
}

// Match PPC lfs/stfs (f32 -> f64 -> f32 with flush-to-zero disabled), which
// preserves exact bits for all floats, -0.0, +/-Inf, subnormals, and qNaNs,
// and quietens signaling NaNs identically to the generated PPC loop.
[[gnu::always_inline]] inline uint32_t LoadGuestBeFloatAsBeU32(const uint8_t* ptr) noexcept {
  uint32_t be;
  std::memcpy(&be, ptr, sizeof(be));
  uint32_t u = __builtin_bswap32(be);
  // Fast check: only NaNs (exponent == 0xFF and mantissa != 0) can alter bits on f32->f64->f32.
  if ((u & 0x7F800000u) == 0x7F800000u && (u & 0x007FFFFFu) != 0) [[unlikely]] {
    float f;
    std::memcpy(&f, &u, sizeof(f));
    f = static_cast<float>(static_cast<double>(f));
    std::memcpy(&u, &f, sizeof(u));
    return __builtin_bswap32(u);
  }
  return be;
}

[[gnu::always_inline]] inline uint64_t ComputeConstantDirtyMask(uint32_t reg_idx,
                                                                 uint32_t vec_count) noexcept {
  const uint32_t start_bit = reg_idx >> 2;
  const uint32_t end_bit = (reg_idx + vec_count - 1) >> 2;
  const uint32_t span = end_bit - start_bit;
  return static_cast<uint64_t>(static_cast<int64_t>(1ULL << 63) >> span) >> start_bit;
}

[[gnu::always_inline]] inline void StoreAndDirtyBank(uint8_t* base, uint32_t dev, uint32_t bank,
                                                     uint32_t dirty_offset, uint32_t reg_idx,
                                                     uint32_t vec_count, uint64_t dirty_mask,
                                                     const simde__m128i* vecs) noexcept {
  auto* to = rex::memory::GuestPtr<uint8_t*>(base, dev + bank + 16 * reg_idx);
  simde_mm_store_si128(reinterpret_cast<simde__m128i*>(to), vecs[0]);
  if (vec_count == 4) {
    simde_mm_store_si128(reinterpret_cast<simde__m128i*>(to + 16), vecs[1]);
    simde_mm_store_si128(reinterpret_cast<simde__m128i*>(to + 32), vecs[2]);
    simde_mm_store_si128(reinterpret_cast<simde__m128i*>(to + 48), vecs[3]);
  }
  auto* mask_ptr = rex::memory::GuestPtr<volatile uint64_t*>(base, dev + dirty_offset);
  const uint64_t updated = __builtin_bswap64(*mask_ptr) | dirty_mask;
  *mask_ptr = __builtin_bswap64(updated);
}

}  // namespace detail

// Bounded native replacement for Cosmic Destruction's shader uniform packer/uploader (sub_82166B08).
// Side-effect free on fallback (returns false without mutating guest memory or non-volatile state).
template <uint32_t TableBase = 0x826C5C88u, uint32_t DefaultScalarAddr = 0x82000A5Cu,
          uint32_t DevicePtrAddr = 0x827657ACu>
[[gnu::always_inline]] inline bool PackAndUploadShaderConstants(PPCContext& ctx, uint8_t* base) {
  using D = Ben10DeviceOffsets;
  constexpr uint32_t kMaxTableIndex = 0x100000u;

  const uint32_t id0 = ctx.r4.u32;
  if (id0 >= kMaxTableIndex) return false;

  const uint32_t e0 = TableBase + id0 * 20u;
  const uint32_t stage = ReadGuestU32(base, e0 + 0);
  const uint32_t reg_idx = ReadGuestU32(base, e0 + 4);
  const uint32_t count = ReadGuestU32(base, e0 + 12);
  const uint32_t src_ptr = ReadGuestU32(base, e0 + 16);

  simde__m128i vecs[4];
  uint32_t vec_count;

  if (count == 4 || count == 16) {
    // Original branches to loc_82166D94 immediately if src_ptr == 0 or stage not in {0, 3, 6}.
    if (src_ptr == 0 || (stage != 0 && stage != 3 && stage != 6)) {
      ctx.fpscr.DisableFlushMode();
      return true;
    }
    vec_count = (count == 4) ? 1u : 4u;
    if (reg_idx > 256u - vec_count) return false;
    const uint32_t bytes = vec_count * 16u;
    if (!detail::SafeGuestSpan(src_ptr, bytes)) return false;

    const uint32_t dev = ReadGuestU32(base, DevicePtrAddr);
    if (dev == 0 || (dev & 15u) != 0 || dev >= 0x7FFF0000u) return false;

    // On stage 6, sub_82166B08 uploads VS first then PS from src_ptr. If src_ptr overlaps the
    // VS destination shadow, fall back so PS sees the post-VS-write memory identically.
    if (stage == 6) {
      const uint32_t vs_dst = dev + D::kVsFloatConstants + 16u * reg_idx;
      if (src_ptr + bytes > vs_dst && src_ptr < vs_dst + bytes) return false;
    }

    const auto* from = rex::memory::GuestPtr<const uint8_t*>(base, src_ptr);
    vecs[0] = simde_mm_loadu_si128(reinterpret_cast<const simde__m128i*>(from));
    if (vec_count == 4) {
      vecs[1] = simde_mm_loadu_si128(reinterpret_cast<const simde__m128i*>(from + 16));
      vecs[2] = simde_mm_loadu_si128(reinterpret_cast<const simde__m128i*>(from + 32));
      vecs[3] = simde_mm_loadu_si128(reinterpret_cast<const simde__m128i*>(from + 48));
    }

    ctx.fpscr.DisableFlushMode();
    const uint64_t dirty_mask = detail::ComputeConstantDirtyMask(reg_idx, vec_count);
    if (stage == 0 || stage == 6) {
      detail::StoreAndDirtyBank(base, dev, D::kVsFloatConstants, D::kVsConstantsDirty, reg_idx,
                                vec_count, dirty_mask, vecs);
    }
    if (stage == 3 || stage == 6) {
      detail::StoreAndDirtyBank(base, dev, D::kPsFloatConstants, D::kPsConstantsDirty, reg_idx,
                                vec_count, dirty_mask, vecs);
    }
    return true;
  }

  // Scalar packing path: validate all entries before mutating guest memory or fpscr.
  if (stage != 0 && stage != 3 && stage != 6) {
    ctx.fpscr.DisableFlushMode();
    return true;
  }
  vec_count = 1u;
  if (reg_idx > 255u) return false;
  const uint32_t dev = ReadGuestU32(base, DevicePtrAddr);
  if (dev == 0 || (dev & 15u) != 0 || dev >= 0x7FFF0000u) return false;

  uint32_t packed[4];
  packed[0] = detail::LoadGuestBeFloatAsBeU32(
      rex::memory::GuestPtr<const uint8_t*>(base, DefaultScalarAddr));
  packed[1] = 0;
  packed[2] = 0;
  packed[3] = 0;

  const uint32_t ids[4] = {id0, ctx.r5.u32, ctx.r6.u32, ctx.r7.u32};
  for (uint32_t i = 0; i < 4; ++i) {
    const uint32_t id = ids[i];
    if (id == 0xFFFFFFFFu) break;
    if (id >= kMaxTableIndex) return false;
    const uint32_t ei = TableBase + id * 20u;
    const int32_t dst_off = static_cast<int32_t>(ReadGuestU32(base, ei + 8));
    const int32_t n = static_cast<int32_t>(ReadGuestU32(base, ei + 12));
    const uint32_t p = ReadGuestU32(base, ei + 16);
    if (n <= 0) continue;
    if (dst_off < 0 || n > 4 || dst_off + n > 4 || p == 0 ||
        !detail::SafeGuestSpan(p, static_cast<uint32_t>(n) * 4u)) {
      return false;
    }
    const auto* scalar_src = rex::memory::GuestPtr<const uint8_t*>(base, p);
    for (int32_t j = 0; j < n; ++j) {
      packed[dst_off + j] = detail::LoadGuestBeFloatAsBeU32(scalar_src + 4 * j);
    }
  }

  std::memcpy(&vecs[0], packed, sizeof(packed));
  ctx.fpscr.DisableFlushMode();
  const uint64_t dirty_mask = detail::ComputeConstantDirtyMask(reg_idx, 1u);
  if (stage == 0 || stage == 6) {
    detail::StoreAndDirtyBank(base, dev, D::kVsFloatConstants, D::kVsConstantsDirty, reg_idx, 1u,
                              dirty_mask, vecs);
  }
  if (stage == 3 || stage == 6) {
    detail::StoreAndDirtyBank(base, dev, D::kPsFloatConstants, D::kPsConstantsDirty, reg_idx, 1u,
                              dirty_mask, vecs);
  }
  return true;
}

}  // namespace cosmic_destruct
