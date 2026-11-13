#include "sampler_fetch_key.h"
#include "spirv_patch.h"
#include "used_value_cache.h"

#include <rex/graphics/pipeline/texture/util.h>
#include <array>
#include <cstdlib>
#include <cstring>
#include <iostream>
#include <map>
#include <stdexcept>

static void Check(bool condition, const char* message) {
  if (!condition) throw std::runtime_error(message);
}

int main() {
  using namespace native_x_renderer;
  namespace x = rex::graphics::xenos;
  // The sparse memo must preserve exact bits, ignore only unused words, and keep
  // variants reusable after intervening draws. Each shader/mask owns a separate memo.
  UsedValueCache<348, int> memo, other_shader;
  std::array<bool, 348> used{};
  used[0] = used[17] = used[347] = true;
  memo.Initialize(used);
  other_shader.Initialize(used);
  std::array<uint32_t, 348> values{};
  values[17] = 0x80000000;  // Preserve sign/NaN bits rather than float comparisons.
  Check(!memo.Find(values), "cold specialization must miss");
  memo.Insert(values, 1);
  auto changed = values;
  changed[25] = 0xffffffff;
  Check(memo.Find(changed) && *memo.Find(changed) == 1, "unused word must reuse shader");
  changed[347] = 0x7fc00001;
  Check(!memo.Find(changed), "used word must select a different shader");
  memo.Insert(changed, 2);
  Check(*memo.Find(values) == 1 && *memo.Find(changed) == 2, "interleaved variants must stay distinct");
  Check(!other_shader.Find(values), "different shaders/masks must not share entries");
  memo.Initialize(used);
  Check(!memo.Find(values), "new analysis must invalidate old entries");

  // Exhaustively flip every descriptor bit around valid descriptors. A compact-key
  // hit must preserve every input FindSampler obtains from the SDK's dimension/mip
  // helpers and every sampler field it reads directly. Pages above the low 17 bits
  // deliberately exercise the SDK's masking rule.
  auto inputs = [](const x::xe_gpu_texture_fetch_t& f) {
    x::ClampMode cx, cy, cz;
    rex::graphics::texture_util::GetClampModesForDimension(f, cx, cy, cz);
    uint32_t lo, hi;
    rex::graphics::texture_util::GetSubresourcesFromFetchConstant(f, nullptr, nullptr, nullptr,
                                                               nullptr, nullptr, &lo, &hi);
    return std::array<uint32_t, 10>{uint32_t(cx), uint32_t(cy), uint32_t(cz), lo, hi,
        uint32_t(f.mag_filter), uint32_t(f.min_filter), uint32_t(f.mip_filter),
        uint32_t(f.aniso_filter), uint32_t(f.border_color)};
  };
  unsigned hits = 0, misses = 0;
  for (auto dimension : {x::DataDimension::k1D, x::DataDimension::k2DOrStacked,
                         x::DataDimension::k3D, x::DataDimension::kCube}) {
    for (uint32_t base : {0u, 1u, 0x20000u, 0x3ffffu}) {
      for (uint32_t mip : {0u, 1u, 0x20000u, 0x3ffffu}) {
        x::xe_gpu_texture_fetch_t f{};
        f.type = x::FetchConstantType::kTexture;
        f.dimension = dimension;
        f.size_2d.width = 255;
        if (dimension != x::DataDimension::k1D) f.size_2d.height = 127;
        if (dimension == x::DataDimension::kCube) f.size_2d.stack_depth = 5;
        f.base_address = base;
        f.mip_address = mip;
        f.mip_min_level = 2;
        f.mip_max_level = 8;
        for (uint32_t word = 0; word < 6; ++word) for (uint32_t bit = 0; bit < 32; ++bit) {
          auto g = f;
          std::array<uint32_t, 6> words;
          std::memcpy(words.data(), &g, sizeof(g));
          words[word] ^= 1u << bit;
          std::memcpy(&g, words.data(), sizeof(g));
          // Keep both inputs valid for SDK assertions: no tiled/stacked/packed 1D,
          // no stacked 3D/cube, and the cube's face count must stay five.
          if (g.dimension != f.dimension || g.stacked ||
              (g.dimension == x::DataDimension::k1D && (g.tiled || g.packed_mips)) ||
              (g.dimension == x::DataDimension::kCube && g.size_2d.stack_depth != 5)) continue;
          if (SamplerFetchKey(f) == SamplerFetchKey(g)) {
            ++hits;
            Check(inputs(f) == inputs(g), "sampler key omitted an SDK sampler dependency");
          } else ++misses;
        }
        auto relocated = f;
        if (base & 0x1ffffu) relocated.base_address = 0x12345;
        if (mip & 0x1ffffu) relocated.mip_address = 0x15432;
        Check(SamplerFetchKey(f) == SamplerFetchKey(relocated), "texture relocation should keep sampler");
      }
    }
  }
  Check(hits && misses, "exercise both sampler reuse and invalidation");
  // Compact texture specialization key validation:
  // Key size must be exactly 25 words. Mutating an unused word in [0, 25) must be
  // detected if used, or ignored if unused. Mutating words >= 25 must not affect
  // the compact key.
  static_assert(native_x_renderer::spirv::kDrawSpecTextureWords == 25);
  static_assert(sizeof(native_x_renderer::spirv::CompactDrawSpecKey) == 100);
  native_x_renderer::spirv::CompactDrawSpecKey compact_key{};
  compact_key[0] = 0x40;  // textures_resolution_scaled
  compact_key[1] = 0x1;   // texture_swizzled_signs[0]
  compact_key[9] = 0x688; // texture_swizzles[0]
  std::map<native_x_renderer::spirv::CompactDrawSpecKey, int> compact_map;
  compact_map[compact_key] = 42;
  Check(compact_map.find(compact_key) != compact_map.end(), "exact compact key must hit map");
  auto compact_mutated = compact_key;
  compact_mutated[9] ^= 1u;
  Check(compact_map.find(compact_mutated) == compact_map.end(), "mutated used word must miss map");

  std::cout << "draw cache invariants passed; sampler bit mutations: " << hits << " reusable, "
            << misses << " invalidated\n";
  return EXIT_SUCCESS;
}
