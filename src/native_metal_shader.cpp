#include "native_metal_shader.h"
#include "native_metal_scale.h"
#include "native_metal_timing.h"
#include <iostream>
#include <map>
#include <tuple>
#include <mutex>
#include <rex/graphics/registers.h>
#include <rex/graphics/util/draw.h>
#include <rex/string/buffer.h>
#include <rex/cvar.h>
#include "xenia/gpu/metal/dxbc_to_dxil_converter.h"
#include "xenia/gpu/metal/metal_shader_converter.h"
#include <xxhash.h>
#include <fstream>
#include <cstdio>
REXCVAR_DEFINE_BOOL(use_fuzzy_alpha_epsilon,false,"GPU","SDK DXBC default");
REXCVAR_DEFINE_STRING(native_metal_shader_cache_dir, "out/cache/metal_shaders", "Performance",
                     "Persistent disk cache for converted Metal shader libraries");
namespace cosmic::metal {
namespace rg=rex::graphics;namespace reg=rex::graphics::reg;
namespace {
bool Save(const std::filesystem::path& p,const void* data,size_t n){std::ofstream f(p,std::ios::binary);f.write(static_cast<const char*>(data),n);return bool(f);}
bool Convert(bool pixel,const std::vector<uint8_t>& dxbc,const std::filesystem::path& dir,std::vector<uint8_t>& out,std::string& e,bool evidence){
 const std::string cache_dir_str = REXCVAR_GET(native_metal_shader_cache_dir);
 std::filesystem::path cache_file;
 if (!cache_dir_str.empty() && !dxbc.empty()) {
   const uint64_t dxbc_hash = XXH3_64bits(dxbc.data(), dxbc.size());
   char hex[32];
   std::snprintf(hex, sizeof(hex), "%016llx", (unsigned long long)dxbc_hash);
   cache_file = std::filesystem::path(cache_dir_str) / (std::string(hex) + (pixel ? ".pixel.metallib" : ".vertex.metallib"));
   std::ifstream f(cache_file, std::ios::binary | std::ios::ate);
   if (f.is_open()) {
     auto sz = f.tellg();
     if (sz > 0) {
       out.resize(static_cast<size_t>(sz));
       f.seekg(0);
       f.read(reinterpret_cast<char*>(out.data()), sz);
       if (f.good()) {
         const char* stem = pixel ? "pixel" : "vertex";
         if (evidence && !Save(dir / (std::string(stem) + ".metallib"), out.data(), out.size())) {
           e = "shader evidence write failed";
           return false;
         }
         return true;
       }
     }
   }
 }
 using namespace xe::gpu::metal;DxbcToDxilConverter dxil;MetalShaderConverter msc;std::vector<uint8_t> intermediate;
 if(!dxil.Initialize(&e)||!dxil.Convert(dxbc,intermediate,&e)){e=std::string(pixel?"pixel":"vertex")+" DXBC->DXIL compiler error: "+e;return false;}
 if(!msc.Initialize(true,&e)||!msc.Convert(pixel?MetalShaderConverter::Stage::kFragment:MetalShaderConverter::Stage::kVertex,intermediate,out,&e)){e=std::string(pixel?"pixel":"vertex")+" DXIL->Metal compiler error: "+e;return false;}
 const char* stem=pixel?"pixel":"vertex";
 if(evidence&&(!Save(dir/(std::string(stem)+".dxil"),intermediate.data(),intermediate.size())||!Save(dir/(std::string(stem)+".metallib"),out.data(),out.size()))){e="shader evidence write failed";return false;}
 if (!cache_file.empty()) {
   std::error_code ec;
   std::filesystem::create_directories(cache_file.parent_path(), ec);
   Save(cache_file, out.data(), out.size());
 }
 return true;
}
}
const TranslatedPair* FindOrTranslateGuestPair(const rg::RegisterFile& regs,uint64_t vh,const std::vector<uint32_t>& vbe,uint64_t ph,const std::vector<uint32_t>& pbe,const std::filesystem::path& dir,std::string& e,bool evidence,uint32_t render_scale){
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
 static thread_local std::array<PreFastSlot, 64> s_pre_tls{};
 const std::array<uint32_t, 10> cur_sig = {
   regs[rg::XE_GPU_REG_SQ_PROGRAM_CNTL],
   regs[rg::XE_GPU_REG_PA_CL_CLIP_CNTL],
   regs[rg::XE_GPU_REG_RB_SURFACE_INFO],
   regs[rg::XE_GPU_REG_RB_COLORCONTROL],
   regs[rg::XE_GPU_REG_SQ_CONTEXT_MISC],
   regs[rg::XE_GPU_REG_SQ_INTERPOLATOR_CNTL],
   regs[rg::XE_GPU_REG_VGT_DRAW_INITIATOR],
   regs[rg::XE_GPU_REG_RB_MODECONTROL],
   regs[rg::XE_GPU_REG_RB_COLOR_MASK],
   regs[rg::XE_GPU_REG_RB_BLENDCONTROL0],
 };
 const uint64_t pre_hash = vh ^ (pbe.empty() ? 0ull : (ph * 0x9e3779b97f4a7c15ull)) ^
     (uint64_t(cur_sig[0]) << 3) ^ (uint64_t(cur_sig[7]) << 11) ^ (uint64_t(render_scale) << 17);
 auto& pre_slot = s_pre_tls[pre_hash & 63];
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
 static std::map<AnalyzedKey, std::shared_ptr<rg::DxbcShader>> s_analyzed_shaders;
 static std::mutex s_analyzed_mutex;

 auto get_analyzed = [&](rg::xenos::ShaderType type, uint64_t h, const std::vector<uint32_t>& be) -> std::shared_ptr<rg::DxbcShader> {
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
   auto shader = std::make_shared<rg::DxbcShader>(type, h, be.data(), be.size());
   rex::string::StringBuffer text;
   shader->AnalyzeUcode(text);
   if (!shader->is_ucode_analyzed()) {
     e = "guest shader analysis failed";
     return nullptr;
   }
   if (shader->memexport_eM_written()) {
     e = "memexport shader unsupported";
     return nullptr;
   }
   std::lock_guard<std::mutex> lock(s_analyzed_mutex);
   auto it = s_analyzed_shaders.find(AnalyzedKey{h,uint32_t(type),render_scale});
   if (it != s_analyzed_shaders.end()) return it->second;
   s_analyzed_shaders[AnalyzedKey{h,uint32_t(type),render_scale}] = shader;
   return shader;
 };

 auto vs_ptr = get_analyzed(rg::xenos::ShaderType::kVertex, vh, vbe);
 if (!vs_ptr) { if (e.empty()) e = "guest shader analysis failed"; return nullptr; }
 std::shared_ptr<rg::DxbcShader> ps_ptr;
 if (!pbe.empty()) {
   ps_ptr = get_analyzed(rg::xenos::ShaderType::kPixel, ph, pbe);
   if (!ps_ptr) { if (e.empty()) e = "guest shader analysis failed"; return nullptr; }
 }

 auto& vs = *vs_ptr;
 bool is_pixel_needed = ps_ptr && rg::draw_util::IsPixelShaderNeededWithRasterization(*ps_ptr, regs);
 auto ps = is_pixel_needed ? ps_ptr : nullptr;

 const auto program=regs.Get<reg::SQ_PROGRAM_CNTL>();
 const auto clip=regs.Get<reg::PA_CL_CLIP_CNTL>();
 const auto surface_info=regs.Get<reg::RB_SURFACE_INFO>();
 const auto color_control=regs.Get<reg::RB_COLORCONTROL>();
 const auto context_misc=regs.Get<reg::SQ_CONTEXT_MISC>();
 const auto interpolator_cntl=regs.Get<reg::SQ_INTERPOLATOR_CNTL>();
 const auto draw_init=regs.Get<reg::VGT_DRAW_INITIATOR>();

 uint32_t param_gen_pos=UINT32_MAX;
 uint32_t interpolators=ps ? (vs.writes_interpolators() & ps->GetInterpolatorInputMask(program,context_misc,param_gen_pos)) : 0;

 const RenderScale rs{render_scale};
 const uint32_t int_scale = (render_scale == RenderScale::k1_5x) ? 1u : render_scale;
 rg::DxbcShaderTranslator translator(rex::ui::GraphicsProvider::GpuVendorID(0), true, false,
                                     true, true, int_scale, int_scale);
 translator.SetShaderResolutionScale(rs.Factor(), rs.Factor());
 rg::DxbcShaderTranslator::Modification vm(translator.GetDefaultVertexShaderModification(vs.GetDynamicAddressableRegisterCount(program.vs_num_reg)));
 vm.vertex.interpolator_mask=interpolators;
 uint32_t user_clip_planes=clip.clip_disable?0:clip.ucp_ena;
 vm.vertex.user_clip_plane_count=rex::bit_count(user_clip_planes);
 vm.vertex.user_clip_plane_cull=uint32_t(user_clip_planes && clip.ucp_cull_only_ena);
 vm.vertex.point_ps_ucp_mode=clip.ps_ucp_mode;
 vm.vertex.vertex_kill_and=uint32_t((vs.writes_point_size_edge_flag_kill_vertex() & 0b100) && !clip.vtx_kill_or);
 vm.vertex.output_point_size=uint32_t((vs.writes_point_size_edge_flag_kill_vertex() & 0b001) && draw_init.prim_type==rg::xenos::PrimitiveType::kPointList);

 rg::DxbcShaderTranslator::Modification pm(0);
 if(ps){
  pm=rg::DxbcShaderTranslator::Modification(translator.GetDefaultPixelShaderModification(ps->GetDynamicAddressableRegisterCount(program.ps_num_reg)));
  pm.pixel.interpolator_mask=interpolators;
  pm.pixel.interpolators_centroid=interpolators & ~rg::xenos::GetInterpolatorSamplingPattern(surface_info.msaa_samples,context_misc.sc_sample_cntl,interpolator_cntl.sampling_pattern);
  if(param_gen_pos < rg::xenos::kMaxInterpolators){
    pm.pixel.param_gen_enable=1;
    pm.pixel.param_gen_interpolator=param_gen_pos;
    pm.pixel.param_gen_point=uint32_t(draw_init.prim_type==rg::xenos::PrimitiveType::kPointList);
  } else {
    pm.pixel.param_gen_enable=0;
    pm.pixel.param_gen_interpolator=0;
    pm.pixel.param_gen_point=0;
  }
  using M=rg::DxbcShaderTranslator::Modification::DepthStencilMode;
  pm.pixel.depth_stencil_mode=ps->implicit_early_z_write_allowed() && (!ps->writes_color_target(0) || !rg::draw_util::DoesCoverageDependOnAlpha(color_control)) ? M::kEarlyHint : M::kNoModifiers;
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
 static thread_local std::array<LocalShaderSlot, 4> s_tls_shader{};
 const uint64_t sh_hash = vh ^ (ps ? ph : 0) ^ vm.value ^ (ps ? pm.value : 0) ^ (uint64_t(render_scale) << 32);
 auto& sslot = s_tls_shader[sh_hash & 3];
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

 auto* vt=vs.GetOrCreateTranslation(vm.value);if(!translator.TranslateAnalyzedShader(*vt)||!vt->is_valid()){e="vertex Xenos->DXBC compiler error";return nullptr;}
 out.pixel_present=bool(ps);out.pixel_writes_depth=ps&&ps->writes_depth();out.interpolators=interpolators;
 out.vertex_modification=vm.value;out.vertex_constants=vs.constant_register_map();out.vertex_textures=vs.GetTextureBindingsAfterTranslation();out.vertex_samplers=vs.GetSamplerBindingsAfterTranslation();
 if((evidence&&!Save(dir/"vertex.dxbc",vt->translated_binary().data(),vt->translated_binary().size()))||!Convert(false,vt->translated_binary(),dir,out.vertex_metallib,e,evidence))return nullptr;

 if(ps){
  auto* pt=ps->GetOrCreateTranslation(pm.value);if(!translator.TranslateAnalyzedShader(*pt)||!pt->is_valid()){e="pixel Xenos->DXBC compiler error";return nullptr;}
  out.pixel_modification=pm.value;out.pixel_constants=ps->constant_register_map();out.pixel_textures=ps->GetTextureBindingsAfterTranslation();out.pixel_samplers=ps->GetSamplerBindingsAfterTranslation();
  if((evidence&&!Save(dir/"pixel.dxbc",pt->translated_binary().data(),pt->translated_binary().size()))||!Convert(true,pt->translated_binary(),dir,out.pixel_metallib,e,evidence))return nullptr;
  if(evidence)std::ofstream(dir/"pixel.ucode.txt")<<ps->ucode_disassembly();
 } else {
  out.pixel_modification=0;out.pixel_writes_depth=false;out.pixel_metallib.clear();out.pixel_constants={};out.pixel_textures.clear();out.pixel_samplers.clear();
 }
 if(evidence){std::ofstream(dir/"vertex.ucode.txt")<<vs.ucode_disassembly();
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

bool TranslateGuestPair(const rg::RegisterFile& regs,uint64_t vh,const std::vector<uint32_t>& vbe,uint64_t ph,const std::vector<uint32_t>& pbe,const std::filesystem::path& dir,TranslatedPair& out,std::string& e,bool evidence,uint32_t render_scale){
  const TranslatedPair* borrowed = FindOrTranslateGuestPair(regs, vh, vbe, ph, pbe, dir, e, evidence, render_scale);
  if (!borrowed) return false;
  out = *borrowed;
  return true;
}
}
