#pragma once

#include <cstdint>
#include <rex/ppc/context.h>

namespace papaya {

// Native macOS NSAlert + NSTextField implementation of XamShowKeyboardUI for
// standalone Native Metal mode (where ReXGlue's ImGui overlay is not drawn).
// Returns true if handled (ctx.r3 populated); false to fall through to XAM.
bool HandleMacosKeyboardUI(PPCContext& ctx, uint8_t* base);

}  // namespace papaya
