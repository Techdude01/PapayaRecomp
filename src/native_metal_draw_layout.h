#pragma once

#include <bit>
#include <cstdint>
#include <cstring>
#include <vector>

namespace cosmic::metal {

// Cache only shader metadata. Each draw still reads the current register bank.
struct ConstantLayout {
  struct Run {
    uint16_t first;
    uint16_t count;
  };
  std::vector<Run> runs;
  uint64_t used_block_mask = 0;
  bool uses_bool_or_loop = false;

  template <typename Map>
  void Build(const Map& map) {
    runs.clear();
    used_block_mask = 0;
    uses_bool_or_loop = map.loop_bitmap != 0;
    for (auto bits : map.bool_bitmap) uses_bool_or_loop |= bits != 0;
    unsigned first = 0;
    for (unsigned i = 0; i < 256; ++i) {
      if (!(map.float_bitmap[i / 64] & (uint64_t{1} << (i % 64)))) continue;
      used_block_mask |= (uint64_t{1} << (i >> 2));
      if (runs.empty() || first + runs.back().count != i) {
        first = i;
        runs.push_back({static_cast<uint16_t>(i), 1});
      } else {
        ++runs.back().count;
      }
    }
  }

  // A single run can be bound directly with setBytes. Sparse layouts use
  // scratch in the same ascending register order as the MSL translator.
  const void* Pack(const uint32_t* bank, uint8_t* scratch) const {
    if (runs.size() == 1) return bank + runs.front().first * 4;
    auto* out = scratch;
    for (const auto& run : runs) {
      const auto* src = bank + run.first * 4;
      if (run.count == 1) std::memcpy(out, src, 16);
      else std::memcpy(out, src, run.count * 16);
      out += run.count * 16;
    }
    return scratch;
  }
};

inline std::vector<uint8_t> ActiveVertexSlots(const auto& map) {
  std::vector<uint8_t> slots;
  for (unsigned group = 0; group < 3; ++group) {
    uint32_t bits = map.vertex_fetch_bitmap[group];
    while (bits) {
      slots.push_back(static_cast<uint8_t>(group * 32 + std::countr_zero(bits)));
      bits &= bits - 1;
    }
  }
  return slots;
}

}  // namespace cosmic::metal
