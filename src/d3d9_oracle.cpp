// Read-only producer-side differential observer. Never publishes a command or
// modifies the tracker, guest memory, fences, or executor register file.
#include "d3d9_oracle.h"
#include "d3d9_prediction.h"
#include "native_x_renderer_ben10.h"
#include "commands.h"
#include "renderer.h"

#include <algorithm>
#include <bitset>
#include <cstdio>
#include <cstdlib>
#include <memory>

namespace cosmic_destruct::d3d9 {
using D = Ben10DeviceOffsets;
using native_x_renderer::Call;
using native_x_renderer::Command;
bool enabled = false;

namespace {
struct Memory {
  uint8_t* base;
  uint32_t dev;
  const uint8_t* ptr(uint32_t va) const { return rex::memory::GuestPtr<const uint8_t*>(base, va); }
  uint32_t word(uint32_t va) const { return ReadGuestU32(base, va); }
  uint32_t at(uint32_t offset) const { return word(dev + offset); }
  uint8_t byte(uint32_t offset) const { return *ptr(dev + offset); }
  uint64_t mask(uint32_t offset) const { return (uint64_t(at(offset)) << 32) | at(offset + 4); }
  void copy(uint32_t* out, uint32_t address, size_t count) const {
    const auto* bytes = ptr(address);
    for (size_t i = 0; i < count; ++i) {
      uint32_t v;
      std::memcpy(&v, bytes + i * 4, 4);
      out[i] = std::byteswap(v);
    }
  }
};

struct Binding {
  uint32_t value = 0;
  bool known = false;
  void set(uint32_t v) { value = v; known = true; }
};

// Input evidence is local to the thread making the XDK call. A new device
// starts with its own shadows, never predictions from the preceding device.
struct Inputs {
  uint32_t device = 0;
  uint64_t dirty[3]{};
  uint32_t program_flags = 0;
  unsigned texture_checks = 0, texture_errors = 0;
  uint32_t texture_field = 0, texture_expected = 0, texture_observed = 0;
  Binding ib, vs, ps, declaration, vb[16], textures[26];
  Binding state[192];
  uint32_t constants[2048]{};
  std::bitset<512> written;
  bool draw_pending = false;
};
thread_local Inputs inputs;

enum Category { Scalar, VS, PS, BoolLoop, FetchBank, Draw, Index, Stream, Texture, Shader,
                Surface, Inline, Coverage, Categories };
constexpr const char* names[] = {"scalar","vs","ps","bool_loop","fetch","draw","index","stream",
                                 "texture","shader","surface","inline","coverage"};
struct Counts {
  unsigned draws = 0, indexed = 0, up = 0, bad = 0;
  unsigned mismatches[Categories]{};
  unsigned comparisons[Categories]{};
};

struct Oracle {
  FILE* log = nullptr;
  uint32_t frame = 0, device = 0;
  Counts stats;
  uint32_t predicted[0x5003]{}, actual[0x5003]{};
  unsigned samples[Categories]{};
  unsigned failures = 0;
  const uint32_t* args = nullptr;

  void check(Category cat, uint32_t field, uint32_t expected, uint32_t observed) {
    ++stats.comparisons[cat];
    if (expected == observed) return;
    ++stats.mismatches[cat];
    ++failures;
    if (samples[cat]++ < 12) {
      std::fprintf(log, "{\"mismatch\":\"%s\",\"frame\":%u,\"draw\":%u,\"field\":%u,"
                   "\"expected\":%u,\"actual\":%u,\"args\":[%u,%u,%u,%u,%u]}\n",
                   names[cat], frame, stats.draws, field, expected, observed,
                   args[0], args[1], args[2], args[3], args[4]);
    }
  }

  void range(Category cat, uint32_t reg, unsigned n) {
    if (!std::memcmp(predicted + reg, actual + reg, n * 4)) {
      stats.comparisons[cat] += n;
      return;
    }
    for (unsigned i = 0; i < n; ++i) check(cat, reg + i, predicted[reg+i], actual[reg+i]);
  }

  void present() {
    std::fprintf(log, "{\"frame\":%u,\"draws\":%u,\"indexed\":%u,\"up\":%u,\"bad_draws\":%u",
                 frame++, stats.draws, stats.indexed, stats.up, stats.bad);
    for (unsigned i = 0; i < Categories; ++i)
      std::fprintf(log, ",\"%s\":[%u,%u]", names[i], stats.comparisons[i], stats.mismatches[i]);
    std::fputs("}\n", log);
    if (std::fflush(log) != 0) std::abort();
    stats = {};
  }

  void bindings(const Memory& mem, const Command& c) {
    auto binding = [&](Category cat, uint32_t offset, Binding& b) {
      if (b.known) check(cat, offset, b.value, mem.at(offset));
    };
    binding(Index, D::kIndexBuffer, inputs.ib);
    binding(Shader, D::kVertexShader, inputs.vs);
    binding(Shader, D::kPixelShader, inputs.ps);
    binding(Shader, 11992, inputs.declaration);
    for (unsigned i = 0; i < 16; ++i)
      binding(Stream, D::kVertexBuffers + i * 4, inputs.vb[i]);
    for (unsigned i = 0; i < 26; ++i)
      binding(Texture, D::kTextures + i * 4, inputs.textures[i]);
    for (unsigned i = 0; i < 5; ++i) {
      const auto object = mem.at(D::kRenderTargets + i * 4);
      const auto& surface = c.surfaces[i];
      check(Surface, i, object, surface.object);
      if (!object) continue;
      check(Surface, 10+i, mem.word(object + 24), surface.surface_info);
      check(Surface, 20+i, mem.word(object + 28), surface.info);
      const auto size = mem.word(object + 36);
      check(Surface, 30+i, (size >> 18) + 1, surface.width);
      check(Surface, 40+i, ((size >> 3) & 0x7fff) + 1, surface.height);
    }
  }

  // Independently decode the XDK shader literal table (8248DF00). Literal
  // groups overwrite the float bank after the ordinary dirty-group upload.
  void literals(const Memory& mem, uint32_t shader, bool pixel) {
    if (!shader) return;
    const auto header = shader + (pixel ? 40 : 872);
    const uint32_t relative = mem.word(header + 20);
    if (!relative) return;
    const uint32_t table = header + relative;
    const uint32_t bytes = mem.word(table + 16);
    const uint32_t data = mem.word(shader + (pixel ? 24 : 32));
    if (bytes > 0x10000 || (bytes & 3)) {
      check(Coverage, 3, 0, bytes);
      return;
    }
    for (unsigned i = 0; i < bytes; i += 8) {
      const auto run = mem.word(table + 20 + i);
      const auto first = (run >> 16) * 4;
      const auto count = run & 65535;
      // A zero count is a four-byte terminator without an address.
      if (!count) break;
      if (bytes - i < 8) {
        check(Coverage, 5, 0, run);
        return;
      }
      const auto physical = Physical(data + mem.word(table + 24 + i));
      if (first + count > 2048 || physical > 0x20000000u - count * 4) {
        check(Coverage, 4, 0, run);
        continue;
      }
      const auto* src = mem.base + 0x100000000ull + physical;
      for (unsigned k = 0; k < count; ++k) {
        uint32_t word;
        std::memcpy(&word, src + k * 4, 4);
        predicted[0x4000 + first + k] = std::byteswap(word);
      }
    }
  }

  void predict(const Memory& mem, const Command& c) {
    // The unhooked XDK render-state leaves write the device directly. Read
    // every group in oracle mode, including the shader-generated SQ words.
    for (const auto& g : GetBen10Profile().device.register_groups) {
      if (g.count && g.first_register != 0x4900)
        mem.copy(predicted + g.first_register, mem.dev + g.offset, g.count);
    }
    mem.copy(predicted + 0x2388, mem.dev + 10272, 24);
    mem.copy(predicted + 0x4900, mem.dev + D::kBoolLoopConstants, 40);
    const bool init = device != mem.dev;
    device = mem.dev;
    for (unsigned stage = 0; stage < 2; ++stage) {
      const uint32_t offset = stage ? D::kPsFloatConstants : D::kVsFloatConstants;
      for (uint64_t dirty = init ? UINT64_MAX : inputs.dirty[stage]; dirty;) {
        const auto group = std::countl_zero(dirty);
        dirty &= ~(1ull << (63 - group));
        auto* dst = predicted + 0x4000 + stage * 1024 + group * 16;
        mem.copy(dst, mem.dev + offset + group * 64, 16);
        for (unsigned i = 0; i < 4; ++i) {
          const auto vector = stage * 256 + group * 4 + i;
          if (inputs.written[vector])
            std::copy_n(inputs.constants + vector * 4, 4, dst + i * 4);
        }
      }
    }
    inputs.written.reset();
    if (inputs.program_flags & 0x100000) literals(mem, mem.at(D::kPixelShader), true);
    if (inputs.program_flags & 0x080000) literals(mem, mem.at(D::kVertexShader), false);
    // 8248D208 emits slots from the low half. The high half can also
    // force a shadow refresh via the title profile's fetch_dirty_slot0_bit.
    const uint32_t mask = uint32_t(inputs.dirty[2] | (inputs.dirty[2] >> 32));
    for (uint32_t m = init ? UINT32_MAX : mask; m;) {
      const auto slot = std::countl_zero(m);
      m &= ~(0x80000000u >> slot);
      mem.copy(predicted + 0x4800 + slot * 6, mem.dev + D::kFetchConstants + slot * 24, 6);
    }
    stats.comparisons[Texture] += inputs.texture_checks;
    if (inputs.texture_errors) {
      --stats.comparisons[Texture];
      check(Texture, inputs.texture_field, inputs.texture_expected, inputs.texture_observed);
      stats.mismatches[Texture] += inputs.texture_errors - 1;
    }
    inputs.texture_checks = inputs.texture_errors = 0;
    for (unsigned i = 158; i < 192; ++i) {
      auto& word = inputs.state[i];
      if (!word.known) continue;
      check(Stream, 0x4800+i, word.value, mem.at(D::kFetchConstants+i*4));
      word.known = false;
    }
    const bool indexed = c.call == Call::kDrawIndexedVertices;
    const bool up = c.call == Call::kDrawVerticesUP;
    const uint32_t count = args[indexed ? 4 : up ? 2 : 3];
    check(Coverage, 1, 1, count <= 65535);
    DrawWords draw = Vertices(args[1], up ? 0 : args[2], count);
    if (indexed) {
      ++stats.indexed;
      const auto ib = mem.at(D::kIndexBuffer);
      check(Coverage, 2, 1, ib != 0);
      if (ib) draw = Indexed(args[1], args[2], args[3], count, mem.word(ib), mem.word(ib + 24));
      predicted[0x21fa] = draw.dma_base;
      predicted[0x21fb] = draw.dma_size;
    }
    if (up) {
      ++stats.up;
      const uint64_t bytes = uint64_t(count) * args[4];
      const auto fetch = InlineFetch(mem.at(13656), uint32_t(bytes));
      std::copy(fetch.begin(), fetch.end(), predicted + 0x48ba);
      check(Inline, 0, 1, c.copy_count);
      if (c.copy_count) {
        const auto& copy = c.copies[0];
        check(Inline, 1, fetch[4] & ~3u, copy.address);
        check(Inline, 2, uint32_t(bytes), copy.size);
        const bool valid = args[3] && bytes <= (1u << 20) && copy.offset <= c.data.size() &&
                           bytes <= c.data.size() - copy.offset;
        check(Inline, 3, 1, valid && !std::memcmp(c.data.data()+copy.offset, mem.ptr(args[3]), bytes));
      }
    }
    predicted[0x2102] = draw.offset;
    predicted[0x21fc] = draw.initiator;
  }

  void observe(const Command& c, const uint8_t* base, const uint32_t* a,
               const native_x_renderer::TrackedCall* tracked) {
    native_x_renderer::ApplyRecord(c.registers.data(), c.registers.size(), actual);
    if (c.type == Command::Type::kPresent) { present(); return; }
    args = a;
    const auto before = failures;
    ++stats.draws;
    const Memory mem{const_cast<uint8_t*>(base), a[0]};
    check(Coverage, 0, 1, inputs.draw_pending && inputs.device == mem.dev && tracked &&
          tracked->scan && tracked->scan->complete && tracked->scan->draws == 1);
    inputs.draw_pending = false;
    bindings(mem, c);
    predict(mem, c);
    for (const auto& g : GetBen10Profile().device.register_groups)
      if (g.count && g.first_register != 0x4900) range(Scalar, g.first_register, g.count);
    range(Scalar, 0x2388, 24);
    range(VS, 0x4000, 1024);
    range(PS, 0x4400, 1024);
    range(FetchBank, 0x4800, 192);
    range(BoolLoop, 0x4900, 40);
    range(Draw, 0x21fc, 1);
    if (c.call == Call::kDrawIndexedVertices) range(Index, 0x21fa, 2);
    stats.bad += before != failures;
  }
};
Oracle* oracle;
}  // namespace

void TextureCheck::finish() const {
  if (!device || slot >= 26 || device != inputs.device) return;
  const Memory mem{base, device};
  for (unsigned i = slot * 6; i < slot * 6 + 6; ++i) {
    const uint32_t got = mem.at(D::kFetchConstants + i * 4);
    ++inputs.texture_checks;
    if (got != inputs.state[i].value && inputs.texture_errors++ == 0) {
      inputs.texture_field = 0x4800 + i;
      inputs.texture_expected = inputs.state[i].value;
      inputs.texture_observed = got;
    }
  }
}

void Enter(Call call, const PPCContext& ctx, uint8_t* base) {
  const Memory mem{base, ctx.r3.u32};
  if (!mem.dev) return;
  if (inputs.device != mem.dev) {
    inputs = {};
    inputs.device = mem.dev;
  }
  const auto x = ctx.r4.u32, y = ctx.r5.u32, z = ctx.r6.u32;
  switch (call) {
    case Call::kDrawIndexedVertices: case Call::kDrawVertices: case Call::kDrawVerticesUP:
      inputs.dirty[0] = mem.mask(0);
      inputs.dirty[1] = mem.mask(8);
      inputs.dirty[2] = mem.mask(24);
      inputs.program_flags = mem.at(20);
      inputs.draw_pending = true;
      break;
    case Call::kSetVertexShaderConstantF: case Call::kSetPixelShaderConstantF:
      if (y && x < 256 && z <= 256-x) {
        const auto first = x + (call == Call::kSetPixelShaderConstantF ? 256 : 0);
        mem.copy(inputs.constants + first * 4, y, 4 * z);
        for (unsigned i = 0; i < z; ++i) inputs.written.set(first+i);
      }
      break;
    case Call::kSetVertexShader: inputs.vs.set(x); break;
    case Call::kSetPixelShader: inputs.ps.set(x); break;
    case Call::kSetVertexDeclaration: inputs.declaration.set(x); break;
    case Call::kSetIndices: inputs.ib.set(x); break;
    case Call::kSetStreamSource:
      if (x < 16) {
        inputs.vb[x].set(y);
        if (y) {
          const auto i = 190 - 2*x;
          inputs.state[i].set(Physical(mem.word(y+24) + z));
          inputs.state[i+1].set(mem.word(y+28) - z);
        }
      }
      break;
    case Call::kSetTexture:
      if (x < 26) {
        inputs.textures[x].set(y);
        Fetch f{}, desc{};
        mem.copy(f.data(), mem.dev + D::kFetchConstants + x*24, 6);
        if (y) {
          mem.copy(desc.data(), y+28, 6);
          f = BindTexture(f, desc, mem.byte(12126+x), mem.byte(12152+x));
        } else f[0] &= ~3u;
        for (unsigned i = 0; i < 6; ++i) inputs.state[6*x+i].set(f[i]);
      }
      break;
    default: break;
  }
}
}  // namespace cosmic_destruct::d3d9

void cosmic_destruct::StartD3D9Oracle(const std::filesystem::path& directory) {
  using namespace d3d9;
  std::filesystem::create_directories(directory);
  static Oracle instance;
  oracle = &instance;
  oracle->log = std::fopen((directory / "d3d9-oracle.jsonl").c_str(), "w");
  if (!oracle->log) std::abort();
  native_x_renderer::renderer::SetCaptureObserver(
      [](const Command& c, const uint8_t* base, const uint32_t* args,
         const native_x_renderer::TrackedCall* tracked) { oracle->observe(c, base, args, tracked); });
  enabled = true;
}
