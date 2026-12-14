#pragma once

#include "shader_packer.h"
#include <bit>
#include <cstring>

namespace cosmic_destruct {

namespace detail {

[[gnu::always_inline]] inline uint32_t TranslateXdkPhysMask(uint32_t w) noexcept {
  return (((w >> 20) & 0xFFFu) + 512u) & 0x1000u;
}

[[gnu::always_inline]] inline void WriteGuestBeU32(uint8_t* base, uint32_t addr,
                                                   uint32_t val) noexcept {
  const uint32_t be = __builtin_bswap32(val);
  std::memcpy(rex::memory::GuestPtr<uint8_t*>(base, addr), &be, sizeof(be));
}

[[gnu::always_inline]] inline bool FastSetTextureImpl(uint8_t* base, uint32_t dev, uint32_t slot,
                                                      uint32_t tex, uint64_t dirty_bit) noexcept {
  if (dev == 0 || dev >= 0x7FFF0000u || slot >= 26u) return false;
  if (tex != 0 && !SafeGuestSpan(tex + 28u, 24u)) return false;

  const uint32_t tex_slot_addr = dev + (slot + 3180u) * 4u;
  const uint32_t old_tex = ReadGuestU32(base, tex_slot_addr);
  const uint32_t fence_counter = ReadGuestU32(base, dev + Ben10DeviceOffsets::kFenceCounter);
  if (old_tex != 0) {
    if (fence_counter == 0) return false;
    if (!SafeGuestSpan(old_tex + 8u, 4u)) return false;
  }

  const uint32_t fetch_addr = dev + (slot + 48u) * 24u;
  if (tex != 0) {
    const uint32_t t28 = ReadGuestU32(base, tex + 28u);
    const uint32_t t32 = ReadGuestU32(base, tex + 32u);
    const uint32_t t36 = ReadGuestU32(base, tex + 36u);
    const uint32_t t40 = ReadGuestU32(base, tex + 40u);
    const uint32_t t44 = ReadGuestU32(base, tex + 44u);
    const uint32_t t48 = ReadGuestU32(base, tex + 48u);

    const uint32_t f0 = ReadGuestU32(base, fetch_addr + 0u);
    const uint32_t f4 = ReadGuestU32(base, fetch_addr + 4u);
    const uint32_t f12 = ReadGuestU32(base, fetch_addr + 12u);
    const uint32_t f16 = ReadGuestU32(base, fetch_addr + 16u);
    const uint32_t f20 = ReadGuestU32(base, fetch_addr + 20u);

    const uint32_t w0 = (f0 & 0x003FFC00u) | (t28 & 0xFFC003FFu);
    const uint32_t w1_addr = (t32 & 0x1FFFFFFFu) + TranslateXdkPhysMask(t32);
    const uint32_t w1 = (f4 & 0x00000800u) | (w1_addr & 0xFFFFF7FFu);
    const uint32_t w2 = t36;
    const uint32_t w3 = (f12 & 0x7FF80000u) | (t40 & 0x8007FFFFu);

    const uint32_t s_min = *rex::memory::GuestPtr<const uint8_t*>(base, dev + slot + 12126u);
    const uint32_t s_max = *rex::memory::GuestPtr<const uint8_t*>(base, dev + slot + 12152u);
    const uint32_t t_min = (t44 >> 2) & 0xFu;
    const uint32_t t_max = (t44 >> 6) & 0xFu;
    const uint32_t min_mip = (t_min > s_min) ? t_min : s_min;
    const uint32_t max_mip = (t_max < s_max) ? t_max : s_max;
    uint32_t w4 = (f16 & 0xFFFFFC03u) | (t44 & 0x000003FCu);
    w4 = (w4 & 0xFFFFFFC3u) | ((min_mip & 0xFu) << 2);
    w4 = (w4 & 0xFFFFFC3Fu) | ((max_mip & 0xFu) << 6);

    const uint32_t w5_addr = (t48 & 0x1FFFFE00u) + TranslateXdkPhysMask(t48);
    const uint32_t w5 = (f20 & 0x000001FFu) | (w5_addr & 0xFFFFFE00u);

    WriteGuestBeU32(base, fetch_addr + 0u, w0);
    WriteGuestBeU32(base, fetch_addr + 4u, w1);
    WriteGuestBeU32(base, fetch_addr + 8u, w2);
    WriteGuestBeU32(base, fetch_addr + 12u, w3);
    WriteGuestBeU32(base, fetch_addr + 16u, w4);
    WriteGuestBeU32(base, fetch_addr + 20u, w5);

    auto* dirty_ptr = rex::memory::GuestPtr<volatile uint64_t*>(
        base, dev + Ben10DeviceOffsets::kGroupDirty1);
    *dirty_ptr = __builtin_bswap64(__builtin_bswap64(*dirty_ptr) | dirty_bit);
  } else {
    const uint32_t f0 = ReadGuestU32(base, fetch_addr + 0u);
    WriteGuestBeU32(base, fetch_addr + 0u, f0 & 0xFFFFFFFCu);
  }

  WriteGuestBeU32(base, tex_slot_addr, tex);
  if (old_tex != 0) {
    WriteGuestBeU32(base, old_tex + 8u, fence_counter);
  }
  return true;
}

}  // namespace detail

// Bounded native replacement for sub_824846E0 (D3DDevice::SetTexture).
[[gnu::always_inline]] inline bool FastSetTexture(PPCContext& ctx, uint8_t* base) {
  return detail::FastSetTextureImpl(base, ctx.r3.u32, ctx.r4.u32, ctx.r5.u32, ctx.r6.u64);
}

// Bounded native replacement for sub_821A81D8 (SetTexture wrapper computing dirty bit).
[[gnu::always_inline]] inline bool FastSetTextureWrapper(PPCContext& ctx, uint8_t* base) {
  const uint32_t shift = ctx.r4.u32 + 32u;
  const uint64_t dirty_bit =
      (shift & 0x40u) ? 0ULL : ((1ULL << 63) >> (shift & 0x7Fu));
  if (!detail::FastSetTextureImpl(base, ctx.r3.u32, ctx.r4.u32, ctx.r5.u32, dirty_bit)) {
    return false;
  }
  ctx.r3.u64 = 0;
  return true;
}

// Bounded native replacement for sub_8248D360 (XDK dirty float-constant PM4 emitter).
[[gnu::always_inline]] inline bool FastEmitDirtyFloatConstants(PPCContext& ctx, uint8_t* base) {
  const uint32_t dev = ctx.r3.u32;
  const uint64_t mask = ctx.r4.u64;
  const uint32_t base_reg = ctx.r5.u32;
  const uint32_t src_base = ctx.r6.u32;

  if (mask == 0 || dev == 0 || dev >= 0x7FFF0000u || (src_base & 15u) != 0) return false;

  const uint32_t wptr = ReadGuestU32(base, dev + Ben10DeviceOffsets::kCommandBufferWrite);
  const uint32_t wend = ReadGuestU32(base, dev + Ben10DeviceOffsets::kCommandBufferEnd);
  if ((wptr & 3u) != 0 || wptr >= wend) return false;

  // Pre-validate all runs (segment bounds and memory spans) before mutating the ring.
  uint32_t sim_wptr = wptr;
  uint32_t sim_src = src_base;
  uint64_t m = mask;
  while (m) {
    const uint32_t lead = static_cast<uint32_t>(std::countl_zero(m));
    m <<= lead;
    const uint32_t run = static_cast<uint32_t>(std::countl_zero(~m));
    const uint32_t words = run * 16u;
    if (sim_wptr >= wend || (wend - sim_wptr) <= 4u * (words + 3u)) return false;
    const uint32_t nops = ((8u - (sim_wptr & 15u)) & 15u) >> 2;
    sim_wptr += nops * 4u + 4u + run * 64u;
    sim_src += lead * 64u;
    if (!detail::SafeGuestSpan(sim_src, run * 64u)) return false;
    sim_src += run * 64u;
    m = (run == 64u) ? 0ULL : (m << run);
  }
  if (!detail::SafeGuestSpan(wptr + 4u, sim_wptr - wptr)) return false;
  if (sim_src > wptr + 4u && sim_wptr + 4u > src_base) return false;

  // Emit pass: write NOP alignment words, PM4 type-0 header, and raw big-endian constant payload.
  uint32_t cur_wptr = wptr;
  uint32_t cur_reg = base_reg;
  uint32_t cur_src = src_base;
  m = mask;
  while (m) {
    const uint32_t lead = static_cast<uint32_t>(std::countl_zero(m));
    m <<= lead;
    const uint32_t run = static_cast<uint32_t>(std::countl_zero(~m));
    const uint32_t words = run * 16u;
    cur_reg += lead * 16u;
    cur_src += lead * 64u;

    const uint32_t nops = ((8u - (cur_wptr & 15u)) & 15u) >> 2;
    for (uint32_t i = 0; i < nops; ++i) {
      cur_wptr += 4u;
      detail::WriteGuestBeU32(base, cur_wptr, 0x80000000u);
    }
    cur_wptr += 4u;
    detail::WriteGuestBeU32(base, cur_wptr, ((words - 1u) << 16) | cur_reg);

    const uint32_t bytes = run * 64u;
    std::memcpy(rex::memory::GuestPtr<uint8_t*>(base, cur_wptr + 4u),
                rex::memory::GuestPtr<const uint8_t*>(base, cur_src), bytes);
    cur_wptr += bytes;
    cur_reg += words;
    cur_src += bytes;
    m = (run == 64u) ? 0ULL : (m << run);
  }

  detail::WriteGuestBeU32(base, dev + Ben10DeviceOffsets::kCommandBufferWrite, cur_wptr);
  return true;
}

// Bounded native replacement for sub_8245DC90 (XDK memcpy).
[[gnu::always_inline]] inline bool FastMemcpy(PPCContext& ctx, uint8_t* base) {
  const uint32_t dst = ctx.r3.u32;
  const uint32_t src = ctx.r4.u32;
  const uint32_t len = ctx.r5.u32;
  if (len == 0) return true;
  if (!detail::SafeGuestSpan(dst, len) || !detail::SafeGuestSpan(src, len)) return false;
  if (dst + len > src && src + len > dst) return false;
  std::memcpy(rex::memory::GuestPtr<uint8_t*>(base, dst),
              rex::memory::GuestPtr<const uint8_t*>(base, src), len);
  return true;
}

}  // namespace cosmic_destruct
