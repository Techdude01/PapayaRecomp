// Isolated replay of authentic captured DXT draws. No PPC or display claim.
#include "native_metal_draw.h"
#include <rex/graphics/registers.h>
#import <Metal/Metal.h>
#include <nlohmann/json.hpp>
#include <fstream>
#include <iostream>
#include <cstring>
#include <stdexcept>
using namespace cosmic::metal;
using Json = nlohmann::json;
namespace rg = rex::graphics;
static void Check(bool b, const std::string& message) { if (!b) throw std::runtime_error(message); }
static std::vector<uint8_t> Read(const std::filesystem::path& p) {
  std::ifstream f(p, std::ios::binary); Check(bool(f), "missing " + p.string());
  return {std::istreambuf_iterator<char>(f), {}};
}
static std::vector<uint32_t> Words(const std::filesystem::path& p) {
  auto b = Read(p); Check(b.size() % 4 == 0, "word alignment");
  std::vector<uint32_t> w(b.size()/4); std::memcpy(w.data(), b.data(), b.size()); return w;
}
int main(int argc, char** argv) try {
  Check(argc == 4 || argc == 5, "usage: native_metal_texture_replay_test <diagnostics> <sequence> <new output> [expected coverage samples]");
  std::filesystem::path in = argv[1], out = argv[3];
  std::string sequence = argv[2];
  Check(std::filesystem::create_directory(out), "output must be new");
  auto inputs = in / ("draw-input-" + sequence), draw = in / ("draw-" + sequence);
  auto meta = Json::parse(std::ifstream(inputs/"inputs.json"));
  auto captured = Json::parse(std::ifstream(draw/"draw.json"));
  auto regs = std::make_unique<rg::RegisterFile>(); auto rb = Read(inputs/"registers.bin");
  Check(rb.size() == sizeof(regs->values), "register size"); std::memcpy(regs->values, rb.data(), rb.size());
  auto vs = Words(inputs/"vertex.ucode.be"), ps = Words(inputs/"pixel.ucode.be");
  std::vector<uint8_t> memory(512u << 20, 0);
  for (const auto& level : captured.at("guest_texture").at("levels")) {
    auto bytes = Read(draw/("guest-texture-raw-level" + std::to_string(level.at("level").get<unsigned>()) + ".bin"));
    uint32_t origin = level.at("guest_origin");
    Check(uint64_t(origin) + bytes.size() <= memory.size(), "raw texture bounds");
    std::memcpy(memory.data()+origin, bytes.data(), bytes.size());
  }
  std::vector<std::vector<uint8_t>> inline_bytes;
  std::vector<InlineCopy> copies;
  for (const auto& copy : meta.at("copies")) {
    inline_bytes.push_back(Read(inputs/copy.at("file").get<std::string>()));
    copies.push_back({copy.at("address"), inline_bytes.back().data(), uint32_t(inline_bytes.back().size())});
  }
  Json results = Json::array();
  @autoreleasepool {
    auto d = MTLCreateSystemDefaultDevice(); auto q = [d newCommandQueue]; Check(d && q, "Metal unavailable");
    auto td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:1280 height:720 mipmapped:NO];
    td.storageMode = MTLStorageModeShared; td.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
    for (const std::string variant : {"authentic", "no-cull", "opposite-face"}) {
      auto r = std::make_unique<rg::RegisterFile>(*regs);
      if (variant == "no-cull") r->values[rg::XE_GPU_REG_PA_SU_SC_MODE_CNTL] &= ~3u;
      if (variant == "opposite-face") r->values[rg::XE_GPU_REG_PA_SU_SC_MODE_CNTL] ^= 4u;
      auto target = [d newTextureWithDescriptor:td]; Check(target != nil, "target allocation");
      std::vector<uint32_t> black(1280*720, 0);
      [target replaceRegion:MTLRegionMake2D(0,0,1280,720) mipmapLevel:0 withBytes:black.data() bytesPerRow:1280*4];
      DrawResult result; std::string error;
      bool ok = ExecuteDraw((__bridge void*)d, (__bridge void*)q, (__bridge void*)target, memory.data(), *r,
          meta.at("vertex_hash"), vs, meta.at("pixel_hash"), ps, {}, copies, out/variant, result, error);
      results.push_back({{"variant",variant},{"success",ok},{"error",error},{"passing_samples",result.passing_samples},{"changed_pixels",result.changed_pixels}});
      Check(ok, error);
      Check(Read(out/variant/captured.at("guest_texture").at("file").get<std::string>()) == Read(draw/captured.at("guest_texture").at("file").get<std::string>()), "texture upload replay changed");
    }
  }
  std::ofstream(out/"results.json") << results.dump(2);
  std::cout << results.dump(2) << '\n';
  Check(results[0]["passing_samples"].get<uint64_t>() > 0, "authentic textured draw has no passing samples");
  Check(results[0]["changed_pixels"].get<uint32_t>() > 0, "authentic textured draw has no destination effect");
  if (argc == 5) {
    const uint64_t expected = std::stoull(argv[4]);
    Check(results[0]["passing_samples"].get<uint64_t>() == expected, "authentic coverage differs from captured oracle");
    Check(results[1]["passing_samples"].get<uint64_t>() == expected, "no-cull control differs from captured oracle");
    Check(results[2]["passing_samples"].get<uint64_t>() == 0, "opposite-face control was not culled");
  }
  return 0;
} catch (const std::exception& e) { std::cerr << e.what() << '\n'; return 1; }
