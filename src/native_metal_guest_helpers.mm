#include "native_metal_guest_helpers.h"

#include <cmath>

namespace cosmic::metal {

float Halton(uint32_t index, uint32_t base) {
  float f = 1.0f, r = 0.0f;
  while (index > 0) {
    f /= float(base);
    r += f * float(index % base);
    index /= base;
  }
  return r;
}

bool Invert4x4(const float m[16], float invOut[16]) {
  double inv[16];
  inv[0] = m[5]*m[10]*m[15] - m[5]*m[11]*m[14] - m[9]*m[6]*m[15] + m[9]*m[7]*m[14] + m[13]*m[6]*m[11] - m[13]*m[7]*m[10];
  inv[4] = -m[4]*m[10]*m[15] + m[4]*m[11]*m[14] + m[8]*m[6]*m[15] - m[8]*m[7]*m[14] - m[12]*m[6]*m[11] + m[12]*m[7]*m[10];
  inv[8] = m[4]*m[9]*m[15] - m[4]*m[11]*m[13] - m[8]*m[5]*m[15] + m[8]*m[7]*m[13] + m[12]*m[5]*m[11] - m[12]*m[7]*m[9];
  inv[12] = -m[4]*m[9]*m[14] + m[4]*m[10]*m[13] + m[8]*m[5]*m[14] - m[8]*m[6]*m[13] - m[12]*m[5]*m[10] + m[12]*m[6]*m[9];
  inv[1] = -m[1]*m[10]*m[15] + m[1]*m[11]*m[14] + m[9]*m[2]*m[15] - m[9]*m[3]*m[14] - m[13]*m[2]*m[11] + m[13]*m[3]*m[10];
  inv[5] = m[0]*m[10]*m[15] - m[0]*m[11]*m[14] - m[8]*m[2]*m[15] + m[8]*m[3]*m[14] + m[12]*m[2]*m[11] - m[12]*m[3]*m[10];
  inv[9] = -m[0]*m[9]*m[15] + m[0]*m[11]*m[13] + m[8]*m[1]*m[15] - m[8]*m[3]*m[13] - m[12]*m[1]*m[11] + m[12]*m[3]*m[9];
  inv[13] = m[0]*m[9]*m[14] - m[0]*m[10]*m[13] - m[8]*m[1]*m[14] + m[8]*m[2]*m[13] + m[12]*m[1]*m[10] - m[12]*m[2]*m[9];
  inv[2] = m[1]*m[6]*m[15] - m[1]*m[7]*m[14] - m[5]*m[2]*m[15] + m[5]*m[3]*m[14] + m[13]*m[2]*m[7] - m[13]*m[3]*m[6];
  inv[6] = -m[0]*m[6]*m[15] + m[0]*m[7]*m[14] + m[4]*m[2]*m[15] - m[4]*m[3]*m[14] - m[12]*m[2]*m[7] + m[12]*m[3]*m[6];
  inv[10] = m[0]*m[5]*m[15] - m[0]*m[7]*m[13] - m[4]*m[1]*m[15] + m[4]*m[3]*m[13] + m[12]*m[1]*m[7] - m[12]*m[3]*m[5];
  inv[14] = -m[0]*m[5]*m[14] + m[0]*m[6]*m[13] + m[4]*m[1]*m[14] - m[4]*m[2]*m[13] - m[12]*m[1]*m[6] + m[12]*m[2]*m[5];
  inv[3] = -m[1]*m[6]*m[11] + m[1]*m[7]*m[10] + m[5]*m[2]*m[11] - m[5]*m[3]*m[10] - m[9]*m[2]*m[7] + m[9]*m[3]*m[6];
  inv[7] = m[0]*m[6]*m[11] - m[0]*m[7]*m[10] - m[4]*m[2]*m[11] + m[4]*m[3]*m[10] + m[8]*m[2]*m[7] - m[8]*m[3]*m[6];
  inv[11] = -m[0]*m[5]*m[11] + m[0]*m[7]*m[9] + m[4]*m[1]*m[11] - m[4]*m[3]*m[9] - m[8]*m[1]*m[7] + m[8]*m[3]*m[5];
  inv[15] = m[0]*m[5]*m[10] - m[0]*m[6]*m[9] - m[4]*m[1]*m[10] + m[4]*m[2]*m[9] + m[8]*m[1]*m[6] - m[8]*m[2]*m[5];
  double det = m[0]*inv[0] + m[1]*inv[4] + m[2]*inv[8] + m[3]*inv[12];
  if (!std::isfinite(det) || std::fabs(det) < 1e-12) return false;
  det = 1.0 / det;
  for (int i = 0; i < 16; ++i) invOut[i] = float(inv[i] * det);
  return true;
}

void Mul4x4ColMajor(const float a[16], const float b[16], float out[16]) {
  for (int col = 0; col < 4; ++col) {
    for (int row = 0; row < 4; ++row) {
      double sum = 0.0;
      for (int k = 0; k < 4; ++k) sum += double(a[k * 4 + row]) * double(b[col * 4 + k]);
      out[col * 4 + row] = float(sum);
    }
  }
}

uint32_t SwapForEndian(uint32_t value, uint32_t endian_bits) {
  switch (endian_bits & 3u) {
    case 2u: return __builtin_bswap32(value);  // k8in32
    case 1u: return ((value & 0x00FF00FFu) << 8) | ((value & 0xFF00FF00u) >> 8);  // k8in16
    default: return value;
  }
}

uint32_t ComputeShadowMapScale(uint32_t render_scale, uint32_t cached_shadow_scale) {
  if (cached_shadow_scale == 0) {
    return render_scale == 1 ? 1u : (render_scale == RenderScale::k1_5x ? RenderScale::k1_5x : 2u);
  }
  return RenderScale{cached_shadow_scale}.Supported() ? cached_shadow_scale : 1u;
}

uint32_t ComputeSurfaceScale(const native_x_renderer::GuestSurface& s,
                             uint32_t render_scale,
                             uint32_t cached_shadow_scale,
                             bool fast_path,
                             bool retain_all,
                             bool cached_native_small_targets) {
  if (s.depth && s.width == 1024 && s.height == 1024) {
    return ComputeShadowMapScale(render_scale, cached_shadow_scale);
  }
  if (fast_path && !retain_all && cached_native_small_targets &&
      s.width == 320 && s.height == 180) {
    return 1;
  }
  return render_scale;
}

uint32_t ComputeEffectiveMaxMsaaEnum(bool fast_path,
                                     bool retain_all,
                                     uint32_t msaa_override,
                                     bool cached_metalfx) {
  if (!fast_path || retain_all) return 2u;
  if (msaa_override == 1u) return 0u;  // xenos::MsaaSamples::k1X
  if (msaa_override == 2u) return 1u;  // xenos::MsaaSamples::k2X
  if (msaa_override == 4u) return 2u;  // xenos::MsaaSamples::k4X
  return cached_metalfx ? 0u : 1u;
}

native_x_renderer::GuestSurface ComputeEffectiveSurface(native_x_renderer::GuestSurface s,
                                                        bool fast_path,
                                                        bool retain_all,
                                                        uint32_t msaa_override,
                                                        bool cached_metalfx) {
  if (!s) return s;
  const uint32_t cur_msaa = (s.surface_info >> 16) & 3u;
  if (fast_path && !retain_all && msaa_override == 4u && cur_msaa == 1u) {
    s.surface_info = (s.surface_info & ~(3u << 16)) | (2u << 16);
    return s;
  }
  const uint32_t max_msaa = ComputeEffectiveMaxMsaaEnum(fast_path, retain_all, msaa_override, cached_metalfx);
  if (cur_msaa > max_msaa) {
    s.surface_info = (s.surface_info & ~(3u << 16)) | (max_msaa << 16);
  }
  return s;
}

const char* const kHalfResLightUpsampleShader = R"metal(
#include <metal_stdlib>
using namespace metal;
vertex float4 light_vertex(uint id [[vertex_id]]) {
  return float4(float2((id << 1) & 2, id & 2) * 2.0 - 1.0, 0, 1);
}
fragment half4 light_fragment(float4 position [[position]],
                              texture2d<half, access::read> light [[texture(0)]],
                              depth2d<float, access::sample> coarse [[texture(1)]],
                              depth2d<float, access::read> scene [[texture(2)]]) {
  constexpr sampler s_gather(coord::normalized, filter::nearest, address::clamp_to_edge);
  int2 size(light.get_width(), light.get_height());
  uint2 sp = uint2(position.xy);
  uint2 smax = uint2(scene.get_width() - 1, scene.get_height() - 1);
  float z = scene.read(sp);
  float zL = scene.read(uint2(sp.x > 0 ? sp.x - 1 : 0, sp.y));
  float zR = scene.read(uint2(sp.x < smax.x ? sp.x + 1 : smax.x, sp.y));
  float zU = scene.read(uint2(sp.x, sp.y > 0 ? sp.y - 1 : 0));
  float zD = scene.read(uint2(sp.x, sp.y < smax.y ? sp.y + 1 : smax.y));
  half slope = half(min(abs(z - zL), abs(z - zR)) + min(abs(z - zU), abs(z - zD)));
  half inv_sigma = half(1.0h) / max(slope * half(3.5h), half(1.5e-4h));
  float2 p = position.xy * float2(size) / float2(scene.get_width(), scene.get_height()) - 0.5f;
  int2 origin = int2(floor(p));
  half2 f = half2(fract(p));
  float2 gather_uv = (float2(origin) + 1.0f) / float2(size);
  float4 cz = coarse.gather(s_gather, gather_uv);
  // Metal gather component mapping: w=(0,0), z=(1,0), x=(0,1), y=(1,1)
  half4 delta = half4(abs(float4(cz.w, cz.z, cz.x, cz.y) - z));
  uint2 xy0 = uint2(clamp(origin, int2(0), size - 1));
  uint2 xy1 = uint2(clamp(origin + int2(1, 0), int2(0), size - 1));
  uint2 xy2 = uint2(clamp(origin + int2(0, 1), int2(0), size - 1));
  uint2 xy3 = uint2(clamp(origin + int2(1, 1), int2(0), size - 1));
  half4 spatial = half4((half(1.0h) - f.x) * (half(1.0h) - f.y),
                        f.x * (half(1.0h) - f.y),
                        (half(1.0h) - f.x) * f.y,
                        f.x * f.y);
  half4 r = delta * inv_sigma;
  half4 r2 = r * r;
  half4 w = spatial / (half(1.0h) + r2 * r2);
  half4 c0 = light.read(xy0);
  half4 c1 = light.read(xy1);
  half4 c2 = light.read(xy2);
  half4 c3 = light.read(xy3);
  half4 color = c0 * w.x + c1 * w.y + c2 * w.z + c3 * w.w;
  half sum = w.x + w.y + w.z + w.w;
  if (sum > half(1e-4h)) return color / sum;
  half min01 = min(delta.x, delta.y);
  half min23 = min(delta.z, delta.w);
  if (min01 <= min23) return (delta.x <= delta.y) ? c0 : c1;
  return (delta.z <= delta.w) ? c2 : c3;
}
)metal";

const char* const kHalfResDepthCopyShader = R"metal(
#include <metal_stdlib>
using namespace metal;
struct VOut { float4 pos [[position]]; float2 uv; };
vertex VOut vs_copy(uint vid [[vertex_id]]) {
  VOut o;
  float2 p = float2((vid << 1) & 2, vid & 2);
  o.pos = float4(p * 2.0 - 1.0, 0.0, 1.0);
  o.uv = float2(p.x, 1.0 - p.y);
  return o;
}
struct FOut { float depth [[depth(any)]]; };
fragment FOut fs_copy(VOut in [[stage_in]], depth2d<float> src [[texture(0)]]) {
  constexpr sampler s(coord::normalized, filter::nearest, address::clamp_to_edge);
  FOut o; o.depth = src.sample(s, in.uv); return o;
}
)metal";

}  // namespace cosmic::metal
