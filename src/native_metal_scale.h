#pragma once
#include <cstdint>
#include "native_metal_color_ops.h"

namespace cosmic::metal {
// Integer subset of NativeX RenderScale's edge mapping: at 1x/2x/3x its rounded
// HostX/HostY are exact multiplication. Guest addresses/pitches never use this.
struct RenderScale {
  uint32_t value=1;
  constexpr bool Supported() const { return value==1 || value==2 || value==3; }
  constexpr bool Extent(uint32_t width,uint32_t height,uint32_t& host_width,
                        uint32_t& host_height,uint32_t limit=16384) const {
    if(!Supported() || !width || !height || uint64_t(width)*value>limit ||
       uint64_t(height)*value>limit)return false;
    host_width=width*value;host_height=height*value;return true;
  }
  constexpr bool Rectangle(Rect guest,Rect& host,uint32_t limit=16384) const {
    uint32_t w,h;
    if(!Extent(guest.width,guest.height,w,h,limit) ||
       (uint64_t(guest.x)+guest.width)*value>limit ||
       (uint64_t(guest.y)+guest.height)*value>limit)return false;
    host={guest.x*value,guest.y*value,w,h};return true;
  }
};
}
