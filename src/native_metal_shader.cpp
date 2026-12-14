#include "native_metal_shader.h"
#include "native_metal_msl_translator.h"
#include "native_metal_recipes.h"
#include "native_metal_scale.h"
#include "native_metal_settings.h"
#include "native_metal_timing.h"

#include <array>
#include <bit>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <fstream>
#include <map>
#include <memory>
#include <mutex>
#include <tuple>
#include <utility>

#include <rex/bit.h>
#include <rex/string/text.h>
#include <rex/xenos/register.h>
#include <rex/xenos/state.h>
#include "gpu/xenos/draw_state.h"
#include <xxhash.h>

namespace cosmic::metal {

namespace rg = rex::gpu;
namespace reg = rex::xenos::reg;
namespace x = rex::xenos;

namespace {

bool Save(const std::filesystem::path& p, const void* data, size_t n) {
  std::ofstream f(p, std::ios::binary);
  f.write(static_cast<const char*>(data), n);
  return bool(f);
}

struct AnalyzedMslShader : MSLShader {
  using MSLShader::MSLShader;
  std::mutex translation_mutex;
};

using AnalyzedKey = std::tuple<uint64_t, uint32_t, uint32_t>;
std::map<AnalyzedKey, std::shared_ptr<AnalyzedMslShader>> s_analyzed_msl_shaders;
std::mutex s_analyzed_msl_mutex;

std::shared_ptr<AnalyzedMslShader> GetAnalyzedMsl(x::ShaderType type, uint64_t h,
                                                  const std::vector<uint32_t>& be,
                                                  uint32_t render_scale, std::string& e,
                                                  bool evidence) {
  if (be.empty()) return nullptr;
  if (evidence && XXH3_64bits(be.data(), be.size() * sizeof(uint32_t)) != h) {
    e = "guest shader identity mismatch";
    return nullptr;
  }
  {
    std::lock_guard<std::mutex> lock(s_analyzed_msl_mutex);
    auto it = s_analyzed_msl_shaders.find(AnalyzedKey{h, uint32_t(type), render_scale});
    if (it != s_analyzed_msl_shaders.end()) return it->second;
  }
  if (XXH3_64bits(be.data(), be.size() * 4) != h) {
    e = "guest shader identity mismatch";
    return nullptr;
  }
  auto shader = std::make_shared<AnalyzedMslShader>(type, h, be.data(), be.size());
  rex::string::StringBuffer text;
  shader->AnalyzeUcode(text, "");
  if (!shader->IsUcodeAnalyzed()) {
    e = "guest shader analysis failed";
    return nullptr;
  }
  if (shader->GetMemExportEMWritten()) {
    e = "memexport shader unsupported";
    return nullptr;
  }
  std::lock_guard<std::mutex> lock(s_analyzed_msl_mutex);
  auto it = s_analyzed_msl_shaders.find(AnalyzedKey{h, uint32_t(type), render_scale});
  if (it != s_analyzed_msl_shaders.end()) return it->second;
  s_analyzed_msl_shaders[AnalyzedKey{h, uint32_t(type), render_scale}] = shader;
  return shader;
}

MSLShaderTranslator& MslTranslator(uint32_t scale) {
  thread_local MSLShaderTranslator translator;
  translator.SetShaderResolutionScale(RenderScale{scale}.Factor(), RenderScale{scale}.Factor());
  return translator;
}

using ShaderKey = std::tuple<uint64_t, uint64_t, uint64_t, uint64_t, bool, uint32_t>;
std::map<ShaderKey, std::unique_ptr<TranslatedPair>> s_cache;
std::mutex s_cache_mutex;

bool TranslateStageMsl(AnalyzedMslShader& shader, bool pixel, uint64_t modification, uint32_t scale,
                       const std::filesystem::path& dir, bool evidence, TranslatedPair& out,
                       std::string& error) {
  MSLShader::MSLTranslation* stage = nullptr;
  {
    std::lock_guard lock(shader.translation_mutex);
    stage = static_cast<MSLShader::MSLTranslation*>(shader.GetOrCreateTranslation(modification));
    if ((!stage->IsTranslated() && !MslTranslator(scale).TranslateAnalyzedShader(*stage)) ||
        !stage->IsValid()) {
      std::string detail;
      for (const auto& err : stage->GetErrors()) {
        if (!detail.empty()) detail += "; ";
        detail += err.message;
      }
      error = std::string(pixel ? "pixel" : "vertex") + " Xenos->MSL compiler error" +
              (detail.empty() ? "" : (": " + detail));
      return false;
    }
    const auto& constants = shader.GetConstantRegisterMap();
    (pixel ? out.pixel_constants : out.vertex_constants) = constants;
    (pixel ? out.pixel_layout : out.vertex_layout).Build(constants);
    if (!pixel) out.vertex_slots = ActiveVertexSlots(constants);
    (pixel ? out.pixel_textures : out.vertex_textures) = shader.GetTextureBindingsAfterTranslation();
    (pixel ? out.pixel_samplers : out.vertex_samplers) = shader.GetSamplerBindingsAfterTranslation();
    if (pixel) {
      out.pixel_uses_fetches = stage->uses_texture_fetch_words;
    } else if (stage->uses_texture_fetch_words) {
      out.vertex_fetches_bytes = 768;
    } else if (stage->max_vertex_fetch_slot != UINT32_MAX) {
      out.vertex_fetches_bytes = ((stage->max_vertex_fetch_slot + 2) / 2) * 16;
    }
    (pixel ? out.pixel_msl : out.vertex_msl) = stage->GetMslSource();
  }
  const auto& src = pixel ? out.pixel_msl : out.vertex_msl;
  if (evidence && !Save(dir / (pixel ? "pixel.msl" : "vertex.msl"), src.data(), src.size())) {
    error = "shader evidence write failed";
    return false;
  }
  return true;
}

const TranslatedPair* CompilePairMsl(const ShaderKey& key, AnalyzedMslShader& vs,
                                     AnalyzedMslShader* ps, const std::filesystem::path& dir,
                                     std::string& e, bool evidence) {
  const auto& [vh, ph, vmod, pmod, has_ps, render_scale] = key;
  const MslModification vm(vmod), pm(pmod);
  if (evidence) std::filesystem::create_directories(dir);
  auto pair = std::make_unique<TranslatedPair>();
  auto& out = *pair;

  out.is_msl = true;
  out.pixel_present = bool(ps);
  out.pixel_writes_depth = ps && ps->IsDepthWritten();
  out.pixel_early_z_safe = ps && ps->IsImplicitEarlyZWriteAllowed();
  out.interpolators = vm.vertex.interpolator_mask;
  out.vertex_modification = vm.value;
  out.pixel_modification = pm.value;
  if (!TranslateStageMsl(vs, false, vm.value, render_scale, dir, evidence, out, e)) return nullptr;
  if (ps && !TranslateStageMsl(*ps, true, pm.value, render_scale, dir, evidence, out, e))
    return nullptr;
  if (evidence && ps) std::ofstream(dir / "pixel.ucode.txt") << ps->GetUcodeDisassembly();
  if (evidence) {
    std::ofstream(dir / "vertex.ucode.txt") << vs.GetUcodeDisassembly();
    std::ofstream(dir / "translation.txt")
        << std::hex << "vertex_modification=" << out.vertex_modification
        << "\npixel_modification=" << out.pixel_modification
        << "\ninterpolators=" << out.interpolators << "\ndirect_msl=true\n";
  }
  std::lock_guard lock(s_cache_mutex);
  return s_cache.try_emplace(key, std::move(pair)).first->second.get();
}

}  // namespace

void FlushMetalShaderWrites() {}

size_t PreloadMetalShaderLibraries() { return 0; }

bool HasPretranslatedPixelShaders(uint32_t /*scale*/, uint64_t /*program_set*/) { return true; }

void SavePretranslatedPixelShaders(uint32_t /*scale*/, uint64_t /*program_set*/,
                                   const std::vector<uint64_t>& /*library_keys*/) {}

bool PretranslatePixelShader(const std::vector<uint32_t>& /*words*/, uint32_t /*scale*/,
                             std::vector<uint64_t>& /*library_keys*/) {
  return true;
}

bool PretranslatePixelShaderMsl(const std::vector<uint32_t>& words, uint32_t scale,
                                std::vector<std::string>& msl_sources) {
  if (words.empty() || !RenderScale{scale}.Supported()) return false;
  std::string error;
  const auto hash = XXH3_64bits(words.data(), words.size() * sizeof(uint32_t));
  auto shader = GetAnalyzedMsl(x::ShaderType::kPixel, hash, words, scale, error, false);
  if (!shader) return false;
  MslModification modification(0);
  modification.pixel.dynamic_addressable_register_count =
      shader->GetDynamicAddressableRegisterCount(0);
  uint32_t param_gen_pos = UINT32_MAX;
  modification.pixel.interpolator_mask = shader->GetInterpolatorInputMask({}, {}, param_gen_pos);
  using Mode = MslModification::DepthStencilMode;
  modification.pixel.depth_stencil_mode = Mode::kNoModifiers;
  TranslatedPair stage;
  if (!TranslateStageMsl(*shader, true, modification.value, scale, {}, false, stage, error)) {
    return false;
  }
  msl_sources.push_back(std::move(stage.pixel_msl));
  if (!shader->IsImplicitEarlyZWriteAllowed()) return true;

  modification.pixel.depth_stencil_mode = Mode::kEarlyHint;
  TranslatedPair stage_early;
  if (!TranslateStageMsl(*shader, true, modification.value, scale, {}, false, stage_early, error)) {
    return false;
  }
  msl_sources.push_back(std::move(stage_early.pixel_msl));
  return true;
}

const TranslatedPair* ReplayShaderPair(const recipes::Pair& recipe,
                                       const recipes::Snapshot& snapshot) {
  const auto& [vh, ph, vmod, pmod, has_ps, scale] = recipe;
  if (!RenderScale{scale}.Supported()) return nullptr;
  ShaderKey key{vh, ph, vmod, pmod, bool(has_ps), scale};
  {
    std::lock_guard lock(s_cache_mutex);
    auto it = s_cache.find(key);
    if (it != s_cache.end()) return it->second.get();
  }
  auto vertex = snapshot.blobs.find(vh);
  auto pixel = snapshot.blobs.find(ph);
  if (vertex == snapshot.blobs.end() || (has_ps && pixel == snapshot.blobs.end())) return nullptr;
  std::string error;
  auto vs = GetAnalyzedMsl(x::ShaderType::kVertex, vh, vertex->second, scale, error, false);
  auto ps = has_ps ? GetAnalyzedMsl(x::ShaderType::kPixel, ph, pixel->second, scale, error, false)
                   : nullptr;
  if (!vs || (has_ps && !ps)) return nullptr;
  return CompilePairMsl(key, *vs, ps.get(), {}, error, false);
}

const TranslatedPair* FindOrTranslateGuestPair(const x::RegisterFile& regs, uint64_t vh,
                                               const std::vector<uint32_t>& vbe, uint64_t ph,
                                               const std::vector<uint32_t>& pbe,
                                               const std::filesystem::path& dir, std::string& e,
                                               bool evidence, uint32_t render_scale) {
  timing::Scope translation_timing(timing::ShaderTranslateCompile);
  if (!RenderScale{render_scale}.Supported()) {
    e = "unsupported shader render scale";
    return nullptr;
  }

  struct PreFastSlot {
    uint64_t vh = 0, ph = 0;
    uint32_t scale = 0;
    bool pbe_empty = true;
    bool has_ps = false;
    std::array<uint32_t, 10> regs_sig{};
    const TranslatedPair* ptr = nullptr;
  };
  static thread_local std::array<PreFastSlot, 256> s_pre_tls{};
  const std::array<uint32_t, 10> cur_sig = {
      regs[x::Register::SQ_PROGRAM_CNTL],
      regs[x::Register::PA_CL_CLIP_CNTL],
      regs[x::Register::RB_SURFACE_INFO],
      regs[x::Register::RB_COLORCONTROL],
      regs[x::Register::SQ_CONTEXT_MISC],
      regs[x::Register::SQ_INTERPOLATOR_CNTL],
      uint32_t(regs.Get<reg::VGT_DRAW_INITIATOR>().prim_type == x::PrimitiveType::kPointList),
      regs[x::Register::RB_MODECONTROL],
      regs[x::Register::RB_COLOR_MASK],
      regs[x::Register::RB_BLENDCONTROL0],
  };
  const uint64_t pre_hash = vh ^ (pbe.empty() ? 0ull : (ph * 0x9e3779b97f4a7c15ull)) ^
                            (uint64_t(cur_sig[0]) << 3) ^ (uint64_t(cur_sig[7]) << 11) ^
                            (uint64_t(render_scale) << 17);
  auto& pre_slot = s_pre_tls[pre_hash & 255];
  if (!evidence && !vbe.empty() && pre_slot.ptr && pre_slot.vh == vh &&
      pre_slot.ph == (pbe.empty() ? 0ull : ph) && pre_slot.pbe_empty == pbe.empty() &&
      pre_slot.scale == render_scale && pre_slot.regs_sig == cur_sig) {
    timing::RecordShaderIdentity(vh, pre_slot.has_ps ? ph : 0);
    timing::CountShaderCache(true);
    timing::CountShaderCacheBorrowed();
    return pre_slot.ptr;
  }

  auto vs_msl = GetAnalyzedMsl(x::ShaderType::kVertex, vh, vbe, render_scale, e, evidence);
  if (!vs_msl) {
    if (e.empty()) e = "guest shader analysis failed";
    return nullptr;
  }
  std::shared_ptr<AnalyzedMslShader> ps_msl;
  if (!pbe.empty()) {
    ps_msl = GetAnalyzedMsl(x::ShaderType::kPixel, ph, pbe, render_scale, e, evidence);
    if (!ps_msl) {
      if (e.empty()) e = "guest shader analysis failed";
      return nullptr;
    }
  }

  auto& vs = *vs_msl;
  bool is_pixel_needed =
      ps_msl && rg::draw_state::IsPixelShaderNeededWithRasterization(*ps_msl, regs);
  auto* ps = is_pixel_needed ? ps_msl.get() : nullptr;

  const auto program = regs.Get<reg::SQ_PROGRAM_CNTL>();
  const auto clip = regs.Get<reg::PA_CL_CLIP_CNTL>();
  const auto surface_info = regs.Get<reg::RB_SURFACE_INFO>();
  const auto color_control = regs.Get<reg::RB_COLORCONTROL>();
  const auto context_misc = regs.Get<reg::SQ_CONTEXT_MISC>();
  const auto interpolator_cntl = regs.Get<reg::SQ_INTERPOLATOR_CNTL>();
  const auto draw_init = regs.Get<reg::VGT_DRAW_INITIATOR>();

  uint32_t param_gen_pos = UINT32_MAX;
  uint32_t interpolators =
      ps ? (vs.GetWritesInterpolators() &
            ps->GetInterpolatorInputMask(program, context_misc, param_gen_pos))
         : 0;

  MslModification vm(0);
  vm.vertex.dynamic_addressable_register_count =
      vs.GetDynamicAddressableRegisterCount(program.vs_num_reg);
  vm.vertex.host_vertex_shader_type = rg::Shader::HostVertexShaderType::kVertex;
  vm.vertex.interpolator_mask = interpolators;
  uint32_t user_clip_planes = clip.clip_disable ? 0 : clip.ucp_ena;
  vm.vertex.user_clip_plane_count = std::popcount(user_clip_planes);
  vm.vertex.user_clip_plane_cull = uint32_t(user_clip_planes && clip.ucp_cull_only_ena);
  vm.vertex.point_ps_ucp_mode = clip.ps_ucp_mode;
  vm.vertex.vertex_kill_and =
      uint32_t((vs.GetWritesPointSizeEdgeFlagKillVertex() & 0b100) && !clip.vtx_kill_or);
  vm.vertex.output_point_size = uint32_t((vs.GetWritesPointSizeEdgeFlagKillVertex() & 0b001) &&
                                         draw_init.prim_type == x::PrimitiveType::kPointList);

  MslModification pm(0);
  if (ps) {
    pm.pixel.dynamic_addressable_register_count =
        ps->GetDynamicAddressableRegisterCount(program.ps_num_reg);
    pm.pixel.interpolator_mask = interpolators;
    pm.pixel.interpolators_centroid =
        interpolators & ~x::GetInterpolatorSamplingPattern(surface_info.msaa_samples,
                                                           context_misc.sc_sample_cntl,
                                                           interpolator_cntl.sampling_pattern);
    if (param_gen_pos < x::kMaxInterpolators) {
      pm.pixel.param_gen_enable = 1;
      pm.pixel.param_gen_interpolator = param_gen_pos;
      pm.pixel.param_gen_point = uint32_t(draw_init.prim_type == x::PrimitiveType::kPointList);
    } else {
      pm.pixel.param_gen_enable = 0;
      pm.pixel.param_gen_interpolator = 0;
      pm.pixel.param_gen_point = 0;
    }
    using M = MslModification::DepthStencilMode;
    pm.pixel.depth_stencil_mode =
        ps->IsImplicitEarlyZWriteAllowed() &&
                (!ps->IsColorTargetWritten(0) ||
                 !rg::draw_state::IsCoverageAlphaDependent(color_control))
            ? M::kEarlyHint
            : M::kNoModifiers;
  }

  ShaderKey key{vh, ps ? ph : 0, vm.value, ps ? pm.value : 0, bool(ps), render_scale};
  timing::RecordShaderIdentity(vh, ps ? ph : 0);
  struct LocalShaderSlot {
    uint64_t hash = 0;
    uint64_t vh = 0, ph = 0, vm = 0, pm = 0;
    uint32_t scale = 0;
    const TranslatedPair* ptr = nullptr;
  };
  static thread_local std::array<LocalShaderSlot, 64> s_tls_shader{};
  const uint64_t sh_hash =
      vh ^ (ps ? ph : 0) ^ vm.value ^ (ps ? pm.value : 0) ^ (uint64_t(render_scale) << 32);
  auto& sslot = s_tls_shader[sh_hash & 63];
  if (sslot.ptr && sslot.hash == sh_hash && sslot.vh == vh && sslot.ph == (ps ? ph : 0) &&
      sslot.vm == vm.value && sslot.pm == (ps ? pm.value : 0) && sslot.scale == render_scale) {
    if (!evidence)
      pre_slot = {vh, pbe.empty() ? 0ull : ph, render_scale, pbe.empty(), bool(ps), cur_sig,
                  sslot.ptr};
    timing::CountShaderCache(true);
    timing::CountShaderCacheBorrowed();
    return sslot.ptr;
  }
  {
    timing::Scope lookup_timing(timing::ShaderCacheLookup);
    std::lock_guard<std::mutex> lock(s_cache_mutex);
    auto it = s_cache.find(key);
    if (it != s_cache.end()) {
      timing::CountShaderCache(true);
      timing::CountShaderCacheBorrowed();
      sslot = {sh_hash, vh, ps ? ph : 0, vm.value, ps ? pm.value : 0, render_scale,
               it->second.get()};
      if (!evidence)
        pre_slot = {vh, pbe.empty() ? 0ull : ph, render_scale, pbe.empty(), bool(ps), cur_sig,
                    it->second.get()};
      return it->second.get();
    }
  }
  timing::CountShaderCache(false);

  const auto* result = CompilePairMsl(key, *vs_msl, ps, dir, e, evidence);
  if (!result) return nullptr;
  recipes::RecordBlob(vh, vbe);
  if (ps) recipes::RecordBlob(ph, pbe);
  recipes::RecordPair({vh, ps ? ph : 0, vm.value, pm.value, uint8_t(bool(ps)), render_scale});
  sslot = {sh_hash, vh, ps ? ph : 0, vm.value, ps ? pm.value : 0, render_scale, result};
  if (!evidence)
    pre_slot = {vh, pbe.empty() ? 0ull : ph, render_scale, pbe.empty(), bool(ps), cur_sig, result};
  return result;
}

bool TranslateGuestPair(const x::RegisterFile& regs, uint64_t vh,
                        const std::vector<uint32_t>& vbe, uint64_t ph,
                        const std::vector<uint32_t>& pbe, const std::filesystem::path& dir,
                        TranslatedPair& out, std::string& e, bool evidence,
                        uint32_t render_scale) {
  const TranslatedPair* borrowed =
      FindOrTranslateGuestPair(regs, vh, vbe, ph, pbe, dir, e, evidence, render_scale);
  if (!borrowed) return false;
  out = *borrowed;
  return true;
}

}  // namespace cosmic::metal

#include "native_metal_recipes.inc"
