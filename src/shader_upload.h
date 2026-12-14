#pragma once

#include "native_x_renderer_ben10.h"
#include <rex/ppc/context.h>
#include <rex/ppc/vmx.h>

namespace cosmic_destruct {
#ifdef COSMIC_SHADER_UPLOAD_PROBE
void ObserveShaderUpload(const uint8_t* from, const uint8_t* to, uint32_t bytes,
                         const uint8_t* dirty, uint64_t mask);
#endif

inline bool CanUploadConstants(uint64_t count, uint32_t index, uint32_t src, uint32_t dev) {
  // Fall back for unaligned VMX pairs, nonstandard device addresses and
  // spans crossing the SDK physical alias or the end of guest memory.
  return !((count != 1 && count != 4) || ((src | dev) & 15) ||
      index > 256 - count || dev >= 0x7fff0000 || src >= 0xffffffc0 ||
      (src < 0xe0000000 && src > 0xe0000000 - 64));
}

// Aligned single-vector and matrix cases of 8247AF40 / 8247B018.
// Preserve the scratch registers as well as the device shadow and dirty bits.
template <bool pixel>
[[gnu::always_inline]] inline bool UploadConstants(PPCContext& ctx, uint8_t* base) {
  using D = Ben10DeviceOffsets;
  constexpr uint32_t bank = pixel ? D::kPsFloatConstants : D::kVsFloatConstants;
  constexpr uint32_t dirty = pixel ? D::kPsConstantsDirty : D::kVsConstantsDirty;
  const auto count = ctx.r6.u64;
  const auto index = ctx.r4.u32;
  const auto src = ctx.r5.u32;
  const auto dev = ctx.r3.u32;
  if (!CanUploadConstants(count, index, src, dev)) return false;

  const uint32_t offset = bank + 16 * index;
  auto* from = rex::memory::GuestPtr<const uint8_t*>(base, src);
  auto* to = rex::memory::GuestPtr<uint8_t*>(base, dev + offset);
#ifdef COSMIC_SHADER_UPLOAD_PROBE
  ObserveShaderUpload(from, to, uint32_t(count * 16),
                      rex::memory::GuestPtr<const uint8_t*>(base, dev + dirty), ctx.r7.u64);
#endif
  // The guest loads the entire group before storing it. Preserve that
  // ordering for overlapping ranges and reverse bytes only for VMX state.
  auto load = [](const uint8_t* p, auto& reg) {
    auto v = simde_mm_load_si128(reinterpret_cast<const simde__m128i*>(p));
    simde_mm_store_si128(reinterpret_cast<simde__m128i*>(reg.u8), rex::ppc::simd::ToGuestByteOrder(v));
    return v;
  };
  auto store = [](uint8_t* p, simde__m128i v) {
    simde_mm_store_si128(reinterpret_cast<simde__m128i*>(p), v);
  };
  const auto first = load(from, ctx.v63);
  if (count == 4) {
    const auto second = load(from + 16, ctx.v62);
    const auto third = load(from + 32, ctx.v61);
    const auto fourth = load(from + 48, ctx.v60);
    ctx.v59 = ctx.v60;
    store(to, first);
    store(to + 16, second);
    store(to + 32, third);
    store(to + 48, fourth);
    ctx.r4.u64 = 64;
    ctx.r6.u64 = 32;
    ctx.r8.u64 = 48;
    ctx.r9.u64 = 0;
  } else {
    ctx.v62 = {};
    store(to, first);
    ctx.r8.u64 = 128;
    ctx.r9.u64 = 1;
  }
  ctx.r5.u64 = 16;
  ctx.r10.u64 = ctx.r3.u64 + offset + count * 16;
  ctx.ctr.u64 = 0;
  ctx.cr6.Compare<uint32_t>(ctx.r9.u32, 0, ctx.xer);
  auto* mask = rex::memory::GuestPtr<volatile uint64_t*>(base, dev + dirty);
  ctx.r11.u64 = __builtin_bswap64(*mask) | ctx.r7.u64;
  *mask = __builtin_bswap64(ctx.r11.u64);
  return true;
}
}  // namespace cosmic_destruct
