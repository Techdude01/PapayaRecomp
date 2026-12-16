#pragma once

#include <array>
#include <bit>
#include <cstdint>

namespace cosmic_destruct::d3d9 {

// XDK 11164, sub_82480F40. Address translation includes the extra 4 KiB
// on the 0xe0000000 physical alias. Offset is in indices, not bytes.
constexpr uint32_t Physical(uint32_t va) {
  return (va & 0x1fffffffu) + (va >= 0xe0000000u ? 4096u : 0u);
}

struct DrawWords {
  uint32_t initiator, offset, dma_base, dma_size;
};

constexpr DrawWords Indexed(uint32_t prim, uint32_t base_vertex, uint32_t start, uint32_t count,
                            uint32_t ib_flags, uint32_t ib_address) {
  const uint32_t wide = ib_flags >> 31;
  return {(count << 16) | (wide << 11) | (prim & 63), base_vertex,
          Physical(ib_address + (start << (1 + wide))),
          (std::rotl(ib_flags, 1) & 0xc0000000u) | ((count << wide) & 0xffffff)};
}

constexpr DrawWords Vertices(uint32_t prim, uint32_t first, uint32_t count) {
  return {(count << 16) | 0x80u | (prim & 63), first, 0, 0};
}

constexpr std::array<uint32_t, 6> InlineFetch(uint32_t va, uint32_t bytes) {
  return {1, 0, 1, 0, Physical(va) | 3u, 0x10000002u | (bytes & 0x03fffffcu)};
}

// sub_824846E0 merges the resource descriptor with existing sampler bits.
using Fetch = std::array<uint32_t, 6>;
constexpr Fetch BindTexture(const Fetch& old, const Fetch& texture, uint32_t min_lod, uint32_t max_lod) {
  Fetch result = texture;
  result[1] = Physical(texture[1]);
  result[5] = Physical(texture[5] & ~511u);
  constexpr uint32_t preserve[] = {0x003ffc00, 0x800, 0, 0x7ff80000, 0xfffffc03, 0x1ff};
  for (unsigned i = 0; i < 6; ++i)
    result[i] = (result[i] & ~preserve[i]) | (old[i] & preserve[i]);
  const uint32_t lo = (texture[4] >> 2) & 15, hi = (texture[4] >> 6) & 15;
  result[4] = (result[4] & ~0x3fcu) | ((lo > min_lod ? lo : min_lod) << 2) |
              ((hi < max_lod ? hi : max_lod) << 6);
  return result;
}
}  // namespace cosmic_destruct::d3d9
