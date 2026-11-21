#pragma once
#include <cstdint>
#include "native_metal_color_ops.h"

namespace cosmic::metal {
// Exact rational subset of NativeX RenderScale's edge mapping:
// 1 = 1x (2/2), k1_5x (15) = 1.5x (3/2 = 1080p), 2 = 2x (4/2 = 1440p), 3 = 3x (6/2 = 4K).
// Host edges use floor(guest * num/2 + 0.5) = (guest * num + 1) / 2 so adjacent
// guest rectangles always share the exact same host edge with no gap or overlap.
struct RenderScale {
  static constexpr uint32_t k1_5x = 15;
  uint32_t value=1;
  constexpr bool Supported() const { return value==1 || value==2 || value==3 || value==k1_5x; }
  constexpr bool IsScaled() const { return value!=1; }
  constexpr uint32_t Num() const {
    return value==1 ? 2u : value==k1_5x ? 3u : value==2 ? 4u : value==3 ? 6u : 0u;
  }
  constexpr float Factor() const { return float(Num()) * 0.5f; }
  constexpr uint32_t HostCoord(uint32_t guest) const {
    return uint32_t((uint64_t(guest) * Num() + 1u) / 2u);
  }
  constexpr uint32_t GuestCoord(uint32_t host) const {
    const uint32_t n = Num();
    return n ? uint32_t((uint64_t(host) * 2u) / n) : 0u;
  }
  constexpr bool Extent(uint32_t width,uint32_t height,uint32_t& host_width,
                        uint32_t& host_height,uint32_t limit=16384) const {
    if(!Supported() || !width || !height) return false;
    const uint64_t n = Num();
    const uint64_t hw = (uint64_t(width) * n + 1u) / 2u;
    const uint64_t hh = (uint64_t(height) * n + 1u) / 2u;
    if(!hw || !hh || hw > limit || hh > limit) return false;
    host_width = uint32_t(hw); host_height = uint32_t(hh); return true;
  }
  constexpr bool Rectangle(Rect guest,Rect& host,uint32_t limit=16384) const {
    if(!Supported() || !guest.width || !guest.height) return false;
    const uint64_t n = Num();
    const uint64_t x0 = (uint64_t(guest.x) * n + 1u) / 2u;
    const uint64_t y0 = (uint64_t(guest.y) * n + 1u) / 2u;
    const uint64_t x1 = ((uint64_t(guest.x) + guest.width) * n + 1u) / 2u;
    const uint64_t y1 = ((uint64_t(guest.y) + guest.height) * n + 1u) / 2u;
    if(x1 <= x0 || y1 <= y0 || x1 > limit || y1 > limit) return false;
    host = {uint32_t(x0), uint32_t(y0), uint32_t(x1 - x0), uint32_t(y1 - y0)}; return true;
  }
};
}
