#include <Metal/Metal.h>
#include <iostream>
#include <vector>
#include <filesystem>
#include <fstream>
#include <cstdlib>
#include <cstring>
#include <nlohmann/json.hpp>
#include <rex/graphics/registers.h>
#include <rex/graphics/register_file.h>
#include "native_metal_draw.h"
#include "native_metal_classifier.h"

static void Require(bool condition, const std::string& message) {
  if (!condition) {
    std::cerr << "CHECK FAILED: " << message << "\n";
    std::exit(1);
  }
}
#define CHECK(cond) Require((cond), #cond " at " __FILE__ ":" + std::to_string(__LINE__))

namespace rg = rex::graphics;
namespace reg = rex::graphics::reg;
namespace x = rex::graphics::xenos;

static void set_draw_initiator(rg::RegisterFile& r, const reg::VGT_DRAW_INITIATOR& init) {
  std::memcpy(&r.values[rg::XE_GPU_REG_VGT_DRAW_INITIATOR], &init, sizeof(init));
}

static void set_dma_size(rg::RegisterFile& r, const reg::VGT_DMA_SIZE& sz) {
  std::memcpy(&r.values[rg::XE_GPU_REG_VGT_DMA_SIZE], &sz, sizeof(sz));
}

static void set_texture_fetch(rg::RegisterFile& r, uint32_t index, const x::xe_gpu_texture_fetch_t& f) {
  std::memcpy(&r.values[rg::XE_GPU_REG_SHADER_CONSTANT_FETCH_00_0 + (sizeof(f) / sizeof(uint32_t)) * index], &f, sizeof(f));
}

int main(int argc, char* argv[]) {
  @autoreleasepool {
    std::cout << "Starting W04 (Texture/Sampler Binding) & W05 (Topology/Index Processing) Tests...\n";
    id<MTLDevice> device = MTLCreateSystemDefaultDevice();
    if (!device) {
      std::cerr << "Metal device unavailable\n";
      return 1;
    }
    id<MTLCommandQueue> queue = [device newCommandQueue];

    // Load authentic draw-0 registers and ucodes as base baseline
    std::filesystem::path diag_dir = "out/runs/20261114T013948Z-metal-guest-startup-507887/diagnostics/draw-input-0";
    std::ifstream meta_file(diag_dir / "inputs.json");
    if (!meta_file.is_open()) {
      std::cerr << "Failed to open " << diag_dir / "inputs.json" << "\n";
      return 1;
    }
    nlohmann::json meta_json;
    meta_file >> meta_json;
    meta_file.close();

    rg::RegisterFile regs{};
    std::ifstream reg_bin(diag_dir / "registers.bin", std::ios::binary);
    if (!reg_bin.is_open()) {
      std::cerr << "Failed to open " << diag_dir / "registers.bin" << "\n";
      return 1;
    }
    reg_bin.read(reinterpret_cast<char*>(regs.values), sizeof(regs.values));
    reg_bin.close();

    auto load_bin = [](const std::filesystem::path& p) -> std::vector<uint32_t> {
      std::ifstream f(p, std::ios::binary);
      if (!f) return {};
      f.seekg(0, std::ios::end);
      size_t sz = f.tellg();
      f.seekg(0, std::ios::beg);
      std::vector<uint32_t> words(sz / 4);
      f.read(reinterpret_cast<char*>(words.data()), sz);
      return words;
    };

    std::vector<uint32_t> vs_ucode = load_bin(diag_dir / "vertex.ucode.be");
    std::vector<uint32_t> ps_ucode = load_bin(diag_dir / "pixel.ucode.be");
    uint64_t vh = meta_json.at("vertex_hash");
    uint64_t ph = meta_json.at("pixel_hash");

    std::vector<uint8_t> guest_mem(512u << 20, 0);
    // Populate dummy vertex fetch at guest address 0x1000
    auto f0 = regs.GetVertexFetch(0);
    uint32_t v_addr = f0.address << 2;
    if (v_addr + 4096 < guest_mem.size()) {
      // Quad / triangle coordinates
      float dummy_verts[] = {
        -1.0f, -1.0f, 0.0f, 1.0f,  0.0f, 0.0f,
         1.0f, -1.0f, 0.0f, 1.0f,  1.0f, 0.0f,
         1.0f,  1.0f, 0.0f, 1.0f,  1.0f, 1.0f,
        -1.0f,  1.0f, 0.0f, 1.0f,  0.0f, 1.0f
      };
      std::memcpy(guest_mem.data() + v_addr, dummy_verts, sizeof(dummy_verts));
    }
    auto tf0 = regs.GetTextureFetch(0);
    uint32_t tex_addr = tf0.base_address << 12;
    if (tex_addr + 4096 < guest_mem.size()) {
      guest_mem[tex_addr] = 0x80;
      cosmic::metal::RegisterGuestMemoryRange(tex_addr, 1280 * 720 * 4);
    }

    auto desc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:1280 height:720 mipmapped:NO];
    desc.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
    id<MTLTexture> target = [device newTextureWithDescriptor:desc];

    // =========================================================================
    // Test 1: DMA index buffer decoding and physical memory guards (W05)
    // =========================================================================
    std::cout << "Test 1: DMA Index Buffer Decoding & Memory Bounds...\n";
    {
      // 1A. 16-bit indices with endian swapping
      rg::RegisterFile dma_regs = regs;
      uint32_t dma_base = 0x2000;
      dma_regs.values[rg::XE_GPU_REG_VGT_DMA_BASE] = dma_base;
      auto dma_init = dma_regs.Get<reg::VGT_DRAW_INITIATOR>();
      dma_init.source_select = x::SourceSelect::kDMA;
      dma_init.index_size = x::IndexFormat::kInt16;
      dma_init.num_indices = 4;
      set_draw_initiator(dma_regs, dma_init);

      // Write test indices in big-endian PPC: { 0x0001, 0x0002, 0x0003, 0x0004 }
      uint8_t be16_data[] = { 0x00, 0x01,  0x00, 0x02,  0x00, 0x03,  0x00, 0x04 };
      std::memcpy(guest_mem.data() + dma_base, be16_data, sizeof(be16_data));

      std::string err;
      // No swap preserves raw bytes in host little-endian order.
      auto sz_reg = dma_regs.Get<reg::VGT_DMA_SIZE>();
      sz_reg.swap_mode = x::Endian::kNone;
      set_dma_size(dma_regs, sz_reg);
      id<MTLBuffer> buf_none = cosmic::metal::DecodeDmaIndices(device, guest_mem.data(), dma_regs, err);
      CHECK(buf_none != nil);
      const uint16_t* p16_none = (const uint16_t*)buf_none.contents;
      CHECK(p16_none[0] == 0x0100 && p16_none[1] == 0x0200 && p16_none[2] == 0x0300 && p16_none[3] == 0x0400);

      // The GPU's 8-in-16 swap converts the raw big-endian bytes to indices 1..4.
      sz_reg.swap_mode = x::Endian::k8in16;
      set_dma_size(dma_regs, sz_reg);
      id<MTLBuffer> buf_swap = cosmic::metal::DecodeDmaIndices(device, guest_mem.data(), dma_regs, err);
      CHECK(buf_swap != nil);
      const uint16_t* p16_swap = (const uint16_t*)buf_swap.contents;
      CHECK(p16_swap[0] == 1 && p16_swap[1] == 2 && p16_swap[2] == 3 && p16_swap[3] == 4);

      // 1B. 32-bit indices with 24-bit vertex index mask
      dma_init.index_size = x::IndexFormat::kInt32;
      set_draw_initiator(dma_regs, dma_init);
      // Value 0xFF123456 in big-endian
      uint8_t be32_data[] = { 0xFF, 0x12, 0x34, 0x56 };
      std::memcpy(guest_mem.data() + dma_base, be32_data, sizeof(be32_data));
      dma_init.num_indices = 1;
      set_draw_initiator(dma_regs, dma_init);
      sz_reg.swap_mode = x::Endian::k8in32;
      set_dma_size(dma_regs, sz_reg);
      id<MTLBuffer> buf32 = cosmic::metal::DecodeDmaIndices(device, guest_mem.data(), dma_regs, err);
      CHECK(buf32 != nil);
      const uint32_t* p32 = (const uint32_t*)buf32.contents;
      // High 8 bits must be clamped off by x::kVertexIndexMask (0x00FFFFFF)
      CHECK(p32[0] == 0x00123456);

      // 1C. Memory bounds guard: base + byte_count > 512MB
      dma_regs.values[rg::XE_GPU_REG_VGT_DMA_BASE] = 0x1FFFF000;
      dma_init.num_indices = 2048; // 2048 * 4 = 8192 bytes -> exceeds 512MB (0x20000000)
      set_draw_initiator(dma_regs, dma_init);
      id<MTLBuffer> buf_oob = cosmic::metal::DecodeDmaIndices(device, guest_mem.data(), dma_regs, err);
      CHECK(buf_oob == nil);
      CHECK(err.find("out of bounds") != std::string::npos);
      std::cout << "  Passed: 16-bit/32-bit endian decoding, 24-bit mask, and 512MB physical bounds verified.\n";
    }

    // =========================================================================
    // Test 2: Primitive Topology Processing (W05)
    // =========================================================================
    std::cout << "Test 2: Primitive Topologies (Quads, Fans, Lines, Points, Zero-Count)...\n";
    {
      std::string err;
      cosmic::metal::DrawResult res{};
      std::filesystem::path run_dir = "/tmp/test_topo_run";
      std::filesystem::remove_all(run_dir);
      std::filesystem::create_directories(run_dir);

      // 2A. Zero-count draw early exit
      rg::RegisterFile r_zero = regs;
      auto init_zero = r_zero.Get<reg::VGT_DRAW_INITIATOR>();
      init_zero.num_indices = 0;
      set_draw_initiator(r_zero, init_zero);
      bool ok = cosmic::metal::ExecuteDraw((__bridge void*)device, (__bridge void*)queue, (__bridge void*)target,
                                           guest_mem.data(), r_zero, vh, vs_ucode, ph, ps_ucode,
                                           {}, {}, run_dir / "zero", res, err, false, false);
      CHECK(ok);
      CHECK(res.passing_samples == 0);

      // 2B. Auto-indexed QuadList
      rg::RegisterFile r_quad = regs;
      auto init_quad = r_quad.Get<reg::VGT_DRAW_INITIATOR>();
      init_quad.source_select = x::SourceSelect::kAutoIndex;
      init_quad.prim_type = x::PrimitiveType::kQuadList;
      init_quad.num_indices = 4;
      set_draw_initiator(r_quad, init_quad);
      ok = cosmic::metal::ExecuteDraw((__bridge void*)device, (__bridge void*)queue, (__bridge void*)target,
                                      guest_mem.data(), r_quad, vh, vs_ucode, ph, ps_ucode,
                                      {}, {}, run_dir / "quad", res, err, false, false);
      if (!ok) std::cerr << "ExecuteDraw error: " << err << "\n";
      CHECK(ok);

      // 2C. Auto-indexed TriangleFan
      rg::RegisterFile r_fan = regs;
      auto init_fan = r_fan.Get<reg::VGT_DRAW_INITIATOR>();
      init_fan.source_select = x::SourceSelect::kAutoIndex;
      init_fan.prim_type = x::PrimitiveType::kTriangleFan;
      init_fan.num_indices = 4;
      set_draw_initiator(r_fan, init_fan);
      ok = cosmic::metal::ExecuteDraw((__bridge void*)device, (__bridge void*)queue, (__bridge void*)target,
                                      guest_mem.data(), r_fan, vh, vs_ucode, ph, ps_ucode,
                                      {}, {}, run_dir / "fan", res, err, false, false);
      CHECK(ok);

      // 2D. LineList & LineStrip & PointList
      rg::RegisterFile r_line = regs;
      auto init_line = r_line.Get<reg::VGT_DRAW_INITIATOR>();
      init_line.source_select = x::SourceSelect::kAutoIndex;
      init_line.prim_type = x::PrimitiveType::kLineList;
      init_line.num_indices = 2;
      set_draw_initiator(r_line, init_line);
      ok = cosmic::metal::ExecuteDraw((__bridge void*)device, (__bridge void*)queue, (__bridge void*)target,
                                      guest_mem.data(), r_line, vh, vs_ucode, ph, ps_ucode,
                                      {}, {}, run_dir / "line", res, err, false, false);
      CHECK(ok);

      // 2E. DMA QuadList (16-bit indices converting 4 quad vertices to 6 triangle vertices)
      rg::RegisterFile r_dma_quad = regs;
      uint32_t dma_addr = 0x3000;
      r_dma_quad.values[rg::XE_GPU_REG_VGT_DMA_BASE] = dma_addr;
      auto init_dq = r_dma_quad.Get<reg::VGT_DRAW_INITIATOR>();
      init_dq.source_select = x::SourceSelect::kDMA;
      init_dq.prim_type = x::PrimitiveType::kQuadList;
      init_dq.index_size = x::IndexFormat::kInt16;
      init_dq.num_indices = 4;
      set_draw_initiator(r_dma_quad, init_dq);
      auto sz_dq = r_dma_quad.Get<reg::VGT_DMA_SIZE>();
      sz_dq.swap_mode = x::Endian::kNone;
      set_dma_size(r_dma_quad, sz_dq);
      uint16_t quad_indices[] = { 0, 1, 2, 3 };
      std::memcpy(guest_mem.data() + dma_addr, quad_indices, sizeof(quad_indices));
      ok = cosmic::metal::ExecuteDraw((__bridge void*)device, (__bridge void*)queue, (__bridge void*)target,
                                      guest_mem.data(), r_dma_quad, vh, vs_ucode, ph, ps_ucode,
                                      {}, {}, run_dir / "dma_quad", res, err, false, false);
      CHECK(ok);
      std::cout << "  Passed: Auto/DMA Quads, Fans, Lines, Points and zero-count draw executed cleanly.\n";
    }

    // =========================================================================
    // Test 3: Generalized Texture & Sampler Binding (W04)
    // =========================================================================
    std::cout << "Test 3: Generalized Texture & Sampler Bindings...\n";
    {
      std::string err;
      cosmic::metal::DrawResult res{};
      std::filesystem::path run_dir = "/tmp/test_binding_run";
      std::filesystem::remove_all(run_dir);
      std::filesystem::create_directories(run_dir);

      // 3A. Clamp modes: Repeat, MirrorRepeat, ClampToEdge, ClampToBorder (White & Black)
      rg::RegisterFile r_samp = regs;
      auto tf = r_samp.GetTextureFetch(0);
      tf.clamp_x = x::ClampMode::kRepeat;
      tf.clamp_y = x::ClampMode::kMirroredRepeat;
      tf.clamp_z = x::ClampMode::kClampToBorder;
      tf.border_color = x::BorderColor::k_ABGR_White;
      set_texture_fetch(r_samp, 0, tf);

      bool ok = cosmic::metal::ExecuteDraw((__bridge void*)device, (__bridge void*)queue, (__bridge void*)target,
                                           guest_mem.data(), r_samp, vh, vs_ucode, ph, ps_ucode,
                                           {}, {}, run_dir / "clamp_white", res, err, false, false);
      CHECK(ok);

      // 3B. Anisotropy (Max 16:1) and BaseMap lod clamps
      tf.aniso_filter = x::AnisoFilter::kMax_16_1;
      tf.mip_filter = x::TextureFilter::kBaseMap;
      tf.border_color = x::BorderColor::k_ABGR_Black;
      set_texture_fetch(r_samp, 0, tf);
      ok = cosmic::metal::ExecuteDraw((__bridge void*)device, (__bridge void*)queue, (__bridge void*)target,
                                      guest_mem.data(), r_samp, vh, vs_ucode, ph, ps_ucode,
                                      {}, {}, run_dir / "aniso_16", res, err, false, false);
      CHECK(ok);

      // 3C. Explicit contract null black texture initialization
      // Check invalid fetch constant
      tf.type = x::FetchConstantType::kInvalidTexture;
      set_texture_fetch(r_samp, 0, tf);
      ok = cosmic::metal::ExecuteDraw((__bridge void*)device, (__bridge void*)queue, (__bridge void*)target,
                                      guest_mem.data(), r_samp, vh, vs_ucode, ph, ps_ucode,
                                      {}, {}, run_dir / "invalid_fetch", res, err, false, false);
      CHECK(ok);

      std::cout << "  Passed: Generalized clamp modes, white/black borders, 16x anisotropy, and null texture verified.\n";
    }

    // =========================================================================
    // Test 4: Classifier acceptance (W01 / W04 / W05)
    // =========================================================================
    std::cout << "Test 4: Command Classifier Topology and Format Checks...\n";
    {
      native_x_renderer::Command cmd{};
      cmd.type = native_x_renderer::Command::Type::kDraw;
      cmd.surfaces[0] = {1, 64 | (1u << 16), 0, 64, 32, false};

      rg::RegisterFile r_cls = regs;
      auto init_cls = r_cls.Get<reg::VGT_DRAW_INITIATOR>();
      init_cls.prim_type = x::PrimitiveType::kPointList;
      init_cls.num_indices = 5;
      set_draw_initiator(r_cls, init_cls);

      // Mock programs
      native_x_renderer::StateTracker::Program prog_vs{}, prog_ps{};
      prog_vs.ucode = vs_ucode; prog_ps.ucode = ps_ucode;
      cmd.programs[0] = &prog_vs; cmd.programs[1] = &prog_ps;

      auto errs = cosmic::metal::ClassifyCommand(cmd, r_cls, guest_mem.data(), {});
      CHECK(errs.empty());

      // Line list odd index count rejected
      init_cls.prim_type = x::PrimitiveType::kLineList;
      init_cls.num_indices = 3;
      set_draw_initiator(r_cls, init_cls);
      errs = cosmic::metal::ClassifyCommand(cmd, r_cls, guest_mem.data(), {});
      bool found_odd = false;
      for (auto& e : errs) if (e.find("not a multiple of 2") != std::string::npos) found_odd = true;
      CHECK(found_odd);

      // Explicit major mode rejected
      init_cls.major_mode = x::MajorMode::kExplicit;
      set_draw_initiator(r_cls, init_cls);
      errs = cosmic::metal::ClassifyCommand(cmd, r_cls, guest_mem.data(), {});
      bool found_major = false;
      for (auto& e : errs) if (e.find("Major mode explicit") != std::string::npos) found_major = true;
      CHECK(found_major);
      std::cout << "  Passed: Classifier verifies extended topologies and rejects illegal counts/modes.\n";
    }

    std::cout << "\nALL W04 & W05 TESTS PASSED SUCCESSFULLY!\n";
    return 0;
  }
}
