#include "spirv_patch.h"

#include <array>
#include <cmath>
#include <cstring>
#include <fstream>
#include <iostream>
#include <iterator>
#include <map>
#include <stdexcept>

using namespace native_x_renderer;
static void Check(bool ok, const char* message) {
  if (!ok) throw std::runtime_error(message);
}

// Evaluate the actual injected scalar instructions, not a duplicate remap formula.
static std::array<float, 4> Evaluate(const std::vector<uint32_t>& module,
                                     const std::array<float, 4>& input) {
  std::map<uint32_t, float> values;
  std::map<uint32_t, bool> conditions;
  size_t name_id = 0;
  for (size_t i = 5; i < module.size(); i += module[i] >> 16) {
    const auto* p = module.data() + i;
    if ((p[0] & 0xFFFF) == 5 && std::strcmp(reinterpret_cast<const char*>(p + 2), "xe_in_interpolator_1") == 0)
      name_id = p[1];
    if ((p[0] & 0xFFFF) == 43 && (p[0] >> 16) == 4) {
      float value; std::memcpy(&value, p + 3, 4); values[p[2]] = value;
    }
  }
  bool injected = false;
  for (size_t i = 5; i < module.size(); i += module[i] >> 16) {
    const auto* p = module.data() + i;
    const auto op = p[0] & 0xFFFF;
    if (op == 61 && (p[0] >> 16) == 4 && p[3] == name_id) { injected = true; continue; }
    if (!injected) continue;
    switch (op) {
      case 81: values[p[2]] = input.at(p[4]); break;
      case 167: conditions[p[2]] = conditions.at(p[3]) && conditions.at(p[4]); break;
      case 186: conditions[p[2]] = values.at(p[3]) > values.at(p[4]); break;
      case 184: conditions[p[2]] = values.at(p[3]) < values.at(p[4]); break;
      case 169: values[p[2]] = values.at(conditions.at(p[3]) ? p[4] : p[5]); break;
      case 136: values[p[2]] = values.at(p[3]) / values.at(p[4]); break;
      case 133: values[p[2]] = values.at(p[3]) * values.at(p[4]); break;
      case 80: return {values.at(p[3]), values.at(p[4]), values.at(p[5]), values.at(p[6])};
      default: throw std::runtime_error("unexpected injected instruction");
    }
  }
  throw std::runtime_error("missing injected load");
}

int main(int argc, char** argv) {
  try {
    Check(argc == 3, "usage: native_menu_text_test input.spv patched.spv");
    std::ifstream file(argv[1], std::ios::binary);
    Check(bool(file), "missing captured shader");
    std::vector<char> bytes{std::istreambuf_iterator<char>(file), {}};
    Check(bytes.size() % 4 == 0 && !bytes.empty(), "invalid bytecode size");
    std::vector<uint32_t> original(bytes.size() / 4);
    std::memcpy(original.data(), bytes.data(), bytes.size());
    auto patched = spirv::LiftDarkMenuText(original.data(), original.size(), spirv::kMenuTextPixelShader);
    Check(!patched.empty(), "captured menu shader was not recognized");
    Check(spirv::LiftDarkMenuText(original.data(), original.size(), 123).empty(), "unrelated shader changed");
    Check(spirv::LiftDarkMenuText(nullptr, 0, spirv::kMenuTextPixelShader).empty(), "invalid module accepted");
    auto malformed = original;
    malformed[5] = 0;
    Check(spirv::LiftDarkMenuText(malformed.data(), malformed.size(), spirv::kMenuTextPixelShader).empty(), "zero-length instruction accepted");
    const std::array<float, 4> selected{.76f, 1, .64f, .37f};
    Check(Evaluate(patched, selected) == selected, "selected RGB or alpha changed");
    const std::array<float, 4> boundary{.15f, .1f, .05f, .5f};
    Check(Evaluate(patched, boundary) == boundary, "threshold must be exclusive");
    const std::array<float, 4> black{0, 0, 0, .75f};
    Check(Evaluate(patched, black) == black, "black or alpha changed");
    const std::array<float, 4> dark{9.f / 255, 31.f / 255, 5.f / 255, .42f};
    const auto lifted = Evaluate(patched, dark);
    Check(std::abs(lifted[0] - .48f) < 1e-6f && std::abs(lifted[1] - .65f) < 1e-6f && std::abs(lifted[2] - .39f) < 1e-6f && lifted[3] == dark[3], "dark text color or alpha wrong");
    std::ofstream out(argv[2], std::ios::binary);
    out.write(reinterpret_cast<const char*>(patched.data()), patched.size() * 4);
    Check(bool(out), "failed to save patched bytecode");
    std::cout << "Captured shader: dark RGB lifted; selected, boundary, black and alpha preserved\n";
  } catch (const std::exception& error) {
    std::cerr << error.what() << '\n';
    return 1;
  }
}
