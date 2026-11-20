#include <cstring>
#include <filesystem>
#include <fstream>
#include <iostream>
#include <stdexcept>
#include "xenia/gpu/metal/dxbc_to_dxil_converter.h"
#include "xenia/gpu/metal/metal_shader_converter.h"
#include "xenia/gpu/metal/metal_converter_options.h"

static void Write(const std::filesystem::path& path, const std::vector<uint8_t>& bytes) {
  std::ofstream f(path, std::ios::binary);
  f.write(reinterpret_cast<const char*>(bytes.data()), bytes.size());
  if (!f) throw std::runtime_error("write failed: " + path.string());
}
int main(int argc, char** argv) try {
  if (argc != 2) throw std::runtime_error("usage: msc_convert <fixture directory>");
  const std::filesystem::path dir = argv[1];
  using namespace xe::gpu::metal;
  auto convert = [&](const std::string& name, MetalShaderConverter::Stage stage) {
  std::ifstream f(dir / (name + ".dxbc"), std::ios::binary);
  std::vector<uint8_t> dxbc{std::istreambuf_iterator<char>(f), {}};
  if (dxbc.size() < 32 || std::memcmp(dxbc.data(), "DXBC", 4)) throw std::runtime_error("invalid DXBC input");
  using namespace xe::gpu::metal;
  DxbcToDxilConverter dxil_converter;
  MetalShaderConverter metal_converter;
  std::string error;
  std::vector<uint8_t> dxil, metallib, repeat;
  if (!dxil_converter.Initialize(&error) || !dxil_converter.Convert(dxbc, dxil, &error))
    throw std::runtime_error(error);
  Write(dir / (name + ".dxil"), dxil);
  if (!dxil_converter.Convert(dxbc, repeat, &error) || dxil != repeat)
    throw std::runtime_error("DXIL repeated conversion differs: " + error);
  if (!metal_converter.Initialize(true, &error) ||
      !metal_converter.Convert(stage, dxil, metallib, &error))
    throw std::runtime_error(error);
  if (metallib.size() < 4 || std::memcmp(metallib.data(), "MTLB", 4))
    throw std::runtime_error("invalid metallib output");
  Write(dir / (name + ".metallib"), metallib);
  if (!metal_converter.Convert(stage, dxil, repeat, &error) || metallib != repeat)
    throw std::runtime_error("MSC repeated conversion differs: " + error);
  std::ofstream options(dir / (name == "shader" ? "converter-options.txt" : name + "-converter-options.txt"));
  options << "dxilconv=" << MetalDxbcToDxilEffectiveOptions()
          << "\nposition_invariance=" << MetalPositionInvarianceEnabled()
          << "\nbindless=true\nstage=" << (stage == MetalShaderConverter::Stage::kVertex ? "vertex" : "fragment")
          << "\nrepeat_dxil=identical\nrepeat_metallib=identical\n";
  std::cout << "DXBC " << dxbc.size() << " -> DXIL " << dxil.size()
            << " -> metallib " << metallib.size() << " bytes; repeated conversions identical\n";
  };
  convert("shader", MetalShaderConverter::Stage::kFragment);
  if (std::filesystem::exists(dir / "vertex.dxbc")) {
    convert("vertex", MetalShaderConverter::Stage::kVertex);
    convert("vertex-diagnostic", MetalShaderConverter::Stage::kVertex);
  }
  return 0;
} catch (const std::exception& e) { std::cerr << e.what() << '\n'; return 1; }
