#pragma once
#include <array>
#include <cstdint>
#include <string>
#include <vector>
namespace cosmic::metal {
struct Rect { uint32_t x,y,width,height; };
// Linear RGBA8 packed words. sample=-1 averages all samples; otherwise reads one.
bool ReadColor(void* device, void* queue, void* texture, Rect rect, int32_t sample,
               bool swap_rb, std::vector<uint32_t>& words, std::string& error);
// Resolve directly to a GPU texture and scatter endian-adjusted words into a
// shared guest buffer. Completion makes the guest bytes visible to the CPU.
bool ResolveColorGpu(void* device,void* queue,void* source,void* destination,
                     void* guest_buffer,Rect rect,uint32_t dx,uint32_t dy,
                     int32_t sample,bool swap_rb,uint32_t base,uint32_t endian,
                     const std::vector<uint32_t>& offsets,std::string& error,void* cached_offsets=nullptr,bool defer=false,
                     uint32_t render_scale=1,bool direct_single_copy=false,
                     bool scatter_to_guest=true);
// Resolves a full-surface MTLStorageModePrivate MSAA color attachment into a
// 1x-scaled RGBA8Unorm destination via fixed-function TBDR store action.
bool HardwareResolveColorPrivate(void* device,void* queue,void* source,void* destination,
                                 std::string& error,bool defer=false);
// Hardware DMA blit copy for single-sample RGBA8 resolves.
bool BlitResolveColorPrivate(void* device,void* queue,void* source,void* destination,
                             Rect host_rect,uint32_t host_dx,uint32_t host_dy,
                             std::string& error,bool defer=false);
// Hardware rasterized render pass for single-sample RGBA8 resolves with optional channel swizzle.
bool RenderResolveColorPrivate(void* device,void* queue,void* source,void* destination,
                              Rect host_rect,uint32_t host_dx,uint32_t host_dy,bool swap_rb,
                              std::string& error,bool defer=false);
// Seeds a GPU-resident RGBA8 resolved texture from a decoded 1x guest texture (scaling to host extent).
bool SeedResolvedColorFromGuest(void* device,void* queue,void* source,void* destination,
                                uint32_t dst_w,uint32_t dst_h,bool swap_rb,
                                std::string& error,bool defer=true);
// Scatters 1x representative texels from an already-resolved RGBA8Unorm texture
// into tiled guest RAM at guest resolution (1/4th threads at 2x render scale).
bool ScatterResolvedColorToGuestGpu(void* device,void* queue,void* resolved_texture,
                                    void* guest_buffer,Rect rect,uint32_t dx,uint32_t dy,
                                    bool swap_rb,uint32_t base,uint32_t endian,
                                    const std::vector<uint32_t>& offsets,std::string& error,
                                    void* cached_offsets=nullptr,bool defer=false,uint32_t render_scale=1);
// Detile already-ordered RGBA8 guest memory into a single-level native texture.
// The offset buffer contains one validated word offset per output texel.
bool DetileGuestColor(void* device, void* queue, void* guest_buffer, uint32_t base,
                      void* offsets, void* destination, bool swap_endian, std::string& error);
bool WarmupColorResolvePipelines(void* device, std::string& error);
// LOAD/STORE preserves every texel/sample and aspect outside the selected rect.
bool FillRect(void* device, void* queue, void* texture, Rect rect,
              const std::array<float,4>& color, bool depth, float z,
              bool stencil, uint8_t s, std::string& error);
// Inlined scissor clear on active render encoder or combined color+depth pass.
bool FillRectAttachments(void* device, void* queue,
                         void* color_texture, void* depth_texture,
                         Rect rect,
                         const std::array<float,4>& color, bool has_color,
                         bool clear_depth, float z,
                         bool clear_stencil, uint8_t s,
                         std::string& error);
}
