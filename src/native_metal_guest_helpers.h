#pragma once

#include <algorithm>
#include <array>
#include <bit>
#include <cstddef>
#include <cstdint>
#include <cstring>
#include <utility>

#include <rex/xenos/register.h>
#include "commands.h"
#include "native_metal_scale.h"
#include "native_metal_submission.h"
#include "state.h"

namespace cosmic::metal {

enum ScalarDirtyBit : uint8_t {
  kDirtyVp = 1u << 0,
  kDirtyPso = 1u << 1,
  kDirtyDss = 1u << 2,
  kDirtyRaster = 1u << 3,
  kDirtySys = 1u << 4,
};

consteval std::array<uint8_t, 0x400> BuildScalarDirtyMask() {
  std::array<uint8_t, 0x400> m{};
  auto mark = [&](rex::xenos::Register reg, uint8_t bits) {
    const uint32_t idx = std::to_underlying(reg) - 0x2000u;
    if (idx < m.size()) m[idx] |= bits;
  };
  using R = rex::xenos::Register;
  mark(R::PA_CL_VPORT_XSCALE, kDirtyVp);
  mark(R::PA_CL_VPORT_XOFFSET, kDirtyVp);
  mark(R::PA_CL_VPORT_YSCALE, kDirtyVp);
  mark(R::PA_CL_VPORT_YOFFSET, kDirtyVp);
  mark(R::PA_CL_VPORT_ZSCALE, kDirtyVp);
  mark(R::PA_CL_VPORT_ZOFFSET, kDirtyVp);
  mark(R::PA_CL_VTE_CNTL, kDirtyVp | kDirtySys);
  mark(R::PA_SC_WINDOW_OFFSET, kDirtyVp);
  mark(R::PA_SC_WINDOW_SCISSOR_TL, kDirtyVp);
  mark(R::PA_SC_WINDOW_SCISSOR_BR, kDirtyVp);
  mark(R::PA_SC_SCREEN_SCISSOR_TL, kDirtyVp);
  mark(R::PA_SC_SCREEN_SCISSOR_BR, kDirtyVp);
  mark(R::PA_CL_CLIP_CNTL, kDirtyVp | kDirtySys);
  mark(R::PA_SU_VTX_CNTL, kDirtyVp);
  mark(R::RB_DEPTH_INFO, kDirtyVp | kDirtySys);
  mark(R::PA_SU_SC_MODE_CNTL, kDirtyVp | kDirtyRaster | kDirtySys);
  mark(R::RB_SURFACE_INFO, kDirtyVp | kDirtyPso | kDirtySys);
  mark(R::RB_MODECONTROL, kDirtyVp | kDirtyPso | kDirtyDss);
  mark(R::RB_DEPTHCONTROL, kDirtyVp | kDirtyDss);
  mark(R::RB_COLOR_MASK, kDirtyPso);
  mark(R::RB_BLENDCONTROL0, kDirtyPso);
  mark(R::RB_COLORCONTROL, kDirtyPso | kDirtySys);
  mark(R::RB_ALPHA_REF, kDirtySys);
  mark(R::VGT_INDX_OFFSET, kDirtySys);
  mark(R::VGT_MIN_VTX_INDX, kDirtySys);
  mark(R::VGT_MAX_VTX_INDX, kDirtySys);
  mark(R::PA_SU_POINT_MINMAX, kDirtySys);
  mark(R::PA_SU_POINT_SIZE, kDirtySys);
  mark(R::RB_COLOR_INFO, kDirtySys);
  mark(R::RB_COLOR1_INFO, kDirtySys);
  mark(R::RB_COLOR2_INFO, kDirtySys);
  mark(R::RB_COLOR3_INFO, kDirtySys);
  const uint32_t ucp_base = std::to_underlying(R::PA_CL_UCP_0_X) - 0x2000u;
  for (uint32_t i = 0; i < 24; ++i) {
    if (ucp_base + i < m.size()) m[ucp_base + i] |= kDirtySys;
  }
  mark(R::RB_STENCILREFMASK, kDirtyDss);
  mark(R::RB_STENCILREFMASK_BF, kDirtyDss);
  mark(R::RB_BLEND_RED, kDirtyRaster);
  mark(R::RB_BLEND_GREEN, kDirtyRaster);
  mark(R::RB_BLEND_BLUE, kDirtyRaster);
  mark(R::RB_BLEND_ALPHA, kDirtyRaster);
  mark(R::PA_SU_POLY_OFFSET_FRONT_SCALE, kDirtyRaster);
  mark(R::PA_SU_POLY_OFFSET_FRONT_OFFSET, kDirtyRaster);
  return m;
}

inline void MarkRegisterRangeDirty(uint32_t first, uint32_t count,
                                   SubmissionBatch::RegisterDirtyState& dirty,
                                   SubmissionBatch::EncoderState& es) {
  static constexpr auto kScalarDirtyMask = BuildScalarDirtyMask();
  if (!count) return;
  const uint32_t end = first + count;
  if (first < 0x4400u && end > 0x4000u) {
    const uint32_t lo = std::max(first, 0x4000u) - 0x4000u;
    const uint32_t hi = std::min(end, 0x4400u) - 0x4000u;
    const uint32_t b0 = lo >> 4;
    const uint32_t b1 = (hi - 1u) >> 4;
    es.vs_dirty_blocks |= ((~uint64_t{0} >> (63u - (b1 - b0))) << b0);
  }
  if (first < 0x4800u && end > 0x4400u) {
    const uint32_t lo = std::max(first, 0x4400u) - 0x4400u;
    const uint32_t hi = std::min(end, 0x4800u) - 0x4400u;
    const uint32_t b0 = lo >> 4;
    const uint32_t b1 = (hi - 1u) >> 4;
    es.ps_dirty_blocks |= ((~uint64_t{0} >> (63u - (b1 - b0))) << b0);
  }
  if (first < 0x48C0u && end > 0x4800u) {
    const uint32_t s0 = (std::max(first, 0x4800u) - 0x4800u) / 6u;
    const uint32_t s1 = (std::min(end, 0x48C0u) - 0x4800u - 1u) / 6u;
    for (uint32_t s = s0; s <= s1; ++s) ++dirty.fetch_slot_gen[s];
    ++dirty.fetch_all_gen;
  }
  if (first < 0x4928u && end > 0x4900u) {
    ++dirty.bool_loop_gen;
  }
  if (first < 0x2400u && end > 0x2000u) {
    const uint32_t lo = std::max(first, 0x2000u) - 0x2000u;
    const uint32_t hi = std::min(end, 0x2400u) - 0x2000u;
    uint8_t bits = 0;
    for (uint32_t idx = lo; idx < hi; ++idx) bits |= kScalarDirtyMask[idx];
    if (bits & kDirtyVp) ++dirty.vp_scissor_gen;
    if (bits & kDirtyPso) ++dirty.pso_gen;
    if (bits & kDirtyDss) ++dirty.dss_gen;
    if (bits & kDirtyRaster) ++dirty.raster_gen;
    if (bits & kDirtySys) ++dirty.sys_gen;
  }
}

inline void ApplyRecordTracked(const uint32_t* record, size_t size, uint32_t* registers,
                               SubmissionBatch::RegisterDirtyState& dirty,
                               SubmissionBatch::EncoderState& es) {
  while (size >= 2) {
    const uint32_t h = *record++;
    --size;
    if (h & native_x_renderer::CompactRegisters::kTag) {
      const uint32_t count = (h >> 16) & 0x7FFFu;
      const uint32_t first = h & 0xFFFFu;
      uint32_t* dst = registers + first;
      if (!count) {
        *dst = *record++;
        --size;
        MarkRegisterRangeDirty(first, 1u, dirty, es);
        continue;
      }
      if (count > size) return;
      for (uint32_t i = 0; i < count; ++i) dst[i] = std::byteswap(record[i]);
      MarkRegisterRangeDirty(first, count, dirty, es);
      record += count;
      size -= count;
      continue;
    }
    const uint32_t count = h & 0xFFFFFFu;
    if (count > size - 1) return;
    const uint32_t first = *record++;
    uint32_t* dst = registers + first;
    if ((h >> 24) == native_x_renderer::RegisterRecord::kShadow) {
      for (uint32_t i = 0; i < count; ++i) dst[i] = std::byteswap(record[i]);
    } else {
      std::memcpy(dst, record, size_t(count) * sizeof(uint32_t));
    }
    MarkRegisterRangeDirty(first, count, dirty, es);
    record += count;
    size -= 1 + count;
  }
  dirty.active = true;
}

float Halton(uint32_t index, uint32_t base);
bool Invert4x4(const float m[16], float invOut[16]);
void Mul4x4ColMajor(const float a[16], const float b[16], float out[16]);

uint32_t SwapForEndian(uint32_t value, uint32_t endian_bits);

uint32_t ComputeShadowMapScale(uint32_t render_scale, uint32_t cached_shadow_scale);
uint32_t ComputeSurfaceScale(const native_x_renderer::GuestSurface& s,
                             uint32_t render_scale,
                             uint32_t cached_shadow_scale,
                             bool fast_path,
                             bool retain_all,
                             bool cached_native_small_targets);
uint32_t ComputeEffectiveMaxMsaaEnum(bool fast_path,
                                     bool retain_all,
                                     uint32_t msaa_override,
                                     bool cached_metalfx);
native_x_renderer::GuestSurface ComputeEffectiveSurface(native_x_renderer::GuestSurface s,
                                                        bool fast_path,
                                                        bool retain_all,
                                                        uint32_t msaa_override,
                                                        bool cached_metalfx);

extern const char* const kHalfResLightUpsampleShader;
extern const char* const kHalfResDepthCopyShader;

}  // namespace cosmic::metal
