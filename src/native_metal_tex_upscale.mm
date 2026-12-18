#include "native_metal_tex_upscale.h"
#include "native_metal_submission.h"

#import <Foundation/Foundation.h>
#import <Metal/Metal.h>

#include <map>
#include <mutex>

namespace cosmic::metal {

id<MTLTexture> UpscaleR8UiTexture4x(id<MTLDevice> d, id<MTLCommandQueue> q,
                                     id<MTLTexture> src_tex, uint32_t levels,
                                     bool private_dst, std::string& e) {
  static std::mutex s_pso_mutex;
  static std::map<void*, id<MTLComputePipelineState>> s_pso_cache;
  id<MTLComputePipelineState> pso = nil;
  {
    std::lock_guard<std::mutex> lock(s_pso_mutex);
    auto it = s_pso_cache.find((__bridge void*)d);
    if (it != s_pso_cache.end()) {
      pso = it->second;
    } else {
      static NSString* const kUpscaleR8Source =
          @"#include <metal_stdlib>\n"
           "using namespace metal;\n"
           "inline float cr_weight(float t) {\n"
           "  const float a = -0.5f;\n"
           "  const float x = abs(t);\n"
           "  if (x < 1.0f) return ((a + 2.0f) * x - (a + 3.0f)) * x * x + 1.0f;\n"
           "  if (x < 2.0f) return ((a * x - 5.0f * a) * x + 8.0f * a) * x - 4.0f * a;\n"
           "  return 0.0f;\n"
           "}\n"
           "inline float sample_clamped(texture2d<float, access::read> tex, int2 coord, int2 dims) {\n"
           "  coord = clamp(coord, int2(0), dims - 1);\n"
           "  return tex.read(uint2(coord), 0).r;\n"
           "}\n"
           "kernel void upscale_r8_4x(\n"
           "    texture2d<float, access::read> src [[texture(0)]],\n"
           "    texture2d<float, access::write> dst [[texture(1)]],\n"
           "    uint2 gid [[thread_position_in_grid]]) {\n"
           "  const int2 dst_dims(int(dst.get_width()), int(dst.get_height()));\n"
           "  if (int(gid.x) >= dst_dims.x || int(gid.y) >= dst_dims.y) return;\n"
           "  const int2 src_dims(int(src.get_width()), int(src.get_height()));\n"
           "  const float2 p = (float2(gid) + 0.5f) * 0.25f - 0.5f;\n"
           "  const int2 base_i = int2(floor(p));\n"
           "  const float2 f = p - float2(base_i);\n"
           "  float c = 0.0f;\n"
           "  for (int dy = -1; dy <= 2; ++dy) {\n"
           "    const float wy = cr_weight(f.y - float(dy));\n"
           "    for (int dx = -1; dx <= 2; ++dx) {\n"
           "      const float wx = cr_weight(f.x - float(dx));\n"
           "      c += sample_clamped(src, base_i + int2(dx, dy), src_dims) * (wx * wy);\n"
           "    }\n"
           "  }\n"
           "  const float s00 = sample_clamped(src, base_i + int2(0, 0), src_dims);\n"
           "  const float s10 = sample_clamped(src, base_i + int2(1, 0), src_dims);\n"
           "  const float s01 = sample_clamped(src, base_i + int2(0, 1), src_dims);\n"
           "  const float s11 = sample_clamped(src, base_i + int2(1, 1), src_dims);\n"
           "  const float min2 = min(min(s00, s10), min(s01, s11));\n"
           "  const float max2 = max(max(s00, s10), max(s01, s11));\n"
           "  c = clamp(c, min2, max2);\n"
           "  const float span = max2 - min2;\n"
           "  if (span > 0.08f) {\n"
           "    const float u = clamp((c - min2) / span, 0.0f, 1.0f);\n"
           "    const float sharp_u = clamp((u - 0.5f) * 1.85f + 0.5f, 0.0f, 1.0f);\n"
           "    const float weight = 0.78f * smoothstep(0.08f, 0.30f, span);\n"
           "    c = min2 + mix(u, sharp_u, weight) * span;\n"
           "  }\n"
           "  dst.write(float4(c, 0.0f, 0.0f, 1.0f), gid);\n"
           "}\n";
      NSError* err = nil;
      id<MTLLibrary> lib = [d newLibraryWithSource:kUpscaleR8Source options:nil error:&err];
      id<MTLFunction> fn = lib ? [lib newFunctionWithName:@"upscale_r8_4x"] : nil;
      pso = fn ? [d newComputePipelineStateWithFunction:fn error:&err] : nil;
      if (!pso) {
        e = err && err.localizedDescription
                ? std::string("R8 upscale shader failed: ") + err.localizedDescription.UTF8String
                : "R8 upscale shader compilation failed";
        return nil;
      }
      s_pso_cache[(__bridge void*)d] = pso;
    }
  }
  const uint32_t dst_w = uint32_t(src_tex.width) * 4u;
  const uint32_t dst_h = uint32_t(src_tex.height) * 4u;
  auto td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR8Unorm
                                                               width:dst_w
                                                              height:dst_h
                                                           mipmapped:levels > 1];
  td.mipmapLevelCount = levels;
  td.storageMode = private_dst ? MTLStorageModePrivate : MTLStorageModeShared;
  td.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite | MTLTextureUsagePixelFormatView;
  id<MTLTexture> dst = [d newTextureWithDescriptor:td];
  if (!dst) {
    e = "R8 4x upscale texture allocation failed";
    return nil;
  }
  auto cmd = BatchCommand(q);
  auto comp = cmd ? [cmd computeCommandEncoder] : nil;
  if (!comp) {
    e = "R8 4x upscale compute encoder failed";
    return nil;
  }
  comp.label = @"GuestTexture.UpscaleR8_4x";
  [comp setComputePipelineState:pso];
  [comp setTexture:src_tex atIndex:0];
  [comp setTexture:dst atIndex:1];
  [comp dispatchThreadgroups:MTLSizeMake((dst_w + 15u) / 16u, (dst_h + 15u) / 16u, 1)
       threadsPerThreadgroup:MTLSizeMake(16u, 16u, 1)];
  [comp endEncoding];
  if (levels > 1) {
    auto blit = [cmd blitCommandEncoder];
    if (!blit) {
      e = "R8 4x upscale mipmap blit encoder failed";
      return nil;
    }
    blit.label = @"GuestTexture.UpscaleR8_Mips";
    [blit generateMipmapsForTexture:dst];
    [blit endEncoding];
  }
  if (!FinishBatchCommand(cmd, e, active_submission != nullptr)) {
    return nil;
  }
  return dst;
}

}  // namespace cosmic::metal
