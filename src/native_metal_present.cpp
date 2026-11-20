#include "native_metal_present.h"
#include <rex/graphics/pipeline/texture/util.h>
#include <rex/graphics/xenos.h>
#include <algorithm>
#include <cmath>
#include <cstring>
#include <map>
#include <tuple>
#include <dispatch/dispatch.h>
namespace cosmic::metal {
bool DecodeFrontBuffer(const std::array<uint32_t,6>& words, uint32_t physical,
                       FrontBuffer& out, std::string& error) {
  rex::graphics::xenos::xe_gpu_texture_fetch_t f{};
  std::memcpy(&f,words.data(),sizeof(f));
  if (uint32_t(f.type)!=2 || uint32_t(f.format)!=6 || uint32_t(f.dimension)!=1 ||
      f.stacked || f.size_2d.stack_depth || f.num_format || f.exp_adjust ||
      uint32_t(f.sign_x) || uint32_t(f.sign_y) || uint32_t(f.sign_z) || uint32_t(f.sign_w) || f.mip_min_level ||
      f.mip_max_level || f.packed_mips || physical==UINT32_MAX) {
    error="unsupported Present fetch: requires unsigned base-level 2D RGBA8 and valid physical mapping";return false;
  }
  out={uint32_t(f.base_address)<<12,physical,uint32_t(f.size_2d.width)+1,uint32_t(f.size_2d.height)+1,
       uint32_t(f.pitch)<<5,uint32_t(f.endianness),uint32_t(f.swizzle),bool(f.tiled)};
  if (!out.pitch || out.width>out.pitch || out.width>8192 || out.height>8192 ||
      (physical&4095) || (!out.tiled && (out.pitch*4)%256)) {
    error="invalid Present dimensions/pitch/base alignment";return false;
  }
  return true;
}
bool FrontBufferAddresses(const FrontBuffer& f,size_t size,std::vector<uint32_t>& a,std::string& error) {
  if(!f.width||!f.height||f.width>f.pitch||f.pitch>16384||f.height>8192||f.width>8192){error="invalid front-buffer layout";return false;}
  static std::map<std::tuple<uint32_t,uint32_t,uint32_t,bool>, std::vector<uint32_t>> s_cached_relative;
  auto& rel = s_cached_relative[{f.pitch, f.width, f.height, f.tiled}];
  if (rel.empty()) {
    rel.resize(size_t(f.width)*f.height);
    for(uint32_t y=0;y<f.height;++y)for(uint32_t x=0;x<f.width;++x){
      uint64_t offset=f.tiled?rex::graphics::texture_util::GetTiledOffset2D(x,y,f.pitch,2):(uint64_t(y)*f.pitch+x)*4;
      rel[size_t(y)*f.width+x]=uint32_t(offset);
    }
  }
  a.resize(rel.size());
  for(size_t i=0;i<rel.size();++i){
    uint64_t address=uint64_t(f.physical_address)+rel[i];
    if(address+4>size||address+4>0x20000000ull||(address&3)){error="Present destination exceeds guest physical memory";a.clear();return false;}
    a[i]=uint32_t(address);
  }
  return true;
}
bool ReadFrontBuffer(const FrontBuffer& f,std::span<const uint8_t> memory,const std::vector<bool>& written,
                     std::vector<uint8_t>& rgba,std::string& error){
  return ValidateFrontBufferWrites(f,memory.size(),written,error) && ReadFrontBufferPixels(f,memory,rgba,error);
}
bool ValidateFrontBufferWrites(const FrontBuffer& f,size_t memory_size,const std::vector<bool>& written,std::string& error){
  std::vector<uint32_t> addresses;
  if(!FrontBufferAddresses(f,memory_size,addresses,error))return false;
  for(auto a:addresses)if(a/4>=written.size()||!written[a/4]){error="Present texel has no demonstrated guest color write at physical "+std::to_string(a);return false;}
  return true;
}
bool ReadFrontBufferPixels(const FrontBuffer& f,std::span<const uint8_t> memory,std::vector<uint8_t>& rgba,std::string& error){
  std::vector<uint32_t> addresses;
  if(!FrontBufferAddresses(f,memory.size(),addresses,error))return false;
  rgba.resize(addresses.size()*4);
  const uint8_t* mem_ptr = memory.data();
  uint32_t* dst_words = reinterpret_cast<uint32_t*>(rgba.data());
  const size_t num_texels = addresses.size();
  const auto endian = rex::graphics::xenos::Endian(f.endian);
  for(size_t i=0;i<num_texels;++i){
    uint32_t v = *reinterpret_cast<const uint32_t*>(mem_ptr + addresses[i]);
    dst_words[i] = rex::graphics::xenos::GpuSwap(v, endian);
  }
  return true;
}
bool ComposeFrontBuffer(const FrontBuffer& f,std::span<const uint8_t> rgba,const std::array<uint32_t,256>& gamma,
                        uint32_t width,uint32_t height,std::vector<uint8_t>& bgra,std::string& error){
  if(!width||!height||width>16384||height>16384||!f.width||!f.height||rgba.size()!=size_t(f.width)*f.height*4){error="Present compose dimensions/data invalid";return false;}
  alignas(16) static uint8_t s_lut_u8[256][4];
  static std::array<uint32_t,256> s_last_gamma{};
  static bool s_gamma_valid = false;
  if(!s_gamma_valid || s_last_gamma != gamma) {
    for(unsigned v=0;v<256;++v) {
      for(unsigned c=0;c<3;++c) {
        float f16_val = float(_Float16(float((gamma[v]>>(20-10*c))&1023)/1023.0f));
        s_lut_u8[v][c] = uint8_t(std::clamp(int(f16_val * 255.0f + 0.5f), 0, 255));
      }
      s_lut_u8[v][3] = 255;
    }
    s_last_gamma = gamma;
    s_gamma_valid = true;
  }

  const unsigned sw0 = (f.swizzle >> 0) & 7;
  const unsigned sw1 = (f.swizzle >> 3) & 7;
  const unsigned sw2 = (f.swizzle >> 6) & 7;

  // Single-buffer uint8_t linear intermediate (RGBA 4 bytes per pixel)
  static std::vector<uint32_t> s_linear;
  s_linear.resize(size_t(f.width)*f.height);
  const uint8_t* src_ptr = rgba.data();
  uint8_t* lin_ptr = reinterpret_cast<uint8_t*>(s_linear.data());
  const size_t total_src_pixels = size_t(f.width)*f.height;
  for(size_t i=0;i<total_src_pixels;++i, src_ptr += 4, lin_ptr += 4){
    unsigned v0 = sw0 < 4 ? src_ptr[sw0] : (sw0 & 1) * 255;
    unsigned v1 = sw1 < 4 ? src_ptr[sw1] : (sw1 & 1) * 255;
    unsigned v2 = sw2 < 4 ? src_ptr[sw2] : (sw2 & 1) * 255;
    lin_ptr[0] = s_lut_u8[v0][0];
    lin_ptr[1] = s_lut_u8[v1][1];
    lin_ptr[2] = s_lut_u8[v2][2];
    lin_ptr[3] = 255;
  }
  float scale=std::min(float(width)/f.width,float(height)/f.height);
  uint32_t w=uint32_t(float(f.width)*scale),h=uint32_t(float(f.height)*scale);
  if(!w||!h){error="Present letterbox has zero area";return false;}
  uint32_t left=(width-w)/2,top=(height-h)/2;
  bgra.assign(size_t(width)*height*4,0);for(size_t i=3;i<bgra.size();i+=4)bgra[i]=255;

  // Check if resolution matches directly (e.g. 1280x720 guest to 1280x720 host, or identical scale)
  if(w == f.width && h == f.height) {
    for(uint32_t y=0;y<h;++y){
      const uint8_t* src_row = reinterpret_cast<const uint8_t*>(&s_linear[size_t(y) * f.width]);
      uint8_t* dst_row = &bgra[(size_t(top+y)*width+left)*4];
      for(uint32_t x=0;x<w;++x){
        dst_row[x*4+2] = src_row[x*4+0];
        dst_row[x*4+1] = src_row[x*4+1];
        dst_row[x*4+0] = src_row[x*4+2];
      }
    }
    return true;
  }
  const float inv_w = float(f.width) / w;
  const float inv_h = float(f.height) / h;
  const int max_sx = int(f.width) - 1;
  const int max_sy = int(f.height) - 1;

  struct XSample { int sx0, sx1; float fx, om_fx; };
  static std::vector<XSample> s_x_samples;
  static uint32_t s_source_width = 0;
  if(s_x_samples.size() != w || s_source_width != f.width) {
    s_source_width = f.width;
    s_x_samples.resize(w);
    for(uint32_t x=0; x<w; ++x) {
      float u = (float(x) + 0.5f) * inv_w - 0.5f;
      int ix = int(std::floor(u)); float fx = u - ix;
      s_x_samples[x] = {std::clamp(ix, 0, max_sx) * 4, std::clamp(ix + 1, 0, max_sx) * 4, fx, 1.0f - fx};
    }
  }

  for(uint32_t y=0;y<h;++y){
    float v=(float(y)+0.5f)*inv_h-0.5f;
    int iy=int(std::floor(v)); float fy=v-iy;
    int sy0 = std::clamp(iy, 0, max_sy);
    int sy1 = std::clamp(iy + 1, 0, max_sy);
    const uint8_t* row0 = reinterpret_cast<const uint8_t*>(&s_linear[size_t(sy0) * f.width]);
    const uint8_t* row1 = reinterpret_cast<const uint8_t*>(&s_linear[size_t(sy1) * f.width]);
    uint8_t* dst_row = &bgra[(size_t(top+y)*width+left)*4];

    float w0_y = 1.0f - fy;
    float w1_y = fy;

    for(uint32_t x=0;x<w;++x){
      const auto& xs = s_x_samples[x];
      const uint8_t* p00 = row0 + xs.sx0;
      const uint8_t* p10 = row0 + xs.sx1;
      const uint8_t* p01 = row1 + xs.sx0;
      const uint8_t* p11 = row1 + xs.sx1;

      float w00 = xs.om_fx * w0_y;
      float w10 = xs.fx * w0_y;
      float w01 = xs.om_fx * w1_y;
      float w11 = xs.fx * w1_y;

      uint8_t* px = dst_row + x * 4;
      float v0 = float(p00[0]) * w00 + float(p10[0]) * w10 + float(p01[0]) * w01 + float(p11[0]) * w11;
      float v1 = float(p00[1]) * w00 + float(p10[1]) * w10 + float(p01[1]) * w01 + float(p11[1]) * w11;
      float v2 = float(p00[2]) * w00 + float(p10[2]) * w10 + float(p01[2]) * w01 + float(p11[2]) * w11;
      px[2] = uint8_t(std::clamp(int(v0 + 0.5f), 0, 255));
      px[1] = uint8_t(std::clamp(int(v1 + 0.5f), 0, 255));
      px[0] = uint8_t(std::clamp(int(v2 + 0.5f), 0, 255));
    }
  }
  return true;
}
}
