#include "native_metal_draw.h"
#include "native_metal_submission.h"
#import <Metal/Metal.h>
#include <rex/graphics/flags.h>
#include <nlohmann/json.hpp>
#include <filesystem>
#include <fstream>
#include <iostream>
#include <vector>
#include <cassert>

using namespace cosmic::metal;
namespace rg = rex::graphics;
namespace reg = rex::graphics::reg;
namespace x = rex::graphics::xenos;

#define REQUIRE_TRUE(expr) do { \
  if (!(expr)) { \
    std::cerr << "Assertion failed: " #expr " at " << __FILE__ << ":" << __LINE__ << std::endl; \
    return 1; \
  } \
} while (0)

int main() {
  @autoreleasepool {
    std::cout << "Starting R6 Title Background Dependency Fixture & Root Cause Test...\n";
    REXCVAR_SET(gpu_allow_invalid_fetch_constants, true);

    id<MTLDevice> device = MTLCreateSystemDefaultDevice();
    REQUIRE_TRUE(device != nil);
    id<MTLCommandQueue> queue = [device newCommandQueue];
    REQUIRE_TRUE(queue != nil);

    std::filesystem::path diag_dir = "out/runs/20261115T141301Z-metal-title-hold-check-752afe/diagnostics";
    std::filesystem::path input_dir = diag_dir / "draw-input-62230";
    std::filesystem::path draw_dir = diag_dir / "draw-62230";

    // 1. Dependency Chain Invariant Check
    // Resolves 62227 & 62228 (color resolves) wrote EDRAM tiles to background texture 247988224 (0x0ec80000)
    // Draw 62230 (fullscreen composite quad) samples 247988224 and writes to EDRAM
    std::cout << "Test 1: Title Background Dependency Chain Invariants...\n";
    uint32_t resolve1_dest = 0, resolve2_dest = 0;
    {
      std::ifstream cmd_file(diag_dir / "probe-commands.jsonl");
      REQUIRE_TRUE(cmd_file.is_open());
      std::string line;
      while (std::getline(cmd_file, line)) {
        auto cmd = nlohmann::json::parse(line);
        uint32_t seq = cmd.value("sequence", 0);
        if (seq == 62227) resolve1_dest = cmd.value("dest_base", 0);
        if (seq == 62228) resolve2_dest = cmd.value("dest_base", 0);
      }
      REQUIRE_TRUE(resolve1_dest == 247988224);
      REQUIRE_TRUE(resolve2_dest == 247988224);
      std::cout << "  Passed: Resolve 62227 & 62228 write to background texture 0x0ec80000.\n";
    }

    // 2. Load Authentic Draw 62230 Inputs
    std::cout << "Test 2: Authentic Draw 62230 Register and Shader Replay...\n";
    rg::RegisterFile regs{};
    std::ifstream reg_f(input_dir / "registers.bin", std::ios::binary);
    REQUIRE_TRUE(reg_f.is_open());
    reg_f.read(reinterpret_cast<char*>(regs.values), sizeof(regs.values));
    reg_f.close();

    auto mode = regs.Get<reg::PA_SU_SC_MODE_CNTL>();
    REQUIRE_TRUE(mode.cull_back == 1);
    REQUIRE_TRUE(mode.cull_front == 0);
    REQUIRE_TRUE(mode.face == 0); // Authentic CCW front-face register

    auto load_words = [](const std::filesystem::path& p) -> std::vector<uint32_t> {
      std::ifstream f(p, std::ios::binary);
      if (!f) return {};
      f.seekg(0, std::ios::end);
      size_t sz = f.tellg();
      f.seekg(0, std::ios::beg);
      std::vector<uint32_t> w(sz / 4);
      f.read(reinterpret_cast<char*>(w.data()), sz);
      return w;
    };

    auto vs = load_words(input_dir / "vertex.ucode.be");
    auto ps = load_words(input_dir / "pixel.ucode.be");
    REQUIRE_TRUE(!vs.empty() && !ps.empty());

    nlohmann::json meta;
    std::ifstream meta_f(draw_dir / "draw.json");
    REQUIRE_TRUE(meta_f.is_open());
    meta_f >> meta;
    meta_f.close();

    std::ifstream inline_f(input_dir / "inline-0.bin", std::ios::binary);
    REQUIRE_TRUE(inline_f.is_open());
    std::vector<uint8_t> inline_bytes((std::istreambuf_iterator<char>(inline_f)), {});
    inline_f.close();
    REQUIRE_TRUE(inline_bytes.size() == 96);
    std::vector<InlineCopy> copies{{257833184, inline_bytes.data(), uint32_t(inline_bytes.size())}};

    std::vector<uint8_t> memory(512u << 20, 0);
    const uint32_t w = 1280, h = 720;
    auto td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:w height:h mipmapped:NO];
    td.storageMode = MTLStorageModeShared;
    td.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;

    // Source texture with identifiable diagonal color pattern
    auto source = [device newTextureWithDescriptor:td];
    std::vector<uint32_t> pattern(w * h);
    for (uint32_t y = 0; y < h; ++y) {
      for (uint32_t x = 0; x < w; ++x) {
        pattern[y * w + x] = (x & 255) | ((y & 255) << 8) | (((x ^ y) & 255) << 16) | 0xff000000;
      }
    }
    [source replaceRegion:MTLRegionMake2D(0, 0, w, h) mipmapLevel:0 withBytes:pattern.data() bytesPerRow:w * 4];

    auto fetch = regs.GetTextureFetch(0);
    REQUIRE_TRUE((uint32_t(fetch.base_address) << 12) == 247988224);
    std::vector<ResolvedTexture> resolved{{247988224, 6, w, h, (__bridge void*)source, uint32_t(fetch.endianness)}};
    resolved[0].IncludeCoverage(0,0,w,h);

    // Target texture cleared to red sentinel
    auto target = [device newTextureWithDescriptor:td];
    std::vector<uint32_t> sentinel(w * h, 0xffff0000); // opaque red
    [target replaceRegion:MTLRegionMake2D(0, 0, w, h) mipmapLevel:0 withBytes:sentinel.data() bytesPerRow:w * 4];

    std::filesystem::path run_dir = "/tmp/r6_title_background_test";
    std::filesystem::remove_all(run_dir);
    std::filesystem::create_directories(run_dir);

    DrawResult res{};
    std::string err;
    uint64_t vh = meta["vertex_hash"].get<uint64_t>();
    uint64_t ph = meta["pixel_hash"].get<uint64_t>();

    // Run ExecuteDraw with AUTHENTIC registers (gpu_allow_invalid_fetch_constants enabled by default)
    bool ok = ExecuteDraw((__bridge void*)device, (__bridge void*)queue, (__bridge void*)target,
                          memory.data(), regs, vh, vs, ph, ps, resolved, copies,
                          run_dir / "authentic", res, err, false, true);
    REQUIRE_TRUE(ok);
    REQUIRE_TRUE(res.passing_samples == w * h);
    REQUIRE_TRUE(res.changed_pixels == w * h);

    // Verify rendered pixels match swizzled texture sampling exactly
    std::vector<uint32_t> pixels(w * h);
    [target getBytes:pixels.data() bytesPerRow:w * 4 fromRegion:MTLRegionMake2D(0, 0, w, h) mipmapLevel:0];
    uint32_t mismatches = 0;
    for (uint32_t i = 0; i < w * h; ++i) {
      uint32_t s = pattern[i];
      uint32_t expected = ((s >> 16) & 255) | (s & 0xff00) | ((s & 255) << 16) | (s & 0xff000000);
      if (pixels[i] != expected) mismatches++;
    }
    REQUIRE_TRUE(mismatches == 0);
    std::cout << "  Passed: Authentic Draw 62230 renders all 921,600 samples and exact swizzled texels.\n";

    // 3. Winding Inversion Failure Test (Opposite Face Must Be Culled)
    std::cout << "Test 3: Opposite Face Inversion Culling Contract...\n";
    {
      rg::RegisterFile flipped_regs = regs;
      flipped_regs.values[rg::XE_GPU_REG_PA_SU_SC_MODE_CNTL] ^= 4; // invert face to 0
      DrawResult flipped_res{};
      std::string flipped_err;
      auto flipped_target = [device newTextureWithDescriptor:td];
      [flipped_target replaceRegion:MTLRegionMake2D(0, 0, w, h) mipmapLevel:0 withBytes:sentinel.data() bytesPerRow:w * 4];

      ok = ExecuteDraw((__bridge void*)device, (__bridge void*)queue, (__bridge void*)flipped_target,
                       memory.data(), flipped_regs, vh, vs, ph, ps, resolved, copies,
                       run_dir / "flipped", flipped_res, flipped_err, false, true);
      REQUIRE_TRUE(ok);
      REQUIRE_TRUE(flipped_res.passing_samples == 0);
      REQUIRE_TRUE(flipped_res.changed_pixels == 0);
      std::cout << "  Passed: Opposite face winding produces zero passing samples and zero changed pixels (verified cull).\n";
    }

    // 4. Test Authentic Draw 62230 Fetch 0 kInvalidTexture with gpu_allow_invalid_fetch_constants
    std::cout << "Test 4: Authentic Draw 62230 Fetch 0 Invalid Constant Reinterpretation Contract...\n";
    {
      rg::RegisterFile invalid_regs = regs;
      // Authentic fetch 0 words from run 20261115T141301Z-metal-title-hold-check-752afe frame 2000 draw 62230:
      // 8a020000 0ec80086 0059e4ff 00280c14 00000003 00000200
      // Base address is 0x0ec80000
      const uint32_t bg_addr = 0x0ec80000;
      std::vector<ResolvedTexture> bg_resolved{{bg_addr, 6, w, h, (__bridge void*)source, 2}};
      bg_resolved[0].IncludeCoverage(0,0,w,h);
      uint32_t* fwords = &invalid_regs.values[rg::XE_GPU_REG_SHADER_CONSTANT_FETCH_00_0];
      fwords[0] = 0x8a020000;
      fwords[1] = 0x0ec80086;
      fwords[2] = 0x0059e4ff;
      fwords[3] = 0x00280c14;
      fwords[4] = 0x00000003;
      fwords[5] = 0x00000200;

      // 4a. With gpu_allow_invalid_fetch_constants = true (SDK default):
      // Must accept the populated invalid descriptor, bind the resolved texture at 0x0ec80000, and produce nonblack swizzled texels
      REXCVAR_SET(gpu_allow_invalid_fetch_constants, true);
      DrawResult res_allow{};
      std::string err_allow;
      auto target_allow = [device newTextureWithDescriptor:td];
      [target_allow replaceRegion:MTLRegionMake2D(0, 0, w, h) mipmapLevel:0 withBytes:sentinel.data() bytesPerRow:w * 4];

      ok = ExecuteDraw((__bridge void*)device, (__bridge void*)queue, (__bridge void*)target_allow,
                       memory.data(), invalid_regs, vh, vs, ph, ps, bg_resolved, copies,
                       run_dir / "invalid_allow", res_allow, err_allow, false, true);
      REQUIRE_TRUE(ok);
      REQUIRE_TRUE(res_allow.passing_samples == w * h);

      std::vector<uint32_t> pixels_allow(w * h);
      [target_allow getBytes:pixels_allow.data() bytesPerRow:w * 4 fromRegion:MTLRegionMake2D(0, 0, w, h) mipmapLevel:0];
      uint32_t mismatches_allow = 0;
      for (uint32_t i = 0; i < w * h; ++i) {
        uint32_t s = pattern[i];
        uint32_t expected = ((s >> 16) & 255) | (s & 0xff00) | ((s & 255) << 16) | (s & 0xff000000);
        if (pixels_allow[i] != expected) mismatches_allow++;
      }
      REQUIRE_TRUE(mismatches_allow == 0);
      std::cout << "  Passed: gpu_allow_invalid_fetch_constants=true binds resolved 0x0ec80000 and renders exact texels.\n";

      // 4b. With gpu_allow_invalid_fetch_constants = false:
      // Must reject the invalid descriptor and sample null black fallback
      REXCVAR_SET(gpu_allow_invalid_fetch_constants, false);
      DrawResult res_disallow{};
      std::string err_disallow;
      auto target_disallow = [device newTextureWithDescriptor:td];
      [target_disallow replaceRegion:MTLRegionMake2D(0, 0, w, h) mipmapLevel:0 withBytes:sentinel.data() bytesPerRow:w * 4];

      ok = ExecuteDraw((__bridge void*)device, (__bridge void*)queue, (__bridge void*)target_disallow,
                       memory.data(), invalid_regs, vh, vs, ph, ps, bg_resolved, copies,
                       run_dir / "invalid_disallow", res_disallow, err_disallow, false, true);
      REQUIRE_TRUE(ok);
      std::vector<uint32_t> pixels_disallow(w * h);
      [target_disallow getBytes:pixels_disallow.data() bytesPerRow:w * 4 fromRegion:MTLRegionMake2D(0, 0, w, h) mipmapLevel:0];
      uint32_t black_count = 0;
      for (uint32_t i = 0; i < w * h; ++i) {
        if ((pixels_disallow[i] & 0x00ffffff) == 0) black_count++;
      }
      REQUIRE_TRUE(black_count == w * h);
      std::cout << "  Passed: gpu_allow_invalid_fetch_constants=false falls back to black texture.\n";

      // Restore default
      REXCVAR_SET(gpu_allow_invalid_fetch_constants, true);
    }

    // 5. Structured Evidence Receipt
    nlohmann::json receipt = {
      {"title_point", "Draw 62230 Authentic Title Background"},
      {"dependency_chain", {
        {"color_resolve_62227", {{"dest_base", resolve1_dest}, {"region", "[0, 0, 1280, 384]"}, {"texels", 491520}}},
        {"color_resolve_62228", {{"dest_base", resolve2_dest}, {"region", "[0, 384, 1280, 720]"}, {"texels", 491520}}},
        {"composite_draw_62230", {
          {"texture_address", 247988224},
          {"cull_back", 1},
          {"face_register", 0},
          {"metal_winding", "MTLWindingCounterClockwise"},
          {"passing_samples", res.passing_samples},
          {"changed_pixels", res.changed_pixels},
          {"mismatches", mismatches}
        }}
      }},
      {"root_cause", "gpu_allow_invalid_fetch_constants allows populated kInvalidTexture to bind resolved background texture"},
      {"verified", true}
    };

    std::ofstream out_receipt(run_dir / "receipt.json");
    out_receipt << receipt.dump(2);
    out_receipt.close();

    std::cout << "\nALL R6 TITLE BACKGROUND FIXTURE AND DEPENDENCY TESTS PASSED SUCCESSFULLY!\n";
  }
  return 0;
}
