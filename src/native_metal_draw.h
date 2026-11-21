#pragma once
#include <cstdint>
#include <string>
#include <vector>
#include <filesystem>
#include <algorithm>
#include <memory>
#include <rex/graphics/register_file.h>
#include "native_metal_shader.h"

#if defined(__OBJC__)
@protocol MTLDevice;
@protocol MTLBuffer;
#endif

namespace cosmic::metal {
struct ResolvedTexture {
  uint32_t address=0,format=0,width=0,height=0;
  void* texture=nullptr;
  uint32_t endian=0;
  uint32_t covered_min_x=0,covered_min_y=0,covered_max_x=0,covered_max_y=0;
  uint64_t last_resolve_sequence=0;
  bool dirty_by_cpu=false;
  // Shared ownership keeps cropped views alive across copies and queued draws.
  mutable std::shared_ptr<void> logical_texture{};
  mutable uint32_t logical_width=0,logical_height=0;
  mutable uint64_t logical_sequence=UINT64_MAX;
  // width/height and coverage remain in guest texels. The GPU backing and any
  // sampling crop contain render_scale host texels per guest axis.
  uint32_t render_scale=1;
  mutable void* logical_source=nullptr;
  // GPU consumers can read the retained texture while the RAM scatter is pending.
  mutable bool ram_scatter_pending=false;
  mutable uint32_t ram_scatter_bytes=0;
  bool swap_rb=false;
  uint32_t watched_ram_bytes=0;
  // Zero means the backing uses the entire guest destination height.
  uint32_t backing_height=0;
    bool HasCompleteCoverage(uint32_t w,uint32_t h) const {
    return !dirty_by_cpu && covered_min_x==0 && covered_min_y==0 &&
           covered_max_x>=w && covered_max_y>=h;
  }
  void IncludeCoverage(uint32_t x,uint32_t y,uint32_t right,uint32_t bottom) {
    if(dirty_by_cpu){covered_min_x=x;covered_min_y=y;covered_max_x=right;covered_max_y=bottom;dirty_by_cpu=false;return;}
    const auto left=std::min(x,covered_min_x),top=std::min(y,covered_min_y);
    const auto r=std::max(right,covered_max_x),b=std::max(bottom,covered_max_y);
    const auto ix=std::max(x,covered_min_x),iy=std::max(y,covered_min_y);
    const auto ir=std::min(right,covered_max_x),ib=std::min(bottom,covered_max_y);
    const uint64_t overlap=ir>ix&&ib>iy?uint64_t(ir-ix)*(ib-iy):0;
    const uint64_t area=uint64_t(covered_max_x-covered_min_x)*(covered_max_y-covered_min_y)+uint64_t(right-x)*(bottom-y)-overlap;
    // A bounding box with holes is not evidence of initialized texels. Keep a
    // conservative rectangle unless the union itself is rectangular.
    if(area==uint64_t(r-left)*(b-top)){
      covered_min_x=left;covered_min_y=top;covered_max_x=r;covered_max_y=b;
    }
  }
};
struct InlineCopy { uint32_t address=0; const uint8_t* data=nullptr; uint32_t size=0; };
struct DrawResult {
  uint64_t vertex_hash=0,pixel_hash=0;
  uint32_t changed_pixels=0;
  uint64_t passing_samples=0;
  bool pending=false;
};
// diagnostic_mode: 0 normal, 1 synchronous sample measurement, 2 isolated
// coverage-only replay with a white fragment shader. Mode 2 is for scratch
// targets in native_metal_scene_coverage_test, never guest presentation.
bool ExecuteDraw(void* device,void* queue,void* target,const uint8_t* memory,
  const rex::graphics::RegisterFile& regs,uint64_t vertex_hash,const std::vector<uint32_t>& vertex,
  uint64_t pixel_hash,const std::vector<uint32_t>& pixel,const std::vector<ResolvedTexture>& resolved,const std::vector<InlineCopy>& copies,
  const std::filesystem::path& dir,DrawResult&,std::string&,bool evidence=true,bool verify_pixels=true,void* depth=nullptr,uint32_t diagnostic_mode=0,uint32_t render_scale=1);
// Observed depth-only EDRAM mode: no PS, depth test off, stencil Always/Replace.
bool ExecuteStencilDraw(void* device,void* queue,void* depth,const uint8_t* memory,
  const rex::graphics::RegisterFile& regs,uint64_t vertex_hash,const std::vector<uint32_t>& vertex,
  uint64_t pixel_hash,const std::vector<uint32_t>& pixel,const std::vector<InlineCopy>& copies,
  const std::filesystem::path& dir,DrawResult&,std::string&,bool evidence=true,uint32_t render_scale=1);
bool LoadGuestTexture(void* device, const uint8_t* memory, const rex::graphics::xenos::xe_gpu_texture_fetch_t& fetch,
  const std::vector<ResolvedTexture>& resolved, const std::filesystem::path& dir, void*& out_texture,
  uint32_t& levels, std::string& error, bool debug_evidence=false);

void RegisterGuestMemoryRange(uint32_t address, uint32_t size);
void UnregisterGuestMemoryRange(uint32_t address, uint32_t size);
bool HasGuestMemoryOwnership(uint32_t address, uint32_t size);
void ClearGuestMemoryOwnership();

void InvalidateTextureCacheRange(uint32_t address, uint32_t size);
void ClearTextureCache();

float DepthUnorm24ToFloat(uint32_t z24);
float DepthFloat24ToFloat(uint32_t f24);
#if defined(__OBJC__)
id<MTLBuffer> DecodeDmaIndices(id<MTLDevice> d, const uint8_t* memory, const rex::graphics::RegisterFile& regs, std::string& e);
void* PrepareResolvedSampling(void* device,void* queue,const ResolvedTexture&,
                              uint32_t width,uint32_t height,std::string& error);
id<MTLBuffer> DecodeDmaIndices(id<MTLDevice> d, const uint8_t* memory, const rex::graphics::RegisterFile& regs, size_t& out_offset, std::string& e);
#endif
}
