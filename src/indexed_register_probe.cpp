// Cosmic Destruction XDK register emitter. Only linked into comparison builds.
#include "native_x_renderer_ben10.h"
#include "register_probe.h"
#include <rex/ppc/hook.h>
#include <rex/ppc/context.h>

REX_EXTERN(__imp__sub_8248CFC8);
REX_HOOK_RAW(sub_8248CFC8) {
  auto& probe = native_x_renderer::register_probe;
  const uint32_t device = ctx.r3.u32;
  if (!probe.device || probe.device != device || probe.rejected ||
      ctx.lr < 0x82481018 || ctx.lr > 0x82481178) {
    __imp__sub_8248CFC8(ctx, base);
    return;
  }
  using cosmic_destruct::ReadGuestU32;
  const auto pointer = device + cosmic_destruct::Ben10DeviceOffsets::kCommandBufferWrite;
  const uint32_t before = ReadGuestU32(base, pointer);
  const uint64_t mask = ctx.r4.u64;
  const uint32_t first = ctx.r5.u32, source = ctx.r6.u32;
  __imp__sub_8248CFC8(ctx, base);
  probe.Record(before, ReadGuestU32(base, pointer), mask, first,
               [&](uint32_t i) { return ReadGuestU32(base, source + 4 * i); });
}
