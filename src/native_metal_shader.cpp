#include "native_metal_shader.h"
#include "native_metal_msl_translator.h"
#include "native_metal_recipes.h"
#include "native_metal_scale.h"
#include "native_metal_settings.h"
#include "native_metal_timing.h"
#include <bit>
#include <dispatch/dispatch.h>
#include <iostream>
#include <map>
#include <tuple>
#include <mutex>
#include <rex/bit.h>
#include <rex/xenos/register.h>
#include <rex/xenos/state.h>
#include "gpu/xenos/draw_state.h"
#include <rex/string/text.h>
#include "xenia/gpu/metal/dxbc_to_dxil_converter.h"
#include "xenia/gpu/metal/metal_shader_converter.h"
#include <xxhash.h>
#include <fstream>
#include <cstdio>
#include <cstring>
#include <charconv>
#include <cstdlib>
#include <unistd.h>
#include <unordered_map>
namespace cosmic::metal {
namespace rg=rex::gpu;namespace reg=rex::xenos::reg;namespace x=rex::xenos;
namespace {
std::filesystem::path ResolveShaderCacheDir() {
  const std::string configured = GetNativeMetalSettings().shader_cache_dir.Get();
  if (!configured.empty()) return std::filesystem::path(configured);
  const char* home = std::getenv("HOME");
  if (!home || !*home) return {};
  return std::filesystem::path(home) / "Library/Caches/Papaya/metal_shaders";
}
struct ShaderMemoryCache {
  std::mutex mutex;
  std::unordered_map<uint64_t, std::vector<uint8_t>> entries;
  static uint64_t Key(uint64_t dxbc_hash, bool pixel) {
    return dxbc_hash ^ (pixel ? 0x9e3779b97f4a7c15ull : 0ull);
  }
};
ShaderMemoryCache& MemoryShaderCache() {
  static ShaderMemoryCache cache;
  return cache;
}
bool Save(const std::filesystem::path& p,const void* data,size_t n){std::ofstream f(p,std::ios::binary);f.write(static_cast<const char*>(data),n);return bool(f);}
bool SaveAtomic(const std::filesystem::path& p,const void* data,size_t n){
  std::error_code ec;
  std::filesystem::create_directories(p.parent_path(), ec);
  const std::filesystem::path tmp = p.string() + "." + std::to_string(getpid()) + ".tmp";
  if (!Save(tmp, data, n)) {
    std::filesystem::remove(tmp, ec);
    return false;
  }
  std::filesystem::rename(tmp, p, ec);
  if (ec) {
    std::filesystem::remove(tmp, ec);
    return false;
  }
  return true;
}
bool ReadFileBytes(const std::filesystem::path& p, std::vector<uint8_t>& out) {
  std::ifstream f(p, std::ios::binary | std::ios::ate);
  if (!f.is_open()) return false;
  const auto sz = f.tellg();
  if (sz <= 0) return false;
  out.resize(static_cast<size_t>(sz));
  f.seekg(0);
  f.read(reinterpret_cast<char*>(out.data()), sz);
  return f.good();
}
rg::DXBCShaderTranslator& Translator(uint32_t scale) {
  thread_local std::unique_ptr<rg::DXBCShaderTranslator> translator;
  thread_local uint32_t previous_scale = 0;
  if (!translator || previous_scale != scale) {
    const uint32_t integer_scale = scale == RenderScale::k1_5x ? 1 : scale;
    translator = std::make_unique<rg::DXBCShaderTranslator>(
        GetXenosSettingsForMetal(), rg::DXBCOptions{}, rg::GraphicsProvider::GPUVendorID(0),
        true, false, true, true, integer_scale, integer_scale);
    translator->SetShaderResolutionScale(RenderScale{scale}.Factor(), RenderScale{scale}.Factor());
    previous_scale = scale;
  }
  return *translator;
}
dispatch_queue_t ShaderWriteQueue() {
  static dispatch_queue_t queue = dispatch_queue_create("papaya.shader-cache", DISPATCH_QUEUE_SERIAL);
  return queue;
}
void QueueShaderCacheWrite(const std::filesystem::path& file, const void* data, size_t size) {
  struct Write {
    std::filesystem::path path;
    std::vector<uint8_t> bytes;
  };
  const auto* begin = static_cast<const uint8_t*>(data);
  dispatch_async_f(ShaderWriteQueue(), new Write{file, {begin, begin + size}}, [](void* context) {
    std::unique_ptr<Write> write(static_cast<Write*>(context));
    SaveAtomic(write->path, write->bytes.data(), write->bytes.size());
  });
}

std::filesystem::path PixelWarmupManifest(uint32_t scale, uint64_t program_set) {
  auto dir = ResolveShaderCacheDir();
  if (dir.empty()) return {};
  // Bump the version when the set of pre-translated variants or their keys changes.
  return dir / ("psc-v1-" + std::to_string(scale) + "-" + std::to_string(program_set) + ".manifest");
}
bool Convert(bool pixel,const std::vector<uint8_t>& dxbc,const std::filesystem::path& dir,std::vector<uint8_t>& out,std::string& e,bool evidence, uint64_t* library_key){
 const std::filesystem::path cache_dir = ResolveShaderCacheDir();
 std::filesystem::path cache_file;
 uint64_t dxbc_hash = 0;
 if (!dxbc.empty()) {
   dxbc_hash = XXH3_64bits(dxbc.data(), dxbc.size());
   if (library_key) *library_key = dxbc_hash;
   const uint64_t mem_key = ShaderMemoryCache::Key(dxbc_hash, pixel);
   {
     auto& mem = MemoryShaderCache();
     std::lock_guard<std::mutex> lock(mem.mutex);
     auto it = mem.entries.find(mem_key);
     if (it != mem.entries.end()) {
       out = it->second;
       const char* stem = pixel ? "pixel" : "vertex";
       if (evidence && !Save(dir / (std::string(stem) + ".metallib"), out.data(), out.size())) {
         e = "shader evidence write failed";
         return false;
       }
       return true;
     }
   }
   if (!cache_dir.empty()) {
     char hex[32];
     std::snprintf(hex, sizeof(hex), "%016llx", (unsigned long long)dxbc_hash);
     cache_file = cache_dir / (std::string(hex) + (pixel ? ".pixel.metallib" : ".vertex.metallib"));
     if (ReadFileBytes(cache_file, out)) {
       {
         auto& mem = MemoryShaderCache();
         std::lock_guard<std::mutex> lock(mem.mutex);
         mem.entries.try_emplace(mem_key, out);
       }
       const char* stem = pixel ? "pixel" : "vertex";
       if (evidence && !Save(dir / (std::string(stem) + ".metallib"), out.data(), out.size())) {
         e = "shader evidence write failed";
         return false;
       }
       return true;
     }
   }
 }
 using namespace xe::gpu::metal;
 thread_local DxbcToDxilConverter dxil;
 thread_local MetalShaderConverter msc;
 thread_local bool dxil_ready = false;
 thread_local bool msc_ready = false;
 std::vector<uint8_t> intermediate;
 if (!dxil_ready) dxil_ready = dxil.Initialize(&e);
 if(!dxil_ready||!dxil.Convert(dxbc,intermediate,&e)){e=std::string(pixel?"pixel":"vertex")+" DXBC->DXIL compiler error: "+e;return false;}
 if (!msc_ready) msc_ready = msc.Initialize(true, &e);
 if(!msc_ready||!msc.Convert(pixel?MetalShaderConverter::Stage::kFragment:MetalShaderConverter::Stage::kVertex,intermediate,out,&e)){e=std::string(pixel?"pixel":"vertex")+" DXIL->Metal compiler error: "+e;return false;}
 const char* stem=pixel?"pixel":"vertex";
 if(evidence&&(!Save(dir/(std::string(stem)+".dxil"),intermediate.data(),intermediate.size())||!Save(dir/(std::string(stem)+".metallib"),out.data(),out.size()))){e="shader evidence write failed";return false;}
 if (!dxbc.empty()) {
   const uint64_t mem_key = ShaderMemoryCache::Key(dxbc_hash, pixel);
   auto& mem = MemoryShaderCache();
   std::lock_guard<std::mutex> lock(mem.mutex);
   mem.entries.try_emplace(mem_key, out);
 }
 if (!cache_file.empty()) {
   QueueShaderCacheWrite(cache_file, out.data(), out.size());
 }
 return true;
}
}
void FlushMetalShaderWrites() {
  dispatch_sync_f(ShaderWriteQueue(), nullptr, [](void*) {});
}
size_t PreloadMetalShaderLibraries() {
  if (GetNativeMetalSettings().direct_msl_shaders.Get()) return 0;
  const auto dir = ResolveShaderCacheDir();
  std::error_code ec;
  if (dir.empty() || !std::filesystem::is_directory(dir, ec)) return 0;
  size_t pixel_count = 0;
  for (std::filesystem::directory_iterator it(dir, ec), end; !ec && it != end; it.increment(ec)) {
    const auto& entry = *it;
    std::error_code status_error;
    if (!entry.is_regular_file(status_error)) continue;
    const std::string name = entry.path().filename().string();
    bool pixel = false;
    if (name.size() == 16 + 15 && name.compare(16, 15, ".pixel.metallib") == 0) {
      pixel = true;
    } else if (name.size() == 16 + 16 && name.compare(16, 16, ".vertex.metallib") == 0) {
      pixel = false;
    } else {
      continue;
    }
    uint64_t dxbc_hash = 0;
    const auto [ptr, parse_ec] = std::from_chars(name.data(), name.data() + 16, dxbc_hash, 16);
    if (parse_ec != std::errc{} || ptr != name.data() + 16) continue;
    std::vector<uint8_t> bytes;
    if (!ReadFileBytes(entry.path(), bytes)) continue;
    auto& mem = MemoryShaderCache();
    std::lock_guard<std::mutex> lock(mem.mutex);
    if (pixel) ++pixel_count;
    mem.entries.try_emplace(ShaderMemoryCache::Key(dxbc_hash, pixel), std::move(bytes));
  }
  return pixel_count;
}
bool HasPretranslatedPixelShaders(uint32_t scale, uint64_t program_set) {
  if (GetNativeMetalSettings().direct_msl_shaders.Get()) return true;
  const auto path = PixelWarmupManifest(scale, program_set);
  if (path.empty()) return false;
  std::error_code ec;
  const auto size = std::filesystem::file_size(path, ec);
  if (ec || size < 2 * sizeof(uint64_t) || size % sizeof(uint64_t) || size > 1024 * 1024) return false;
  std::vector<uint8_t> keys;
  if (!ReadFileBytes(path, keys) || keys.size() != size) return false;
  uint64_t checksum;
  std::memcpy(&checksum, keys.data(), sizeof(checksum));
  if (checksum != XXH3_64bits(keys.data() + sizeof(checksum), keys.size() - sizeof(checksum))) {
    return false;
  }
  auto& mem = MemoryShaderCache();
  std::lock_guard lock(mem.mutex);
  for (size_t offset = sizeof(checksum); offset < keys.size(); offset += sizeof(uint64_t)) {
    uint64_t key;
    std::memcpy(&key, keys.data() + offset, sizeof(key));
    if (!mem.entries.contains(ShaderMemoryCache::Key(key, true))) return false;
  }
  return true;
}

void SavePretranslatedPixelShaders(uint32_t scale, uint64_t program_set,
                                   const std::vector<uint64_t>& library_keys) {
  if (library_keys.empty()) return;
  const auto path = PixelWarmupManifest(scale, program_set);
  if (path.empty()) return;
  const size_t key_bytes = library_keys.size() * sizeof(uint64_t);
  std::vector<uint64_t> manifest;
  manifest.reserve(library_keys.size() + 1);
  manifest.push_back(XXH3_64bits(library_keys.data(), key_bytes));
  manifest.insert(manifest.end(), library_keys.begin(), library_keys.end());
  QueueShaderCacheWrite(path, manifest.data(), manifest.size() * sizeof(uint64_t));
}

namespace {
struct AnalyzedShader : rg::DXBCShader {
  using DXBCShader::DXBCShader;
  std::mutex translation_mutex;
};
using AnalyzedKey = std::tuple<uint64_t, uint32_t, uint32_t>;
std::map<AnalyzedKey, std::shared_ptr<AnalyzedShader>> s_analyzed_shaders;
std::mutex s_analyzed_mutex;

std::shared_ptr<AnalyzedShader> GetAnalyzed(x::ShaderType type, uint64_t h,
    const std::vector<uint32_t>& be, uint32_t render_scale, std::string& e, bool evidence) {
   if (be.empty()) return nullptr;
   if (evidence && XXH3_64bits(be.data(), be.size() * sizeof(uint32_t)) != h) {
     e = "guest shader identity mismatch";
     return nullptr;
   }
   {
     std::lock_guard<std::mutex> lock(s_analyzed_mutex);
     auto it = s_analyzed_shaders.find(AnalyzedKey{h,uint32_t(type),render_scale});
     if (it != s_analyzed_shaders.end()) return it->second;
   }
   if (XXH3_64bits(be.data(), be.size() * 4) != h) {
     e = "guest shader identity mismatch";
     return nullptr;
   }
   auto shader = std::make_shared<AnalyzedShader>(type, h, be.data(), be.size());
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
   std::lock_guard<std::mutex> lock(s_analyzed_mutex);
   auto it = s_analyzed_shaders.find(AnalyzedKey{h,uint32_t(type),render_scale});
   if (it != s_analyzed_shaders.end()) return it->second;
   s_analyzed_shaders[AnalyzedKey{h,uint32_t(type),render_scale}] = shader;
   return shader;
 }

struct AnalyzedMslShader : MSLShader {
  using MSLShader::MSLShader;
  std::mutex translation_mutex;
};
std::map<AnalyzedKey, std::shared_ptr<AnalyzedMslShader>> s_analyzed_msl_shaders;
std::mutex s_analyzed_msl_mutex;

std::shared_ptr<AnalyzedMslShader> GetAnalyzedMsl(x::ShaderType type, uint64_t h,
    const std::vector<uint32_t>& be, uint32_t render_scale, std::string& e, bool evidence) {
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

using ShaderKey = std::tuple<uint64_t, uint64_t, uint64_t, uint64_t, bool, uint32_t, bool>;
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
    (pixel ? out.pixel_constants : out.vertex_constants) = shader.GetConstantRegisterMap();
    (pixel ? out.pixel_textures : out.vertex_textures) = shader.GetTextureBindingsAfterTranslation();
    (pixel ? out.pixel_samplers : out.vertex_samplers) = shader.GetSamplerBindingsAfterTranslation();
    (pixel ? out.pixel_msl : out.vertex_msl) = stage->GetMslSource();
  }
  const auto& src = pixel ? out.pixel_msl : out.vertex_msl;
  if (evidence && !Save(dir / (pixel ? "pixel.msl" : "vertex.msl"), src.data(), src.size())) {
    error = "shader evidence write failed";
    return false;
  }
  return true;
}

bool TranslateStage(AnalyzedShader& shader, bool pixel, uint64_t modification, uint32_t scale,
                    const std::filesystem::path& dir, bool evidence, TranslatedPair& out, std::string& error, uint64_t* library_key = nullptr) {
  rg::Shader::Translation* stage;
  {
    std::lock_guard lock(shader.translation_mutex);
    stage = shader.GetOrCreateTranslation(modification);
    if ((!stage->IsTranslated() && !Translator(scale).TranslateAnalyzedShader(*stage)) || !stage->IsValid()) {
      error = pixel ? "pixel Xenos->DXBC compiler error" : "vertex Xenos->DXBC compiler error";
      return false;
    }
    (pixel ? out.pixel_constants : out.vertex_constants) = shader.GetConstantRegisterMap();
    (pixel ? out.pixel_textures : out.vertex_textures) = shader.GetTextureBindingsAfterTranslation();
    (pixel ? out.pixel_samplers : out.vertex_samplers) = shader.GetSamplerBindingsAfterTranslation();
  }
  const auto& binary = stage->GetTranslatedBinary();
  if (evidence && !Save(dir / (pixel ? "pixel.dxbc" : "vertex.dxbc"), binary.data(), binary.size())) {
    error = "shader evidence write failed";
    return false;
  }
  return Convert(pixel, binary, dir, pixel ? out.pixel_metallib : out.vertex_metallib, error, evidence, library_key);
}
const TranslatedPair* CompilePair(const ShaderKey& key, AnalyzedShader& vs, AnalyzedShader* ps,
    const std::filesystem::path& dir, std::string& e, bool evidence) {
 const auto& [vh, ph, vmod, pmod, has_ps, render_scale, is_msl] = key;
 (void)is_msl;
 const rg::DXBCShaderTranslator::Modification vm(vmod), pm(pmod);
 if(evidence)std::filesystem::create_directories(dir);
 auto pair = std::make_unique<TranslatedPair>();
 auto& out = *pair;

 out.is_msl = false;
 out.pixel_present = bool(ps);
 out.pixel_writes_depth = ps && ps->IsDepthWritten();
 out.pixel_early_z_safe = ps && ps->IsImplicitEarlyZWriteAllowed();
 out.interpolators = vm.vertex.interpolator_mask;
 out.vertex_modification = vm.value;
 out.pixel_modification = pm.value;
 if (!TranslateStage(vs, false, vm.value, render_scale, dir, evidence, out, e)) return nullptr;
 if (ps && !TranslateStage(*ps, true, pm.value, render_scale, dir, evidence, out, e)) return nullptr;
 if (evidence && ps) std::ofstream(dir/"pixel.ucode.txt") << ps->GetUcodeDisassembly();
 if(evidence){std::ofstream(dir/"vertex.ucode.txt")<<vs.GetUcodeDisassembly();
 std::ofstream(dir/"translation.txt")<<std::hex<<"vertex_modification="<<out.vertex_modification<<"\npixel_modification="<<out.pixel_modification<<"\ninterpolators="<<out.interpolators<<"\nbindless=true\nrov=false\n";}
 std::lock_guard lock(s_cache_mutex);
 return s_cache.try_emplace(key, std::move(pair)).first->second.get();
}

const TranslatedPair* CompilePairMsl(const ShaderKey& key, AnalyzedMslShader& vs,
    AnalyzedMslShader* ps, const std::filesystem::path& dir, std::string& e, bool evidence) {
 const auto& [vh, ph, vmod, pmod, has_ps, render_scale, is_msl] = key;
 (void)is_msl;
 const rg::DXBCShaderTranslator::Modification vm(vmod), pm(pmod);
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
 if (ps && !TranslateStageMsl(*ps, true, pm.value, render_scale, dir, evidence, out, e)) return nullptr;
 if (evidence && ps) std::ofstream(dir / "pixel.ucode.txt") << ps->GetUcodeDisassembly();
 if (evidence) {
   std::ofstream(dir / "vertex.ucode.txt") << vs.GetUcodeDisassembly();
   std::ofstream(dir / "translation.txt") << std::hex << "vertex_modification=" << out.vertex_modification
       << "\npixel_modification=" << out.pixel_modification
       << "\ninterpolators=" << out.interpolators << "\ndirect_msl=true\n";
 }
 std::lock_guard lock(s_cache_mutex);
 return s_cache.try_emplace(key, std::move(pair)).first->second.get();
}
}
const TranslatedPair* ReplayShaderPair(const recipes::Pair& recipe, const recipes::Snapshot& snapshot) {
  const auto& [vh, ph, vmod, pmod, has_ps, scale] = recipe;
  if (!RenderScale{scale}.Supported()) return nullptr;
  const bool use_msl = GetNativeMetalSettings().direct_msl_shaders.Get();
  ShaderKey key{vh, ph, vmod, pmod, bool(has_ps), scale, use_msl};
  {
    std::lock_guard lock(s_cache_mutex);
    auto it = s_cache.find(key);
    if (it != s_cache.end()) return it->second.get();
  }
  auto vertex = snapshot.blobs.find(vh);
  auto pixel = snapshot.blobs.find(ph);
  if (vertex == snapshot.blobs.end() || (has_ps && pixel == snapshot.blobs.end())) return nullptr;
  std::string error;
  if (use_msl) {
    auto vs = GetAnalyzedMsl(x::ShaderType::kVertex, vh, vertex->second, scale, error, false);
    auto ps = has_ps ? GetAnalyzedMsl(x::ShaderType::kPixel, ph, pixel->second, scale, error, false) : nullptr;
    if (!vs || (has_ps && !ps)) return nullptr;
    return CompilePairMsl(key, *vs, ps.get(), {}, error, false);
  }
  auto vs = GetAnalyzed(x::ShaderType::kVertex, vh, vertex->second, scale, error, false);
  auto ps = has_ps ? GetAnalyzed(x::ShaderType::kPixel, ph, pixel->second, scale, error, false) : nullptr;
  if (!vs || (has_ps && !ps)) return nullptr;
  return CompilePair(key, *vs, ps.get(), {}, error, false);
}
bool PretranslatePixelShader(const std::vector<uint32_t>& words, uint32_t scale,
                             std::vector<uint64_t>& library_keys) {
  if (words.empty() || !RenderScale{scale}.Supported()) return false;
  std::string error;
  const auto hash = XXH3_64bits(words.data(), words.size() * sizeof(uint32_t));
  auto shader = GetAnalyzed(x::ShaderType::kPixel, hash, words, scale, error, false);
  if (!shader) return false;
  rg::DXBCShaderTranslator::Modification modification;
  modification.pixel.dynamic_addressable_register_count = shader->GetDynamicAddressableRegisterCount(0);
  uint32_t param_gen_pos;
  modification.pixel.interpolator_mask = shader->GetInterpolatorInputMask({}, {}, param_gen_pos);
  using Mode = rg::DXBCShaderTranslator::Modification::DepthStencilMode;
  modification.pixel.depth_stencil_mode = Mode::kNoModifiers;
  TranslatedPair stage;
  uint64_t key;
  if (!TranslateStage(*shader, true, modification.value, scale, {}, false, stage, error, &key)) {
    return false;
  }
  library_keys.push_back(key);
  if (!shader->IsImplicitEarlyZWriteAllowed()) return true;

  modification.pixel.depth_stencil_mode = Mode::kEarlyHint;
  if (!TranslateStage(*shader, true, modification.value, scale, {}, false, stage, error, &key)) {
    return false;
  }
  library_keys.push_back(key);
  return true;
}
const TranslatedPair* FindOrTranslateGuestPair(const x::RegisterFile& regs,uint64_t vh,const std::vector<uint32_t>& vbe,uint64_t ph,const std::vector<uint32_t>& pbe,const std::filesystem::path& dir,std::string& e,bool evidence,uint32_t render_scale){
 timing::Scope translation_timing(timing::ShaderTranslateCompile);
 if(!RenderScale{render_scale}.Supported()){e="unsupported shader render scale";return nullptr;}

 const bool use_msl = GetNativeMetalSettings().direct_msl_shaders.Get();
 struct PreFastSlot {
   uint64_t vh = 0, ph = 0;
   uint32_t scale = 0;
   bool pbe_empty = true;
   bool has_ps = false;
   bool is_msl = false;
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
     (uint64_t(cur_sig[0]) << 3) ^ (uint64_t(cur_sig[7]) << 11) ^ (uint64_t(render_scale) << 17) ^
     (use_msl ? 0x55aa55aaull : 0ull);
 auto& pre_slot = s_pre_tls[pre_hash & 255];
 if (!evidence && !vbe.empty() && pre_slot.ptr &&
     pre_slot.vh == vh && pre_slot.ph == (pbe.empty() ? 0ull : ph) &&
     pre_slot.pbe_empty == pbe.empty() && pre_slot.scale == render_scale &&
     pre_slot.is_msl == use_msl && pre_slot.regs_sig == cur_sig) {
   timing::RecordShaderIdentity(vh, pre_slot.has_ps ? ph : 0);
   timing::CountShaderCache(true);
   timing::CountShaderCacheBorrowed();
   return pre_slot.ptr;
 }

 std::shared_ptr<AnalyzedShader> vs_dxbc, ps_dxbc;
 std::shared_ptr<AnalyzedMslShader> vs_msl, ps_msl;
 rg::Shader* vs_base = nullptr;
 rg::Shader* ps_base = nullptr;
 if (use_msl) {
   vs_msl = GetAnalyzedMsl(x::ShaderType::kVertex, vh, vbe, render_scale, e, evidence);
   if (!vs_msl) { if (e.empty()) e = "guest shader analysis failed"; return nullptr; }
   vs_base = vs_msl.get();
   if (!pbe.empty()) {
     ps_msl = GetAnalyzedMsl(x::ShaderType::kPixel, ph, pbe, render_scale, e, evidence);
     if (!ps_msl) { if (e.empty()) e = "guest shader analysis failed"; return nullptr; }
     ps_base = ps_msl.get();
   }
 } else {
   vs_dxbc = GetAnalyzed(x::ShaderType::kVertex, vh, vbe, render_scale, e, evidence);
   if (!vs_dxbc) { if (e.empty()) e = "guest shader analysis failed"; return nullptr; }
   vs_base = vs_dxbc.get();
   if (!pbe.empty()) {
     ps_dxbc = GetAnalyzed(x::ShaderType::kPixel, ph, pbe, render_scale, e, evidence);
     if (!ps_dxbc) { if (e.empty()) e = "guest shader analysis failed"; return nullptr; }
     ps_base = ps_dxbc.get();
   }
 }

 auto& vs = *vs_base;
 bool is_pixel_needed = ps_base && rg::draw_state::IsPixelShaderNeededWithRasterization(*ps_base, regs);
 auto* ps = is_pixel_needed ? ps_base : nullptr;

 const auto program=regs.Get<reg::SQ_PROGRAM_CNTL>();
 const auto clip=regs.Get<reg::PA_CL_CLIP_CNTL>();
 const auto surface_info=regs.Get<reg::RB_SURFACE_INFO>();
 const auto color_control=regs.Get<reg::RB_COLORCONTROL>();
 const auto context_misc=regs.Get<reg::SQ_CONTEXT_MISC>();
 const auto interpolator_cntl=regs.Get<reg::SQ_INTERPOLATOR_CNTL>();
 const auto draw_init=regs.Get<reg::VGT_DRAW_INITIATOR>();

 uint32_t param_gen_pos=UINT32_MAX;
 uint32_t interpolators=ps ? (vs.GetWritesInterpolators() & ps->GetInterpolatorInputMask(program,context_misc,param_gen_pos)) : 0;

 rg::DXBCShaderTranslator::Modification vm;
 vm.vertex.dynamic_addressable_register_count = vs.GetDynamicAddressableRegisterCount(program.vs_num_reg);
 vm.vertex.host_vertex_shader_type = rg::Shader::HostVertexShaderType::kVertex;
 vm.vertex.interpolator_mask=interpolators;
 uint32_t user_clip_planes=clip.clip_disable?0:clip.ucp_ena;
 vm.vertex.user_clip_plane_count=std::popcount(user_clip_planes);
 vm.vertex.user_clip_plane_cull=uint32_t(user_clip_planes && clip.ucp_cull_only_ena);
 vm.vertex.point_ps_ucp_mode=clip.ps_ucp_mode;
 vm.vertex.vertex_kill_and=uint32_t((vs.GetWritesPointSizeEdgeFlagKillVertex() & 0b100) && !clip.vtx_kill_or);
 vm.vertex.output_point_size=uint32_t((vs.GetWritesPointSizeEdgeFlagKillVertex() & 0b001) && draw_init.prim_type==x::PrimitiveType::kPointList);

 rg::DXBCShaderTranslator::Modification pm(0);
 if(ps){
  pm.pixel.dynamic_addressable_register_count = ps->GetDynamicAddressableRegisterCount(program.ps_num_reg);
  pm.pixel.interpolator_mask=interpolators;
  pm.pixel.interpolators_centroid=interpolators & ~x::GetInterpolatorSamplingPattern(surface_info.msaa_samples,context_misc.sc_sample_cntl,interpolator_cntl.sampling_pattern);
  if(param_gen_pos < x::kMaxInterpolators){
    pm.pixel.param_gen_enable=1;
    pm.pixel.param_gen_interpolator=param_gen_pos;
    pm.pixel.param_gen_point=uint32_t(draw_init.prim_type==x::PrimitiveType::kPointList);
  } else {
    pm.pixel.param_gen_enable=0;
    pm.pixel.param_gen_interpolator=0;
    pm.pixel.param_gen_point=0;
  }
  using M=rg::DXBCShaderTranslator::Modification::DepthStencilMode;
  pm.pixel.depth_stencil_mode=ps->IsImplicitEarlyZWriteAllowed() && (!ps->IsColorTargetWritten(0) || !rg::draw_state::IsCoverageAlphaDependent(color_control)) ? M::kEarlyHint : M::kNoModifiers;
 }

 // In-memory cache keyed by authentic guest shader hashes, canonical modification identities, and pixel stage selection.
 ShaderKey key{vh, ps ? ph : 0, vm.value, ps ? pm.value : 0, bool(ps), render_scale, use_msl};
 timing::RecordShaderIdentity(vh, ps ? ph : 0);
 struct LocalShaderSlot {
   uint64_t hash = 0;
   uint64_t vh = 0, ph = 0, vm = 0, pm = 0;
   uint32_t scale = 0;
   bool is_msl = false;
   const TranslatedPair* ptr = nullptr;
 };
 static thread_local std::array<LocalShaderSlot, 64> s_tls_shader{};
 const uint64_t sh_hash = vh ^ (ps ? ph : 0) ^ vm.value ^ (ps ? pm.value : 0) ^
     (uint64_t(render_scale) << 32) ^ (use_msl ? 0x55aa55aaull : 0ull);
 auto& sslot = s_tls_shader[sh_hash & 63];
 if (sslot.ptr && sslot.hash == sh_hash && sslot.vh == vh && sslot.ph == (ps ? ph : 0) &&
     sslot.vm == vm.value && sslot.pm == (ps ? pm.value : 0) && sslot.scale == render_scale &&
     sslot.is_msl == use_msl) {
   if (!evidence) pre_slot = {vh, pbe.empty() ? 0ull : ph, render_scale, pbe.empty(), bool(ps), use_msl, cur_sig, sslot.ptr};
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
     sslot = {sh_hash, vh, ps ? ph : 0, vm.value, ps ? pm.value : 0, render_scale, use_msl, it->second.get()};
     if (!evidence) pre_slot = {vh, pbe.empty() ? 0ull : ph, render_scale, pbe.empty(), bool(ps), use_msl, cur_sig, it->second.get()};
     return it->second.get();
   }
 }
 timing::CountShaderCache(false);

 const auto* result = use_msl
     ? CompilePairMsl(key, *vs_msl, is_pixel_needed ? ps_msl.get() : nullptr, dir, e, evidence)
     : CompilePair(key, *vs_dxbc, is_pixel_needed ? ps_dxbc.get() : nullptr, dir, e, evidence);
 if (!result) return nullptr;
 recipes::RecordBlob(vh, vbe);
 if (ps) recipes::RecordBlob(ph, pbe);
 recipes::RecordPair({vh, ps ? ph : 0, vm.value, pm.value, uint8_t(bool(ps)), render_scale});
 sslot = {sh_hash, vh, ps ? ph : 0, vm.value, ps ? pm.value : 0, render_scale, use_msl, result};
 if (!evidence) pre_slot = {vh, pbe.empty() ? 0ull : ph, render_scale, pbe.empty(), bool(ps), use_msl, cur_sig, result};
 return result;
}

bool TranslateGuestPair(const x::RegisterFile& regs,uint64_t vh,const std::vector<uint32_t>& vbe,uint64_t ph,const std::vector<uint32_t>& pbe,const std::filesystem::path& dir,TranslatedPair& out,std::string& e,bool evidence,uint32_t render_scale){
  const TranslatedPair* borrowed = FindOrTranslateGuestPair(regs, vh, vbe, ph, pbe, dir, e, evidence, render_scale);
  if (!borrowed) return false;
  out = *borrowed;
  return true;
}
}

#include "native_metal_recipes.inc"
