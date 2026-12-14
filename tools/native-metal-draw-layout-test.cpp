#include "native_metal_draw_layout.h"
#include "native_metal_vertex_watch.h"

#include <array>
#include <iostream>
#include <random>
#include <stdexcept>

static void Check(bool ok) {
  if (!ok) throw std::runtime_error("draw cache parity failure");
}

int main() {
  struct Map {
    uint64_t float_bitmap[4];
    uint32_t bool_bitmap[8], loop_bitmap, vertex_fetch_bitmap[3];
  };
  cosmic::metal::ConstantLayout layout;
  std::mt19937_64 rng(1234);
  for (unsigned trial = 0; trial < 5000; ++trial) {
    Map map{};
    for (auto& bits : map.float_bitmap) bits = rng();
    if (trial < 3) {
      map = {};
      if (trial == 1) for (auto& bits : map.float_bitmap) bits = UINT64_MAX;
      if (trial == 2) {
        map.float_bitmap[0] = 1ull << 63;
        map.float_bitmap[1] = 3;
      }
    }
    if (trial % 3 == 1) map.bool_bitmap[trial % 8] = 1;
    if (trial % 3 == 2) map.loop_bitmap = 1;
    for (auto& bits : map.vertex_fetch_bitmap) bits = rng();
    std::vector<uint8_t> expected_slots;
    for (int i = 0; i < 96; ++i)
      if ((map.vertex_fetch_bitmap[i / 32] >> (i % 32)) & 1) expected_slots.push_back(i);
    Check(cosmic::metal::ActiveVertexSlots(map) == expected_slots);
    layout.Build(map);
    Check(layout.uses_bool_or_loop == (trial % 3 != 0));
    if (trial == 1 || trial == 2) Check(layout.runs.size() == 1);
    for (int change = 0; change < 2; ++change) {
      std::array<uint32_t, 1024> bank;
      for (auto& value : bank) value = rng();
      uint8_t scratch[4096], expected[4096];
      size_t n = 0;
      for (unsigned i = 0; i < 256; ++i) {
        if ((map.float_bitmap[i / 64] >> (i % 64)) & 1) {
          std::memcpy(expected + n, bank.data() + 4 * i, 16);
          n += 16;
        }
      }
      Check(!std::memcmp(layout.Pack(bank.data(), scratch), expected, n));
    }
  }

  cosmic::metal::VertexWriteWatch watch;
  auto before = watch.Epoch();
  Check(!watch.Clean(0, 1, 0));
  Check(watch.Clean(0, 8192, before));
  watch.Invalidate(4095, 2);
  Check(!watch.Clean(0, 1, before));
  Check(!watch.Clean(4096, 1, before));
  Check(watch.Clean(8192, 1, before));
  auto after = watch.Epoch();
  Check(watch.Clean(0, 8192, after));
  watch.Invalidate((512u << 20) - 1, UINT32_MAX);
  Check(!watch.Clean((512u << 20) - 1, 1, after));
  Check(!watch.Clean(512u << 20, 1, after));
  Check(watch.Clean(0, 8192, after));
  std::cout << "10,000 constant packs, 5,000 slot maps and vertex page checks passed\n";
}
