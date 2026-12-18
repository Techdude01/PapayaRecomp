#include "native_metal_index_decode.h"

#include <cstdint>
#include <cstring>

#include <rex/xenos/state.h>

namespace cosmic::metal {
namespace x = rex::xenos;

bool DecodeDmaIndexData(void* dst, const void* src, size_t count, bool is16,
                        x::Endian swap, std::string& e) {
  if (is16) {
    auto* out = static_cast<uint16_t*>(dst);
    const auto* in_bytes = static_cast<const uint8_t*>(src);
    switch (swap) {
      case x::Endian::kNone:
        std::memcpy(dst, src, count * sizeof(uint16_t));
        return true;
      case x::Endian::k8in16: {
        size_t i = 0;
        for (; i + 4 <= count; i += 4) {
          uint64_t w;
          std::memcpy(&w, in_bytes + i * 2, sizeof(w));
          w = ((w & 0x00FF00FF00FF00FFull) << 8) | ((w & 0xFF00FF00FF00FF00ull) >> 8);
          std::memcpy(out + i, &w, sizeof(w));
        }
        for (; i < count; ++i) {
          uint16_t v;
          std::memcpy(&v, in_bytes + i * 2, sizeof(v));
          out[i] = static_cast<uint16_t>((v << 8) | (v >> 8));
        }
        return true;
      }
      default:
        e = "DMA 16-bit index endian mode unsupported";
        return false;
    }
  }
  auto* out = static_cast<uint32_t*>(dst);
  const auto* in_bytes = static_cast<const uint8_t*>(src);
  if (((uintptr_t)in_bytes & 3) == 0) {
    const uint32_t* in32 = reinterpret_cast<const uint32_t*>(in_bytes);
    switch (swap) {
      case x::Endian::kNone:
        for (size_t i = 0; i < count; ++i) out[i] = in32[i] & x::kVertexIndexMask;
        return true;
      case x::Endian::k8in16:
        for (size_t i = 0; i < count; ++i) {
          const uint32_t v = in32[i];
          out[i] = (((v << 8) & 0xFF00FF00u) | ((v >> 8) & 0x00FF00FFu)) & x::kVertexIndexMask;
        }
        return true;
      case x::Endian::k8in32:
        for (size_t i = 0; i < count; ++i) out[i] = __builtin_bswap32(in32[i]) & x::kVertexIndexMask;
        return true;
      case x::Endian::k16in32:
        for (size_t i = 0; i < count; ++i) {
          const uint32_t v = in32[i];
          out[i] = ((v >> 16) | (v << 16)) & x::kVertexIndexMask;
        }
        return true;
      default:
        break;
    }
  }
  switch (swap) {
    case x::Endian::kNone:
      for (size_t i = 0; i < count; ++i) {
        uint32_t v;
        std::memcpy(&v, in_bytes + i * 4, sizeof(v));
        out[i] = v & x::kVertexIndexMask;
      }
      return true;
    case x::Endian::k8in16:
      for (size_t i = 0; i < count; ++i) {
        uint32_t v;
        std::memcpy(&v, in_bytes + i * 4, sizeof(v));
        v = ((v << 8) & 0xFF00FF00u) | ((v >> 8) & 0x00FF00FFu);
        out[i] = v & x::kVertexIndexMask;
      }
      return true;
    case x::Endian::k8in32:
      for (size_t i = 0; i < count; ++i) {
        uint32_t v;
        std::memcpy(&v, in_bytes + i * 4, sizeof(v));
        out[i] = __builtin_bswap32(v) & x::kVertexIndexMask;
      }
      return true;
    case x::Endian::k16in32:
      for (size_t i = 0; i < count; ++i) {
        uint32_t v;
        std::memcpy(&v, in_bytes + i * 4, sizeof(v));
        v = (v >> 16) | (v << 16);
        out[i] = v & x::kVertexIndexMask;
      }
      return true;
    default:
      for (size_t i = 0; i < count; ++i) {
        uint32_t v;
        std::memcpy(&v, in_bytes + i * 4, sizeof(v));
        out[i] = x::GPUSwap(v, swap) & x::kVertexIndexMask;
      }
      return true;
  }
}

}  // namespace cosmic::metal
