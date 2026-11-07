// Focused, synthetic test of the real Ben 10 profile and NativeXRenderer decoder.
// Packed size words are reconstructed from the prior run's logged dimensions;
// the synthetic fixture does not establish the guest's size-field offset.
#include "native_x_renderer_ben10.h"
#include "targets.h"

#include <array>
#include <cstdint>
#include <cstdio>

static void PutBigEndian32(std::array<uint8_t, 256>& bytes, size_t offset, uint32_t value) {
  for (unsigned i = 0; i != 4; ++i) bytes[offset + i] = uint8_t(value >> (24 - 8 * i));
}

int main() {
  constexpr uint32_t kSurface = 64;
  constexpr uint32_t kSurfaceInfo = 0x000102D0;  // pitch 720, 2x MSAA
  constexpr uint32_t kColorInfo = 0x00030029;    // format 3, EDRAM base 41
  std::array<uint8_t, 256> bytes{};
  PutBigEndian32(bytes, kSurface + 24, kSurfaceInfo);
  PutBigEndian32(bytes, kSurface + 28, kColorInfo);
  PutBigEndian32(bytes, kSurface + 32, 0xDEADBEEF);
  PutBigEndian32(bytes, kSurface + 36, 0x13FC1678);  // old decode: 5753x5117

  const auto& profile = cosmic_destruct::GetBen10Profile();
  // sub_824846E0 reads the texture's six fetch words at +28 through +48.
  if (profile.objects.texture_fetch != 28) return 5;
  auto surface = native_x_renderer::ReadSurface(bytes.data(), kSurface, false, profile.objects);
  if (surface.surface_info != kSurfaceInfo || surface.info != kColorInfo ||
      surface.pitch() != 720 || surface.msaa() != 1 || surface.edram_base() != 41 ||
      surface.format() != 3 || surface.width != 1280 || surface.height != 720) {
    std::fprintf(stderr, "decoded info=%08X color=%08X size=%ux%u\n", surface.surface_info,
                 surface.info, surface.width, surface.height);
    return 1;
  }
  // Demonstrate that the former two offsets fail this same consumer-level fixture.
  auto old_layout = profile.objects;
  old_layout.surface_info = 28;
  old_layout.surface_color_depth_info = 32;
  const auto old = native_x_renderer::ReadSurface(bytes.data(), kSurface, false, old_layout);
  if (old.surface_info == kSurfaceInfo || old.info == kColorInfo) return 2;
  PutBigEndian32(bytes, kSurface + 36, 0x13FC0BF8);  // old: 3065x5117
  auto partial = native_x_renderer::ReadSurface(bytes.data(), kSurface, false, profile.objects);
  if (partial.width != 1280 || partial.height != 384) return 3;
  PutBigEndian32(bytes, kSurface + 36, 0x0FFC1FF8);  // old: 8185x4093
  auto depth = native_x_renderer::ReadSurface(bytes.data(), kSurface, true, profile.objects);
  if (depth.width != 1024 || depth.height != 1024) return 4;
  std::puts("surface profile fixture passed; guest size-field offset remains unverified");
  return 0;
}
