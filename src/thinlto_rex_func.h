#pragma once
#if defined(__APPLE__) && !defined(DEFINE_REX_FUNC)
// Under ThinLTO (-flto=thin -fvisibility=hidden), __attribute__((weak)) alone prevents
// pre-link per-TU inlining (LLVM treats WeakAny as interposable), so strong REX_HOOK_RAW
// overrides still win at link time. Once ld64 resolves unhooked hidden symbols as prevailing,
// ThinLTO internalizes them and can inline both the thunk and __imp__##name (including
// __savegprlr_*, __restgprlr_*, __savefpr_*, __restfpr_*, and hot leaf PPC helpers).
#define DEFINE_REX_FUNC(name)                                                       \
  extern "C" void __imp__##name(PPCContext& __restrict, u8*);                       \
  __attribute__((weak)) extern "C" void name(                                       \
      PPCContext& __restrict ctx, u8* base) {                                       \
    __imp__##name(ctx, base);                                                       \
  }                                                                                 \
  REX_RECOMPILED_CODE_SECTION extern "C" void __imp__##name([[maybe_unused]] PPCContext& __restrict ctx, u8* base)
#endif
