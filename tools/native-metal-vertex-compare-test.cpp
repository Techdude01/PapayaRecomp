#include "native_metal_vertex_compare.h"
#include <iostream>
#include <vector>

int main() {
  using cosmic::metal::VertexBytesEqual;
  for (size_t n : {0, 1, 15, 16, 63, 64, 255, 256, 257, 511, 512, 513, 4096, 21847}) {
    for (size_t offset : {0, 1, 4, 8, 12, 15}) {
      std::vector<uint8_t> guest(n + offset), ring(n + 1);
      auto* src = guest.data() + offset;
      auto* dst = ring.data() + 1;
      for (size_t i = 0; i < n; ++i) src[i] = dst[i] = uint8_t(i * 37);
      if (!VertexBytesEqual(src, dst, n)) return 1;
      for (size_t i = 0; i < n; ++i) {
        src[i] ^= 1u << (i % 8);
        if (VertexBytesEqual(src, dst, n)) {
          std::cerr << "Missed change at " << i << " of " << n << '\n';
          return 1;
        }
        src[i] = dst[i];
      }
    }
  }
  std::cout << "Vertex equality passed\n";
}
