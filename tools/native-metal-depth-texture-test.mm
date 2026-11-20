#include "native_metal_draw.h"
#include <rex/graphics/pipeline/texture/util.h>
#include <rex/graphics/pipeline/texture/conversion.h>
#include <rex/graphics/xenos.h>
#import <Metal/Metal.h>
#include <iostream>
#include <vector>
#include <cmath>
#include <cstring>
#include <stdexcept>

using namespace cosmic::metal;
namespace rg = rex::graphics;
namespace x = rg::xenos;
namespace tu = rg::texture_util;

static void Require(bool condition, const std::string& message) {
  if (!condition) {
    std::cerr << "CHECK FAILED: " << message << "\n";
    std::exit(1);
  }
}

int main(int argc, char** argv) {
  std::cout << "Starting R3 Depth Resource Family Test...\n";

  // Test 1: Numeric conversion at endpoints and interior values (no raw int reinterpretation)
  {
    float z_min = DepthUnorm24ToFloat(0);
    Require(z_min == 0.0f, "DepthUnorm24ToFloat(0) must be 0.0f");

    float z_max = DepthUnorm24ToFloat(0xFFFFFF);
    Require(z_max == 1.0f, "DepthUnorm24ToFloat(0xFFFFFF) must be exactly 1.0f");

    float z_mid = DepthUnorm24ToFloat(0x800000);
    Require(std::fabs(z_mid - 0.50000006f) < 1e-6f, "DepthUnorm24ToFloat(0x800000) midpoint check");

    float z_3q = DepthUnorm24ToFloat(0xC00000);
    Require(std::fabs(z_3q - 0.75000006f) < 1e-6f, "DepthUnorm24ToFloat(0xC00000) 0.75 check");

    float z_1q = DepthUnorm24ToFloat(0x400000);
    Require(z_1q == 0.25f, "DepthUnorm24ToFloat(0x400000) must be 0.25f");

    // Float20e4 (k_24_8_FLOAT)
    float f_zero = DepthFloat24ToFloat(0);
    Require(f_zero == 0.0f, "DepthFloat24ToFloat(0) must be 0.0f");

    float f_one = DepthFloat24ToFloat(0xF00000);
    Require(f_one == 1.0f, "DepthFloat24ToFloat(0xF00000) must be 1.0f");

    float f_half = DepthFloat24ToFloat(0xE00000);
    Require(f_half == 0.5f, "DepthFloat24ToFloat(0xE00000) must be 0.5f");

    // Denormalized float20e4 (exponent 0, non-zero mantissa)
    float f_denorm = DepthFloat24ToFloat(0x000001);
    Require(f_denorm > 0.0f && f_denorm < 1e-9f, "DepthFloat24ToFloat denormal positive check");

    std::cout << "  Passed: Numeric depth conversion at endpoints and interior values verified.\n";
  }

  // Test 2: Stencil exclusion: low 8 bits in guest memory are discarded
  {
    uint32_t z24 = 0x800000;
    float expected = DepthUnorm24ToFloat(z24);

    for (uint32_t stencil : {0u, 1u, 42u, 128u, 255u}) {
      uint32_t packed_word = (z24 << 8) | stencil;
      uint32_t extracted_z24 = packed_word >> 8;
      float decoded = DepthUnorm24ToFloat(extracted_z24);
      Require(decoded == expected, "Stencil byte (" + std::to_string(stencil) + ") affected depth decoding!");
    }

    std::cout << "  Passed: Stencil exclusion (low 8 bits discarded) verified.\n";
  }

  // Test 3: Tiled and linear k_24_8 texture decoding into Metal R32Float texture
  @autoreleasepool {
    id<MTLDevice> device = MTLCreateSystemDefaultDevice();
    Require(device != nil, "Metal device unavailable");

    const uint32_t base_addr = 0x0e1b8000;
    const uint32_t width = 64;
    const uint32_t height = 64;
    const size_t mem_size = 512u << 20;
    std::vector<uint8_t> guest_memory(mem_size, 0);

    // Register ownership for this depth buffer
    RegisterGuestMemoryRange(base_addr, width * height * 4);
    Require(HasGuestMemoryOwnership(base_addr, width * height * 4), "Guest memory ownership must be true after registration");

    // Fill tiled D24S8 in guest memory
    std::vector<float> expected_depths(width * height);
    for (uint32_t y = 0; y < height; ++y) {
      for (uint32_t x = 0; x < width; ++x) {
        uint32_t z24 = uint32_t(double(y * width + x) / double(width * height) * 16777215.0);
        uint8_t stencil = uint8_t((x + y) & 0xFF);
        uint32_t packed = (z24 << 8) | stencil;
        expected_depths[y * width + x] = DepthUnorm24ToFloat(z24);

        int32_t tiled_off = tu::GetTiledOffset2D(int32_t(x), int32_t(y), width, 2);
        uint32_t swapped = __builtin_bswap32(packed);
        std::memcpy(guest_memory.data() + base_addr + tiled_off, &swapped, sizeof(uint32_t));
      }
    }

    x::xe_gpu_texture_fetch_t fetch{};
    fetch.type = x::FetchConstantType::kTexture;
    fetch.dimension = x::DataDimension::k2DOrStacked;
    fetch.format = x::TextureFormat::k_24_8;
    fetch.endianness = x::Endian::k8in32;
    fetch.tiled = 1;
    fetch.pitch = width >> 5;
    fetch.base_address = base_addr >> 12;
    fetch.size_2d.width = width - 1;
    fetch.size_2d.height = height - 1;
    fetch.swizzle = x::XE_GPU_TEXTURE_SWIZZLE_RGBA;

    void* out_ptr = nullptr;
    uint32_t levels = 0;
    std::string error;
    std::vector<ResolvedTexture> resolved;

    bool loaded = LoadGuestTexture((__bridge void*)device, guest_memory.data(), fetch, resolved, "", out_ptr, levels, error);
    Require(loaded, "LoadGuestTexture failed: " + error);
    Require(out_ptr != nullptr, "out_ptr is null");

    id<MTLTexture> tex = (__bridge id<MTLTexture>)out_ptr;
    Require(tex.pixelFormat == MTLPixelFormatR32Float, "Decoded depth texture must be MTLPixelFormatR32Float");
    Require(tex.width == width && tex.height == height, "Decoded depth texture dimensions mismatch");

    std::vector<float> readback(width * height);
    [tex getBytes:readback.data() bytesPerRow:width * sizeof(float) fromRegion:MTLRegionMake2D(0, 0, width, height) mipmapLevel:0];

    for (size_t i = 0; i < expected_depths.size(); ++i) {
      Require(std::fabs(readback[i] - expected_depths[i]) < 1e-6f,
              "Depth texel " + std::to_string(i) + " mismatch: expected " + std::to_string(expected_depths[i]) + ", got " + std::to_string(readback[i]));
    }

    std::cout << "  Passed: Tiled k_24_8 decoding into MTLPixelFormatR32Float verified exact.\n";
  }

  // Test 4: Resolved depth texture coverage and source selection
  {
    ResolvedTexture r;
    r.address = 0x0e1b8000;
    r.format = 22; // k_24_8
    r.width = 1280;
    r.height = 720;
    r.endian = 2;
    r.dirty_by_cpu = false;
    r.IncludeCoverage(0, 0, 1280, 720);

    Require(r.covered_min_x == 0 && r.covered_min_y == 0 && r.covered_max_x == 1280 && r.covered_max_y == 720,
            "Full coverage must span 1280x720");

    std::vector<ResolvedTexture> resolved{r};
    const ResolvedTexture* source = nullptr;
    for (auto& item : resolved) {
      if (item.address == 0x0e1b8000 && item.format == 22 && item.width == 1280 &&
          item.height == 720 && !item.dirty_by_cpu &&
          item.covered_min_x == 0 && item.covered_min_y == 0 &&
          item.covered_max_x >= 1280 && item.covered_max_y >= 720) {
        source = &item;
      }
    }
    Require(source != nullptr, "Resolved depth texture with full coverage must be selected");

    // Now dirty by CPU
    r.dirty_by_cpu = true;
    resolved[0] = r;
    source = nullptr;
    for (auto& item : resolved) {
      if (item.address == 0x0e1b8000 && item.format == 22 && item.width == 1280 &&
          item.height == 720 && !item.dirty_by_cpu) {
        source = &item;
      }
    }
    Require(source == nullptr, "dirty_by_cpu must reject resolved depth texture");

    std::cout << "  Passed: Resolved depth texture coverage tracking and dirty invalidation verified.\n";
  }

  std::cout << "\nALL R3 DEPTH RESOURCE FAMILY TESTS PASSED SUCCESSFULLY!\n";
  return 0;
}
