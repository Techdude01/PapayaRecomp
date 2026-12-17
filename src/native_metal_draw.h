#pragma once
#include <cstdint>
#include <string>
#include <vector>
#include <filesystem>
#include <algorithm>
#include <memory>
#include <span>
#include <rex/xenos/register.h>
#include <rex/xenos/fetch.h>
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
  mutable uint32_t covered_min_x=0,covered_min_y=0,covered_max_x=0,covered_max_y=0;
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
  bool half_res_light=false;
  uint32_t watched_ram_bytes=0;
  // Zero means the backing uses the entire guest destination height.
  uint32_t backing_height=0;
  struct CoverageRect { uint32_t min_x=0, min_y=0, max_x=0, max_y=0; };
  mutable std::vector<CoverageRect> coverage_rects{};

  void MarkSeededCoverage(uint32_t w, uint32_t h) const {
    covered_min_x = 0;
    covered_min_y = 0;
    covered_max_x = std::max(covered_max_x, w);
    covered_max_y = std::max(covered_max_y, h);
    coverage_rects.clear();
    logical_sequence = UINT64_MAX;
  }

  static bool RectsCoverRegion(const std::vector<CoverageRect>& rects,
                               uint32_t rx0, uint32_t ry0, uint32_t rx1, uint32_t ry1) {
    if (rx1 <= rx0 || ry1 <= ry0 || rects.empty()) return false;
    std::vector<uint32_t> ys;
    ys.reserve(rects.size() * 2 + 2);
    ys.push_back(ry0);
    ys.push_back(ry1);
    for (const auto& r : rects) {
      if (r.max_x <= rx0 || r.min_x >= rx1 || r.max_y <= ry0 || r.min_y >= ry1) continue;
      ys.push_back(std::clamp(r.min_y, ry0, ry1));
      ys.push_back(std::clamp(r.max_y, ry0, ry1));
    }
    std::sort(ys.begin(), ys.end());
    ys.erase(std::unique(ys.begin(), ys.end()), ys.end());
    if (ys.size() < 2) return false;
    std::vector<std::pair<uint32_t, uint32_t>> xs;
    xs.reserve(rects.size());
    for (size_t i = 0; i + 1 < ys.size(); ++i) {
      const uint32_t y0 = ys[i], y1 = ys[i + 1];
      if (y1 <= y0) continue;
      xs.clear();
      for (const auto& r : rects) {
        if (r.min_y <= y0 && r.max_y >= y1 && r.max_x > rx0 && r.min_x < rx1) {
          xs.emplace_back(std::max(r.min_x, rx0), std::min(r.max_x, rx1));
        }
      }
      if (xs.empty()) return false;
      std::sort(xs.begin(), xs.end());
      uint32_t cur = rx0;
      for (const auto& [a, b] : xs) {
        if (a > cur) return false;
        if (b > cur) cur = b;
        if (cur >= rx1) break;
      }
      if (cur < rx1) return false;
    }
    return true;
  }

  void ResetCoverage(uint32_t x, uint32_t y, uint32_t right, uint32_t bottom) {
    covered_min_x = x;
    covered_min_y = y;
    covered_max_x = right;
    covered_max_y = bottom;
    coverage_rects.clear();
    dirty_by_cpu = false;
  }

  bool HasCompleteCoverage(uint32_t w,uint32_t h) const {
    if (dirty_by_cpu) return false;
    if (covered_min_x==0 && covered_min_y==0 && covered_max_x>=w && covered_max_y>=h) return true;
    return !coverage_rects.empty() && RectsCoverRegion(coverage_rects, 0, 0, w, h);
  }
  void IncludeCoverage(uint32_t x,uint32_t y,uint32_t right,uint32_t bottom) {
    if(dirty_by_cpu){ResetCoverage(x,y,right,bottom);return;}
    if (right <= x || bottom <= y) return;
    if (coverage_rects.empty()) {
      const auto left=std::min(x,covered_min_x),top=std::min(y,covered_min_y);
      const auto r=std::max(right,covered_max_x),b=std::max(bottom,covered_max_y);
      const auto ix=std::max(x,covered_min_x),iy=std::max(y,covered_min_y);
      const auto ir=std::min(right,covered_max_x),ib=std::min(bottom,covered_max_y);
      const uint64_t overlap=ir>ix&&ib>iy?uint64_t(ir-ix)*(ib-iy):0;
      const uint64_t area=uint64_t(covered_max_x-covered_min_x)*(covered_max_y-covered_min_y)+uint64_t(right-x)*(bottom-y)-overlap;
      if(area==uint64_t(r-left)*(b-top)){
        covered_min_x=left;covered_min_y=top;covered_max_x=r;covered_max_y=b;
        return;
      }
      if (covered_max_x > covered_min_x && covered_max_y > covered_min_y) {
        coverage_rects.push_back({covered_min_x, covered_min_y, covered_max_x, covered_max_y});
      }
    }
    bool covered_already = false;
    for (const auto& cr : coverage_rects) {
      if (cr.min_x <= x && cr.min_y <= y && cr.max_x >= right && cr.max_y >= bottom) {
        covered_already = true;
        break;
      }
    }
    if (!covered_already && coverage_rects.size() < 64) {
      coverage_rects.push_back({x, y, right, bottom});
    }
    // Collapse back to a single rectangle if the union now forms its full bounding box.
    uint32_t bx0 = UINT32_MAX, by0 = UINT32_MAX, bx1 = 0, by1 = 0;
    for (const auto& cr : coverage_rects) {
      bx0 = std::min(bx0, cr.min_x); by0 = std::min(by0, cr.min_y);
      bx1 = std::max(bx1, cr.max_x); by1 = std::max(by1, cr.max_y);
    }
    if (bx0 < bx1 && by0 < by1 && RectsCoverRegion(coverage_rects, bx0, by0, bx1, by1)) {
      covered_min_x = bx0; covered_min_y = by0; covered_max_x = bx1; covered_max_y = by1;
      coverage_rects.clear();
    }
  }
};
struct InlineCopy { uint32_t address=0; const uint8_t* data=nullptr; uint32_t size=0; bool is_synthetic_inline=false; };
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
  const rex::xenos::RegisterFile& regs,uint64_t vertex_hash,const std::vector<uint32_t>& vertex,
  uint64_t pixel_hash,const std::vector<uint32_t>& pixel,const std::vector<ResolvedTexture>& resolved,std::span<const InlineCopy> copies,
  const std::filesystem::path& dir,DrawResult&,std::string&,bool evidence=true,bool verify_pixels=true,void* depth=nullptr,uint32_t diagnostic_mode=0,uint32_t render_scale=1,bool downsample_gbuffer_linear=false);
// Observed depth-only EDRAM mode: no PS, depth test off, stencil Always/Replace.
bool ExecuteStencilDraw(void* device,void* queue,void* depth,const uint8_t* memory,
  const rex::xenos::RegisterFile& regs,uint64_t vertex_hash,const std::vector<uint32_t>& vertex,
  uint64_t pixel_hash,const std::vector<uint32_t>& pixel,std::span<const InlineCopy> copies,
  const std::filesystem::path& dir,DrawResult&,std::string&,bool evidence=true,uint32_t render_scale=1);
bool LoadGuestTexture(void* device, const uint8_t* memory, const rex::xenos::TextureFetch& fetch,
  const std::vector<ResolvedTexture>& resolved, const std::filesystem::path& dir, void*& out_texture,
  uint32_t& levels, std::string& error, bool debug_evidence=false,
  void* compute_queue=nullptr, bool upscale_r8=false);

void RegisterGuestMemoryRange(uint32_t address, uint32_t size);
void UnregisterGuestMemoryRange(uint32_t address, uint32_t size);
bool HasGuestMemoryOwnership(uint32_t address, uint32_t size);
void ClearGuestMemoryOwnership();

void InvalidateTextureCacheRange(uint32_t address, uint32_t size);
void ClearTextureCache();
namespace recipes { struct Pipeline; }
bool WarmupMetalFunctions(void* device, const TranslatedPair& shaders);
bool WarmupMetalPixelMsl(void* device, const std::string& pixel_msl);
bool WarmupMetalPipeline(void* device, const recipes::Pipeline& recipe, const TranslatedPair& shaders);
void WarmupPsoBinaryArchive(void* device_ptr);
void FlushPsoBinaryArchive();
bool RunMetalShaderPrecache(const std::filesystem::path& game_root,
                            const std::vector<uint32_t>& scales);

void RecordRenderTargetAudit(const char* kind, uint32_t guest_addr, uint32_t guest_w,
                             uint32_t guest_h, uint32_t host_w, uint32_t host_h,
                             uint32_t scale, uint32_t sample_count,
                             const char* pixel_format, const char* note = "");
void RecordPresentAudit(uint32_t src_w, uint32_t src_h, uint32_t sample_w,
                        uint32_t sample_h, uint32_t out_w, uint32_t out_h,
                        const char* upscaler, bool nearest);
void FlushUpscaleAuditIfConfigured();

float DepthUnorm24ToFloat(uint32_t z24);
float DepthFloat24ToFloat(uint32_t f24);
#if defined(__OBJC__)
id<MTLBuffer> DecodeDmaIndices(id<MTLDevice> d, const uint8_t* memory, const rex::xenos::RegisterFile& regs, std::string& e);
void* PrepareResolvedSampling(void* device,void* queue,const ResolvedTexture&,
                              uint32_t width,uint32_t height,std::string& error);
id<MTLBuffer> DecodeDmaIndices(id<MTLDevice> d, const uint8_t* memory, const rex::xenos::RegisterFile& regs, size_t& out_offset, std::string& e);
#endif
}
