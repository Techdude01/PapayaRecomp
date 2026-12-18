#pragma once

#include <native_x_renderer/native_x_renderer.h>
#include <rex/ppc/context.h>

#include <cstdint>

namespace cosmic_destruct::d3d9 {

extern bool direct_enabled;

void SetDirectEnabled(bool enabled);
void NoteTilingBegin();
void NoteTilingEnd();
void NoteShadowMutation();
bool IsInTiling();

bool TryDirectDraw(native_x_renderer::Call call, PPCContext& ctx, uint8_t* base);
void FinishDirectDrawFallback(native_x_renderer::Call call, uint32_t dev, uint8_t* base);
bool TryDirectSetTexture(PPCContext& ctx, uint8_t* base);
bool TryDirectSetStreamSource(PPCContext& ctx, uint8_t* base);
bool TryDirectSetIndices(PPCContext& ctx, uint8_t* base);
bool TryDirectConstantUpload(bool pixel, PPCContext& ctx, uint8_t* base);

void FlushDirectStats();
void PrintDirectStats();

}  // namespace cosmic_destruct::d3d9
