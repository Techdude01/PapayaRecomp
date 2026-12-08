#include "native_metal_shader.h"
#include "native_metal_scale.h"
#include "native_metal_settings.h"
#include "native_metal_timing.h"
#include <bit>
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
#include <charconv>
#include <cstdlib>
#include <thread>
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
  const std::filesystem::path tmp = p.string() + ".tmp";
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
bool Convert(bool pixel,const std::vector<uint8_t>& dxbc,const std::filesystem::path& dir,std::vector<uint8_t>& out,std::string& e,bool evidence){
 const std::filesystem::path cache_dir = ResolveShaderCacheDir();
 std::filesystem::path cache_file;
 uint64_t dxbc_hash = 0;
 if (!dxbc.empty()) {
   dxbc_hash = XXH3_64bits(dxbc.data(), dxbc.size());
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
 using namespace xe::gpu::metal;DxbcToDxilConverter dxil;MetalShaderConverter msc;std::vector<uint8_t> intermediate;
 if(!dxil.Initialize(&e)||!dxil.Convert(dxbc,intermediate,&e)){e=std::string(pixel?"pixel":"vertex")+" DXBC->DXIL compiler error: "+e;return false;}
 if(!msc.Initialize(true,&e)||!msc.Convert(pixel?MetalShaderConverter::Stage::kFragment:MetalShaderConverter::Stage::kVertex,intermediate,out,&e)){e=std::string(pixel?"pixel":"vertex")+" DXIL->Metal compiler error: "+e;return false;}
 const char* stem=pixel?"pixel":"vertex";
 if(evidence&&(!Save(dir/(std::string(stem)+".dxil"),intermediate.data(),intermediate.size())||!Save(dir/(std::string(stem)+".metallib"),out.data(),out.size()))){e="shader evidence write failed";return false;}
 if (!dxbc.empty()) {
   const uint64_t mem_key = ShaderMemoryCache::Key(dxbc_hash, pixel);
   auto& mem = MemoryShaderCache();
   std::lock_guard<std::mutex> lock(mem.mutex);
   mem.entries.try_emplace(mem_key, out);
 }
 if (!cache_file.empty()) {
   (void)SaveAtomic(cache_file, out.data(), out.size());
 }
 return true;
}
}
void WarmupShaderCacheAsync() {
  static std::once_flag s_warmup_once;
  std::call_once(s_warmup_once, [] {
    const std::filesystem::path dir = ResolveShaderCacheDir();
    if (dir.empty()) return;
    std::thread([dir] {
      std::error_code ec;
      if (!std::filesystem::is_directory(dir, ec)) return;
      for (const auto& entry : std::filesystem::directory_iterator(dir, ec)) {
        if (ec || !entry.is_regular_file(ec)) continue;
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
        mem.entries.try_emplace(ShaderMemoryCache::Key(dxbc_hash, pixel), std::move(bytes));
      }
    }).detach();
  });
}
const TranslatedPair* FindOrTranslateGuestPair(const x::RegisterFile& regs,uint64_t vh,const std::vector<uint32_t>& vbe,uint64_t ph,const std::vector<uint32_t>& pbe,const std::filesystem::path& dir,std::string& e,bool evidence,uint32_t render_scale){
 timing::Scope translation_timing(timing::ShaderTranslateCompile);
 if(!RenderScale{render_scale}.Supported()){e="unsupported shader render scale";return nullptr;}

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
     (uint64_t(cur_sig[0]) << 3) ^ (uint64_t(cur_sig[7]) << 11) ^ (uint64_t(render_scale) << 17);
 auto& pre_slot = s_pre_tls[pre_hash & 255];
 if (!evidence && !vbe.empty() && pre_slot.ptr &&
     pre_slot.vh == vh && pre_slot.ph == (pbe.empty() ? 0ull : ph) &&
     pre_slot.pbe_empty == pbe.empty() && pre_slot.scale == render_scale &&
     pre_slot.regs_sig == cur_sig) {
   timing::RecordShaderIdentity(vh, pre_slot.has_ps ? ph : 0);
   timing::CountShaderCache(true);
   timing::CountShaderCacheBorrowed();
   return pre_slot.ptr;
 }

 using AnalyzedKey=std::tuple<uint64_t,uint32_t,uint32_t>;
 static std::map<AnalyzedKey, std::shared_ptr<rg::DXBCShader>> s_analyzed_shaders;
 static std::mutex s_analyzed_mutex;

 auto get_analyzed = [&](x::ShaderType type, uint64_t h, const std::vector<uint32_t>& be) -> std::shared_ptr<rg::DXBCShader> {
   if (be.empty()) return nullptr;
    if(evidence && XXH3_64bits(be.data(),be.size()*4)!=h){
      e="guest shader identity mismatch";return nullptr;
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
   auto shader = std::make_shared<rg::DXBCShader>(type, h, be.data(), be.size());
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
 };

 auto vs_ptr = get_analyzed(x::ShaderType::kVertex, vh, vbe);
 if (!vs_ptr) { if (e.empty()) e = "guest shader analysis failed"; return nullptr; }
 std::shared_ptr<rg::DXBCShader> ps_ptr;
 if (!pbe.empty()) {
   ps_ptr = get_analyzed(x::ShaderType::kPixel, ph, pbe);
   if (!ps_ptr) { if (e.empty()) e = "guest shader analysis failed"; return nullptr; }
 }

 auto& vs = *vs_ptr;
 bool is_pixel_needed = ps_ptr && rg::draw_state::IsPixelShaderNeededWithRasterization(*ps_ptr, regs);
 auto ps = is_pixel_needed ? ps_ptr : nullptr;

 const auto program=regs.Get<reg::SQ_PROGRAM_CNTL>();
 const auto clip=regs.Get<reg::PA_CL_CLIP_CNTL>();
 const auto surface_info=regs.Get<reg::RB_SURFACE_INFO>();
 const auto color_control=regs.Get<reg::RB_COLORCONTROL>();
 const auto context_misc=regs.Get<reg::SQ_CONTEXT_MISC>();
 const auto interpolator_cntl=regs.Get<reg::SQ_INTERPOLATOR_CNTL>();
 const auto draw_init=regs.Get<reg::VGT_DRAW_INITIATOR>();

 uint32_t param_gen_pos=UINT32_MAX;
 uint32_t interpolators=ps ? (vs.GetWritesInterpolators() & ps->GetInterpolatorInputMask(program,context_misc,param_gen_pos)) : 0;

 const RenderScale rs{render_scale};
 const uint32_t int_scale = (render_scale == RenderScale::k1_5x) ? 1u : render_scale;
 rg::DXBCOptions dxbc_options{};
 rg::DXBCShaderTranslator translator(GetXenosSettingsForMetal(), dxbc_options,
                                     rg::GraphicsProvider::GPUVendorID(0), true, false,
                                     true, true, int_scale, int_scale);
 translator.SetShaderResolutionScale(rs.Factor(), rs.Factor());
 rg::DXBCShaderTranslator::Modification vm(translator.GetDefaultVertexShaderModification(vs.GetDynamicAddressableRegisterCount(program.vs_num_reg)));
 vm.vertex.interpolator_mask=interpolators;
 uint32_t user_clip_planes=clip.clip_disable?0:clip.ucp_ena;
 vm.vertex.user_clip_plane_count=std::popcount(user_clip_planes);
 vm.vertex.user_clip_plane_cull=uint32_t(user_clip_planes && clip.ucp_cull_only_ena);
 vm.vertex.point_ps_ucp_mode=clip.ps_ucp_mode;
 vm.vertex.vertex_kill_and=uint32_t((vs.GetWritesPointSizeEdgeFlagKillVertex() & 0b100) && !clip.vtx_kill_or);
 vm.vertex.output_point_size=uint32_t((vs.GetWritesPointSizeEdgeFlagKillVertex() & 0b001) && draw_init.prim_type==x::PrimitiveType::kPointList);

 rg::DXBCShaderTranslator::Modification pm(0);
 if(ps){
  pm=rg::DXBCShaderTranslator::Modification(translator.GetDefaultPixelShaderModification(ps->GetDynamicAddressableRegisterCount(program.ps_num_reg)));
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
 using ShaderKey = std::tuple<uint64_t, uint64_t, uint64_t, uint64_t, bool,uint32_t>;
 static std::map<ShaderKey, std::unique_ptr<TranslatedPair>> s_cache;
 static std::mutex s_cache_mutex;

 ShaderKey key{vh, ps ? ph : 0, vm.value, ps ? pm.value : 0, bool(ps),render_scale};
 timing::RecordShaderIdentity(vh, ps ? ph : 0);
 struct LocalShaderSlot {
   uint64_t hash = 0;
   uint64_t vh = 0, ph = 0, vm = 0, pm = 0;
   uint32_t scale = 0;
   const TranslatedPair* ptr = nullptr;
 };
 static thread_local std::array<LocalShaderSlot, 64> s_tls_shader{};
 const uint64_t sh_hash = vh ^ (ps ? ph : 0) ^ vm.value ^ (ps ? pm.value : 0) ^ (uint64_t(render_scale) << 32);
 auto& sslot = s_tls_shader[sh_hash & 63];
 if (sslot.ptr && sslot.hash == sh_hash && sslot.vh == vh && sslot.ph == (ps ? ph : 0) &&
     sslot.vm == vm.value && sslot.pm == (ps ? pm.value : 0) && sslot.scale == render_scale) {
   if (!evidence) pre_slot = {vh, pbe.empty() ? 0ull : ph, render_scale, pbe.empty(), bool(ps), cur_sig, sslot.ptr};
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
     sslot = {sh_hash, vh, ps ? ph : 0, vm.value, ps ? pm.value : 0, render_scale, it->second.get()};
     if (!evidence) pre_slot = {vh, pbe.empty() ? 0ull : ph, render_scale, pbe.empty(), bool(ps), cur_sig, it->second.get()};
     return it->second.get();
   }
 }
 timing::CountShaderCache(false);

 if(evidence)std::filesystem::create_directories(dir);
 auto pair = std::make_unique<TranslatedPair>();
 auto& out = *pair;

 auto* vt=vs.GetOrCreateTranslation(vm.value);if(!translator.TranslateAnalyzedShader(*vt)||!vt->IsValid()){e="vertex Xenos->DXBC compiler error";return nullptr;}
 out.pixel_present=bool(ps);out.pixel_writes_depth=ps&&ps->IsDepthWritten();out.pixel_early_z_safe=ps&&ps->IsImplicitEarlyZWriteAllowed();out.interpolators=interpolators;
 out.vertex_modification=vm.value;out.vertex_constants=vs.GetConstantRegisterMap();out.vertex_textures=vs.GetTextureBindingsAfterTranslation();out.vertex_samplers=vs.GetSamplerBindingsAfterTranslation();
 if((evidence&&!Save(dir/"vertex.dxbc",vt->GetTranslatedBinary().data(),vt->GetTranslatedBinary().size()))||!Convert(false,vt->GetTranslatedBinary(),dir,out.vertex_metallib,e,evidence))return nullptr;

 if(ps){
  auto* pt=ps->GetOrCreateTranslation(pm.value);if(!translator.TranslateAnalyzedShader(*pt)||!pt->IsValid()){e="pixel Xenos->DXBC compiler error";return nullptr;}
  out.pixel_modification=pm.value;out.pixel_constants=ps->GetConstantRegisterMap();out.pixel_textures=ps->GetTextureBindingsAfterTranslation();out.pixel_samplers=ps->GetSamplerBindingsAfterTranslation();
  if((evidence&&!Save(dir/"pixel.dxbc",pt->GetTranslatedBinary().data(),pt->GetTranslatedBinary().size()))||!Convert(true,pt->GetTranslatedBinary(),dir,out.pixel_metallib,e,evidence))return nullptr;
  if(evidence)std::ofstream(dir/"pixel.ucode.txt")<<ps->GetUcodeDisassembly();
 } else {
  out.pixel_modification=0;out.pixel_writes_depth=false;out.pixel_metallib.clear();out.pixel_constants={};out.pixel_textures.clear();out.pixel_samplers.clear();
 }
 if(evidence){std::ofstream(dir/"vertex.ucode.txt")<<vs.GetUcodeDisassembly();
 std::ofstream(dir/"translation.txt")<<std::hex<<"vertex_modification="<<out.vertex_modification<<"\npixel_modification="<<out.pixel_modification<<"\ninterpolators="<<out.interpolators<<"\nbindless=true\nrov=false\n";}
 {
   std::lock_guard<std::mutex> lock(s_cache_mutex);
   auto it = s_cache.find(key);
   if (it != s_cache.end()) return it->second.get();
   const auto* result = pair.get();
   s_cache.emplace(key, std::move(pair));
   sslot = {sh_hash, vh, ps ? ph : 0, vm.value, ps ? pm.value : 0, render_scale, result};
   return result;
 }
}

bool TranslateGuestPair(const x::RegisterFile& regs,uint64_t vh,const std::vector<uint32_t>& vbe,uint64_t ph,const std::vector<uint32_t>& pbe,const std::filesystem::path& dir,TranslatedPair& out,std::string& e,bool evidence,uint32_t render_scale){
  const TranslatedPair* borrowed = FindOrTranslateGuestPair(regs, vh, vbe, ph, pbe, dir, e, evidence, render_scale);
  if (!borrowed) return false;
  out = *borrowed;
  return true;
}
}
