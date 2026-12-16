#pragma once

#include <native_x_renderer/native_x_renderer.h>
#include <rex/ppc/context.h>

namespace cosmic_destruct::d3d9 {
// Validate SetTexture before a subsequent sampler setter can change its words.
struct TextureCheck {
  uint8_t* base;
  uint32_t device, slot;
  void finish() const;
  ~TextureCheck() { if (base) [[unlikely]] finish(); }
};
extern bool enabled;  // Set once before guest threads start.
void Enter(native_x_renderer::Call call, const PPCContext& ctx, uint8_t* base);
}
