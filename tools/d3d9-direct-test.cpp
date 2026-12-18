// Offline unit tests for Direct D3D9 bypass guards, setters, and draw word emission.
#include "../src/d3d9_direct.h"
#include "../src/d3d9_shader_cache.h"
#include "../src/d3d9_prediction.h"
#include "../src/native_x_renderer_ben10.h"

#include <native_x_renderer/hooks.h>

#include <bit>
#include <cassert>
#include <cstdint>
#include <cstdio>
#include <cstring>
#include <vector>

namespace native_x_renderer::detail {
bool g_hooks_active = true;
bool g_track_shadow_setters = false;
bool g_tracker_initialized = true;
uint32_t g_tracker_epoch = 1;

static LearnedShaderFlush g_mock_learned{};
static bool g_allow_capture_learned = true;

static DirectDrawInput g_last_draw{};
static int g_draw_calls = 0;
static bool g_allow_draw = true;

static uint32_t g_last_flush_dev = 0;
static uint64_t g_last_flush_vs = 0;
static uint64_t g_last_flush_ps = 0;
static int g_flush_calls = 0;

bool TryDirectDraw(const DirectDrawInput& input, const uint8_t*) {
  ++g_draw_calls;
  g_last_draw = input;
  return g_allow_draw;
}

bool FlushDirectFloatConstants(uint32_t device, uint64_t vs_dirty, uint64_t ps_dirty,
                               const uint8_t*) {
  ++g_flush_calls;
  g_last_flush_dev = device;
  g_last_flush_vs = vs_dirty;
  g_last_flush_ps = ps_dirty;
  return true;
}

bool CaptureLastShaderFlush(LearnedShaderFlush& out) {
  if (!g_allow_capture_learned) return false;
  out = g_mock_learned;
  return true;
}
}  // namespace native_x_renderer::detail

namespace {

using namespace cosmic_destruct::d3d9;
using D = cosmic_destruct::Ben10DeviceOffsets;
using native_x_renderer::Call;
namespace nd = native_x_renderer::detail;

void StoreBE32(uint8_t* base, uint32_t addr, uint32_t v) {
  const uint32_t be = std::byteswap(v);
  std::memcpy(base + addr, &be, 4);
}

void StoreBE64(uint8_t* base, uint32_t addr, uint64_t v) {
  const uint64_t be = std::byteswap(v);
  std::memcpy(base + addr, &be, 8);
}

uint32_t LoadBE32(const uint8_t* base, uint32_t addr) {
  uint32_t v;
  std::memcpy(&v, base + addr, 4);
  return std::byteswap(v);
}

uint64_t LoadBE64(const uint8_t* base, uint32_t addr) {
  uint64_t v;
  std::memcpy(&v, base + addr, 8);
  return std::byteswap(v);
}

void ResetHarness(std::vector<uint8_t>& mem, PPCContext& ctx) {
  std::fill(mem.begin(), mem.end(), 0);
  ctx = {};
  nd::g_tracker_initialized = true;
  nd::g_allow_draw = true;
  nd::g_draw_calls = 0;
  nd::g_last_draw = {};
  nd::g_flush_calls = 0;
  nd::g_last_flush_vs = 0;
  nd::g_last_flush_ps = 0;
  if (IsInTiling()) NoteTilingEnd();
  SetDirectEnabled(true);
}

void TestSetTexture() {
  std::vector<uint8_t> mem(256 * 1024, 0);
  PPCContext ctx{};
  ResetHarness(mem, ctx);

  constexpr uint32_t kDev = 0x10000;
  constexpr uint32_t kOldTex = 0x20000;
  constexpr uint32_t kNewTex = 0x22000;

  // Bind new texture over old_tex with fence == 0 -> must fall back.
  StoreBE32(mem.data(), kDev + D::kTextures + 4 * 1, kOldTex);
  StoreBE32(mem.data(), kDev + D::kFenceCounter, 0);
  ctx.r3.u64 = kDev;
  ctx.r4.u64 = 1;
  ctx.r5.u64 = kNewTex;
  ctx.r6.u64 = 0x40000000ULL;
  assert(!TryDirectSetTexture(ctx, mem.data()));
  assert(LoadBE32(mem.data(), kDev + D::kTextures + 4 * 1) == kOldTex);

  // With non-zero fence: must succeed, stamp old_tex+8, merge fetch words, update dirty + kTextures.
  StoreBE32(mem.data(), kDev + D::kFenceCounter, 0x1234u);
  const Fetch old_fetch{0x3ffc00u, 0x800u, 0u, 0x7ff80000u, 0x40000000u, 0xffu};
  const Fetch desc{2u, 0x10004000u, 42u, 7u, 0x3c0u, 0x10010000u};
  for (unsigned i = 0; i < 6; ++i) {
    StoreBE32(mem.data(), kDev + D::kFetchConstants + 24 * 1 + 4 * i, old_fetch[i]);
    StoreBE32(mem.data(), kNewTex + 28 + 4 * i, desc[i]);
  }
  mem[kDev + 12126 + 1] = 2;
  mem[kDev + 12152 + 1] = 8;
  assert(TryDirectSetTexture(ctx, mem.data()));
  assert(LoadBE32(mem.data(), kDev + D::kTextures + 4 * 1) == kNewTex);
  assert(LoadBE32(mem.data(), kOldTex + 8) == 0x1234u);
  assert(LoadBE64(mem.data(), kDev + D::kGroupDirty1) == 0x40000000ULL);
  const Fetch expected = BindTexture(old_fetch, desc, 2, 8);
  for (unsigned i = 0; i < 6; ++i) {
    assert(LoadBE32(mem.data(), kDev + D::kFetchConstants + 24 * 1 + 4 * i) == expected[i]);
  }

  // An identical bind preserves unrelated pending work and stamps the fence.
  StoreBE64(mem.data(), kDev + D::kGroupDirty1, 8);
  assert(TryDirectSetTexture(ctx, mem.data()));
  assert(LoadBE64(mem.data(), kDev + D::kGroupDirty1) == 8);
  assert(LoadBE32(mem.data(), kNewTex + 8) == 0x1234u);
  mem[kDev + 12126 + 1] = 4;
  mem[kDev + 12152 + 1] = 6;
  const Fetch changed = BindTexture(expected, desc, 4, 6);
  assert(changed != expected);
  assert(TryDirectSetTexture(ctx, mem.data()));
  assert(LoadBE64(mem.data(), kDev + D::kGroupDirty1) == 0x40000008ULL);
  for (unsigned i = 0; i < 6; ++i)
    assert(LoadBE32(mem.data(), kDev + D::kFetchConstants + 24 + 4 * i) == changed[i]);

  // Null texture clears low 2 bits of fetch[0], clears kTextures[1], stamps old kNewTex.
  ctx.r5.u64 = 0;
  StoreBE64(mem.data(), kDev + D::kGroupDirty1, 0);
  assert(TryDirectSetTexture(ctx, mem.data()));
  assert(LoadBE32(mem.data(), kDev + D::kTextures + 4 * 1) == 0u);
  assert(LoadBE32(mem.data(), kNewTex + 8) == 0x1234u);
  assert(LoadBE32(mem.data(), kDev + D::kFetchConstants + 24 * 1) == (expected[0] & ~3u));
  assert(LoadBE64(mem.data(), kDev + D::kGroupDirty1) == 0u);
}

void TestSetStreamSourceAndIndices() {
  std::vector<uint8_t> mem(256 * 1024, 0);
  PPCContext ctx{};
  ResetHarness(mem, ctx);

  constexpr uint32_t kDev = 0x10000;
  constexpr uint32_t kOldVb = 0x20000;
  constexpr uint32_t kVb = 0x21000;
  constexpr uint32_t kIb = 0x24000;

  StoreBE32(mem.data(), kDev + D::kFenceCounter, 0x42u);
  StoreBE32(mem.data(), kDev + D::kVertexBuffers, kOldVb);
  StoreBE32(mem.data(), kVb + 24, 0x04000000u);
  StoreBE32(mem.data(), kVb + 28, 4096u);
  mem[kDev + 12008 + 0] = 8;  // decl stride 32 bytes (8 dwords)

  ctx.r3.u64 = kDev;
  ctx.r4.u64 = 0;       // stream 0
  ctx.r5.u64 = kVb;     // vb
  ctx.r6.u64 = 256;     // offset
  ctx.r7.u64 = 48;      // stride mismatch (12 dwords != 8)
  ctx.r8.u64 = 1ULL;    // dirty bit
  assert(TryDirectSetStreamSource(ctx, mem.data()));
  assert(LoadBE32(mem.data(), kOldVb + 8) == 0x42u);
  assert(LoadBE32(mem.data(), kDev + D::kVertexBuffers) == kVb);
  assert(mem[kDev + D::kVertexBufferStrides] == 12);
  assert(LoadBE32(mem.data(), kDev + D::kFetchConstants + 4 * 190) == 0x04000100u);
  assert(LoadBE32(mem.data(), kDev + D::kFetchConstants + 4 * 191) == 3840u);
  assert(LoadBE64(mem.data(), kDev + D::kGroupDirty1) == 1ULL);
  assert(LoadBE64(mem.data(), kDev + D::kGroupDirty0) == 0x80000ULL);

  StoreBE64(mem.data(), kDev + D::kGroupDirty1, 0);
  assert(TryDirectSetStreamSource(ctx, mem.data()));
  assert(LoadBE64(mem.data(), kDev + D::kGroupDirty1) == 0);
  assert(LoadBE32(mem.data(), kVb + 8) == 0x42u);
  StoreBE32(mem.data(), kVb + 28, 8192u);
  assert(TryDirectSetStreamSource(ctx, mem.data()));
  assert(LoadBE64(mem.data(), kDev + D::kGroupDirty1) == 1);
  assert(LoadBE32(mem.data(), kDev + D::kFetchConstants + 4 * 191) == 7936u);

  // SetIndices
  ctx.r3.u64 = kDev;
  ctx.r4.u64 = kIb;
  assert(TryDirectSetIndices(ctx, mem.data()));
  assert(LoadBE32(mem.data(), kDev + D::kIndexBuffer) == kIb);
  assert(TryDirectSetIndices(ctx, mem.data()));
  assert(LoadBE32(mem.data(), kIb + 8) == 0x42u);
}

void TestConstantUploadGeneral() {
  std::vector<uint8_t> mem(256 * 1024, 0);
  PPCContext ctx{};
  ResetHarness(mem, ctx);

  constexpr uint32_t kDev = 0x10000;
  constexpr uint32_t kSrc = 0x20004;  // intentionally unaligned (4-byte, not 16-byte)
  for (uint32_t i = 0; i < 12; ++i) StoreBE32(mem.data(), kSrc + 4 * i, 0x3F800000u + i);

  ctx.r3.u64 = kDev;
  ctx.r4.u64 = 5;     // start index 5
  ctx.r5.u64 = kSrc;
  ctx.r6.u64 = 3;     // count 3 (rejected by aligned 1/4 fast path)
  ctx.r7.u64 = 0xC000000000000000ULL;
  assert(TryDirectConstantUpload(true, ctx, mem.data()));
  assert(LoadBE64(mem.data(), kDev + D::kPsConstantsDirty) == 0xC000000000000000ULL);
  for (uint32_t i = 0; i < 12; ++i) {
    assert(LoadBE32(mem.data(), kDev + D::kPsFloatConstants + 5 * 16 + 4 * i) == 0x3F800000u + i);
  }
}

void TestDirectDrawAndGuards() {
  std::vector<uint8_t> mem(256 * 1024, 0);
  PPCContext ctx{};
  ResetHarness(mem, ctx);

  constexpr uint32_t kDev = 0x10000;
  constexpr uint32_t kIb = 0x24000;
  constexpr uint32_t kInlineSrc = 0x28000;
  StoreBE32(mem.data(), kDev + D::kIndexBuffer, kIb);
  StoreBE32(mem.data(), kIb + 0, 0x40000000u);   // 16-bit IB flags
  StoreBE32(mem.data(), kIb + 24, 0x05008000u);  // physical-maskable address
  StoreBE64(mem.data(), kDev + D::kVsConstantsDirty, 0x8000000000000000ULL);
  StoreBE64(mem.data(), kDev + D::kGroupDirty1, 0x40000001ULL);

  // 1. Indexed draw hit
  ctx.r3.u64 = kDev;
  ctx.r4.u64 = 4;   // triangle list
  ctx.r5.u64 = 10;  // base vertex
  ctx.r6.u64 = 2;   // start index
  ctx.r7.u64 = 30;  // index count
  assert(TryDirectDraw(Call::kDrawIndexedVertices, ctx, mem.data()));
  assert(nd::g_draw_calls == 1);
  assert(nd::g_last_draw.indexed);
  assert(nd::g_last_draw.dma_base == 0x05008004u);
  assert(nd::g_last_draw.dma_size == 0x8000001eu);
  assert(nd::g_last_draw.draw_initiator == 0x001e0004u);
  assert(nd::g_last_draw.indx_offset == 10u);
  assert(nd::g_last_draw.sync_shadow);  // initial direct draw after reset/init syncs shadow
  assert(LoadBE64(mem.data(), kDev + D::kVsConstantsDirty) == 0);
  assert(LoadBE64(mem.data(), kDev + D::kGroupDirty1) == 0);

  // 2. Subsequent DrawVertices hit with zero dirty scalars clears sync_shadow
  ctx.r4.u64 = 6;
  ctx.r5.u64 = 3;
  ctx.r6.u64 = 12;
  assert(TryDirectDraw(Call::kDrawVertices, ctx, mem.data()));
  assert(nd::g_draw_calls == 2);
  assert(!nd::g_last_draw.indexed);
  assert(!nd::g_last_draw.sync_shadow);
  assert(nd::g_last_draw.draw_initiator == 0x000c0086u);

  // 3. DrawVerticesUP hit when stride matches decl stride0
  mem[kDev + 12008] = 8;  // 32 bytes / 4
  for (uint32_t i = 0; i < 64; ++i) mem[kInlineSrc + i] = uint8_t(i + 1);
  ctx.r4.u64 = 4;
  ctx.r5.u64 = 2;
  ctx.r6.u64 = kInlineSrc;
  ctx.r7.u64 = 32;
  assert(TryDirectDraw(Call::kDrawVerticesUP, ctx, mem.data()));
  assert(nd::g_last_draw.has_inline);
  assert(nd::g_last_draw.inline_bytes == 64);
  assert(nd::g_last_draw.inline_phys_addr == 0x1FE00000u);
  assert(std::memcmp(nd::g_last_draw.inline_src, mem.data() + kInlineSrc, 64) == 0);
  assert(LoadBE64(mem.data(), kDev + D::kGroupDirty1) == 1ULL);

  // Subsequent DrawVertices must see group1_dirty == 1ULL (slot 31 refreshed) and clear it.
  ctx.r5.u64 = 0;
  ctx.r6.u64 = 3;
  assert(TryDirectDraw(Call::kDrawVertices, ctx, mem.data()));
  assert(nd::g_last_draw.group1_dirty == 1ULL);
  assert(LoadBE64(mem.data(), kDev + D::kGroupDirty1) == 0ULL);

  // 4. DrawVerticesUP invalid stride (non-4-byte-multiple) falls back AND triggers float pre-flush
  StoreBE64(mem.data(), kDev + D::kPsConstantsDirty, 0x1234ULL);
  ctx.r6.u64 = kInlineSrc;
  ctx.r7.u64 = 26;
  assert(!TryDirectDraw(Call::kDrawVerticesUP, ctx, mem.data()));
  assert(nd::g_flush_calls == 1);
  assert(nd::g_last_flush_ps == 0x1234ULL);
  assert(LoadBE64(mem.data(), kDev + D::kPsConstantsDirty) == 0);

  // 5. Shader guard (0x1E0000) falls back & pre-flushes VS floats
  StoreBE64(mem.data(), kDev + D::kGroupDirty0, 0x020000ULL);
  StoreBE64(mem.data(), kDev + D::kVsConstantsDirty, 0xF000ULL);
  ctx.r4.u64 = 4;
  ctx.r5.u64 = 0;
  ctx.r6.u64 = 0;
  ctx.r7.u64 = 6;
  assert(!TryDirectDraw(Call::kDrawIndexedVertices, ctx, mem.data()));
  assert(nd::g_flush_calls == 2);
  assert(nd::g_last_flush_vs == 0xF000ULL);

  // 6. Tiling mask guard (dev[40]) and clip mask guard (63 << 49) fall back,
  //    while draws inside BeginTiling..EndTiling run directly with sync_shadow at boundaries.
  StoreBE64(mem.data(), kDev + D::kGroupDirty0, 0x10ULL);
  StoreBE64(mem.data(), kDev + 40, 0x10ULL);
  assert(!TryDirectDraw(Call::kDrawIndexedVertices, ctx, mem.data()));
  StoreBE64(mem.data(), kDev + D::kGroupDirty0, 0);
  StoreBE64(mem.data(), kDev + 40, 0);
  StoreBE64(mem.data(), kDev + D::kGroupDirty2, 1ULL << 50);
  assert(!TryDirectDraw(Call::kDrawIndexedVertices, ctx, mem.data()));
  StoreBE64(mem.data(), kDev + D::kGroupDirty2, 0);
  NoteTilingBegin();
  assert(TryDirectDraw(Call::kDrawIndexedVertices, ctx, mem.data()));
  assert(nd::g_last_draw.sync_shadow);
  NoteTilingEnd();
  assert(TryDirectDraw(Call::kDrawIndexedVertices, ctx, mem.data()));
  assert(nd::g_last_draw.sync_shadow);
}

struct CollidingHash {
  static inline int calls = 0;
  size_t operator()(int) const { ++calls; return 3; }
};

void TestFlatCache() {
  ShaderFlushCache<int, int, CollidingHash, 4> cache;
  for (int i = 1; i <= 4; ++i) assert(cache.insert(i, i * 10));
  assert(!cache.insert(5, 50) && !cache.find(5));
  assert(!cache.insert(2, 99));
  for (int i = 1; i <= 4; ++i) {
    assert(*cache.find(i) == i * 10);
    const int before = CollidingHash::calls;
    assert(*cache.find(i) == i * 10 && CollidingHash::calls == before);
  }
  cache.clear();
  assert(!cache.find(4) && !cache.find(1));
  assert(cache.insert(4, 99) && *cache.find(4) == 99);
}

void TestShaderFlushCache() {
  std::vector<uint8_t> mem(256 * 1024, 0);
  PPCContext ctx{};
  ResetHarness(mem, ctx);

  constexpr uint32_t kDev = 0x10000;
  constexpr uint32_t kIb = 0x24000;
  constexpr uint32_t kVs = 0x26000;
  constexpr uint32_t kPs = 0x27000;
  constexpr uint32_t kPs2 = 0x27800;
  constexpr uint32_t kVDecl = 0x28000;
  static const int kFakeVsProg = 1;
  static const int kFakePsProg = 2;

  auto setup_pre_state = [&](uint32_t ps_addr) {
    StoreBE32(mem.data(), kDev + D::kIndexBuffer, kIb);
    StoreBE32(mem.data(), kIb + 0, 0x40000000u);
    StoreBE32(mem.data(), kIb + 24, 0x05008000u);
    StoreBE32(mem.data(), kDev + D::kVertexShader, kVs);
    StoreBE32(mem.data(), kDev + D::kPixelShader, ps_addr);
    StoreBE32(mem.data(), kDev + 11992, kVDecl);
    StoreBE32(mem.data(), kDev + D::kRenderTargets, 0x29000u);
    StoreBE32(mem.data(), kDev + 12876, 0x11111111u);
    StoreBE32(mem.data(), kDev + 10560, 0x00000001u);
    StoreBE64(mem.data(), kDev + D::kGroupDirty0, 0x180000ULL);
    StoreBE64(mem.data(), kDev + D::kVsConstantsDirty, 0x0F00ULL);
  };

  nd::g_tracker_epoch = 7;
  nd::g_mock_learned = {
      &kFakeVsProg,
      &kFakePsProg,
      0x21801111u,
      0x21812222u,
      0x21823333u,
      {{0x4004u, 0xdeadbeefu}, {0x4408u, 0xcafebabeu}},
  };

  setup_pre_state(kPs);
  ctx.r3.u64 = kDev;
  ctx.r4.u64 = 4;
  ctx.r5.u64 = 0;
  ctx.r6.u64 = 0;
  ctx.r7.u64 = 12;

  // 1. Cold miss: falls back, pre-flushes floats, arms learn.
  assert(!TryDirectDraw(Call::kDrawIndexedVertices, ctx, mem.data()));
  assert(nd::g_flush_calls == 1);

  // Simulate post-XDK flush guest mutations, then FinishDirectDrawFallback learns entry.
  StoreBE32(mem.data(), kDev + 10372, 0xA0001037u);
  StoreBE32(mem.data(), kDev + 10528, 0xA0001052u);
  StoreBE32(mem.data(), kDev + 10532, 0xA0001053u);
  StoreBE32(mem.data(), kDev + 10536, 0xA0001054u);
  StoreBE32(mem.data(), kDev + 10560, 0xA0001056u);
  StoreBE32(mem.data(), kDev + 10580, 0xA0001058u);
  StoreBE32(mem.data(), kDev + 12876, kPs);
  mem[kDev + 10941] = 0x22;
  mem[kDev + 10942] = 0x44;
  mem[kDev + 10943] = 0x66;
  StoreBE64(mem.data(), kDev + 12008, 0x0102030405060708ULL);
  StoreBE64(mem.data(), kDev + 12016, 0x1112131415161718ULL);
  FinishDirectDrawFallback(Call::kDrawIndexedVertices, kDev, mem.data());

  // 2. Restore pre-flush state -> warm HIT must replay guest mutations & emit override directly!
  std::memset(mem.data() + kDev + 12008, 0, 16);
  mem[kDev + 10941] = mem[kDev + 10942] = mem[kDev + 10943] = 0;
  StoreBE32(mem.data(), kDev + 10372, 0);
  StoreBE32(mem.data(), kDev + 10528, 0);
  StoreBE32(mem.data(), kDev + 10532, 0);
  StoreBE32(mem.data(), kDev + 10580, 0);
  setup_pre_state(kPs);
  nd::g_draw_calls = 0;
  assert(TryDirectDraw(Call::kDrawIndexedVertices, ctx, mem.data()));
  assert(nd::g_draw_calls == 1);
  assert(nd::g_last_draw.has_shader_override);
  assert(nd::g_last_draw.vs_program == &kFakeVsProg);
  assert(nd::g_last_draw.ps_program == &kFakePsProg);
  assert(nd::g_last_draw.sq_2180 == 0x21801111u);
  assert(nd::g_last_draw.sq_2181 == 0x21812222u);
  assert(nd::g_last_draw.sq_2182 == 0x21823333u);
  assert(nd::g_last_draw.shader_load_count == 2);
  assert(nd::g_last_draw.shader_loads[1].first == 0x4408u);
  assert(nd::g_last_draw.shader_loads[1].second == 0xcafebabeu);
  assert(LoadBE32(mem.data(), kDev + 10372) == 0xA0001037u);
  assert(LoadBE32(mem.data(), kDev + 10560) == 0xA0001056u);
  assert(LoadBE32(mem.data(), kDev + 12876) == kPs);
  assert(mem[kDev + 10941] == 0x22 && mem[kDev + 10942] == 0x44 && mem[kDev + 10943] == 0x66);
  assert(LoadBE64(mem.data(), kDev + 12008) == 0x0102030405060708ULL);
  assert(LoadBE64(mem.data(), kDev + 12016) == 0x1112131415161718ULL);
  assert(LoadBE64(mem.data(), kDev + D::kGroupDirty0) == 0ULL);

  // 3. Changing PS or epoch misses cleanly.
  setup_pre_state(kPs2);
  assert(!TryDirectDraw(Call::kDrawIndexedVertices, ctx, mem.data()));
  setup_pre_state(kPs);
  ++nd::g_tracker_epoch;
  assert(!TryDirectDraw(Call::kDrawIndexedVertices, ctx, mem.data()));

  // 4. Dirty-stack-frame hit test: must not depend on stack padding bytes.
  auto learn_and_dirty_hit = [&]() {
    setup_pre_state(kPs);
    assert(!TryDirectDraw(Call::kDrawIndexedVertices, ctx, mem.data()));
    StoreBE32(mem.data(), kDev + 12876, kPs);
    FinishDirectDrawFallback(Call::kDrawIndexedVertices, kDev, mem.data());

    auto dirty_call = [&]<uint8_t Fill>() {
      volatile uint8_t stack_junk[256];
      for (size_t i = 0; i < sizeof(stack_junk); ++i) stack_junk[i] = Fill;
      (void)stack_junk[0];
      setup_pre_state(kPs);
      return TryDirectDraw(Call::kDrawIndexedVertices, ctx, mem.data());
    };
    auto call_a5 = [&dirty_call]() __attribute__((noinline)) { return dirty_call.template operator()<0xA5>(); };
    auto call_5a = [&dirty_call]() __attribute__((noinline)) { return dirty_call.template operator()<0x5A>(); };
    assert(call_a5());
    assert(call_5a());
  };
  learn_and_dirty_hit();

  // 5. DrawVerticesUP stride-mismatch shader-cache learn & hit test.
  constexpr uint32_t kInlineSrc = 0x2A000;
  for (uint32_t i = 0; i < 64; ++i) mem[kInlineSrc + i] = uint8_t(i + 3);
  mem[kDev + 12008] = 8;
  mem[kDev + D::kVertexBufferStrides] = 8;
  StoreBE64(mem.data(), kDev + D::kGroupDirty0, 0);
  StoreBE64(mem.data(), kDev + D::kGroupDirty1, 1ULL);
  StoreBE32(mem.data(), kDev + D::kVertexShader, kVs);
  StoreBE32(mem.data(), kDev + D::kPixelShader, kPs);
  StoreBE32(mem.data(), kDev + 12876, 0x11111111u);

  ctx.r3.u64 = kDev;
  ctx.r4.u64 = 4;
  ctx.r5.u64 = 2;
  ctx.r6.u64 = kInlineSrc;
  ctx.r7.u64 = 24;  // up_stride_dw = 6 != 8

  // First call misses shader cache (NOT fallback_other) and arms learning.
  assert(!TryDirectDraw(Call::kDrawVerticesUP, ctx, mem.data()));
  // Simulate sub_82480670 flushed stride 6 to dev+12008 while dev+12704 stayed 8.
  mem[kDev + 12008] = 6;
  StoreBE32(mem.data(), kDev + 12876, kPs);
  FinishDirectDrawFallback(Call::kDrawVerticesUP, kDev, mem.data());

  // Restore pre-call dev+12008 = 8, g0 = 0, g1 = 1ULL -> must hit directly!
  mem[kDev + 12008] = 8;
  StoreBE64(mem.data(), kDev + D::kGroupDirty0, 0);
  StoreBE64(mem.data(), kDev + D::kGroupDirty1, 1ULL);
  StoreBE32(mem.data(), kDev + 12876, 0x11111111u);
  nd::g_draw_calls = 0;
  assert(TryDirectDraw(Call::kDrawVerticesUP, ctx, mem.data()));
  assert(nd::g_draw_calls == 1);
  assert(nd::g_last_draw.has_shader_override);
  assert(nd::g_last_draw.has_inline);
  assert(nd::g_last_draw.group1_dirty == 0ULL);
  assert(mem[kDev + 12008] == 6);
  assert(mem[kDev + D::kVertexBufferStrides] == 8);
  assert(LoadBE64(mem.data(), kDev + D::kGroupDirty1) == 1ULL);
}

}  // namespace

int main() {
  TestSetTexture();
  TestSetStreamSourceAndIndices();
  TestConstantUploadGeneral();
  TestDirectDrawAndGuards();
  TestFlatCache();
  TestShaderFlushCache();
  std::puts("PASS d3d9-direct-test");
  return 0;
}
