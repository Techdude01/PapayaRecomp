// cosmic_destruct - Ben 10 XDK D3D Hooks & Profile
#pragma once

#include <cstdint>
#include <cstring>
#include <filesystem>
#include <native_x_renderer/native_x_renderer.h>
#include <rex/memory/mapped_ptr.h>

namespace cosmic_destruct {

struct Ben10DeviceOffsets {
  static constexpr uint32_t kVsConstantsDirty = 0;
  static constexpr uint32_t kPsConstantsDirty = 8;
  static constexpr uint32_t kGroupDirty0 = 16;
  static constexpr uint32_t kGroupDirty1 = 24;
  static constexpr uint32_t kGroupDirty2 = 32;
  static constexpr uint32_t kCommandBufferWrite = 48;
  static constexpr uint32_t kCommandBufferEnd = 52;
  static constexpr uint32_t kCommandBufferLimit = 56;
  static constexpr uint32_t kFetchConstants = 1152;
  static constexpr uint32_t kVsFloatConstants = 1920;
  static constexpr uint32_t kPsFloatConstants = 6016;
  static constexpr uint32_t kBoolLoopConstants = 10112;
  static constexpr uint32_t kRegGroup2000 = 10368;
  static constexpr uint32_t kRegGroup2100 = 10444;
  static constexpr uint32_t kRegGroup2180 = 10528;
  static constexpr uint32_t kRegGroup2200 = 10548;
  static constexpr uint32_t kRegGroup2280 = 10596;
  static constexpr uint32_t kRegGroup2300 = 10680;
  static constexpr uint32_t kRegGroup2380 = 10832;
  static constexpr uint32_t kWriteBackBlock = 10896;
  static constexpr uint32_t kFenceCounter = 10908;
  static constexpr uint32_t kFlags = 10940;
  static constexpr uint32_t kSamplerStates = 12100;
  static constexpr uint32_t kIndexBuffer = 12612;
  static constexpr uint32_t kRenderTargets = 12616;
  static constexpr uint32_t kDepthStencil = 12632;
  static constexpr uint32_t kVertexBuffers = 12636;
  static constexpr uint32_t kVertexBufferStrides = 12704;
  static constexpr uint32_t kTextures = 12720;
  static constexpr uint32_t kViewport = 12824;
  static constexpr uint32_t kPixelShader = 12868;
  static constexpr uint32_t kVertexShader = 12872;
};

const native_x_renderer::Profile& GetBen10Profile();

// Reads a big-endian guest u32 through the SDK's guest-pointer translation. The
// D3D device object lives in the 0x40000000 virtual heap (xmemory maps 0x00000000-0x3FFFFFFF
// and 0x40000000-0x7FFFFFFF as guest virtual), so telemetry must not assume a
// 0x80000000-0xA0000000 window: doing so silently returned 0 for every field.
inline uint32_t ReadGuestU32(uint8_t* base, uint32_t guest_addr) {
  uint32_t value;
  std::memcpy(&value, rex::memory::GuestPtr<const uint8_t*>(base, guest_addr), sizeof(value));
  return __builtin_bswap32(value);
}

void SetBen10HooksActive(bool active);
bool AreBen10HooksActive();
void PrintBen10HookTelemetry();
void StartD3D9Oracle(const std::filesystem::path& directory);
void SetDirectD3D9(bool enabled);

}  // namespace cosmic_destruct
