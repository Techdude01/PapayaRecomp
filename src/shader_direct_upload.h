#pragma once

#include "shader_upload.h"
#include <bit>

namespace cosmic_destruct {

inline thread_local uint64_t dual_shader_uploads = 0;

// Only handle the verified one-vector and matrix call sites. Scalar packing
// stays in the guest. The stage-6 path must read the source again after VS.
template<class PixelSetter>
inline bool TryDirectShaderUpload(PPCContext& ctx, uint8_t* base, PixelSetter pixel_setter) {
  if (ctx.lr != 0x8216733Cu && ctx.lr != 0x821673BCu && ctx.lr != 0x82167464u) return false;
  const uint32_t sp = ctx.r1.u32;
  if (sp < 160 || sp >= 0x80000000u || (sp & 15) || ctx.r4.u32 >= 0x100000u) return false;
  const uint32_t entry = 0x826C5C88u + ctx.r4.u32 * 20;
  const uint32_t words = ReadGuestU32(base, entry + 12);
  if (words != 4 && words != 16) return false;
  const uint32_t stage = ReadGuestU32(base, entry);
  if (stage != 0 && stage != 3 && stage != 6) return false;
  const uint32_t index = ReadGuestU32(base, entry + 4);
  const uint32_t src = ReadGuestU32(base, entry + 16);
  const uint32_t dev = ReadGuestU32(base, 0x827657ACu);
  const uint32_t count = words / 4;
  if (!src || !dev || !CanUploadConstants(count, index, src, dev)) return false;
  if (dev < sp && dev + 16384 > sp - 160) return false;

  // Preserve the guest stack frame, including the scratch vector initialized
  // even on direct calls. No fallback is possible after the first store.
  auto store64 = [&](uint32_t offset, uint64_t value) {
    *reinterpret_cast<volatile uint64_t*>(base + sp - offset) = __builtin_bswap64(value);
  };
  auto store32 = [&](uint32_t offset, uint32_t value) {
    *reinterpret_cast<volatile uint32_t*>(base + sp - offset) = __builtin_bswap32(value);
  };
  store64(48, ctx.r27.u64);
  store64(40, ctx.r28.u64);
  store64(32, ctx.r29.u64);
  store64(24, ctx.r30.u64);
  store64(16, ctx.r31.u64);
  store32(8, ctx.lr);
  store32(160, sp);
  ctx.fpscr.DisableFlushMode();
  ctx.f0.f64 = double(std::bit_cast<float>(ReadGuestU32(base, 0x82000A5Cu)));
  store32(64, std::bit_cast<uint32_t>(float(ctx.f0.f64)));
  store32(60, 0);
  store32(56, 0);
  store32(52, 0);

  const uint32_t first = index / 4;
  const uint32_t last = (index + count - 1) / 4;
  ctx.r3.u64 = dev;
  ctx.r4.u64 = index;
  ctx.r5.u64 = src;
  ctx.r6.u64 = count;
  ctx.r7.u64 = (UINT64_MAX << (63 - (last - first))) >> first;
  ctx.r12.u64 = ctx.lr;
  if (stage != 3) UploadConstants<false>(ctx, base);
  if (stage == 6) {
    ++dual_shader_uploads;
    // The first setter clobbers argument registers. The original packer
    // reloads the device and reconstructs the PS arguments from saved GPRs.
    // Both uploads use the same mask. A source in the VS shadow may have
    // changed, so never reuse the VS payload for the second upload.
    ctx.r3.u64 = ReadGuestU32(base, 0x827657ACu);
    ctx.r4.u64 = index;
    ctx.r5.u64 = src;
    ctx.r6.u64 = count;
  }
  if (stage != 0 && !UploadConstants<true>(ctx, base)) [[unlikely]] {
    // If the second device no longer qualifies, finish just the PS call.
    // Replaying the entire packer would apply the VS stores twice.
    const auto saved_lr = ctx.lr;
    ctx.lr = 0x82166D0C;
    pixel_setter(ctx, base);
    ctx.lr = saved_lr;
  }
  return true;
}

}  // namespace cosmic_destruct
