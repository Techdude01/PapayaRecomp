#pragma once

#include <cstddef>
#include <cstdint>
#include <cstring>
#if defined(__aarch64__)
#include <arm_neon.h>
#endif

namespace cosmic::metal {

// Reused streams usually match. Reduce differences across independent lanes
// without finding the first differing byte. Bound extra work on changed data.
inline bool VertexBytesEqual(const uint8_t* guest, const uint8_t* uploaded, size_t bytes) {
#if defined(__aarch64__)
  while (bytes >= 256) {
    uint8x16_t diff[4] = {};
#pragma clang loop unroll(full)
    for (size_t i = 0; i < 256; i += 64) {
#pragma clang loop unroll(full)
      for (size_t lane = 0; lane < 4; ++lane) {
        const size_t offset = i + 16 * lane;
        const auto delta = veorq_u8(vld1q_u8(guest + offset), vld1q_u8(uploaded + offset));
        diff[lane] = vorrq_u8(diff[lane], delta);
      }
    }
    if (vmaxvq_u8(vorrq_u8(vorrq_u8(diff[0], diff[1]), vorrq_u8(diff[2], diff[3]))))
      return false;
    guest += 256;
    uploaded += 256;
    bytes -= 256;
  }
#endif
  return !bytes || std::memcmp(guest, uploaded, bytes) == 0;
}

}  // namespace cosmic::metal
