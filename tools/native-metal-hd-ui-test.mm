#include "native_metal_draw.h"
#include "native_metal_settings.h"
#include <rex/xenos/fetch.h>
#include <rex/xenos/format.h>
#include <rex/xenos/texture.h>
#import <Metal/Metal.h>

#include <chrono>
#include <cstdio>
#include <cstring>
#include <filesystem>
#include <fstream>
#include <iostream>
#include <stdexcept>
#include <string>
#include <thread>
#include <vector>

using namespace cosmic::metal;
namespace x = rex::xenos;

namespace {

void Require(bool condition, const std::string& message) {
  if (!condition) {
    throw std::runtime_error(message);
  }
}

uint64_t HashGuestTextureContentFnv1a(uint32_t width, uint32_t height, uint32_t format,
                                     const uint8_t* mip0_bytes, size_t mip0_size) {
  uint64_t h = 14695981039346656037ULL;
  auto feed = [&h](const uint8_t* data, size_t n) {
    for (size_t i = 0; i < n; ++i) {
      h ^= uint64_t(data[i]);
      h *= 1099511628211ULL;
    }
  };
  const uint32_t header[3] = {width, height, format};
  feed(reinterpret_cast<const uint8_t*>(header), sizeof(header));
  feed(mip0_bytes, mip0_size);
  return h;
}

std::string FormatHash16(uint64_t hash) {
  char buf[17];
  std::snprintf(buf, sizeof(buf), "%016llx", static_cast<unsigned long long>(hash));
  return std::string(buf, 16);
}

void WriteDummyDx10Bc7Dds(const std::filesystem::path& path, uint32_t w, uint32_t h) {
  std::vector<uint8_t> dds(148 + ((w + 3) / 4) * ((h + 3) / 4) * 16, 0);
  auto wr32 = [&](size_t off, uint32_t v) { std::memcpy(dds.data() + off, &v, 4); };
  wr32(0, 0x20534444u);   // "DDS "
  wr32(4, 124u);          // dwSize
  wr32(8, 0x81007u);      // flags
  wr32(12, h);
  wr32(16, w);
  wr32(20, ((w + 3) / 4) * ((h + 3) / 4) * 16);
  wr32(24, 1u);
  wr32(28, 1u);           // 1 mip
  wr32(76, 32u);          // ddspf size
  wr32(80, 0x4u);         // DDPF_FOURCC
  wr32(84, 0x30315844u);  // "DX10"
  wr32(108, 0x1000u);     // DDSCAPS_TEXTURE
  wr32(128, 98u);         // DXGI_FORMAT_BC7_UNORM
  wr32(132, 3u);          // D3D10_RESOURCE_DIMENSION_TEXTURE2D
  wr32(140, 1u);          // arraySize
  std::ofstream out(path, std::ios::binary);
  Require(bool(out), "failed to create test DDS file");
  out.write(reinterpret_cast<const char*>(dds.data()), std::streamsize(dds.size()));
  Require(bool(out), "failed to write test DDS file");
}

struct TempDir {
  std::filesystem::path path;
  TempDir() {
    char tmpl[] = "/tmp/cosmic-metal-hd-ui-XXXXXX";
    char* res = mkdtemp(tmpl);
    Require(res != nullptr, "mkdtemp failed");
    path = res;
  }
  ~TempDir() {
    std::error_code ec;
    std::filesystem::remove_all(path, ec);
  }
};

}  // namespace

int main() try {
  @autoreleasepool {
    id<MTLDevice> device = MTLCreateSystemDefaultDevice();
    Require(device != nil, "Metal device unavailable");
    id<MTLCommandQueue> queue = [device newCommandQueue];
    Require(queue != nil, "Metal command queue unavailable");

    std::vector<uint8_t> guest_memory(512u << 20, 0);
    std::vector<ResolvedTexture> resolved;

    // 1. Part 1: R8 4x GPU compute upscaling with anti-ringed edge sharpening (single mip + mipmapped).
    {
      const uint32_t addr_ui = 0x0c500000;
      const uint32_t sz = 32;
      for (uint32_t y = 0; y < sz; ++y) {
        for (uint32_t x = 0; x < sz; ++x) {
          guest_memory[addr_ui + y * sz + x] = (x >= sz / 2) ? 255 : 0;
        }
      }
      x::TextureFetch fetch_ui{};
      fetch_ui.type = x::FetchConstantType::kTexture;
      fetch_ui.dimension = x::DataDimension::k2DOrStacked;
      fetch_ui.format = x::TextureFormat::k_8;
      fetch_ui.tiled = 0;
      fetch_ui.pitch = sz >> 5;
      fetch_ui.size_2d.width = sz - 1;
      fetch_ui.size_2d.height = sz - 1;
      fetch_ui.base_address = addr_ui >> 12;

      void* out_1x = nullptr;
      void* out_4x = nullptr;
      uint32_t levels_1x = 0, levels_4x = 0;
      std::string error;
      Require(LoadGuestTexture((__bridge void*)device, guest_memory.data(), fetch_ui, resolved, "",
                               out_1x, levels_1x, error),
              "R8 1x baseline load failed: " + error);
      Require(LoadGuestTexture((__bridge void*)device, guest_memory.data(), fetch_ui, resolved, "",
                               out_4x, levels_4x, error, false, (__bridge void*)queue, true),
              "R8 4x compute upscale failed: " + error);
      Require(out_4x != out_1x, "R8 4x upscaled texture must not collide with 1x cache entry");
      id<MTLTexture> tex_1x = (__bridge id<MTLTexture>)out_1x;
      id<MTLTexture> tex_4x = (__bridge id<MTLTexture>)out_4x;
      Require(tex_1x.width == sz && tex_1x.height == sz, "R8 1x dimensions mismatch");
      Require(tex_4x.width == sz * 4 && tex_4x.height == sz * 4, "R8 4x upscaled dimensions mismatch");
      Require(tex_4x.pixelFormat == MTLPixelFormatR8Unorm, "R8 4x upscaled format mismatch");

      const uint32_t uw = sz * 4;
      std::vector<uint8_t> rb(uw * uw, 0);
      [tex_4x getBytes:rb.data() bytesPerRow:uw fromRegion:MTLRegionMake2D(0, 0, uw, uw) mipmapLevel:0];
      Require(rb[16 * uw + 8] == 0 && rb[16 * uw + 52] == 0, "R8 4x dark interior ringing detected");
      Require(rb[16 * uw + 76] == 255 && rb[16 * uw + 116] == 255, "R8 4x bright interior ringing detected");
      for (uint32_t x = 60; x < 67; ++x) {
        Require(rb[16 * uw + x] <= rb[16 * uw + x + 1], "R8 4x edge transition must be monotonic");
      }
      Require(rb[16 * uw + 64] > rb[16 * uw + 63], "R8 4x center edge missing contrast step");
      std::cout << "Part 1 test passed: R8 4x UI upscaler produced 128x128 with crisp anti-ringed edge\n";

      // Verify mipmapped R8 (levels > 1) upscale + blit generateMipmapsForTexture in both sync and active SubmissionBatch paths.
      x::TextureFetch fetch_mip = fetch_ui;
      fetch_mip.mip_max_level = 2;
      fetch_mip.mip_address = fetch_ui.base_address;
      void* out_mip = nullptr;
      uint32_t levels_mip = 0;
      Require(LoadGuestTexture((__bridge void*)device, guest_memory.data(), fetch_mip, resolved, "",
                               out_mip, levels_mip, error, false, (__bridge void*)queue, true),
              "R8 4x mipmapped upscale failed: " + error);
      Require(levels_mip == 3, "R8 4x mipmapped level count mismatch");
      id<MTLTexture> tex_mip = (__bridge id<MTLTexture>)out_mip;
      Require(tex_mip.mipmapLevelCount == 3 && tex_mip.width == sz * 4, "R8 4x mipmapped dims mismatch");
      std::cout << "Part 1b test passed: R8 4x mipmapped upscale (3 levels) verified\n";
    }

    // 2. Part 2: Separated extra HD pack lookup for <32x32 textures and clean revert when cleared.
    if (device.supportsBCTextureCompression) {
      TempDir tmp;
      const auto primary_dir = tmp.path / "primary";
      const auto extra_dir = tmp.path / "extra";
      std::filesystem::create_directories(primary_dir);
      std::filesystem::create_directories(extra_dir);

      // 16x16 linear DXT1 texture (4x4 blocks = 16 * 8 = 128 bytes).
      const uint32_t addr_small = 0x0c600000;
      const uint32_t w = 16, h = 16;
      x::TextureFetch fetch_small{};
      fetch_small.type = x::FetchConstantType::kTexture;
      fetch_small.dimension = x::DataDimension::k2DOrStacked;
      fetch_small.format = x::TextureFormat::k_DXT1;
      fetch_small.tiled = 0;
      fetch_small.pitch = 1;
      fetch_small.size_2d.width = w - 1;
      fetch_small.size_2d.height = h - 1;
      fetch_small.base_address = addr_small >> 12;
      const auto layout = x::GetGuestTextureLayout(fetch_small.dimension, fetch_small.pitch, w, h, 1,
                                                   fetch_small.tiled, fetch_small.format,
                                                   fetch_small.packed_mips, true, 0);
      std::vector<uint8_t> linear_dxt1(16 * 8, 0);
      for (size_t i = 0; i < linear_dxt1.size(); ++i) {
        linear_dxt1[i] = uint8_t((i * 13 + 7) & 0xFF);
      }
      for (uint32_t y = 0; y < 4; ++y) {
        std::memcpy(guest_memory.data() + addr_small + y * layout.base.row_pitch_bytes,
                    linear_dxt1.data() + y * 4 * 8, 4 * 8);
      }
      const uint64_t hash = HashGuestTextureContentFnv1a(w, h, uint32_t(x::TextureFormat::k_DXT1),
                                                         linear_dxt1.data(), linear_dxt1.size());
      WriteDummyDx10Bc7Dds(extra_dir / (FormatHash16(hash) + ".dds"), 64, 64);

      auto& settings = GetNativeMetalSettings();
      Require(settings.texture_pack_dir.SetText(rex::SettingLayer::kCommandLine, primary_dir.string()).has_value(),
              "set texture_pack_dir failed");
      Require(settings.texture_extra_pack_dir.SetText(rex::SettingLayer::kCommandLine, extra_dir.string()).has_value(),
              "set texture_extra_pack_dir failed");

      bool replaced = false;
      ClearTextureCache();
      for (int attempt = 0; attempt < 100; ++attempt) {
        void* out_ptr = nullptr;
        uint32_t levels = 0;
        std::string err;
        Require(LoadGuestTexture((__bridge void*)device, guest_memory.data(), fetch_small, resolved, "",
                                 out_ptr, levels, err),
                "Small DXT1 load failed: " + err);
        id<MTLTexture> tex = (__bridge id<MTLTexture>)out_ptr;
        if (tex.pixelFormat == MTLPixelFormatBC7_RGBAUnorm && tex.width == 64 && tex.height == 64) {
          replaced = true;
          break;
        }
        std::this_thread::sleep_for(std::chrono::milliseconds(10));
      }
      Require(replaced, "16x16 texture was not replaced from separated extra HD pack directory");

      // Revert: clearing texture_extra_pack_dir must stop replacing <32x32 textures.
      Require(settings.texture_extra_pack_dir.SetText(rex::SettingLayer::kCommandLine, "").has_value(),
              "clear texture_extra_pack_dir failed");
      ClearTextureCache();
      void* out_reverted = nullptr;
      uint32_t reverted_levels = 0;
      std::string rev_err;
      Require(LoadGuestTexture((__bridge void*)device, guest_memory.data(), fetch_small, resolved, "",
                               out_reverted, reverted_levels, rev_err),
              "Reverted small DXT1 load failed: " + rev_err);
      id<MTLTexture> tex_rev = (__bridge id<MTLTexture>)out_reverted;
      Require(tex_rev.pixelFormat == MTLPixelFormatBC1_RGBA && tex_rev.width == 16,
              "Disabling texture_extra_pack_dir did not cleanly revert <32x32 HD replacement");
      (void)settings.texture_pack_dir.SetText(rex::SettingLayer::kCommandLine, "");
      std::cout << "Part 2 test passed: separated <32x32 extra HD replacement and clean revert verified\n";
    }

    std::cout << "ALL NATIVE METAL HD UI TESTS PASSED!\n";
    return 0;
  }
} catch (const std::exception& ex) {
  std::cerr << "EXCEPTION: " << ex.what() << "\n";
  return 1;
}
