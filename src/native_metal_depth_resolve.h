#pragma once
#include <cstdint>
#include <string>
#include <vector>
namespace cosmic::metal {
// Reads exactly one native depth/stencil sample, packs D24S8 low-byte first.
// Output is linear; guest tiling and endian conversion are a separate step.
bool ReadDepthSample(void* device, void* queue, void* depth_texture,
                     uint32_t sample, uint32_t width, uint32_t height,
                     std::vector<uint32_t>& words, std::string& error,
                     uint32_t sx = 0, uint32_t sy = 0);
bool ResolveDepthGpu(void* device, void* queue, void* depth_texture,
                     void* guest_buffer, uint32_t sample, uint32_t width,
                     uint32_t height, uint32_t base,
                     const std::vector<uint32_t>& offsets, void* cached_offsets,
                     std::string& error, bool defer = false,
                     uint32_t sx = 0, uint32_t sy = 0,
                     void* sampling_texture = nullptr, uint32_t dx = 0, uint32_t dy = 0,
                     void* cached_stencil_view = nullptr,uint32_t render_scale = 1,
                     bool scatter_to_guest = true);
bool RenderResolveDepthPrivate(void* device_ptr, void* queue_ptr, void* depth_texture_ptr,
                               void* sampling_texture_ptr, uint32_t sx, uint32_t sy,
                               uint32_t width, uint32_t height, uint32_t dx, uint32_t dy,
                               uint32_t render_scale, std::string& error, bool defer = false);
}
