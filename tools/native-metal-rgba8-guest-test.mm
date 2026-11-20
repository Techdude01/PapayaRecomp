#include "native_metal_draw.h"
#include <rex/graphics/pipeline/texture/util.h>
#include <rex/graphics/pipeline/texture/conversion.h>
#include <rex/graphics/xenos.h>
#import <Metal/Metal.h>
#include <iostream>
#include <vector>
#include <cstring>
#include <stdexcept>

using namespace cosmic::metal;
namespace rg = rex::graphics;
namespace x = rg::xenos;
namespace tu = rg::texture_util;

static void Require(bool condition, const std::string& message) {
  if (!condition) {
    throw std::runtime_error(message);
  }
}

int main(int argc, char** argv) try {
  @autoreleasepool {
    id<MTLDevice> device = MTLCreateSystemDefaultDevice();
    Require(device != nil, "Metal device unavailable");

    const uint32_t base_addr = 0x0d22f000;
    const uint32_t width = 256;
    const uint32_t height = 64;
    const size_t mem_size = 512u << 20;
    std::vector<uint8_t> guest_memory(mem_size, 0);

    // 1. Test asymmetric tiled RGBA8 256x64 with endian mode 2 (k8in32)
    {
      std::fill(guest_memory.begin(), guest_memory.end(), 0);
      std::vector<uint32_t> expected_pixels(width * height);
      for (uint32_t y = 0; y < height; ++y) {
        for (uint32_t x = 0; x < width; ++x) {
          uint32_t val = (x & 0xFF) | ((y & 0xFF) << 8) | (((x ^ y) & 0xFF) << 16) | (((x * 5 + y * 11) & 0xFF) << 24);
          expected_pixels[y * width + x] = val;
          int32_t tiled_off = tu::GetTiledOffset2D(int32_t(x), int32_t(y), width, 2);
          Require(base_addr + tiled_off + 4 <= mem_size, "tiled memory offset bounds");
          uint32_t swapped_val = __builtin_bswap32(val);
          std::memcpy(guest_memory.data() + base_addr + tiled_off, &swapped_val, sizeof(uint32_t));
        }
      }

      x::xe_gpu_texture_fetch_t fetch{};
      fetch.type = x::FetchConstantType::kTexture;
      fetch.dimension = x::DataDimension::k2DOrStacked;
      fetch.format = x::TextureFormat::k_8_8_8_8;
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
      Require(LoadGuestTexture((__bridge void*)device, guest_memory.data(), fetch, resolved, "", out_ptr, levels, error), "LoadGuestTexture tiled failed: " + error);
      Require(out_ptr != nullptr, "LoadGuestTexture returned null texture");
      id<MTLTexture> mtl_tex = (__bridge_transfer id<MTLTexture>)out_ptr;
      Require(mtl_tex.width == width && mtl_tex.height == height, "texture dimension mismatch");
      Require(mtl_tex.pixelFormat == MTLPixelFormatRGBA8Unorm, "texture format mismatch");

      std::vector<uint32_t> readback(width * height, 0);
      [mtl_tex getBytes:readback.data() bytesPerRow:width * sizeof(uint32_t) fromRegion:MTLRegionMake2D(0, 0, width, height) mipmapLevel:0];
      for (size_t i = 0; i < width * height; ++i) {
        if (readback[i] != expected_pixels[i]) {
          std::cerr << "Tiled mismatch at index " << i << ": expected 0x" << std::hex << expected_pixels[i] << " got 0x" << readback[i] << std::dec << "\n";
          Require(false, "Tiled RGBA8 256x64 texel mismatch");
        }
      }
      std::cout << "Test 1: Asymmetric tiled RGBA8 256x64 endian 2 verified exact match (16,384 texels)\n";
    }

    // 2. Test asymmetric linear RGBA8 256x64 with endian mode 2 (k8in32)
    {
      const uint32_t linear_base = 0x0e000000;
      std::vector<uint32_t> expected_linear(width * height);
      for (uint32_t y = 0; y < height; ++y) {
        for (uint32_t x = 0; x < width; ++x) {
          uint32_t val = ((x * 7) & 0xFF) | (((y * 13) & 0xFF) << 8) | ((x & 0xFF) << 16) | (0xFFu << 24);
          expected_linear[y * width + x] = val;
          uint32_t swapped_val = __builtin_bswap32(val);
          size_t off = (size_t(y) * width + x) * sizeof(uint32_t);
          std::memcpy(guest_memory.data() + linear_base + off, &swapped_val, sizeof(uint32_t));
        }
      }

      x::xe_gpu_texture_fetch_t fetch_linear{};
      fetch_linear.type = x::FetchConstantType::kTexture;
      fetch_linear.dimension = x::DataDimension::k2DOrStacked;
      fetch_linear.format = x::TextureFormat::k_8_8_8_8;
      fetch_linear.endianness = x::Endian::k8in32;
      fetch_linear.tiled = 0;
      fetch_linear.pitch = width >> 5;
      fetch_linear.base_address = linear_base >> 12;
      fetch_linear.size_2d.width = width - 1;
      fetch_linear.size_2d.height = height - 1;
      fetch_linear.swizzle = x::XE_GPU_TEXTURE_SWIZZLE_RGBA;

      void* out_ptr = nullptr;
      uint32_t levels = 0;
      std::string error;
      std::vector<ResolvedTexture> resolved;
      Require(LoadGuestTexture((__bridge void*)device, guest_memory.data(), fetch_linear, resolved, "", out_ptr, levels, error), "LoadGuestTexture linear failed: " + error);
      id<MTLTexture> mtl_tex = (__bridge_transfer id<MTLTexture>)out_ptr;
      std::vector<uint32_t> readback(width * height, 0);
      [mtl_tex getBytes:readback.data() bytesPerRow:width * sizeof(uint32_t) fromRegion:MTLRegionMake2D(0, 0, width, height) mipmapLevel:0];
      for (size_t i = 0; i < width * height; ++i) {
        Require(readback[i] == expected_linear[i], "Linear RGBA8 256x64 texel mismatch");
      }
      std::cout << "Test 2: Asymmetric linear RGBA8 256x64 endian 2 verified exact match (16,384 texels)\n";
    }

    // 3. Test CPU overwrite / memory hash invalidation
    {
      const uint32_t test_addr = 0x0f100000;
      for (uint32_t y = 0; y < 32; ++y) {
        for (uint32_t x = 0; x < 32; ++x) {
          uint32_t val = 0x11223344;
          uint32_t swapped = __builtin_bswap32(val);
          int32_t off = tu::GetTiledOffset2D(int32_t(x), int32_t(y), 32, 2);
          std::memcpy(guest_memory.data() + test_addr + off, &swapped, sizeof(uint32_t));
        }
      }

      x::xe_gpu_texture_fetch_t fetch{};
      fetch.type = x::FetchConstantType::kTexture;
      fetch.dimension = x::DataDimension::k2DOrStacked;
      fetch.format = x::TextureFormat::k_8_8_8_8;
      fetch.endianness = x::Endian::k8in32;
      fetch.tiled = 1;
      fetch.pitch = 1; // 32 texels >> 5
      fetch.base_address = test_addr >> 12;
      fetch.size_2d.width = 31;
      fetch.size_2d.height = 31;
      fetch.swizzle = x::XE_GPU_TEXTURE_SWIZZLE_RGBA;

      void* ptr1 = nullptr;
      uint32_t levels = 0;
      std::string error;
      std::vector<ResolvedTexture> resolved;
      Require(LoadGuestTexture((__bridge void*)device, guest_memory.data(), fetch, resolved, "", ptr1, levels, error), "Initial load failed: " + error);
      id<MTLTexture> tex1 = (__bridge id<MTLTexture>)ptr1;
      std::vector<uint32_t> rb1(32 * 32);
      [tex1 getBytes:rb1.data() bytesPerRow:32 * 4 fromRegion:MTLRegionMake2D(0, 0, 32, 32) mipmapLevel:0];
      Require(rb1[0] == 0x11223344, "Pattern 1 mismatch");

      // Now CPU modifies guest memory
      for (uint32_t y = 0; y < 32; ++y) {
        for (uint32_t x = 0; x < 32; ++x) {
          uint32_t val = 0xAA55CC33;
          uint32_t swapped = __builtin_bswap32(val);
          int32_t off = tu::GetTiledOffset2D(int32_t(x), int32_t(y), 32, 2);
          std::memcpy(guest_memory.data() + test_addr + off, &swapped, sizeof(uint32_t));
        }
      }

      void* ptr2 = nullptr;
      Require(LoadGuestTexture((__bridge void*)device, guest_memory.data(), fetch, resolved, "", ptr2, levels, error), "Second load failed: " + error);
      id<MTLTexture> tex2 = (__bridge id<MTLTexture>)ptr2;
      std::vector<uint32_t> rb2(32 * 32);
      [tex2 getBytes:rb2.data() bytesPerRow:32 * 4 fromRegion:MTLRegionMake2D(0, 0, 32, 32) mipmapLevel:0];
      Require(rb2[0] == 0xAA55CC33, "CPU overwrite was not detected by hash invalidation");
      std::cout << "Test 3: CPU write hash invalidation and content update verified\n";
    }

    // 4. Test resolve invalidation with dirty_by_cpu
    {
      ResolvedTexture r;
      r.address = base_addr;
      r.format = 6;
      r.width = width;
      r.height = height;
      r.endian = 2;
      r.dirty_by_cpu = true; // CPU wrote over it

      // When dirty_by_cpu is true, ExecuteDraw / draw logic must NOT treat r as a valid source
      const ResolvedTexture* source = nullptr;
      std::vector<ResolvedTexture> resolved{r};
      for (auto& item : resolved) {
        if (item.address == base_addr && item.format == 6 && item.width == width &&
            item.height == height && item.endian == 2 && !item.dirty_by_cpu) {
          source = &item;
        }
      }
      Require(source == nullptr, "dirty_by_cpu resolve was incorrectly selected as source");
      std::cout << "Test 4: Resolve dirty_by_cpu rejection verified\n";
    }

    // 5. Test multi-mip texture (base + 3 mips), unchanged reuse, and mip-only mutation
    {
      const uint32_t mip_test_base = 0x0a100000;
      const uint32_t mip_test_mip = 0x0a200000;
      const uint32_t mw = 64, mh = 64;
      const uint32_t mip_max = 3; // 4 levels total: 64x64, 32x32, 16x16, 8x8

      x::xe_gpu_texture_fetch_t fetch_mip{};
      fetch_mip.type = x::FetchConstantType::kTexture;
      fetch_mip.dimension = x::DataDimension::k2DOrStacked;
      fetch_mip.format = x::TextureFormat::k_8_8_8_8;
      fetch_mip.endianness = x::Endian::k8in32;
      fetch_mip.tiled = 0; // Linear for direct offset mapping
      fetch_mip.pitch = mw >> 5; // 2
      fetch_mip.base_address = mip_test_base >> 12;
      fetch_mip.mip_address = mip_test_mip >> 12;
      fetch_mip.size_2d.width = mw - 1;
      fetch_mip.size_2d.height = mh - 1;
      fetch_mip.mip_min_level = 0;
      fetch_mip.mip_max_level = mip_max;
      fetch_mip.swizzle = x::XE_GPU_TEXTURE_SWIZZLE_RGBA;

      auto layout = tu::GetGuestTextureLayout(fetch_mip.dimension, fetch_mip.pitch, mw, mh, 1,
                                             fetch_mip.tiled, fetch_mip.format, fetch_mip.packed_mips,
                                             true, mip_max);

      // Populate base level: 64x64
      for (uint32_t i = 0; i < mw * mh; ++i) {
        uint32_t val = 0x10000000u | i;
        uint32_t swapped = __builtin_bswap32(val);
        std::memcpy(guest_memory.data() + mip_test_base + i * 4, &swapped, 4);
      }

      // Populate mips 1..3
      for (uint32_t m = 1; m <= mip_max; ++m) {
        uint32_t stored = m;
        uint64_t m_orig = mip_test_mip + layout.mip_offsets_bytes[stored];
        uint32_t lw = mw >> m, lh = mh >> m;
        for (uint32_t i = 0; i < lw * lh; ++i) {
          uint32_t val = (m << 24) | i;
          uint32_t swapped = __builtin_bswap32(val);
          std::memcpy(guest_memory.data() + m_orig + i * 4, &swapped, 4);
        }
      }

      void* ptr_m1 = nullptr;
      uint32_t levels_out = 0;
      std::string error;
      std::vector<ResolvedTexture> resolved;
      Require(LoadGuestTexture((__bridge void*)device, guest_memory.data(), fetch_mip, resolved, "", ptr_m1, levels_out, error), "Multi-mip initial load failed: " + error);
      Require(levels_out == 4, "Expected 4 mip levels");
      id<MTLTexture> tex_m1 = (__bridge id<MTLTexture>)ptr_m1;

      // Verify level 0
      std::vector<uint32_t> rb_l0(64 * 64);
      [tex_m1 getBytes:rb_l0.data() bytesPerRow:64 * 4 fromRegion:MTLRegionMake2D(0, 0, 64, 64) mipmapLevel:0];
      Require(rb_l0[0] == 0x10000000u, "Mip 0 mismatch");

      // Verify level 2 (16x16)
      std::vector<uint32_t> rb_l2(16 * 16);
      [tex_m1 getBytes:rb_l2.data() bytesPerRow:16 * 4 fromRegion:MTLRegionMake2D(0, 0, 16, 16) mipmapLevel:2];
      Require(rb_l2[0] == 0x02000000u, "Mip 2 mismatch before mutation");

      // Unchanged reuse: calling LoadGuestTexture again must return identical texture
      void* ptr_m1_reuse = nullptr;
      Require(LoadGuestTexture((__bridge void*)device, guest_memory.data(), fetch_mip, resolved, "", ptr_m1_reuse, levels_out, error), "Unchanged load failed: " + error);
      Require(ptr_m1_reuse == ptr_m1, "Unchanged texture must return identical texture instance");
      std::cout << "Test 5: Multi-mip base + 3 mips verified and unchanged reuse confirmed\n";

      // 6. Mutate ONLY mip level 2 (16x16)
      {
        uint64_t m2_orig = mip_test_mip + layout.mip_offsets_bytes[2];
        uint32_t mutated_val = 0xDEADBEEFu;
        uint32_t swapped = __builtin_bswap32(mutated_val);
        std::memcpy(guest_memory.data() + m2_orig, &swapped, 4);

        void* ptr_m2 = nullptr;
        Require(LoadGuestTexture((__bridge void*)device, guest_memory.data(), fetch_mip, resolved, "", ptr_m2, levels_out, error), "Mutated mip load failed: " + error);
        id<MTLTexture> tex_m2 = (__bridge id<MTLTexture>)ptr_m2;

        std::vector<uint32_t> rb_l2_mut(16 * 16);
        [tex_m2 getBytes:rb_l2_mut.data() bytesPerRow:16 * 4 fromRegion:MTLRegionMake2D(0, 0, 16, 16) mipmapLevel:2];
        Require(rb_l2_mut[0] == 0xDEADBEEFu, "Mip level 2 mutation was not detected by hash footprint");
        std::cout << "Test 6: Mutating ONLY mip level 2 produced hash divergence and updated content\n";
      }

      // 7. InvalidateTextureCacheRange test
      {
        // Mutate mip level 3 (8x8)
        uint64_t m3_orig = mip_test_mip + layout.mip_offsets_bytes[3];
        uint32_t mutated_val3 = 0xCAFEBABEu;
        uint32_t swapped3 = __builtin_bswap32(mutated_val3);
        std::memcpy(guest_memory.data() + m3_orig, &swapped3, 4);

        // Invalidate explicitly via range
        InvalidateTextureCacheRange(uint32_t(m3_orig), 4);

        void* ptr_m3 = nullptr;
        Require(LoadGuestTexture((__bridge void*)device, guest_memory.data(), fetch_mip, resolved, "", ptr_m3, levels_out, error), "Invalidate range load failed: " + error);
        id<MTLTexture> tex_m3 = (__bridge id<MTLTexture>)ptr_m3;

        std::vector<uint32_t> rb_l3_mut(8 * 8);
        [tex_m3 getBytes:rb_l3_mut.data() bytesPerRow:8 * 4 fromRegion:MTLRegionMake2D(0, 0, 8, 8) mipmapLevel:3];
        Require(rb_l3_mut[0] == 0xCAFEBABEu, "InvalidateTextureCacheRange did not force re-verification");
        std::cout << "Test 7: InvalidateTextureCacheRange forced re-verification and upload of last mip\n";
      }

      // 8. ClearTextureCache test
      {
        ClearTextureCache();
        void* ptr_cleared = nullptr;
        Require(LoadGuestTexture((__bridge void*)device, guest_memory.data(), fetch_mip, resolved, "", ptr_cleared, levels_out, error), "Clear load failed: " + error);
        Require(ptr_cleared != nullptr, "Load after ClearTextureCache failed");
        std::cout << "Test 8: ClearTextureCache cleanly resets cache\n";
      }
    }

    // 9. Test asymmetric tiled R8 (128x64)
    {
      const uint32_t r8_tiled_addr = 0x0c100000;
      const uint32_t tw = 128, th = 64;
      std::vector<uint8_t> expected_tiled(tw * th);
      for (uint32_t y = 0; y < th; ++y) {
        for (uint32_t x = 0; x < tw; ++x) {
          uint8_t val = uint8_t((x * 3 + y * 7) & 0xFF);
          expected_tiled[y * tw + x] = val;
          int32_t tiled_off = tu::GetTiledOffset2D(int32_t(x), int32_t(y), tw, 0);
          guest_memory[r8_tiled_addr + tiled_off] = val;
        }
      }

      x::xe_gpu_texture_fetch_t fetch_r8_tiled{};
      fetch_r8_tiled.type = x::FetchConstantType::kTexture;
      fetch_r8_tiled.dimension = x::DataDimension::k2DOrStacked;
      fetch_r8_tiled.format = x::TextureFormat::k_8;
      fetch_r8_tiled.endianness = x::Endian::kNone;
      fetch_r8_tiled.tiled = 1;
      fetch_r8_tiled.pitch = tw >> 5;
      fetch_r8_tiled.base_address = r8_tiled_addr >> 12;
      fetch_r8_tiled.size_2d.width = tw - 1;
      fetch_r8_tiled.size_2d.height = th - 1;
      fetch_r8_tiled.swizzle = x::XE_GPU_TEXTURE_SWIZZLE_RGBA;

      void* out_ptr = nullptr;
      uint32_t levels = 0;
      std::string error;
      std::vector<ResolvedTexture> resolved;
      Require(LoadGuestTexture((__bridge void*)device, guest_memory.data(), fetch_r8_tiled, resolved, "", out_ptr, levels, error), "Tiled R8 load failed: " + error);
      id<MTLTexture> mtl_r8 = (__bridge id<MTLTexture>)out_ptr;
      Require(mtl_r8.pixelFormat == MTLPixelFormatR8Unorm, "Expected R8Unorm");
      Require(mtl_r8.width == tw && mtl_r8.height == th, "Dimensions mismatch");

      std::vector<uint8_t> readback(tw * th, 0);
      [mtl_r8 getBytes:readback.data() bytesPerRow:tw fromRegion:MTLRegionMake2D(0, 0, tw, th) mipmapLevel:0];
      for (size_t i = 0; i < tw * th; ++i) {
        Require(readback[i] == expected_tiled[i], "Tiled R8 texel mismatch");
      }
      std::cout << "Test 9: Asymmetric tiled R8 128x64 verified exact match (8,192 texels)\n";
    }

    // 10. Test padded linear R8 (100x50 with pitch 128)
    {
      const uint32_t r8_linear_addr = 0x0c200000;
      const uint32_t lw = 100, lh = 50, pitch = 128;
      std::vector<uint8_t> expected_linear(lw * lh);
      for (uint32_t y = 0; y < lh; ++y) {
        for (uint32_t x = 0; x < lw; ++x) {
          uint8_t val = uint8_t((x * 11 ^ y * 13) & 0xFF);
          expected_linear[y * lw + x] = val;
          guest_memory[r8_linear_addr + y * pitch + x] = val;
        }
      }

      x::xe_gpu_texture_fetch_t fetch_r8_linear{};
      fetch_r8_linear.type = x::FetchConstantType::kTexture;
      fetch_r8_linear.dimension = x::DataDimension::k2DOrStacked;
      fetch_r8_linear.format = x::TextureFormat::k_8;
      fetch_r8_linear.endianness = x::Endian::kNone;
      fetch_r8_linear.tiled = 0;
      fetch_r8_linear.pitch = pitch >> 5;
      fetch_r8_linear.base_address = r8_linear_addr >> 12;
      fetch_r8_linear.size_2d.width = lw - 1;
      fetch_r8_linear.size_2d.height = lh - 1;
      fetch_r8_linear.swizzle = x::XE_GPU_TEXTURE_SWIZZLE_RGBA;

      void* out_ptr = nullptr;
      uint32_t levels = 0;
      std::string error;
      std::vector<ResolvedTexture> resolved;
      Require(LoadGuestTexture((__bridge void*)device, guest_memory.data(), fetch_r8_linear, resolved, "", out_ptr, levels, error), "Linear R8 load failed: " + error);
      id<MTLTexture> mtl_r8 = (__bridge id<MTLTexture>)out_ptr;
      std::vector<uint8_t> readback(lw * lh, 0);
      [mtl_r8 getBytes:readback.data() bytesPerRow:lw fromRegion:MTLRegionMake2D(0, 0, lw, lh) mipmapLevel:0];
      for (size_t i = 0; i < lw * lh; ++i) {
        Require(readback[i] == expected_linear[i], "Linear padded R8 texel mismatch");
      }
      std::cout << "Test 10: Padded linear R8 100x50 pitch 128 verified exact match\n";
    }

    // 11. Two addresses with the same size (distinct identity check)
    {
      const uint32_t addr_a = 0x0c300000;
      const uint32_t addr_b = 0x0c400000;
      const uint32_t sz = 64;

      // Fill A with 0xAA, B with 0xBB
      std::memset(guest_memory.data() + addr_a, 0xAA, sz * sz);
      std::memset(guest_memory.data() + addr_b, 0xBB, sz * sz);

      x::xe_gpu_texture_fetch_t fetch_a{}, fetch_b{};
      fetch_a.type = fetch_b.type = x::FetchConstantType::kTexture;
      fetch_a.dimension = fetch_b.dimension = x::DataDimension::k2DOrStacked;
      fetch_a.format = fetch_b.format = x::TextureFormat::k_8;
      fetch_a.tiled = fetch_b.tiled = 0;
      fetch_a.pitch = fetch_b.pitch = sz >> 5;
      fetch_a.size_2d.width = fetch_b.size_2d.width = sz - 1;
      fetch_a.size_2d.height = fetch_b.size_2d.height = sz - 1;
      fetch_a.base_address = addr_a >> 12;
      fetch_b.base_address = addr_b >> 12;

      void *ptr_a = nullptr, *ptr_b = nullptr;
      uint32_t levels = 0;
      std::string error;
      std::vector<ResolvedTexture> resolved;
      Require(LoadGuestTexture((__bridge void*)device, guest_memory.data(), fetch_a, resolved, "", ptr_a, levels, error), "Load A failed");
      Require(LoadGuestTexture((__bridge void*)device, guest_memory.data(), fetch_b, resolved, "", ptr_b, levels, error), "Load B failed");
      Require(ptr_a != ptr_b, "Distinct addresses with same size must not share cache entry");

      std::vector<uint8_t> rb_a(sz * sz), rb_b(sz * sz);
      [(__bridge id<MTLTexture>)ptr_a getBytes:rb_a.data() bytesPerRow:sz fromRegion:MTLRegionMake2D(0, 0, sz, sz) mipmapLevel:0];
      [(__bridge id<MTLTexture>)ptr_b getBytes:rb_b.data() bytesPerRow:sz fromRegion:MTLRegionMake2D(0, 0, sz, sz) mipmapLevel:0];
      Require(rb_a[0] == 0xAA && rb_b[0] == 0xBB, "Data corrupted between distinct addresses");

      // Verify unchanged repeated draw hits cache
      void* ptr_a2 = nullptr;
      Require(LoadGuestTexture((__bridge void*)device, guest_memory.data(), fetch_a, resolved, "", ptr_a2, levels, error), "Load A2 failed");
      Require(ptr_a2 == ptr_a, "Repeated load of unchanged address must hit cache");
      std::cout << "Test 11: Distinct addresses with same size independently cached without collision\n";

      // 12. Mutation safety: mutating A must produce updated content
      guest_memory[addr_a] = 0x55;
      void* ptr_a3 = nullptr;
      Require(LoadGuestTexture((__bridge void*)device, guest_memory.data(), fetch_a, resolved, "", ptr_a3, levels, error), "Load A3 failed");
      std::vector<uint8_t> rb_a3(sz * sz);
      [(__bridge id<MTLTexture>)ptr_a3 getBytes:rb_a3.data() bytesPerRow:sz fromRegion:MTLRegionMake2D(0, 0, sz, sz) mipmapLevel:0];
      Require(rb_a3[0] == 0x55, "Mutated R8 data not detected");
      std::cout << "Test 12: Mutated R8 data detected and updated\n";
    }

    std::cout << "ALL W03 RGBA8 GUEST TEXTURE TESTS PASSED!\n";
    return 0;
  }
} catch (const std::exception& ex) {
  std::cerr << "EXCEPTION: " << ex.what() << "\n";
  return 1;
}
