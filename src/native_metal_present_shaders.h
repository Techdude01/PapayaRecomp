#pragma once

#include <cstdint>

#if defined(__OBJC__)
#import <Foundation/Foundation.h>
#endif

namespace cosmic::metal {

struct alignas(16) TemporalMvParams {
  float cur_to_prev[16];
  uint32_t width;
  uint32_t height;
  uint32_t has_matrix;
  uint32_t depth_reversed;
};

#if defined(__OBJC__)
inline NSString* const kPresentQuadMsl = @R"(
        #include <metal_stdlib>
        using namespace metal;
        kernel void decode(device const uint* source [[buffer(0)]],constant uint4& p [[buffer(1)]],
                           texture2d<float,access::write> target [[texture(0)]],uint2 xy [[thread_position_in_grid]]) {
          if(xy.x>=target.get_width() || xy.y>=target.get_height())return;
          uint x=xy.x,y=xy.y,offset;
          if(p.y) {
            uint pitch=(p.x+31)&~31u;
            uint macro=((x>>5)+(y>>5)*(pitch>>5))<<9;
            uint micro=((x&7)+((y&14)<<2))<<2;
            uint o=macro+((micro&~15u)<<1)+(micro&15)+((y&1)<<4);
            offset=((o&~511u)<<3)+((y&16)<<7)+((o&448)<<2)+(((((y&8)>>2)+(x>>3))&3)<<6)+(o&63);
          } else offset=(y*p.x+x)*4;
          if(offset/4>=p.w)return;
          uint v=source[offset/4];
          if(p.z==1)v=((v<<8)&0xff00ff00u)|((v>>8)&0x00ff00ffu);
          else if(p.z==2)v=((v&255)<<24)|((v&65280)<<8)|((v>>8)&65280)|(v>>24);
          else if(p.z==3)v=(v>>16)|(v<<16);
          target.write(float4(v&255,(v>>8)&255,(v>>16)&255,v>>24)/255.0f,xy);
        }
        struct VertexOut { float4 pos [[position]]; float2 uv; };
        vertex VertexOut vs(uint vid [[vertex_id]]) {
          float2 pos[4] = { float2(-1, 1), float2(1, 1), float2(-1, -1), float2(1, -1) };
          float2 uv[4]  = { float2(0, 0), float2(1, 0), float2(0, 1), float2(1, 1) };
          VertexOut out;
          out.pos = float4(pos[vid], 0, 1);
          out.uv = uv[vid];
          return out;
        }
        struct PresentParams {
          uint swizzle;
          uint gamma_identity;
          float sharpness;
          uint fxaa;
          uint present_nearest;
        };
        static inline half3 sample_swizzled(texture2d<half,access::sample> tex, sampler s,
                                            float2 uv, uint sw) {
          half4 c = tex.sample(s, uv);
          if ((sw & 0x1ffu) == 0x88u) return c.rgb;
          uint ch0 = sw & 7u;
          uint ch1 = (sw >> 3) & 7u;
          uint ch2 = (sw >> 6) & 7u;
          return half3(ch0 < 4u ? c[ch0] : half(ch0 & 1u),
                       ch1 < 4u ? c[ch1] : half(ch1 & 1u),
                       ch2 < 4u ? c[ch2] : half(ch2 & 1u));
        }
        static inline half fxaa_luma(half3 rgb) {
          return dot(rgb, half3(0.299h, 0.587h, 0.114h));
        }
        fragment half4 ps(VertexOut in [[stage_in]],
                          texture2d<half,access::sample> tex [[texture(0)]],
                          texture2d<half,access::read> lut [[texture(1)]],
                          constant PresentParams& params [[buffer(0)]]) {
          constexpr sampler s(coord::normalized, address::clamp_to_edge, filter::linear);
          constexpr sampler s_nearest(coord::normalized, address::clamp_to_edge, filter::nearest);
          float2 inv_size = float2(1.0f / float(tex.get_width()), 1.0f / float(tex.get_height()));
          half3 rgb = (params.present_nearest != 0u)
              ? sample_swizzled(tex, s_nearest, in.uv, params.swizzle)
              : sample_swizzled(tex, s, in.uv, params.swizzle);
          if (params.fxaa != 0u) {
            half lumaM = fxaa_luma(rgb);
            half lumaN = fxaa_luma(sample_swizzled(tex, s, in.uv + float2(0.0f, -inv_size.y), params.swizzle));
            half lumaS = fxaa_luma(sample_swizzled(tex, s, in.uv + float2(0.0f, inv_size.y), params.swizzle));
            half lumaW = fxaa_luma(sample_swizzled(tex, s, in.uv + float2(-inv_size.x, 0.0f), params.swizzle));
            half lumaE = fxaa_luma(sample_swizzled(tex, s, in.uv + float2(inv_size.x, 0.0f), params.swizzle));
            half lumaMin = min(lumaM, min(min(lumaN, lumaS), min(lumaW, lumaE)));
            half lumaMax = max(lumaM, max(max(lumaN, lumaS), max(lumaW, lumaE)));
            half lumaRange = lumaMax - lumaMin;
            if (lumaRange >= max(half(0.0312h), lumaMax * half(0.125h))) {
              half lumaNW = fxaa_luma(sample_swizzled(tex, s, in.uv + float2(-inv_size.x, -inv_size.y), params.swizzle));
              half lumaNE = fxaa_luma(sample_swizzled(tex, s, in.uv + float2(inv_size.x, -inv_size.y), params.swizzle));
              half lumaSW = fxaa_luma(sample_swizzled(tex, s, in.uv + float2(-inv_size.x, inv_size.y), params.swizzle));
              half lumaSE = fxaa_luma(sample_swizzled(tex, s, in.uv + float2(inv_size.x, inv_size.y), params.swizzle));
              half lumaNS = lumaN + lumaS;
              half lumaWE = lumaW + lumaE;
              half subpixNSWE = lumaNS + lumaWE;
              half subpixNWSWNESE = lumaNW + lumaSW + lumaNE + lumaSE;
              half edgeH = abs(half(-2.0h) * lumaW + lumaNW + lumaSW) +
                           abs(half(-2.0h) * lumaM + lumaNS) * half(2.0h) +
                           abs(half(-2.0h) * lumaE + lumaNE + lumaSE);
              half edgeV = abs(half(-2.0h) * lumaN + lumaNW + lumaNE) +
                           abs(half(-2.0h) * lumaM + lumaWE) * half(2.0h) +
                           abs(half(-2.0h) * lumaS + lumaSW + lumaSE);
              bool isH = edgeH >= edgeV;
              float stepLen = isH ? inv_size.y : inv_size.x;
              half luma1 = isH ? lumaN : lumaW;
              half luma2 = isH ? lumaS : lumaE;
              half grad1 = luma1 - lumaM;
              half grad2 = luma2 - lumaM;
              bool is1Steepest = abs(grad1) >= abs(grad2);
              half gradScaled = half(0.25h) * max(abs(grad1), abs(grad2));
              half lumaLocalAvg;
              if (is1Steepest) {
                stepLen = -stepLen;
                lumaLocalAvg = half(0.5h) * (luma1 + lumaM);
              } else {
                lumaLocalAvg = half(0.5h) * (luma2 + lumaM);
              }
              float2 curUv = in.uv;
              if (isH) curUv.y += stepLen * 0.5f; else curUv.x += stepLen * 0.5f;
              float2 off = isH ? float2(inv_size.x, 0.0f) : float2(0.0f, inv_size.y);
              float2 uv1 = curUv - off;
              float2 uv2 = curUv + off;
              half lumaEnd1 = fxaa_luma(sample_swizzled(tex, s, uv1, params.swizzle)) - lumaLocalAvg;
              half lumaEnd2 = fxaa_luma(sample_swizzled(tex, s, uv2, params.swizzle)) - lumaLocalAvg;
              bool reached1 = abs(lumaEnd1) >= gradScaled;
              bool reached2 = abs(lumaEnd2) >= gradScaled;
              const float steps[7] = {1.5f, 2.0f, 2.0f, 2.0f, 4.0f, 8.0f, 8.0f};
              for (int k = 0; k < 7 && !(reached1 && reached2); ++k) {
                if (!reached1) {
                  uv1 -= off * steps[k];
                  lumaEnd1 = fxaa_luma(sample_swizzled(tex, s, uv1, params.swizzle)) - lumaLocalAvg;
                  reached1 = abs(lumaEnd1) >= gradScaled;
                }
                if (!reached2) {
                  uv2 += off * steps[k];
                  lumaEnd2 = fxaa_luma(sample_swizzled(tex, s, uv2, params.swizzle)) - lumaLocalAvg;
                  reached2 = abs(lumaEnd2) >= gradScaled;
                }
              }
              float dist1 = isH ? (in.uv.x - uv1.x) : (in.uv.y - uv1.y);
              float dist2 = isH ? (uv2.x - in.uv.x) : (uv2.y - in.uv.y);
              bool isDir1 = dist1 < dist2;
              float distMin = min(dist1, dist2);
              bool goodSpan = ((isDir1 ? lumaEnd1 : lumaEnd2) < half(0.0h)) != ((lumaM - lumaLocalAvg) < half(0.0h));
              float edgeOffset = goodSpan ? (-distMin / max(dist1 + dist2, 1e-6f) + 0.5f) : 0.0f;
              half subpixA = subpixNSWE * half(2.0h) + subpixNWSWNESE;
              half subpixB = clamp(abs((subpixA / half(12.0h)) - lumaM) / lumaRange, half(0.0h), half(1.0h));
              half subpixC = (half(-2.0h) * subpixB + half(3.0h)) * subpixB * subpixB;
              half subpixF = subpixC * subpixC * half(0.75h);
              float finalOffset = max(edgeOffset, float(subpixF));
              float2 finalUv = in.uv;
              if (isH) finalUv.y += finalOffset * stepLen; else finalUv.x += finalOffset * stepLen;
              rgb = sample_swizzled(tex, s, finalUv, params.swizzle);
            }
          }
          if (params.sharpness > 0.0f) {
            half3 e = rgb;
            half3 b = sample_swizzled(tex, s, in.uv + float2(0.0f, -inv_size.y), params.swizzle);
            half3 d = sample_swizzled(tex, s, in.uv + float2(-inv_size.x, 0.0f), params.swizzle);
            half3 f = sample_swizzled(tex, s, in.uv + float2(inv_size.x, 0.0f), params.swizzle);
            half3 h = sample_swizzled(tex, s, in.uv + float2(0.0f, inv_size.y), params.swizzle);
            half3 mn = min(min(min(b, d), min(f, h)), e);
            half3 mx = max(max(max(b, d), max(f, h)), e);
            half3 amp = sqrt(saturate(min(mn, half3(1.0h) - mx) / max(mx, half3(1e-4h))));
            half peak = half(-1.0f / mix(8.0f, 5.0f, params.sharpness));
            half3 w = amp * peak;
            rgb = saturate((e + (b + d + f + h) * w) / (half(1.0h) + half(4.0h) * w));
          }
          half3 swz = saturate(rgb);
          if (params.gamma_identity != 0) return half4(swz, half(1.0));
          uint3 idx = uint3(round(swz * half(255.0)));
          return half4(lut.read(uint2(idx.x, 0)).r,
                       lut.read(uint2(idx.y, 0)).g,
                       lut.read(uint2(idx.z, 0)).b, half(1.0));
        }
      )";

inline NSString* const kTemporalMvMsl = @R"MSL(
#include <metal_stdlib>
using namespace metal;
struct MvParams {
  float4x4 cur_to_prev;
  uint width;
  uint height;
  uint has_matrix;
  uint depth_reversed;
};
static inline float2 compute_mv(uint2 gid, float z, constant MvParams& p) {
  if (!p.has_matrix) return float2(0.0f);
  if ((!p.depth_reversed && z >= 0.99999f) || (p.depth_reversed && z <= 0.00001f)) {
    return float2(0.0f);
  }
  float2 cur_px = float2(gid) + 0.5f;
  float2 ndc_xy = float2(cur_px.x / float(p.width) * 2.0f - 1.0f,
                         1.0f - cur_px.y / float(p.height) * 2.0f);
  float4 prev_clip = p.cur_to_prev * float4(ndc_xy, z, 1.0f);
  if (prev_clip.w <= 1e-5f) return float2(0.0f);
  float2 prev_ndc = prev_clip.xy / prev_clip.w;
  float2 prev_px = float2((prev_ndc.x * 0.5f + 0.5f) * float(p.width),
                          (0.5f - prev_ndc.y * 0.5f) * float(p.height));
  return prev_px - cur_px;
}
kernel void build_temporal_inputs(
    depth2d<float, access::read> depth_in [[texture(0)]],
    texture2d<float, access::write> depth_out [[texture(1)]],
    texture2d<half, access::write> motion_out [[texture(2)]],
    constant MvParams& p [[buffer(0)]],
    uint2 gid [[thread_position_in_grid]]) {
  if (gid.x >= p.width || gid.y >= p.height) return;
  float z = depth_in.read(gid);
  depth_out.write(float4(z, 0.0f, 0.0f, 1.0f), gid);
  float2 mv = compute_mv(gid, z, p);
  motion_out.write(half4(half(mv.x), half(mv.y), 0.0h, 0.0h), gid);
}
kernel void build_temporal_inputs_ms(
    depth2d_ms<float, access::read> depth_in [[texture(0)]],
    texture2d<float, access::write> depth_out [[texture(1)]],
    texture2d<half, access::write> motion_out [[texture(2)]],
    constant MvParams& p [[buffer(0)]],
    uint2 gid [[thread_position_in_grid]]) {
  if (gid.x >= p.width || gid.y >= p.height) return;
  float z = depth_in.read(gid, 0);
  depth_out.write(float4(z, 0.0f, 0.0f, 1.0f), gid);
  float2 mv = compute_mv(gid, z, p);
  motion_out.write(half4(half(mv.x), half(mv.y), 0.0h, 0.0h), gid);
}
)MSL";
#endif

}  // namespace cosmic::metal
