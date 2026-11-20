# Complete Native Metal Implementation Architecture & Codebase

This document aggregates all custom native Metal implementation files developed specifically for cosmicR milestone 3. It includes the full source code for every Metal component, eliminating the need to inspect multiple files across the repository.

## Architectural Overview
- **Zero-Copy Guest Memory:** Physical memory is mapped directly to Metal via `newBufferWithBytesNoCopy`, eliminating multi-gigabyte memcpy stalls.
- **Persistent Caching:** Shaders, render pipelines, sampler states, textures, front-buffer relative offsets, and resolve destination offsets are cached in memory.
- **Authentic Guest Pipeline:** Translates and runs genuine Xenos microcode via DXBC/DXIL/Metal Shader Converter; handles planar video (YUV) and DXT textures.
- **Batched Submission & Completion Fencing:** Clear passes, draw calls, color resolves, and depth resolves share command buffers and encode compute/render passes in exact execution order. Completion synchronization is deferred to submission boundaries (`kPresent`, `kEndTiling`, `kFrameEnd`). Uniform/descriptor buffers, vertex staging buffers, and video textures are recycled through a completion-fenced slot pool (`DrawResourceSlot`), eliminating dynamic allocation churn during draws.
- **GPU-Resident Color & Depth Resolves:** Compute kernels sample/average MSAA attachments, apply UNORM conversion, Xenos endian byte-swapping (`Endian::k8in32`), write private host textures, and scatter directly into shared guest physical memory without CPU round trips.
- **Authoritative GPU-Resolved Presentation Ownership:** Presentation presents directly from the authoritative GPU-resolved texture whenever address, layout, covered region, and freshness match and no CPU write has dirtied the surface. This bypasses redundant 921,600-element address loops, 3.6 MB staging memcpys, and compute decode passes while preserving automatic guest-memory fallback.

---

## File: `src/native_metal_timing.h`
*Thread-local inclusive wall clock and GPU execution time measurement*

```cpp
#pragma once
#include <array>
#include <chrono>
#include <cstdint>
#include <string_view>

namespace cosmic::metal::timing {
// Inclusive CPU wall times. Child scopes overlap parents: never sum all rows.
// GPU execution is a separate clock domain; gpu_wait includes queueing/waiting.
enum Metric : unsigned {
  Draw, Clear, Resolve, Present, OtherCommand, Evidence, Prune,
  ShaderTranslateCompile, PipelineCreate, GuestSnapshot, TextureUpload,
  ColorReadback, DepthReadback, RectClear, GpuWait, DrawEvidence,
  ResolveWriteback, PostResolveEvidence,
  ResolveCpuValidationEncoding, ResolveOffsetHandling, ResolveCompletionWait,
  Count
};
inline constexpr std::array<std::string_view, Count> names = {
  "draw", "clear", "resolve", "present", "other_command", "command_evidence", "prune",
  "shader_translate_compile", "pipeline_create", "guest_snapshot", "texture_upload",
  "color_readback", "depth_readback", "rect_clear", "gpu_wait", "draw_evidence",
  "resolve_guest_writeback_and_evidence", "post_resolve_readback_and_evidence",
  "resolve_cpu_validation_encoding", "resolve_offset_handling", "resolve_completion_wait"
};
using Clock = std::chrono::steady_clock;
inline double Milliseconds(Clock::duration d) { return std::chrono::duration<double,std::milli>(d).count(); }
struct Frame {
  std::array<double,Count> wall_ms{};
  std::array<uint64_t,Count> calls{};
  uint64_t snapshot_bytes=0, gpu_completed_buffers=0, gpu_timestamped_buffers=0;
  double gpu_execution_ms=0;
  void Add(Metric m,double ms) { wall_ms[m]+=ms; ++calls[m]; }
  void Gpu(double start_seconds,double end_seconds) {
    ++gpu_completed_buffers;
    if(start_seconds>0 && end_seconds>=start_seconds) {
      gpu_execution_ms+=(end_seconds-start_seconds)*1000; ++gpu_timestamped_buffers;
    }
  }
};
inline thread_local Frame* active=nullptr;
class Activate {
 public:
  explicit Activate(Frame& frame):previous_(active){active=&frame;}
  ~Activate(){active=previous_;}
 private: Frame* previous_;
};
class Scope {
 public:
  explicit Scope(Metric metric):frame_(active),metric_(metric),start_(Clock::now()){}
  ~Scope(){Stop();}
  void Stop(){if(frame_){frame_->Add(metric_,Milliseconds(Clock::now()-start_));frame_=nullptr;}}
 private: Frame* frame_; Metric metric_; Clock::time_point start_;
};
inline void Snapshot(uint64_t bytes){if(active)active->snapshot_bytes+=bytes;}
inline void Gpu(double start,double end){if(active)active->Gpu(start,end);}
}

```

---

## File: `src/native_metal_submission.h`
*Batched command buffer management, dependency boundaries, and GPU completion fencing*

```cpp
#pragma once
#import <Metal/Metal.h>
#include "native_metal_timing.h"
#include <string>

namespace cosmic::metal {
// Owned by the guest executor. Resource-retaining command buffers keep encoded
// attachments alive until the dependency boundary completes.
struct SubmissionBatch {
  id<MTLCommandBuffer> command=nil;
  id<MTLCommandQueue> queue=nil;
  uint64_t batch_id=1;
  bool Flush(std::string& error) {
    if(!command)return true;
    auto pending=command;command=nil;queue=nil;
    timing::Scope wait(timing::GpuWait);
    [pending commit];[pending waitUntilCompleted];wait.Stop();
    if(pending.status!=MTLCommandBufferStatusCompleted){error="Metal batched execution failed: "+std::string(pending.error.localizedDescription.UTF8String?:"unknown");return false;}
    timing::Gpu(pending.GPUStartTime,pending.GPUEndTime);
    ++batch_id;
    return true;
  }
};
inline thread_local SubmissionBatch* active_submission=nullptr;
struct SubmissionScope {
  SubmissionBatch* previous;
  explicit SubmissionScope(SubmissionBatch* batch):previous(active_submission){active_submission=batch;}
  ~SubmissionScope(){active_submission=previous;}
};
inline id<MTLCommandBuffer> BatchCommand(id<MTLCommandQueue> queue){
  if(!active_submission)return [queue commandBuffer];
  if(active_submission->command && active_submission->queue!=queue)return nil;
  if(!active_submission->command){active_submission->queue=queue;active_submission->command=[queue commandBuffer];}
  return active_submission->command;
}
inline bool FinishBatchCommand(id<MTLCommandBuffer> command,std::string& error,bool defer=false){
  if(!command){error="Metal command allocation or batch queue mismatch";return false;}
  if(active_submission && command==active_submission->command){
    return defer || active_submission->Flush(error);
  }
  timing::Scope wait(timing::GpuWait);[command commit];[command waitUntilCompleted];wait.Stop();
  if(command.status!=MTLCommandBufferStatusCompleted){error="Metal command failed";return false;}
  timing::Gpu(command.GPUStartTime,command.GPUEndTime);return true;
}
}

```

---

## File: `src/native_metal_edram.h`
*Physical 80x16-sample EDRAM tile layout and clear-word inheritance authority*

```cpp
#pragma once
#include <algorithm>
#include <cstdint>
#include <vector>

namespace cosmic::metal {
// Narrow authority: only words written by completed guest RGBA8 clears are
// known. Draws and depth writes invalidate their physical footprint. This is
// not a general render-target cache or a claim that new allocations are zero.
class ClearedEdram {
 public:
  struct Layout { uint32_t base_tiles, pitch_pixels, msaa; bool depth; };
  static constexpr uint32_t kWords = 2048 * 80 * 16;
  // ReXGlue render-target ownership uses 80x16-sample tiles; macXenos
  // metal_edram_msl.h xe_edram_offset_bytes spells out this same mapping.
  static uint64_t Word(Layout l, uint32_t x, uint32_t y, uint32_t sample) {
    uint64_t sx = (uint64_t(x) << (l.msaa >= 2)) + ((sample >> 1) & 1);
    uint64_t sy = (uint64_t(y) << (l.msaa >= 1)) + (sample & 1);
    uint64_t pitch = ((uint64_t(l.pitch_pixels) << (l.msaa >= 2)) + 79) / 80;
    uint64_t tile = l.base_tiles + (sy / 16) * pitch + sx / 80;
    uint32_t local_x = sx % 80;
    if (l.depth) local_x = local_x < 40 ? local_x + 40 : local_x - 40;
    return tile * 1280 + (sy % 16) * 80 + local_x;
  }
  void Update(Layout l, uint32_t x, uint32_t y, uint32_t w, uint32_t h,
              bool known_color_clear, uint32_t rgba = 0) {
    if (words_.empty()) { words_.resize(kWords); known_.resize(kWords, false); }
    // All samples of a pixel rectangle form a rectangle in sample space.
    // Fill contiguous physical row spans instead of addressing each sample.
    const uint64_t left=uint64_t(x)<<(l.msaa>=2), right=(uint64_t(x)+w)<<(l.msaa>=2);
    const uint64_t top=uint64_t(y)<<(l.msaa>=1), bottom=(uint64_t(y)+h)<<(l.msaa>=1);
    const uint64_t pitch=((uint64_t(l.pitch_pixels)<<(l.msaa>=2))+79)/80;
    const bool known=known_color_clear && !l.depth;
    for(uint64_t sy=top;sy<bottom;++sy) {
      for(uint64_t sx=left;sx<right;) {
        const uint64_t tile=l.base_tiles+(sy/16)*pitch+sx/80;
        const uint32_t local=sx%80;
        const uint32_t boundary=l.depth && local<40?40:80;
        const uint64_t count=std::min<uint64_t>(right-sx,boundary-local);
        const uint32_t physical=l.depth?(local<40?local+40:local-40):local;
        const uint64_t a=tile*1280+(sy%16)*80+physical;
        // Preserve wrap=false for expanded virtual targets.
        if(a<kWords) {
          const auto n=std::min<uint64_t>(count,kWords-a);
          std::fill(known_.begin()+a,known_.begin()+a+n,known);
          if(known)std::fill(words_.begin()+a,words_.begin()+a+n,rgba);
        }
        sx+=count;
      }
    }
  }
  bool Read(Layout l, uint32_t w, uint32_t h, std::vector<uint32_t>& pixels) const {
    pixels.clear(); if (l.msaa || l.depth || !l.pitch_pixels || known_.empty()) return false;
    for (uint32_t y=0;y<h;++y) for (uint32_t x=0;x<w;++x) {
      auto a=Word(l,x,y,0); if (a>=kWords || !known_[a]) return false;
    }
    pixels.resize(size_t(w)*h);
    for (uint32_t y=0;y<h;++y) for (uint32_t x=0;x<w;++x)
      pixels[size_t(y)*w+x]=words_[Word(l,x,y,0)];
    return true;
  }
 private:
  std::vector<uint32_t> words_;
  std::vector<bool> known_;
};
}

```

---

## File: `src/native_metal_shader.h`
*DXBC bytecode disassembly, hash validation, and Metal translation contracts*

```cpp
#pragma once
#include <cstdint>
#include <vector>
#include <string>
#include <filesystem>
#include <rex/graphics/register_file.h>
#include <rex/graphics/pipeline/shader/dxbc.h>
#include <rex/graphics/pipeline/shader/dxbc_translator.h>
namespace cosmic::metal {
struct TranslatedPair {
 std::vector<uint8_t> vertex_metallib, pixel_metallib;
 rex::graphics::Shader::ConstantRegisterMap vertex_constants{}, pixel_constants{};
 std::vector<rex::graphics::DxbcShader::TextureBinding> vertex_textures, pixel_textures;
 std::vector<rex::graphics::DxbcShader::SamplerBinding> vertex_samplers, pixel_samplers;
 uint32_t interpolators=0; bool pixel_present=false; uint64_t vertex_modification=0,pixel_modification=0;
};
// Uses current guest registers. Rejects every modification this first draw has
// not demonstrated, rather than compiling an incompatible variant.
bool TranslateGuestPair(const rex::graphics::RegisterFile& regs,uint64_t vertex_hash,
  const std::vector<uint32_t>& vertex_be,uint64_t pixel_hash,const std::vector<uint32_t>& pixel_be,
  const std::filesystem::path& dir,TranslatedPair&,std::string&,bool evidence=true);
}

```

---

## File: `src/native_metal_shader.cpp`
*DXBC-to-MSL translation pipeline via DXIL and metal-shader-converter*

```cpp
#include "native_metal_shader.h"
#include "native_metal_timing.h"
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
REXCVAR_DEFINE_BOOL(use_fuzzy_alpha_epsilon,false,"GPU","SDK DXBC default");
namespace cosmic::metal {
namespace rg=rex::graphics;namespace reg=rex::graphics::reg;
namespace {
bool Save(const std::filesystem::path& p,const void* data,size_t n){std::ofstream f(p,std::ios::binary);f.write(static_cast<const char*>(data),n);return bool(f);}
bool Convert(bool pixel,const std::vector<uint8_t>& dxbc,const std::filesystem::path& dir,std::vector<uint8_t>& out,std::string& e,bool evidence){
 using namespace xe::gpu::metal;DxbcToDxilConverter dxil;MetalShaderConverter msc;std::vector<uint8_t> intermediate;
 if(!dxil.Initialize(&e)||!dxil.Convert(dxbc,intermediate,&e)){e=std::string(pixel?"pixel":"vertex")+" DXBC->DXIL compiler error: "+e;return false;}
 if(!msc.Initialize(true,&e)||!msc.Convert(pixel?MetalShaderConverter::Stage::kFragment:MetalShaderConverter::Stage::kVertex,intermediate,out,&e)){e=std::string(pixel?"pixel":"vertex")+" DXIL->Metal compiler error: "+e;return false;}
 const char* stem=pixel?"pixel":"vertex";
 if(evidence&&(!Save(dir/(std::string(stem)+".dxil"),intermediate.data(),intermediate.size())||!Save(dir/(std::string(stem)+".metallib"),out.data(),out.size()))){e="shader evidence write failed";return false;}
 return true;
}
}
bool TranslateGuestPair(const rg::RegisterFile& regs,uint64_t vh,const std::vector<uint32_t>& vbe,uint64_t ph,const std::vector<uint32_t>& pbe,const std::filesystem::path& dir,TranslatedPair& out,std::string& e,bool evidence){
 timing::Scope translation_timing(timing::ShaderTranslateCompile);
 auto hash=[](const std::vector<uint32_t>& w){return XXH3_64bits(w.data(),w.size()*4);};
 if(vbe.empty()||hash(vbe)!=vh||(pbe.size()&&hash(pbe)!=ph)){e="guest shader identity mismatch";return false;}

 // In-memory cache keyed by authentic guest shader hashes, interpolator configuration, and raster state.
 using ShaderKey = std::tuple<uint64_t, uint64_t, uint32_t, uint32_t, uint32_t, uint32_t>;
 static std::map<ShaderKey, TranslatedPair> s_cache;
 static std::mutex s_cache_mutex;

 auto program=regs.Get<reg::SQ_PROGRAM_CNTL>();
 auto clip=regs.Get<reg::PA_CL_CLIP_CNTL>();
 auto surface_info=regs.Get<reg::RB_SURFACE_INFO>();
 auto color_control=regs.Get<reg::RB_COLORCONTROL>();

 ShaderKey key{vh, ph, program.value, clip.value, surface_info.value, color_control.value};
 {
   std::lock_guard<std::mutex> lock(s_cache_mutex);
   auto it = s_cache.find(key);
   if (it != s_cache.end()) {
     out = it->second;
     return true;
   }
 }

 if(evidence)std::filesystem::create_directories(dir);
 rg::DxbcShader vs(rg::xenos::ShaderType::kVertex,vh,vbe.data(),vbe.size());rex::string::StringBuffer text;vs.AnalyzeUcode(text);
 std::unique_ptr<rg::DxbcShader> ps;if(pbe.size()){ps=std::make_unique<rg::DxbcShader>(rg::xenos::ShaderType::kPixel,ph,pbe.data(),pbe.size());ps->AnalyzeUcode(text);}
 if(!vs.is_ucode_analyzed()||(ps&&!ps->is_ucode_analyzed())){e="guest shader analysis failed";return false;}
 if(vs.memexport_eM_written()||(ps&&ps->memexport_eM_written())){e="memexport shader unsupported";return false;}
 if(ps&&!rg::draw_util::IsPixelShaderNeededWithRasterization(*ps,regs))ps.reset();
 uint32_t param=UINT32_MAX;
 out.pixel_present=bool(ps);out.interpolators=ps?vs.writes_interpolators()&ps->GetInterpolatorInputMask(program,regs.Get<reg::SQ_CONTEXT_MISC>(),param):0;
 if(param!=UINT32_MAX){e="pixel parameter generation unsupported";return false;}
 if(!clip.clip_disable&&clip.ucp_ena){e="user clip planes unsupported";return false;}
 if(regs.Get<reg::VGT_DRAW_INITIATOR>().prim_type==rg::xenos::PrimitiveType::kPointList||(vs.writes_point_size_edge_flag_kill_vertex()&4)){e="point/vertex-kill shader modification unsupported";return false;}
 rg::DxbcShaderTranslator translator(rex::ui::GraphicsProvider::GpuVendorID(0),true,false);
 rg::DxbcShaderTranslator::Modification vm(translator.GetDefaultVertexShaderModification(vs.GetDynamicAddressableRegisterCount(program.vs_num_reg)));
 vm.vertex.interpolator_mask=out.interpolators;vm.vertex.point_ps_ucp_mode=clip.ps_ucp_mode;
 auto* vt=vs.GetOrCreateTranslation(vm.value);if(!translator.TranslateAnalyzedShader(*vt)||!vt->is_valid()){e="vertex Xenos->DXBC compiler error";return false;}
 out.vertex_modification=vm.value;out.vertex_constants=vs.constant_register_map();out.vertex_textures=vs.GetTextureBindingsAfterTranslation();out.vertex_samplers=vs.GetSamplerBindingsAfterTranslation();
 if((evidence&&!Save(dir/"vertex.dxbc",vt->translated_binary().data(),vt->translated_binary().size()))||!Convert(false,vt->translated_binary(),dir,out.vertex_metallib,e,evidence))return false;
 if(ps){
  rg::DxbcShaderTranslator::Modification pm(translator.GetDefaultPixelShaderModification(ps->GetDynamicAddressableRegisterCount(program.ps_num_reg)));
  pm.pixel.interpolator_mask=out.interpolators;
  pm.pixel.interpolators_centroid=out.interpolators&~rg::xenos::GetInterpolatorSamplingPattern(regs.Get<reg::RB_SURFACE_INFO>().msaa_samples,regs.Get<reg::SQ_CONTEXT_MISC>().sc_sample_cntl,regs.Get<reg::SQ_INTERPOLATOR_CNTL>().sampling_pattern);
  // Host render-target path, no depth attachment for this draw: SDK chooses
  // EarlyHint only under its implicit-early-Z coverage rule.
  using M=rg::DxbcShaderTranslator::Modification::DepthStencilMode;
  pm.pixel.depth_stencil_mode=ps->implicit_early_z_write_allowed()&&(!ps->writes_color_target(0)||!rg::draw_util::DoesCoverageDependOnAlpha(regs.Get<reg::RB_COLORCONTROL>()))?M::kEarlyHint:M::kNoModifiers;
  auto* pt=ps->GetOrCreateTranslation(pm.value);if(!translator.TranslateAnalyzedShader(*pt)||!pt->is_valid()){e="pixel Xenos->DXBC compiler error";return false;}
  out.pixel_modification=pm.value;out.pixel_constants=ps->constant_register_map();out.pixel_textures=ps->GetTextureBindingsAfterTranslation();out.pixel_samplers=ps->GetSamplerBindingsAfterTranslation();
  if((evidence&&!Save(dir/"pixel.dxbc",pt->translated_binary().data(),pt->translated_binary().size()))||!Convert(true,pt->translated_binary(),dir,out.pixel_metallib,e,evidence))return false;
  if(evidence)std::ofstream(dir/"pixel.ucode.txt")<<ps->ucode_disassembly();
 }
 if(evidence){std::ofstream(dir/"vertex.ucode.txt")<<vs.ucode_disassembly();
 std::ofstream(dir/"translation.txt")<<std::hex<<"vertex_modification="<<out.vertex_modification<<"\npixel_modification="<<out.pixel_modification<<"\ninterpolators="<<out.interpolators<<"\nbindless=true\nrov=false\n";}
 {
   std::lock_guard<std::mutex> lock(s_cache_mutex);
   s_cache.emplace(key, out);
 }
 return true;
}
}

```

---

## File: `src/native_metal_draw.h`
*Draw execution contracts, register states, texture bindings, and completion structures*

```cpp
#pragma once
#include <cstdint>
#include <string>
#include <vector>
#include <filesystem>
#include <rex/graphics/register_file.h>
#include "native_metal_shader.h"
namespace cosmic::metal {
struct ResolvedTexture {
  uint32_t address=0,format=0,width=0,height=0;
  void* texture=nullptr;
  uint32_t endian=0;
  uint32_t covered_min_x=0,covered_min_y=0,covered_max_x=0,covered_max_y=0;
  uint64_t last_resolve_sequence=0;
  bool dirty_by_cpu=false;
};
struct InlineCopy { uint32_t address=0; const uint8_t* data=nullptr; uint32_t size=0; };
struct DrawResult {
  uint64_t vertex_hash=0,pixel_hash=0;
  uint32_t changed_pixels=0;
  uint64_t passing_samples=0;
  bool pending=false;
};
bool ExecuteDraw(void* device,void* queue,void* target,const uint8_t* memory,
  const rex::graphics::RegisterFile& regs,uint64_t vertex_hash,const std::vector<uint32_t>& vertex,
  uint64_t pixel_hash,const std::vector<uint32_t>& pixel,const std::vector<ResolvedTexture>& resolved,const std::vector<InlineCopy>& copies,
  const std::filesystem::path& dir,DrawResult&,std::string&,bool evidence=true,bool verify_pixels=true);
// Observed depth-only EDRAM mode: no PS, depth test off, stencil Always/Replace.
bool ExecuteStencilDraw(void* device,void* queue,void* depth,const uint8_t* memory,
  const rex::graphics::RegisterFile& regs,uint64_t vertex_hash,const std::vector<uint32_t>& vertex,
  uint64_t pixel_hash,const std::vector<uint32_t>& pixel,const std::vector<InlineCopy>& copies,
  const std::filesystem::path& dir,DrawResult&,std::string&,bool evidence=true);
}

```

---

## File: `src/native_metal_draw.mm`
*Metal draw and stencil pipelines, descriptor argument heaps, texture samplers, and completion-fenced resource pool*

```objc
#include "native_metal_draw.h"
#include "native_metal_timing.h"
#include "native_metal_submission.h"
#include "native_metal_depth_resolve.h"
#import <Metal/Metal.h>
#define IR_PRIVATE_IMPLEMENTATION
#include <metal_irconverter_runtime.h>
#include <rex/graphics/registers.h>
#include <rex/graphics/util/draw.h>
#include <rex/graphics/pipeline/shader/dxbc_translator.h>
#include <rex/graphics/pipeline/texture/util.h>
#include <rex/graphics/pipeline/texture/cache.h>
#include <rex/graphics/pipeline/texture/conversion.h>
#include <rex/graphics/pipeline/texture/info.h>
#include <array>
#include <fstream>
#include <cstring>
#include <nlohmann/json.hpp>
namespace cosmic::metal {
namespace rg=rex::graphics;namespace reg=rex::graphics::reg;namespace x=rex::graphics::xenos;
namespace {
// Root ABI copied from pinned macXenos metal_binding_layout.h (ba46014b...).
// Its 25-slot order was converted into the existing MSC shaders.
enum Slot:uint32_t{kSrv0,kSrv1,kSrv2,kSrv3,kSrv10,kUav0,kUav1,kUav2,kUav3,kSampler0,kSystem,kFloatVertex,kBoolLoop,kFetchVertex,kIndicesVertex,kFloatHull,kFetchHull,kIndicesHull,kFloatDomain,kFetchDomain,kIndicesDomain,kFloatPixel,kFetchPixel,kIndicesPixel,kFunctionConstants,kSlotCount};
static_assert(kUav0==5&&kSystem==10&&kFloatPixel==21&&kSlotCount==25);
id<MTLFunction> Function(id<MTLDevice> d,const std::vector<uint8_t>& lib,MTLFunctionType type,std::string& e){
 dispatch_data_t data=dispatch_data_create(lib.data(),lib.size(),nullptr,DISPATCH_DATA_DESTRUCTOR_DEFAULT);NSError* n=nil;
 auto library=[d newLibraryWithData:data error:&n];if(!library){e=std::string("Metal library load error: ")+(n.localizedDescription.UTF8String?:"unknown");return nil;}
 id<MTLFunction> found=nil;for(NSString* name in library.functionNames){auto f=[library newFunctionWithName:name];if(f.functionType==type){if(found){e="ambiguous translated Metal library";return nil;}found=f;}}
 if(!found)e="translated library missing expected stage";return found;
}
MTLBlendFactor Factor(x::BlendFactor f,std::string& e){
 switch(f){case x::BlendFactor::kZero:return MTLBlendFactorZero;case x::BlendFactor::kOne:return MTLBlendFactorOne;
 case x::BlendFactor::kSrcColor:return MTLBlendFactorSourceColor;case x::BlendFactor::kOneMinusSrcColor:return MTLBlendFactorOneMinusSourceColor;
 case x::BlendFactor::kSrcAlpha:return MTLBlendFactorSourceAlpha;case x::BlendFactor::kOneMinusSrcAlpha:return MTLBlendFactorOneMinusSourceAlpha;
 case x::BlendFactor::kDstColor:return MTLBlendFactorDestinationColor;case x::BlendFactor::kOneMinusDstColor:return MTLBlendFactorOneMinusDestinationColor;
 case x::BlendFactor::kDstAlpha:return MTLBlendFactorDestinationAlpha;case x::BlendFactor::kOneMinusDstAlpha:return MTLBlendFactorOneMinusDestinationAlpha;
 default:e="blend factor "+std::to_string(uint32_t(f))+" unsupported";return MTLBlendFactorZero;}
}
// Guest-memory (CPU-loaded) DXT1 / DXT4_5 texture, following pinned SDK texture cache:
// GetSubresourcesFromFetchConstant, GetGuestTextureLayout, GetPackedMipOffset,
// GetTiledOffset2D and CopySwapBlock; host BC1/BC3 as in VulkanTextureCache.
// Loaded synchronously from the same guest-physical memory as the draw snapshot.
bool GuestTexture(id<MTLDevice> d,const uint8_t* memory,const x::xe_gpu_texture_fetch_t& fetch,
    const std::vector<ResolvedTexture>& resolved,const std::filesystem::path& dir,__strong id<MTLTexture>& out,
    uint32_t& levels,nlohmann::json& evidence,std::string& e,bool debug_evidence){
 timing::Scope upload_timing(timing::TextureUpload);
 namespace tu=rg::texture_util;
 if(!d.supportsBCTextureCompression){e="device lacks BC texture compression for guest DXT";return false;}
 const bool dxt1=fetch.format==x::TextureFormat::k_DXT1;
 if(!dxt1&&fetch.format!=x::TextureFormat::k_DXT4_5){e="guest texture format";return false;}

 // In-memory guest texture cache keyed by base_address, mip_address, size, format, endian
 using TexKey = std::tuple<uint32_t, uint32_t, uint32_t, uint32_t, uint32_t, uint32_t>;
 static std::map<TexKey, std::pair<id<MTLTexture>, uint32_t>> s_tex_cache;
 TexKey tkey{fetch.base_address, fetch.mip_address, fetch.size_2d.width, fetch.size_2d.height, uint32_t(fetch.format), uint32_t(fetch.endianness)};
 auto it = s_tex_cache.find(tkey);
 if (it != s_tex_cache.end()) {
   out = it->second.first;
   levels = it->second.second;
   return true;
 }

 const MTLPixelFormat host=dxt1?MTLPixelFormatBC1_RGBA:MTLPixelFormatBC3_RGBA;
 const uint32_t kBlock=rg::FormatInfo::Get(fetch.format)->bytes_per_block(),kLog2=dxt1?3:4;
 if(kBlock!=(dxt1?8u:16u)){e="SDK DXT block size mismatch";return false;}
 uint32_t wm1,hm1,dm1,base_page,mip_page,mip_min,mip_max;
 tu::GetSubresourcesFromFetchConstant(fetch,&wm1,&hm1,&dm1,&base_page,&mip_page,&mip_min,&mip_max);
 const uint32_t w=wm1+1,h=hm1+1;
 if(dm1||!base_page||mip_min!=0){e="guest DXT texture without base level / array unsupported";return false;}
 auto layout=tu::GetGuestTextureLayout(fetch.dimension,fetch.pitch,w,h,1,fetch.tiled,fetch.format,fetch.packed_mips,true,mip_max);
 levels=mip_max+1;
 auto td=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:host width:w height:h mipmapped:levels>1];
 td.mipmapLevelCount=levels;td.storageMode=MTLStorageModeShared;td.usage=MTLTextureUsageShaderRead|MTLTextureUsagePixelFormatView;
 out=[d newTextureWithDescriptor:td];if(!out){e="guest BC texture allocation failed";return false;}
 nlohmann::json level_json=nlohmann::json::array();std::vector<uint8_t> all;
 for(uint32_t level=0;level<levels;++level){
  const bool in_tail=level>=layout.packed_level;const uint32_t stored=in_tail?layout.packed_level:level;
  // Even when packed_level is zero, only level 0 comes from base_address.
  // The other packed levels live in a separate tail at mip_address (SDK).
  const bool from_base=level==0;
  const auto& L=from_base?layout.base:layout.mips[stored];
  const uint64_t origin=(uint64_t(from_base?base_page:mip_page)<<12)+(from_base?0:layout.mip_offsets_bytes[stored]);
  uint32_t ox=0,oy=0,oz=0;if(in_tail)tu::GetPackedMipOffset(w,h,1,fetch.format,level,ox,oy,oz);
  const uint32_t lw=std::max(w>>level,1u),lh=std::max(h>>level,1u),bx=(lw+3)/4,by=(lh+3)/4,pitch_blocks=L.row_pitch_bytes/kBlock;
  if(!L.row_pitch_bytes||uint64_t(origin)+L.level_data_extent_bytes>(512ull<<20)){e="guest DXT level outside guest physical memory";return false;}
  for(const auto& r:resolved){uint64_t rs=r.address,re=rs+uint64_t(r.width)*r.height*4;if(rs<uint64_t(origin)+L.level_data_extent_bytes&&origin<re){e="guest DXT level overlaps resolve output; ordering unproven";return false;}}
  std::vector<uint8_t> linear(size_t(bx)*by*kBlock);uint32_t zero_blocks=0;
  for(uint32_t y=0;y<by;++y)for(uint32_t xb=0;xb<bx;++xb){
   uint64_t off=fetch.tiled?uint64_t(uint32_t(tu::GetTiledOffset2D(int32_t(xb+ox),int32_t(y+oy),pitch_blocks,kLog2))):uint64_t(y+oy)*L.row_pitch_bytes+uint64_t(xb+ox)*kBlock;
   if(off+kBlock>L.level_data_extent_bytes||uint64_t(origin)+off+kBlock>(512ull<<20)){e="guest DXT block outside its level extent";return false;}
   uint8_t* dst=linear.data()+(size_t(y)*bx+xb)*kBlock;
   rg::texture_conversion::CopySwapBlock(fetch.endianness,dst,memory+origin+off,kBlock);
   bool zero=true;for(uint32_t i=0;i<kBlock;++i)zero&=dst[i]==0;zero_blocks+=zero;
  }
  // Raw guest bytes of this level's extent: independent re-derivation input.
  if(debug_evidence){std::ofstream raw(dir/("guest-texture-raw-level"+std::to_string(level)+".bin"),std::ios::binary);
  raw.write(reinterpret_cast<const char*>(memory+origin),L.level_data_extent_bytes);raw.close();
  if(!raw){e="guest texture raw evidence write failed";return false;}}
  [out replaceRegion:MTLRegionMake2D(0,0,lw,lh) mipmapLevel:level withBytes:linear.data() bytesPerRow:bx*kBlock];
  all.insert(all.end(),linear.begin(),linear.end());
  level_json.push_back({{"level",level},{"width",lw},{"height",lh},{"guest_origin",origin},{"packed_tail",in_tail},{"packed_offset_blocks",{ox,oy}},{"row_pitch_blocks",pitch_blocks},{"blocks",bx*by},{"all_zero_blocks",zero_blocks}});
 }
 if(debug_evidence){std::ofstream linear_file(dir/(dxt1?"guest-texture.bc1":"guest-texture.bc3"),std::ios::binary);
 linear_file.write(reinterpret_cast<const char*>(all.data()),all.size());linear_file.close();
 if(!linear_file){e="guest texture linear evidence write failed";return false;}}
 evidence={{"source","guest physical memory; CPU write provenance unverified"},{"guest_format",dxt1?"k_DXT1":"k_DXT4_5"},{"host_format",dxt1?"BC1_RGBA":"BC3_RGBA"},
  {"endian",uint32_t(fetch.endianness)},{"tiled",bool(fetch.tiled)},{"base_page",base_page},{"mip_page",mip_page},{"packed_mips",bool(fetch.packed_mips)},
  {"packed_level",layout.packed_level},{"mip_max_level",mip_max},{"levels",level_json},{"file",dxt1?"guest-texture.bc1":"guest-texture.bc3"},
  {"cpu_write_provenance_verified",false}};
 s_tex_cache.emplace(tkey, std::make_pair(out, levels));
 return true;
}
bool Op(x::BlendOp o,MTLBlendOperation& out,std::string& e){switch(o){case x::BlendOp::kAdd:out=MTLBlendOperationAdd;return true;case x::BlendOp::kSubtract:out=MTLBlendOperationSubtract;return true;case x::BlendOp::kMin:out=MTLBlendOperationMin;return true;case x::BlendOp::kMax:out=MTLBlendOperationMax;return true;case x::BlendOp::kRevSubtract:out=MTLBlendOperationReverseSubtract;return true;default:e="blend op unsupported";return false;}}
// Persistent zero-copy Metal buffer mapped over guest physical memory.
// Synchronous draw execution means guest memory is consistent during the command.
struct DrawResourceSlot {
  id<MTLBuffer> system = nil;
  id<MTLBuffer> vfb = nil;
  id<MTLBuffer> pfb = nil;
  id<MTLBuffer> bool_loop = nil;
  id<MTLBuffer> fetches = nil;
  id<MTLBuffer> pind = nil;
  id<MTLBuffer> views = nil;
  id<MTLBuffer> samplers = nil;
  id<MTLBuffer> table = nil;
  id<MTLBuffer> root = nil;
  id<MTLBuffer> visibility = nil;
  std::map<uint32_t, id<MTLBuffer>> vertex_staging;
  std::map<std::tuple<uint32_t, uint32_t, uint32_t>, id<MTLTexture>> planar_textures;
};
id<MTLBuffer> GetSharedGuestMemoryBuffer(id<MTLDevice> d, const uint8_t* memory) {
  static void* s_last_mem = nullptr;
  static __strong id<MTLBuffer> s_shared_buf = nil;
  if (!s_shared_buf || s_last_mem != (void*)memory) {
    s_last_mem = (void*)memory;
    s_shared_buf = [d newBufferWithBytesNoCopy:(void*)memory length:512u<<20 options:MTLResourceStorageModeShared deallocator:nil];
  }
  return s_shared_buf;
}
}
bool ExecuteDraw(void* dp,void* qp,void* tp,const uint8_t* memory,const rg::RegisterFile& regs,uint64_t vh,const std::vector<uint32_t>& vs,uint64_t ph,const std::vector<uint32_t>& ps,const std::vector<ResolvedTexture>& resolved,const std::vector<InlineCopy>& copies,const std::filesystem::path& dir,DrawResult& result,std::string& e,bool debug_evidence,bool verify_pixels){
 @autoreleasepool{
 verify_pixels |= debug_evidence;
 auto d=(__bridge id<MTLDevice>)dp;auto q=(__bridge id<MTLCommandQueue>)qp;auto target=(__bridge id<MTLTexture>)tp;
 if(!memory||!target||target.sampleCount!=1||target.pixelFormat!=MTLPixelFormatRGBA8Unorm){e="draw target/guest-memory contract unsupported";return false;}
 auto init=regs.Get<reg::VGT_DRAW_INITIATOR>();auto mode=regs.Get<reg::PA_SU_SC_MODE_CNTL>();auto depth=rg::draw_util::GetNormalizedDepthControl(regs);
 auto color=regs.Get<reg::RB_COLORCONTROL>();auto blend=regs.Get<reg::RB_BLENDCONTROL>(reg::RB_BLENDCONTROL::rt_register_indices[0]);
 const bool strip=init.prim_type==x::PrimitiveType::kTriangleStrip;
 const bool triangles=init.prim_type==x::PrimitiveType::kTriangleList;
 if((!strip&&!triangles)||init.source_select!=x::SourceSelect::kAutoIndex||init.major_mode!=x::MajorMode::kImplicit||!init.num_indices||(strip&&init.num_indices<3)||(triangles&&init.num_indices%3)){
  e="unsupported draw topology/source/count: primitive="+std::to_string(uint32_t(init.prim_type))+", source="+std::to_string(uint32_t(init.source_select))+", count="+std::to_string(uint32_t(init.num_indices));return false;
 }
 if(depth.z_enable||depth.stencil_enable||color.alpha_test_enable||color.alpha_to_mask_enable){e="depth/stencil/alpha-test/alpha-to-mask state unsupported";return false;}
 if(mode.poly_mode!=x::PolygonModeEnable::kDisabled||(mode.vtx_window_offset_enable&&regs[rg::XE_GPU_REG_PA_SC_WINDOW_OFFSET])||mode.poly_offset_front_enable||mode.poly_offset_back_enable){e="raster mode/nonzero window offset/depth bias unsupported";return false;}
 if(regs[rg::XE_GPU_REG_RB_COLOR_MASK]!=0xF||regs.Get<reg::RB_SURFACE_INFO>().msaa_samples!=x::MsaaSamples::k1X||regs.Get<reg::RB_COLOR_INFO>().color_format!=x::ColorRenderTargetFormat::k_8_8_8_8){e="render target format/mask/MSAA unsupported";return false;}
 if(regs[rg::XE_GPU_REG_SQ_VS_CONST]!=0xFF000||regs[rg::XE_GPU_REG_SQ_PS_CONST]!=0xFF100){e="constant bank bases unsupported";return false;}
 TranslatedPair shaders;if(!TranslateGuestPair(regs,vh,vs,ph,ps,dir/"shaders",shaders,e,debug_evidence))return false;
 const bool untextured = shaders.pixel_textures.empty() && shaders.pixel_samplers.empty();
 const bool planar=shaders.pixel_textures.size()==6&&shaders.pixel_samplers.size()==3;
 const bool defer_draw=active_submission && !verify_pixels && !debug_evidence;
 static std::vector<DrawResourceSlot> s_draw_pool;
 static uint64_t s_last_batch_id = UINT64_MAX;
 static size_t s_current_slot_index = 0;
 static id<MTLBuffer> s_null_buf = nil;
 if (!s_null_buf) s_null_buf = [d newBufferWithLength:4096 options:MTLResourceStorageModeShared];

 uint64_t current_batch_id = active_submission ? active_submission->batch_id : 0;
 if (!defer_draw) {
   s_current_slot_index = 0;
 } else {
   if (current_batch_id != s_last_batch_id) {
     s_last_batch_id = current_batch_id;
     s_current_slot_index = 0;
   }
 }
 size_t slot_idx = s_current_slot_index++;
 if (s_draw_pool.size() <= slot_idx) s_draw_pool.resize(slot_idx + 1);
 auto& pool_slot = s_draw_pool[slot_idx];
 if(!shaders.pixel_present||shaders.vertex_textures.size()||shaders.vertex_samplers.size()||(!untextured&&!planar&&(shaders.pixel_textures.size()!=2||shaders.pixel_samplers.size()!=1))){
  nlohmann::json textures=nlohmann::json::array();
  for(const auto& binding:shaders.pixel_textures){auto f=regs.GetTextureFetch(binding.fetch_constant);textures.push_back({{"fetch_constant",binding.fetch_constant},{"signed",binding.is_signed},{"dimension",uint32_t(binding.dimension)},{"format",uint32_t(f.format)},{"base_address",uint32_t(f.base_address)<<12},{"width",uint32_t(f.size_2d.width)+1},{"height",uint32_t(f.size_2d.height)+1},{"pitch",uint32_t(f.pitch)<<5},{"tiled",bool(f.tiled)},{"endian",uint32_t(f.endianness)}});}
  std::ofstream contract(dir/"unsupported-resources.json");contract<<nlohmann::json({{"primitive",uint32_t(init.prim_type)},{"source",uint32_t(init.source_select)},{"count",uint32_t(init.num_indices)},{"pixel_textures",textures},{"pixel_sampler_count",shaders.pixel_samplers.size()},{"vertex_texture_count",shaders.vertex_textures.size()}}).dump(2);contract.close();
  e=contract?"shader resource layout unsupported: "+std::to_string(shaders.pixel_textures.size())+" pixel texture views, "+std::to_string(shaders.pixel_samplers.size())+" samplers (requires single fetch-0 unsigned/signed pair)":"unsupported resource evidence write failed";return false;
 }
 const uint32_t texture_count=untextured?0:planar?3:1;
 std::array<id<MTLTexture>,3> bases{},texture_views{},null_textures{};
 std::array<id<MTLSamplerState>,3> sampler_states{};
 std::vector<uint32_t> indices(32,0);
 uint32_t addr=0,w=0,h=0,sw=0;
 nlohmann::json guest_texture_json,plane_evidence=nlohmann::json::array();
 for(uint32_t slot=0;slot<texture_count;++slot){
  const rg::DxbcShader::TextureBinding *unsigned_binding=nullptr,*signed_binding=nullptr;
 for(auto& t:shaders.pixel_textures){if(t.fetch_constant>=texture_count||t.dimension!=x::FetchOpDimension::k2D){e="texture binding outside supported 2D slots";return false;}if(t.fetch_constant==slot)(t.is_signed?signed_binding:unsigned_binding)=&t;}
 if(!unsigned_binding||!signed_binding){e="translator did not emit SDK unsigned/signed 2D pair";return false;}
 auto tb=*unsigned_binding;
 const rg::DxbcShader::SamplerBinding* sampler_binding=nullptr;
 for(const auto& candidate:shaders.pixel_samplers)if(candidate.fetch_constant==slot){if(sampler_binding){e="multiple samplers for one fetch unsupported";return false;}sampler_binding=&candidate;}
 if(!sampler_binding){e="missing fetch sampler";return false;}auto sb=*sampler_binding;
 auto fetch=regs.GetTextureFetch(tb.fetch_constant);
 if(tb.dimension!=x::FetchOpDimension::k2D||fetch.type!=x::FetchConstantType::kTexture||fetch.dimension!=x::DataDimension::k2DOrStacked||fetch.stacked||(!fetch.tiled&&!planar)){e="texture fetch outside supported 2D contract";return false;}
 addr=fetch.base_address<<12;w=fetch.size_2d.width+1;h=fetch.size_2d.height+1;
 const ResolvedTexture* source=nullptr;for(auto& r:resolved)if(r.address==addr&&r.format==6&&r.width==w&&r.height==h&&r.endian==uint32_t(fetch.endianness))source=&r;
 id<MTLTexture> guest_texture=nil;MTLPixelFormat view_format=MTLPixelFormatRGBA8Unorm;uint32_t view_levels=1;
 if(planar){
  timing::Scope upload_timing(timing::TextureUpload);
  const uint32_t pitch=uint32_t(fetch.pitch)<<5;
  if(fetch.format!=x::TextureFormat::k_8||fetch.tiled||fetch.endianness!=x::Endian::kNone||fetch.num_format||fetch.exp_adjust||fetch.mip_min_level||fetch.mip_max_level||fetch.mip_address||pitch<w||!addr||uint64_t(addr)+uint64_t(h-1)*pitch+w>(512ull<<20)){
    e="planar texture outside linear unsigned R8 base-level bounds contract";return false;
  }
  // Draw submission reuses textures from completion-fenced pool slots.
  auto pkey=std::make_tuple(slot,w,h);
  guest_texture=pool_slot.planar_textures[pkey];
  if(!guest_texture){
    auto td=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR8Unorm width:w height:h mipmapped:NO];
    td.storageMode=MTLStorageModeShared;td.usage=MTLTextureUsageShaderRead|MTLTextureUsagePixelFormatView;
    guest_texture=[d newTextureWithDescriptor:td];if(!guest_texture){e="R8 plane allocation failed";return false;}
    pool_slot.planar_textures[pkey]=guest_texture;
  }
  [guest_texture replaceRegion:MTLRegionMake2D(0,0,w,h) mipmapLevel:0 withBytes:memory+addr bytesPerRow:pitch];
  auto file="plane-"+std::to_string(slot)+".r8";
  if(debug_evidence){std::ofstream raw(dir/file,std::ios::binary);for(uint32_t y=0;y<h;++y)raw.write(reinterpret_cast<const char*>(memory+addr+size_t(y)*pitch),w);raw.close();if(!raw){e="plane evidence write failed";return false;}}
  plane_evidence.push_back({{"slot",slot},{"address",addr},{"width",w},{"height",h},{"pitch",pitch},{"file",file},{"cpu_writer_verified",false}});
  view_format=MTLPixelFormatR8Unorm;
 } else if(fetch.format==x::TextureFormat::k_8_8_8_8){
  if(!source){e="fetch-bound RGBA8 texture was not produced by an executed resolve";return false;}
 } else if(fetch.format==x::TextureFormat::k_DXT4_5||fetch.format==x::TextureFormat::k_DXT1){
  for(auto& r:resolved)if(r.address==addr){e="DXT fetch aliases a resolved RGBA8 texture; reinterpretation unsupported";return false;}
  if(!GuestTexture(d,memory,fetch,resolved,dir,guest_texture,view_levels,guest_texture_json,e,debug_evidence))return false;
  view_format=fetch.format==x::TextureFormat::k_DXT1?MTLPixelFormatBC1_RGBA:MTLPixelFormatBC3_RGBA;
 } else {e="texture format "+std::to_string(uint32_t(fetch.format))+" unsupported (resolved RGBA8 or guest DXT1/DXT4_5 only)";return false;}
 uint8_t signs=rg::texture_util::SwizzleSigns(fetch);if(signs!=0){e="texture signs/gamma unsupported";return false;}
 // Swizzle the host RGBA view exactly as the SDK texture cache would.
 sw=rg::TextureCache::GuestToHostSwizzle(fetch.swizzle,planar?x::XE_GPU_TEXTURE_SWIZZLE_RRRR:x::XE_GPU_TEXTURE_SWIZZLE_RGBA);
 auto map=[&](uint32_t c){c=(sw>>(3*c))&7;return c<4?MTLTextureSwizzle(MTLTextureSwizzleRed+c):c==4?MTLTextureSwizzleZero:MTLTextureSwizzleOne;};
 if(fetch.exp_adjust){e="texture exp_adjust unsupported";return false;}
 auto base=guest_texture?guest_texture:(__bridge id<MTLTexture>)source->texture;
 auto view=[base newTextureViewWithPixelFormat:view_format textureType:MTLTextureType2DArray levels:NSMakeRange(0,view_levels) slices:NSMakeRange(0,1) swizzle:MTLTextureSwizzleChannelsMake(map(0),map(1),map(2),map(3))];
 x::TextureFilter mag=sb.mag_filter==x::TextureFilter::kUseFetchConst?fetch.mag_filter:sb.mag_filter,min=sb.min_filter==x::TextureFilter::kUseFetchConst?fetch.min_filter:sb.min_filter,mip=sb.mip_filter==x::TextureFilter::kUseFetchConst?fetch.mip_filter:sb.mip_filter;
 x::AnisoFilter aniso=sb.aniso_filter==x::AnisoFilter::kUseFetchConst?fetch.aniso_filter:sb.aniso_filter;
 x::ClampMode cx,cy,cz;rg::texture_util::GetClampModesForDimension(fetch,cx,cy,cz);
 auto address=[&](x::ClampMode c,MTLSamplerAddressMode& out){if(c==x::ClampMode::kRepeat)out=MTLSamplerAddressModeRepeat;else if(c==x::ClampMode::kClampToEdge)out=MTLSamplerAddressModeClampToEdge;else return false;return true;};
 MTLSamplerAddressMode ax,ay,az;bool base_map=mip==x::TextureFilter::kBaseMap;
 if(aniso!=x::AnisoFilter::kDisabled||mag>x::TextureFilter::kLinear||min>x::TextureFilter::kLinear||(mip>x::TextureFilter::kLinear&&!base_map)||!address(cx,ax)||!address(cy,ay)||!address(cz,az)){e="sampler state outside repeat/clamp, point/linear/base-map contract";return false;}
 using SamplerKey=std::tuple<void*,uint32_t,uint32_t,uint32_t,uint32_t,uint32_t,uint32_t,uint32_t>;
 static std::map<SamplerKey,id<MTLSamplerState>> sampler_cache;
 SamplerKey sampler_key{(__bridge void*)d,uint32_t(mag),uint32_t(min),uint32_t(mip),uint32_t(ax),uint32_t(ay),uint32_t(az),uint32_t(fetch.mip_min_level)};
 auto sampler=sampler_cache[sampler_key];
 if(!sampler){
   auto sd=[MTLSamplerDescriptor new];sd.magFilter=mag==x::TextureFilter::kLinear?MTLSamplerMinMagFilterLinear:MTLSamplerMinMagFilterNearest;sd.minFilter=min==x::TextureFilter::kLinear?MTLSamplerMinMagFilterLinear:MTLSamplerMinMagFilterNearest;sd.mipFilter=mip==x::TextureFilter::kLinear?MTLSamplerMipFilterLinear:MTLSamplerMipFilterNearest;sd.sAddressMode=ax;sd.tAddressMode=ay;sd.rAddressMode=az;sd.lodMinClamp=fetch.mip_min_level;sd.lodMaxClamp=base_map?fetch.mip_min_level+0.25f:FLT_MAX;sd.supportArgumentBuffers=YES;
   sampler=[d newSamplerStateWithDescriptor:sd];
   if(sampler)sampler_cache[sampler_key]=sampler;
 }
 // SDK leaves an unreachable signed descriptor as kNullTexture2DArray.
 static std::map<void*,id<MTLTexture>> null_cache;
 auto null_texture=null_cache[(__bridge void*)d];
 if(!null_texture){auto nd=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:1 height:1 mipmapped:NO];nd.textureType=MTLTextureType2DArray;nd.arrayLength=1;nd.storageMode=MTLStorageModePrivate;nd.usage=MTLTextureUsageShaderRead;
   null_texture=[d newTextureWithDescriptor:nd];if(null_texture)null_cache[(__bridge void*)d]=null_texture;
 }
 if(!null_texture||!view||!sampler){e="texture/sampler allocation failed";return false;}
 bases[slot]=base;texture_views[slot]=view;null_textures[slot]=null_texture;sampler_states[slot]=sampler;
 if(tb.bindless_descriptor_index>=indices.size()||signed_binding->bindless_descriptor_index>=indices.size()||sb.bindless_descriptor_index>=indices.size()){e="binding index outside descriptor constants";return false;}
 indices[tb.bindless_descriptor_index]=slot*2;indices[signed_binding->bindless_descriptor_index]=slot*2+1;indices[sb.bindless_descriptor_index]=slot;
 }
 if(planar&&debug_evidence){std::ofstream metadata(dir/"planes.json");metadata<<plane_evidence.dump(2);metadata.close();if(!metadata){e="plane metadata write failed";return false;}}
 // Exact system constants for this observed non-indexed, non-ROV draw.
 rg::DxbcShaderTranslator::SystemConstants sys{};auto vte=regs.Get<reg::PA_CL_VTE_CNTL>();
 if(vte.vtx_xy_fmt)sys.flags|=rg::DxbcShaderTranslator::kSysFlag_XYDividedByW;if(vte.vtx_z_fmt)sys.flags|=rg::DxbcShaderTranslator::kSysFlag_ZDividedByW;if(vte.vtx_w0_fmt)sys.flags|=rg::DxbcShaderTranslator::kSysFlag_WNotReciprocal;
 sys.flags|=rg::DxbcShaderTranslator::kSysFlag_PrimitivePolygonal|(uint32_t(x::CompareFunction::kAlways)<<rg::DxbcShaderTranslator::kSysFlag_AlphaPassIfLess_Shift);
 sys.tessellation_factor_range_min=regs.Get<float>(rg::XE_GPU_REG_VGT_HOS_MIN_TESS_LEVEL)+1;sys.tessellation_factor_range_max=regs.Get<float>(rg::XE_GPU_REG_VGT_HOS_MAX_TESS_LEVEL)+1;
 sys.vertex_index_endian=x::Endian::kNone;sys.vertex_index_offset=regs.Get<reg::VGT_INDX_OFFSET>().indx_offset;sys.vertex_index_min=regs.Get<reg::VGT_MIN_VTX_INDX>().min_indx;sys.vertex_index_max=regs.Get<reg::VGT_MAX_VTX_INDX>().max_indx;
 rg::draw_util::ViewportInfo vp;rg::draw_util::GetHostViewportInfo(regs,1,1,true,16384,16384,false,depth,false,false,false,vp);
 for(int i=0;i<3;++i){sys.ndc_scale[i]=vp.ndc_scale[i];sys.ndc_offset[i]=vp.ndc_offset[i];}
 // All accepted fetch signs are unsigned (validated per slot above).

 for(int i=0;i<4;++i){auto ci=regs.Get<reg::RB_COLOR_INFO>(reg::RB_COLOR_INFO::rt_register_indices[i]);uint32_t bits=0x3F800000u+(uint32_t(ci.color_exp_bias)<<23);std::memcpy(&sys.color_exp_bias[i],&bits,4);}
 rg::draw_util::Scissor sc;rg::draw_util::GetScissor(regs,sc);
 if(!vp.xy_extent[0]||!vp.xy_extent[1]||!sc.extent[0]||!sc.extent[1]||sc.offset[0]+sc.extent[0]>target.width||sc.offset[1]+sc.extent[1]>target.height){e="viewport/scissor outside target";return false;}
 auto pack=[&](const rg::Shader::ConstantRegisterMap& m,uint32_t base){std::vector<uint8_t> out(16*std::max(1u,m.float_count));uint8_t* p=out.data();for(int b=0;b<4;++b){uint64_t bits=m.float_bitmap[b];while(bits){int i=__builtin_ctzll(bits);bits&=bits-1;std::memcpy(p,&regs[base+(b<<8)+(i<<2)],16);p+=16;}}return out;};
 auto vfloats=pack(shaders.vertex_constants,rg::XE_GPU_REG_SHADER_CONSTANT_000_X),pfloats=pack(shaders.pixel_constants,rg::XE_GPU_REG_SHADER_CONSTANT_256_X);
 auto buffer=[&](const void* bytes,size_t n){return [d newBufferWithBytes:bytes length:n options:MTLResourceStorageModeShared];};
 timing::Scope snapshot_timing(timing::GuestSnapshot);
 auto shared=GetSharedGuestMemoryBuffer(d, memory);
 snapshot_timing.Stop();timing::Snapshot(0);
 if(!shared){e="shared-memory buffer mapping failed";return false;}
 id<MTLBuffer> draw_shared = shared;
 auto cmd=BatchCommand(q);
 std::vector<std::pair<uint32_t, std::vector<uint8_t>>> original_words;
 for(auto& copy:copies){
   uint32_t physical=copy.address&0x1fffffff;
   if(copy.data && copy.size && uint64_t(physical)+copy.size <= shared.length){
     std::vector<uint8_t> orig(copy.size);
     std::memcpy(orig.data(), (uint8_t*)shared.contents + physical, copy.size);
     original_words.emplace_back(physical, std::move(orig));
     std::memcpy((uint8_t*)shared.contents + physical, copy.data, copy.size);
   }
 }
 if(planar){
  nlohmann::json vertices=nlohmann::json::array();
  for(uint32_t slot=0;slot<96;++slot)if(shaders.vertex_constants.vertex_fetch_bitmap[slot/32]&(1u<<(slot%32))){
    auto f=regs.GetVertexFetch(slot);uint64_t address=uint64_t(f.address)<<2,bytes=uint64_t(f.size)<<2;
    if(f.type!=x::FetchConstantType::kVertex||!bytes||address+bytes>shared.length){e="planar draw vertex fetch outside guest memory";return false;}
    // Capture only the bounded observed stream, never the 512 MB snapshot.
    if(bytes>(4u<<20)){e="planar vertex stream exceeds observed capture bound";return false;}
    auto file="vertex-fetch-"+std::to_string(slot)+".bin";if(debug_evidence){std::ofstream raw(dir/file,std::ios::binary);
    raw.write(static_cast<const char*>(shared.contents)+address,bytes);raw.close();if(!raw){e="vertex fetch evidence write failed";return false;}}
    vertices.push_back({{"slot",slot},{"address",address},{"size",bytes},{"file",file}});
  }
  if(debug_evidence){std::ofstream meta(dir/"vertex-fetches.json");meta<<vertices.dump(2);meta.close();if(!meta){e="vertex fetch metadata write failed";return false;}}
 }
 nlohmann::json inline_json=nlohmann::json::array();
 for(auto& copy:copies){uint32_t physical=copy.address&0x1fffffff;if(!copy.data||!copy.size||uint64_t(physical)+copy.size>shared.length){e="inline copy outside guest physical memory";return false;}
  inline_json.push_back({{"address",physical},{"size",copy.size}});
  if(debug_evidence)std::ofstream(dir/("inline-"+std::to_string(physical)+".bin"),std::ios::binary).write((const char*)copy.data,copy.size);}
 if(defer_draw){
   // Preserve guest addresses while snapshotting only streams actually fetched
   // by this shader. Ordered blits update the GPU address space before its draw.
   static std::map<void*,id<MTLBuffer>> gpu_guest_buffers;
   draw_shared=gpu_guest_buffers[(__bridge void*)d];
   if(!draw_shared){draw_shared=[d newBufferWithLength:512u<<20 options:MTLResourceStorageModePrivate];gpu_guest_buffers[(__bridge void*)d]=draw_shared;}
   if(!draw_shared){e="batched vertex address-space allocation failed";return false;}
   auto blit=[cmd blitCommandEncoder];
   for(uint32_t slot=0;slot<96;++slot)if(shaders.vertex_constants.vertex_fetch_bitmap[slot/32]&(1u<<(slot%32))){
     auto f=regs.GetVertexFetch(slot);uint64_t address=uint64_t(f.address)<<2,bytes=uint64_t(f.size)<<2;
     if(f.type!=x::FetchConstantType::kVertex || !bytes || address+bytes>shared.length){[blit endEncoding];e="batched vertex fetch bounds invalid";return false;}
     auto& snapshot=pool_slot.vertex_staging[slot];
     if(!snapshot || snapshot.length < bytes){
       snapshot=[d newBufferWithLength:std::max<size_t>(bytes, 4096) options:MTLResourceStorageModeShared];
     }
     if(!snapshot){[blit endEncoding];e="batched vertex snapshot allocation failed";return false;}
     std::memcpy(snapshot.contents, static_cast<const uint8_t*>(shared.contents)+address, bytes);
     [blit copyFromBuffer:snapshot sourceOffset:0 toBuffer:draw_shared destinationOffset:address size:bytes];
   }
   [blit endEncoding];
 }
 if (!pool_slot.system) pool_slot.system = [d newBufferWithLength:sizeof(sys) options:MTLResourceStorageModeShared];
 if (!pool_slot.vfb || pool_slot.vfb.length < vfloats.size()) pool_slot.vfb = [d newBufferWithLength:std::max(vfloats.size(), size_t(4096)) options:MTLResourceStorageModeShared];
 if (!pool_slot.pfb || pool_slot.pfb.length < pfloats.size()) pool_slot.pfb = [d newBufferWithLength:std::max(pfloats.size(), size_t(4096)) options:MTLResourceStorageModeShared];
 if (!pool_slot.bool_loop) pool_slot.bool_loop = [d newBufferWithLength:160 options:MTLResourceStorageModeShared];
 if (!pool_slot.fetches) pool_slot.fetches = [d newBufferWithLength:768 options:MTLResourceStorageModeShared];
 if (!pool_slot.pind || pool_slot.pind.length < indices.size() * 4) pool_slot.pind = [d newBufferWithLength:std::max(indices.size() * 4, size_t(256)) options:MTLResourceStorageModeShared];
 if (!pool_slot.views || pool_slot.views.length < std::max(1u, texture_count) * 2 * sizeof(IRDescriptorTableEntry))
   pool_slot.views = [d newBufferWithLength:std::max(8u, texture_count * 2) * sizeof(IRDescriptorTableEntry) options:MTLResourceStorageModeShared];
 if (!pool_slot.samplers || pool_slot.samplers.length < std::max(1u, texture_count) * sizeof(IRDescriptorTableEntry))
   pool_slot.samplers = [d newBufferWithLength:std::max(4u, texture_count) * sizeof(IRDescriptorTableEntry) options:MTLResourceStorageModeShared];
 if (!pool_slot.table) pool_slot.table = [d newBufferWithLength:3 * sizeof(IRDescriptorTableEntry) options:MTLResourceStorageModeShared];
 if (!pool_slot.root) pool_slot.root = [d newBufferWithLength:sizeof(uint64_t) * kSlotCount options:MTLResourceStorageModeShared];
 if (!pool_slot.visibility) pool_slot.visibility = [d newBufferWithLength:8 options:MTLResourceStorageModeShared];

 std::memcpy(pool_slot.system.contents, &sys, sizeof(sys));
 std::memcpy(pool_slot.vfb.contents, vfloats.data(), vfloats.size());
 std::memcpy(pool_slot.pfb.contents, pfloats.data(), pfloats.size());
 std::memcpy(pool_slot.bool_loop.contents, &regs[rg::XE_GPU_REG_SHADER_CONSTANT_BOOL_000_031], 160);
 std::memcpy(pool_slot.fetches.contents, &regs[rg::XE_GPU_REG_SHADER_CONSTANT_FETCH_00_0], 768);
 std::memcpy(pool_slot.pind.contents, indices.data(), indices.size() * 4);
 std::memset(pool_slot.visibility.contents, 0, 8);

 auto system = pool_slot.system, vfb = pool_slot.vfb, pfb = pool_slot.pfb, bool_loop = pool_slot.bool_loop, fetches = pool_slot.fetches;
 auto pind = pool_slot.pind, null_buffer = s_null_buf, views = pool_slot.views, samplers = pool_slot.samplers, table = pool_slot.table;
 auto root = pool_slot.root, visibility = pool_slot.visibility;
 if(untextured){
  IRDescriptorTableSetBuffer((IRDescriptorTableEntry*)views.contents,null_buffer.gpuAddress,null_buffer.length);
  IRDescriptorTableSetBuffer((IRDescriptorTableEntry*)views.contents+1,null_buffer.gpuAddress,null_buffer.length);
  IRDescriptorTableSetBuffer((IRDescriptorTableEntry*)samplers.contents,null_buffer.gpuAddress,null_buffer.length);
 }
 for(uint32_t slot=0;slot<texture_count;++slot){
  IRDescriptorTableSetTexture((IRDescriptorTableEntry*)views.contents+slot*2,texture_views[slot],0,0);
  IRDescriptorTableSetTexture((IRDescriptorTableEntry*)views.contents+slot*2+1,null_textures[slot],0,0);
  IRDescriptorTableSetSampler((IRDescriptorTableEntry*)samplers.contents+slot,sampler_states[slot],float(regs.GetTextureFetch(slot).lod_bias)/32.0f);
 }
 auto* entries=(IRDescriptorTableEntry*)table.contents;IRDescriptorTableSetBuffer(entries,draw_shared.gpuAddress,draw_shared.length);IRDescriptorTableSetBuffer(entries+1,null_buffer.gpuAddress,null_buffer.length);IRDescriptorTableSetBuffer(entries+2,null_buffer.gpuAddress,null_buffer.length);
 std::array<uint64_t,kSlotCount> root_values;root_values.fill(null_buffer.gpuAddress);
 root_values[kSrv0]=table.gpuAddress;root_values[kSrv1]=root_values[kSrv2]=root_values[kSrv3]=root_values[kSrv10]=views.gpuAddress;
 root_values[kUav0]=table.gpuAddress+sizeof(IRDescriptorTableEntry);root_values[kUav1]=root_values[kUav2]=root_values[kUav3]=views.gpuAddress;
 root_values[kSampler0]=samplers.gpuAddress;root_values[kSystem]=system.gpuAddress;root_values[kFloatVertex]=vfb.gpuAddress;root_values[kBoolLoop]=bool_loop.gpuAddress;root_values[kFetchVertex]=fetches.gpuAddress;
 root_values[kIndicesVertex]=null_buffer.gpuAddress;root_values[kFloatPixel]=pfb.gpuAddress;root_values[kFetchPixel]=fetches.gpuAddress;root_values[kIndicesPixel]=pind.gpuAddress;
 std::memcpy(root.contents,root_values.data(),sizeof(root_values));
 bool blend_on=!(blend.color_srcblend==x::BlendFactor::kOne&&blend.color_destblend==x::BlendFactor::kZero&&blend.color_comb_fcn==x::BlendOp::kAdd&&blend.alpha_srcblend==x::BlendFactor::kOne&&blend.alpha_destblend==x::BlendFactor::kZero&&blend.alpha_comb_fcn==x::BlendOp::kAdd);
 // Match the translation cache's full key; generated shaders depend on registers.
 using PipelineKey = std::tuple<void*, uint64_t, uint64_t, uint32_t, uint32_t, uint32_t, uint32_t, uint32_t>;
 static std::map<PipelineKey, id<MTLRenderPipelineState>> s_pipeline_cache;
 static std::mutex s_pso_mutex;

 PipelineKey pso_key{(__bridge void*)d, vh, ph, regs.Get<reg::SQ_PROGRAM_CNTL>().value, regs.Get<reg::PA_CL_CLIP_CNTL>().value, regs.Get<reg::RB_SURFACE_INFO>().value, regs.Get<reg::RB_COLORCONTROL>().value, blend.value};
 id<MTLRenderPipelineState> pipeline = nil;
 {
   std::lock_guard<std::mutex> lock(s_pso_mutex);
   auto it = s_pipeline_cache.find(pso_key);
   if (it != s_pipeline_cache.end()) pipeline = it->second;
 }
 if (!pipeline) {
   auto vf=Function(d,shaders.vertex_metallib,MTLFunctionTypeVertex,e);if(!vf)return false;auto pf=Function(d,shaders.pixel_metallib,MTLFunctionTypeFragment,e);if(!pf)return false;
   auto pd=[MTLRenderPipelineDescriptor new];pd.vertexFunction=vf;pd.fragmentFunction=pf;pd.colorAttachments[0].pixelFormat=MTLPixelFormatRGBA8Unorm;
   if(blend_on){auto c=pd.colorAttachments[0];c.blendingEnabled=YES;c.sourceRGBBlendFactor=Factor(blend.color_srcblend,e);c.destinationRGBBlendFactor=Factor(blend.color_destblend,e);c.sourceAlphaBlendFactor=Factor(blend.alpha_srcblend,e);c.destinationAlphaBlendFactor=Factor(blend.alpha_destblend,e);MTLBlendOperation o;if(!Op(blend.color_comb_fcn,o,e))return false;c.rgbBlendOperation=o;if(!Op(blend.alpha_comb_fcn,o,e))return false;c.alphaBlendOperation=o;if(!e.empty())return false;}
   timing::Scope pipeline_timing(timing::PipelineCreate);
   NSError* n=nil; pipeline=[d newRenderPipelineStateWithDescriptor:pd error:&n]; pipeline_timing.Stop();
   if(!pipeline){e=std::string("Metal pipeline creation error: ")+(n.localizedDescription.UTF8String?:"unknown");return false;}
   std::lock_guard<std::mutex> lock(s_pso_mutex);
   s_pipeline_cache.emplace(pso_key, pipeline);
 }
 size_t row=target.width*4,size=row*target.height;
 static id<MTLBuffer> s_draw_before = nil, s_draw_after = nil;
 static size_t s_draw_buf_size = 0;
 if (verify_pixels && (!s_draw_before || s_draw_buf_size < size)) {
   s_draw_buf_size = std::max(size, size_t(1280 * 720 * 4));
   s_draw_before = [d newBufferWithLength:s_draw_buf_size options:MTLResourceStorageModeShared];
   s_draw_after = [d newBufferWithLength:s_draw_buf_size options:MTLResourceStorageModeShared];
 }
 auto before = s_draw_before, after = s_draw_after;
 if(verify_pixels){auto blit=[cmd blitCommandEncoder];[blit copyFromTexture:target sourceSlice:0 sourceLevel:0 sourceOrigin:{} sourceSize:MTLSizeMake(target.width,target.height,1) toBuffer:before destinationOffset:0 destinationBytesPerRow:row destinationBytesPerImage:size];[blit endEncoding];}
  // Measure the authentic pipeline independently of whether its output bytes
  // differ from the loaded attachment. This buffer never supplies guest data.
  if(!visibility||!visibility.contents){e="draw visibility buffer allocation failed";return false;}
  std::memset(visibility.contents,0,8);
 auto pass=[MTLRenderPassDescriptor renderPassDescriptor];pass.colorAttachments[0].texture=target;pass.colorAttachments[0].loadAction=MTLLoadActionLoad;pass.colorAttachments[0].storeAction=MTLStoreActionStore;if(!defer_draw)pass.visibilityResultBuffer=visibility;
 auto enc=[cmd renderCommandEncoderWithDescriptor:pass];[enc setRenderPipelineState:pipeline];
 [enc setVertexBuffer:root offset:0 atIndex:kIRArgumentBufferBindPoint];[enc setFragmentBuffer:root offset:0 atIndex:kIRArgumentBufferBindPoint];
 [enc setVertexBuffer:views offset:0 atIndex:kIRDescriptorHeapBindPoint];[enc setFragmentBuffer:views offset:0 atIndex:kIRDescriptorHeapBindPoint];
 [enc setVertexBuffer:samplers offset:0 atIndex:kIRSamplerHeapBindPoint];[enc setFragmentBuffer:samplers offset:0 atIndex:kIRSamplerHeapBindPoint];
 for(id<MTLBuffer> r:@[draw_shared,system,vfb,pfb,bool_loop,fetches,pind,null_buffer,views,samplers,table,root])[enc useResource:r usage:MTLResourceUsageRead stages:MTLRenderStageVertex|MTLRenderStageFragment];
 for(uint32_t slot=0;slot<texture_count;++slot){[enc useResource:bases[slot] usage:MTLResourceUsageRead stages:MTLRenderStageFragment];[enc useResource:texture_views[slot] usage:MTLResourceUsageRead stages:MTLRenderStageFragment];[enc useResource:null_textures[slot] usage:MTLResourceUsageRead stages:MTLRenderStageFragment];}
 [enc setViewport:{double(vp.xy_offset[0]),double(vp.xy_offset[1]),double(vp.xy_extent[0]),double(vp.xy_extent[1]),vp.z_min,vp.z_max}];[enc setScissorRect:{sc.offset[0],sc.offset[1],sc.extent[0],sc.extent[1]}];
 // macXenos GetMetalCullFrontFaceState: face!=0 is clockwise. Verified
 // against active NativeX SPIR-V coverage for both startup VS classes.
 [enc setFrontFacingWinding:mode.face?MTLWindingClockwise:MTLWindingCounterClockwise];
 [enc setCullMode:mode.cull_front&&mode.cull_back?MTLCullModeNone:mode.cull_front?MTLCullModeFront:mode.cull_back?MTLCullModeBack:MTLCullModeNone];
 if(mode.cull_front&&mode.cull_back){e="both faces culled";return false;}
 [enc setBlendColorRed:regs.Get<float>(rg::XE_GPU_REG_RB_BLEND_RED) green:regs.Get<float>(rg::XE_GPU_REG_RB_BLEND_GREEN) blue:regs.Get<float>(rg::XE_GPU_REG_RB_BLEND_BLUE) alpha:regs.Get<float>(rg::XE_GPU_REG_RB_BLEND_ALPHA)];
  if(!defer_draw)[enc setVisibilityResultMode:MTLVisibilityResultModeCounting offset:0];
  IRRuntimeDrawPrimitives(enc,strip?MTLPrimitiveTypeTriangleStrip:MTLPrimitiveTypeTriangle,0,init.num_indices,1,0);[enc endEncoding];
 if(verify_pixels){auto blit=[cmd blitCommandEncoder];[blit copyFromTexture:target sourceSlice:0 sourceLevel:0 sourceOrigin:{} sourceSize:MTLSizeMake(target.width,target.height,1) toBuffer:after destinationOffset:0 destinationBytesPerRow:row destinationBytesPerImage:size];[blit endEncoding];}
 if(!FinishBatchCommand(cmd,e,defer_draw))return false;
 result.pending=defer_draw;
 auto* b=(const uint8_t*)before.contents;auto* c=(const uint8_t*)after.contents;if(verify_pixels)for(size_t i=0;i<size;i+=4)result.changed_pixels+=std::memcmp(b+i,c+i,4)!=0;
  if(!defer_draw)std::memcpy(&result.passing_samples,visibility.contents,8);
 for(const auto& orig: original_words){
   std::memcpy((uint8_t*)shared.contents + orig.first, orig.second.data(), orig.second.size());
 }
 timing::Scope evidence_timing(timing::DrawEvidence);
 if(debug_evidence && (dir.string().find("undefined")!=std::string::npos || dir.string().find("draw-6")!=std::string::npos)) {
   std::ofstream(dir/"target-before.rgba",std::ios::binary).write((const char*)b,size);
   std::ofstream(dir/"target-after.rgba",std::ios::binary).write((const char*)c,size);
 }
 result.vertex_hash=vh;result.pixel_hash=ph;
  if(debug_evidence)std::ofstream(dir/"draw.json")<<nlohmann::json({{"vertex_hash",vh},{"pixel_hash",ph},{"texture_address",addr},{"texture_size",{w,h}},{"swizzle",sw},{"viewport",{vp.xy_offset[0],vp.xy_offset[1],vp.xy_extent[0],vp.xy_extent[1]}},{"scissor",{sc.offset[0],sc.offset[1],sc.extent[0],sc.extent[1]}},{"blend",blend.value},{"cull_front",uint32_t(mode.cull_front)},{"cull_back",uint32_t(mode.cull_back)},{"face_cw",uint32_t(mode.face)},{"changed_pixels",result.changed_pixels},{"passing_samples",result.passing_samples},{"gpu_completed",true},{"inline_copies",inline_json},{"guest_texture",guest_texture_json}}).dump(2);
 return true;
 }
}
bool ExecuteStencilDraw(void* dp,void* qp,void* tp,const uint8_t* memory,const rg::RegisterFile& regs,
    uint64_t vh,const std::vector<uint32_t>& vs,uint64_t ph,const std::vector<uint32_t>& ps,
    const std::vector<InlineCopy>& copies,const std::filesystem::path& dir,DrawResult& result,std::string& e,bool debug_evidence){
 @autoreleasepool {
  auto d=(__bridge id<MTLDevice>)dp;auto q=(__bridge id<MTLCommandQueue>)qp;auto target=(__bridge id<MTLTexture>)tp;
  auto depth=rg::draw_util::GetNormalizedDepthControl(regs);auto init=regs.Get<reg::VGT_DRAW_INITIATOR>();
  auto mode=regs.Get<reg::PA_SU_SC_MODE_CNTL>();auto masks=regs.Get<reg::RB_STENCILREFMASK>();
  auto color=regs.Get<reg::RB_COLORCONTROL>();
  if(!memory||!target||target.pixelFormat!=MTLPixelFormatDepth32Float_Stencil8||target.sampleCount!=1||
     regs.Get<reg::RB_DEPTH_INFO>().depth_format!=x::DepthRenderTargetFormat::kD24S8||
     regs.Get<reg::RB_SURFACE_INFO>().msaa_samples!=x::MsaaSamples::k1X||
     regs.Get<reg::RB_MODECONTROL>().edram_mode!=x::EdramMode::kDepthOnly||regs[rg::XE_GPU_REG_RB_COLOR_MASK]||
     depth.z_enable||!depth.stencil_enable||depth.backface_enable||depth.stencilfunc!=x::CompareFunction::kAlways||
     depth.stencilzpass!=x::StencilOp::kReplace||masks.stencilmask!=255||masks.stencilwritemask!=255||
     init.prim_type!=x::PrimitiveType::kTriangleList||init.source_select!=x::SourceSelect::kAutoIndex||
     init.major_mode!=x::MajorMode::kImplicit||init.num_indices!=3||color.alpha_test_enable||color.alpha_to_mask_enable||
     mode.poly_mode!=x::PolygonModeEnable::kDisabled||(mode.vtx_window_offset_enable&&regs[rg::XE_GPU_REG_PA_SC_WINDOW_OFFSET])||
     mode.poly_offset_front_enable||mode.poly_offset_back_enable||(mode.cull_front&&mode.cull_back)){
    e="draw outside observed untextured stencil-only Always/Replace triangle contract";return false;
  }
  TranslatedPair shaders;if(!TranslateGuestPair(regs,vh,vs,ph,ps,dir/"shaders",shaders,e,debug_evidence))return false;
  if(shaders.pixel_present||!shaders.vertex_textures.empty()||!shaders.vertex_samplers.empty()||
     shaders.vertex_constants.float_count){e="stencil-only shader requires unsupported resources/constants or pixel stage";return false;}
  rg::draw_util::ViewportInfo vp;rg::draw_util::GetHostViewportInfo(regs,1,1,true,16384,16384,true,depth,false,false,false,vp);
  rg::draw_util::Scissor sc;rg::draw_util::GetScissor(regs,sc);
  if(!vp.xy_extent[0]||!vp.xy_extent[1]||!sc.extent[0]||!sc.extent[1]||
     uint64_t(sc.offset[0])+sc.extent[0]>target.width||uint64_t(sc.offset[1])+sc.extent[1]>target.height){e="stencil-only viewport/scissor outside target";return false;}
  rg::DxbcShaderTranslator::SystemConstants sys{};auto vte=regs.Get<reg::PA_CL_VTE_CNTL>();
  if(vte.vtx_xy_fmt)sys.flags|=rg::DxbcShaderTranslator::kSysFlag_XYDividedByW;
  if(vte.vtx_z_fmt)sys.flags|=rg::DxbcShaderTranslator::kSysFlag_ZDividedByW;
  if(vte.vtx_w0_fmt)sys.flags|=rg::DxbcShaderTranslator::kSysFlag_WNotReciprocal;
  sys.flags|=rg::DxbcShaderTranslator::kSysFlag_PrimitivePolygonal;
  sys.vertex_index_endian=x::Endian::kNone;sys.vertex_index_offset=regs.Get<reg::VGT_INDX_OFFSET>().indx_offset;
  sys.vertex_index_min=regs.Get<reg::VGT_MIN_VTX_INDX>().min_indx;sys.vertex_index_max=regs.Get<reg::VGT_MAX_VTX_INDX>().max_indx;
  sys.tessellation_factor_range_min=regs.Get<float>(rg::XE_GPU_REG_VGT_HOS_MIN_TESS_LEVEL)+1;
  sys.tessellation_factor_range_max=regs.Get<float>(rg::XE_GPU_REG_VGT_HOS_MAX_TESS_LEVEL)+1;
  for(int i=0;i<3;++i){sys.ndc_scale[i]=vp.ndc_scale[i];sys.ndc_offset[i]=vp.ndc_offset[i];}
  auto buffer=[&](const void* data,size_t size){return [d newBufferWithBytes:data length:size options:MTLResourceStorageModeShared];};
  timing::Scope snapshot_timing(timing::GuestSnapshot);
  auto shared=GetSharedGuestMemoryBuffer(d, memory);
  snapshot_timing.Stop();timing::Snapshot(0);
  if(!shared){e="stencil shared-memory mapping failed";return false;}
  id<MTLBuffer> draw_shared = shared;
  std::vector<std::pair<uint32_t, std::vector<uint8_t>>> original_words;
  for(const auto& copy:copies){
    uint32_t physical=copy.address&0x1fffffff;
    if(copy.data && copy.size && uint64_t(physical)+copy.size <= shared.length){
      std::vector<uint8_t> orig(copy.size);
      std::memcpy(orig.data(), (uint8_t*)shared.contents + physical, copy.size);
      original_words.emplace_back(physical, std::move(orig));
      std::memcpy((uint8_t*)shared.contents + physical, copy.data, copy.size);
    }
  }
  static id<MTLBuffer> s_stencil_system = nil;
  static id<MTLBuffer> s_stencil_unused = nil;
  static id<MTLBuffer> s_stencil_bool_loop = nil;
  static id<MTLBuffer> s_stencil_fetches = nil;
  static id<MTLBuffer> s_stencil_descriptors = nil;
  static id<MTLBuffer> s_stencil_root = nil;
  static id<MTLBuffer> s_stencil_visibility = nil;
  if (!s_stencil_system) s_stencil_system = [d newBufferWithLength:sizeof(sys) options:MTLResourceStorageModeShared];
  if (!s_stencil_unused) s_stencil_unused = [d newBufferWithLength:4096 options:MTLResourceStorageModeShared];
  if (!s_stencil_bool_loop) s_stencil_bool_loop = [d newBufferWithLength:160 options:MTLResourceStorageModeShared];
  if (!s_stencil_fetches) s_stencil_fetches = [d newBufferWithLength:768 options:MTLResourceStorageModeShared];
  if (!s_stencil_descriptors) s_stencil_descriptors = [d newBufferWithLength:3*sizeof(IRDescriptorTableEntry) options:MTLResourceStorageModeShared];
  if (!s_stencil_root) s_stencil_root = [d newBufferWithLength:sizeof(std::array<uint64_t,kSlotCount>) options:MTLResourceStorageModeShared];
  if (!s_stencil_visibility) s_stencil_visibility = [d newBufferWithLength:8 options:MTLResourceStorageModeShared];

  std::memcpy(s_stencil_system.contents, &sys, sizeof(sys));
  std::memcpy(s_stencil_bool_loop.contents, &regs[rg::XE_GPU_REG_SHADER_CONSTANT_BOOL_000_031], 160);
  std::memcpy(s_stencil_fetches.contents, &regs[rg::XE_GPU_REG_SHADER_CONSTANT_FETCH_00_0], 768);
  auto system = s_stencil_system, unused = s_stencil_unused;
  auto bool_loop = s_stencil_bool_loop, fetches = s_stencil_fetches, descriptors = s_stencil_descriptors;
  if(!system||!unused||!bool_loop||!fetches||!descriptors){e="stencil binding allocation failed";return false;}
  auto* entries=(IRDescriptorTableEntry*)descriptors.contents;
  IRDescriptorTableSetBuffer(entries,draw_shared.gpuAddress,draw_shared.length);
  IRDescriptorTableSetBuffer(entries+1,unused.gpuAddress,unused.length);IRDescriptorTableSetBuffer(entries+2,unused.gpuAddress,unused.length);
  std::array<uint64_t,kSlotCount> addresses;addresses.fill(unused.gpuAddress);
  addresses[kSrv0]=descriptors.gpuAddress;addresses[kUav0]=descriptors.gpuAddress+sizeof(IRDescriptorTableEntry);
  addresses[kSystem]=system.gpuAddress;addresses[kBoolLoop]=bool_loop.gpuAddress;addresses[kFetchVertex]=fetches.gpuAddress;
  std::memcpy(s_stencil_root.contents, addresses.data(), sizeof(addresses));
  auto root = s_stencil_root, visibility = s_stencil_visibility;
  if(!root||!visibility){e="stencil root/visibility allocation failed";return false;}std::memset(visibility.contents,0,8);
  using StencilKey=std::tuple<void*,uint64_t,uint64_t,uint32_t,uint32_t,uint32_t,uint32_t,uint32_t>;
  static std::map<StencilKey,id<MTLRenderPipelineState>> s_stencil_pipelines;
  StencilKey key{(__bridge void*)d,vh,ph,regs.Get<reg::SQ_PROGRAM_CNTL>().value,regs.Get<reg::PA_CL_CLIP_CNTL>().value,regs.Get<reg::RB_SURFACE_INFO>().value,regs.Get<reg::RB_COLORCONTROL>().value,uint32_t(target.pixelFormat)};
  id<MTLRenderPipelineState> pipeline = s_stencil_pipelines[key];
  if(!pipeline) {
    auto vf=Function(d,shaders.vertex_metallib,MTLFunctionTypeVertex,e);if(!vf)return false;
    auto pd=[MTLRenderPipelineDescriptor new];pd.vertexFunction=vf;pd.depthAttachmentPixelFormat=target.pixelFormat;pd.stencilAttachmentPixelFormat=target.pixelFormat;
    timing::Scope pipeline_timing(timing::PipelineCreate);
    NSError* n=nil; pipeline=[d newRenderPipelineStateWithDescriptor:pd error:&n]; pipeline_timing.Stop();
    if(!pipeline){e="stencil pipeline creation failed: "+std::string(n.localizedDescription.UTF8String?:"unknown");return false;}
    s_stencil_pipelines[key] = pipeline;
  }
  static constexpr MTLStencilOperation ops[]={MTLStencilOperationKeep,MTLStencilOperationZero,MTLStencilOperationReplace,MTLStencilOperationIncrementClamp,MTLStencilOperationDecrementClamp,MTLStencilOperationInvert,MTLStencilOperationIncrementWrap,MTLStencilOperationDecrementWrap};
  static std::map<std::tuple<void*,uint32_t,uint32_t,uint32_t,uint32_t,uint32_t>,id<MTLDepthStencilState>> s_stencil_states;
  auto ds_idx=std::make_tuple((__bridge void*)d,uint32_t(masks.stencilmask),uint32_t(masks.stencilwritemask),uint32_t(depth.stencilfail),uint32_t(depth.stencilzfail),uint32_t(depth.stencilzpass));
  id<MTLDepthStencilState> ds = s_stencil_states[ds_idx];
  if(!ds) {
    auto sd=[MTLStencilDescriptor new];sd.stencilCompareFunction=MTLCompareFunctionAlways;
    sd.stencilFailureOperation=ops[uint32_t(depth.stencilfail)];sd.depthFailureOperation=ops[uint32_t(depth.stencilzfail)];sd.depthStencilPassOperation=ops[uint32_t(depth.stencilzpass)];
    sd.readMask=masks.stencilmask;sd.writeMask=masks.stencilwritemask;
    auto dd=[MTLDepthStencilDescriptor new];dd.depthCompareFunction=MTLCompareFunctionAlways;dd.depthWriteEnabled=NO;
    dd.frontFaceStencil=sd;dd.backFaceStencil=sd; ds=[d newDepthStencilStateWithDescriptor:dd];
    if(!ds){e="stencil state allocation failed";return false;}
    s_stencil_states[ds_idx] = ds;
  }
  std::vector<uint32_t> before,after;
  if(debug_evidence && !ReadDepthSample(dp,qp,tp,0,target.width,target.height,before,e))return false;
  auto command=[q commandBuffer];auto pass=[MTLRenderPassDescriptor renderPassDescriptor];
  pass.depthAttachment.texture=target;pass.depthAttachment.loadAction=MTLLoadActionLoad;pass.depthAttachment.storeAction=MTLStoreActionStore;
  pass.stencilAttachment.texture=target;pass.stencilAttachment.loadAction=MTLLoadActionLoad;pass.stencilAttachment.storeAction=MTLStoreActionStore;pass.visibilityResultBuffer=visibility;
  auto enc=[command renderCommandEncoderWithDescriptor:pass];if(!command||!enc){e="stencil command/encoder allocation failed";return false;}
  [enc setRenderPipelineState:pipeline];[enc setDepthStencilState:ds];[enc setStencilReferenceValue:masks.stencilref];
  [enc setVertexBuffer:root offset:0 atIndex:kIRArgumentBufferBindPoint];
  [enc setVertexBuffer:unused offset:0 atIndex:kIRDescriptorHeapBindPoint];[enc setVertexBuffer:unused offset:0 atIndex:kIRSamplerHeapBindPoint];
  for(id<MTLBuffer> b:@[draw_shared,system,unused,bool_loop,fetches,descriptors,root])[enc useResource:b usage:MTLResourceUsageRead stages:MTLRenderStageVertex];
  [enc setViewport:{double(vp.xy_offset[0]),double(vp.xy_offset[1]),double(vp.xy_extent[0]),double(vp.xy_extent[1]),vp.z_min,vp.z_max}];
  [enc setScissorRect:{sc.offset[0],sc.offset[1],sc.extent[0],sc.extent[1]}];
  [enc setFrontFacingWinding:mode.face?MTLWindingClockwise:MTLWindingCounterClockwise];
  [enc setCullMode:mode.cull_front?MTLCullModeFront:mode.cull_back?MTLCullModeBack:MTLCullModeNone];
  [enc setVisibilityResultMode:MTLVisibilityResultModeCounting offset:0];IRRuntimeDrawPrimitives(enc,MTLPrimitiveTypeTriangle,0,3,1,0);[enc endEncoding];
  timing::Scope wait_timing(timing::GpuWait);
  [command commit];[command waitUntilCompleted];wait_timing.Stop();
  if(command.status==MTLCommandBufferStatusCompleted)timing::Gpu(command.GPUStartTime,command.GPUEndTime);
  if(command.status!=MTLCommandBufferStatusCompleted){e="stencil GPU execution failed: "+std::string(command.error.localizedDescription.UTF8String?:"unknown");return false;}
  if(debug_evidence && !ReadDepthSample(dp,qp,tp,0,target.width,target.height,after,e))return false;
  for(const auto& orig: original_words){
    std::memcpy((uint8_t*)shared.contents + orig.first, orig.second.data(), orig.second.size());
  }
  uint32_t changed_depth=0;for(size_t i=0;i<after.size();++i){result.changed_pixels+=before[i]!=after[i];changed_depth+=((before[i]^after[i])&0xffffff00u)!=0;}
  std::memcpy(&result.passing_samples,visibility.contents,8);result.vertex_hash=vh;result.pixel_hash=ph;
  timing::Scope evidence_timing(timing::DrawEvidence);
  if(debug_evidence){auto save=[&](const char* name,const void* data,size_t size){std::ofstream f(dir/name,std::ios::binary);f.write(static_cast<const char*>(data),size);f.close();return bool(f);};
  auto metadata=nlohmann::json({{"vertex_hash",vh},{"bound_pixel_hash",ph},{"pixel_stage_executed",false},{"gpu_completed",true},{"passing_samples",result.passing_samples},{"changed_pixels",result.changed_pixels},{"changed_depth_pixels",changed_depth},{"effective_depth_write",false},{"raw_depth_write",uint32_t(depth.z_write_enable)},{"stencil_reference",uint32_t(masks.stencilref)},{"viewport",{vp.xy_offset[0],vp.xy_offset[1],vp.xy_extent[0],vp.xy_extent[1]}},{"scissor",{sc.offset[0],sc.offset[1],sc.extent[0],sc.extent[1]}}}).dump(2);
  if(!save("target-before.packed",before.data(),before.size()*4)||!save("target-after.packed",after.data(),after.size()*4)||!save("draw.json",metadata.data(),metadata.size())){e="stencil draw evidence write failed";return false;}}
  if(changed_depth){e="stencil-only draw unexpectedly modified guest depth";return false;}
  return true;
 }
}
}

```

---

## File: `src/native_metal_color_ops.h`
*Fast rectangular clear and sample readback / resolve interfaces*

```cpp
#pragma once
#include <array>
#include <cstdint>
#include <string>
#include <vector>
namespace cosmic::metal {
struct Rect { uint32_t x,y,width,height; };
// Linear RGBA8 packed words. sample=-1 averages all samples; otherwise reads one.
bool ReadColor(void* device, void* queue, void* texture, Rect rect, int32_t sample,
               bool swap_rb, std::vector<uint32_t>& words, std::string& error);
// Resolve directly to a GPU texture and scatter endian-adjusted words into a
// shared guest buffer. Completion makes the guest bytes visible to the CPU.
bool ResolveColorGpu(void* device,void* queue,void* source,void* destination,
                     void* guest_buffer,Rect rect,uint32_t dx,uint32_t dy,
                     int32_t sample,bool swap_rb,uint32_t base,uint32_t endian,
                     const std::vector<uint32_t>& offsets,std::string& error,void* cached_offsets=nullptr,bool defer=false);
// LOAD/STORE preserves every texel/sample and aspect outside the selected rect.
bool FillRect(void* device, void* queue, void* texture, Rect rect,
              const std::array<float,4>& color, bool depth, float z,
              bool stencil, uint8_t s, std::string& error);
}

```

---

## File: `src/native_metal_color_ops.mm`
*GPU color resolve compute kernels, UNORM conversion, and batched rectangular clear passes*

```objc
#include "native_metal_color_ops.h"
#include "native_metal_timing.h"
#include "native_metal_submission.h"
#import <Metal/Metal.h>
#include <cstring>
#include <cmath>
#include <map>
namespace cosmic::metal {
namespace {
bool Finish(id<MTLCommandBuffer> c,std::string& e){return FinishBatchCommand(c,e);}
bool Bounds(id<MTLTexture> t,Rect r){return t&&r.width&&r.height&&uint64_t(r.x)+r.width<=t.width&&uint64_t(r.y)+r.height<=t.height;}
id<MTLLibrary> Library(id<MTLDevice> d,NSString* source,std::string& e){timing::Scope compile(timing::ShaderTranslateCompile);NSError* n=nil;auto o=[MTLCompileOptions new];o.fastMathEnabled=NO;auto l=[d newLibraryWithSource:source options:o error:&n];if(!l)e=n.localizedDescription.UTF8String ?: "Metal compilation failed";return l;}
static id<MTLComputePipelineState> GetReadPipeline(id<MTLDevice> d, bool ms, std::string& e) {
  static id<MTLComputePipelineState> s_single = nil;
  static id<MTLComputePipelineState> s_multi = nil;
  if (ms && s_multi) return s_multi;
  if (!ms && s_single) return s_single;
  NSString* source=@R"(#include <metal_stdlib>
using namespace metal;
kernel void read_single(texture2d<float,access::read> t [[texture(0)]],device uint* out [[buffer(0)]],constant uint4& r [[buffer(1)]],constant int2& options [[buffer(2)]],uint2 p [[thread_position_in_grid]]) {
 if(p.x>=r.z||p.y>=r.w)return;
 float4 c=t.read(p+r.xy);if(options.y)c=c.bgra;
 uint4 b=uint4(rint(clamp(c,0.0f,1.0f)*255.0f));out[p.y*r.z+p.x]=b.x|(b.y<<8)|(b.z<<16)|(b.w<<24);
}
kernel void read_color(texture2d_ms<float,access::read> t [[texture(0)]],device uint* out [[buffer(0)]],constant uint4& r [[buffer(1)]],constant int2& options [[buffer(2)]],uint2 p [[thread_position_in_grid]]) {
 if(p.x>=r.z||p.y>=r.w)return;
 float4 c=0;
 if(options.x>=0)c=t.read(p+r.xy,uint(options.x));
 else {for(uint i=0;i<t.get_num_samples();++i)c+=t.read(p+r.xy,i);c/=float(t.get_num_samples());}
 if(options.y)c=c.bgra;
 uint4 b=uint4(rint(clamp(c,0.0f,1.0f)*255.0f));
 out[p.y*r.z+p.x]=b.x|(b.y<<8)|(b.z<<16)|(b.w<<24);
})";
  auto l=Library(d,source,e);if(!l)return nil;NSError* n=nil;
  auto ps=[d newComputePipelineStateWithFunction:[l newFunctionWithName:ms?@"read_color":@"read_single"] error:&n];
  if(!ps){e="color pipeline allocation failed";return nil;}
  if(ms) s_multi = ps; else s_single = ps;
  return ps;
}
static id<MTLBuffer> s_read_buffer = nil;
static size_t s_read_buffer_capacity = 0;
id<MTLBuffer> GetReadBuffer(id<MTLDevice> d, size_t size) {
  if (!s_read_buffer || s_read_buffer_capacity < size) {
    s_read_buffer_capacity = std::max(size, size_t(1280 * 720 * 4));
    s_read_buffer = [d newBufferWithLength:s_read_buffer_capacity options:MTLResourceStorageModeShared];
  }
  return s_read_buffer;
}
}
bool ReadColor(void* dp,void* qp,void* tp,Rect r,int32_t sample,bool swap,std::vector<uint32_t>& words,std::string& e){
 @autoreleasepool {
 timing::Scope readback_timing(timing::ColorReadback);
 auto d=(__bridge id<MTLDevice>)dp;auto q=(__bridge id<MTLCommandQueue>)qp;auto t=(__bridge id<MTLTexture>)tp;
 bool ms=t.textureType==MTLTextureType2DMultisample;
 if(!Bounds(t,r)||t.pixelFormat!=MTLPixelFormatRGBA8Unorm||(!ms&&t.textureType!=MTLTextureType2D)||sample < -1||sample>=int32_t(t.sampleCount)){e="unsupported color read contract";return false;}
 auto ps = GetReadPipeline(d, ms, e); if(!ps) return false;
 size_t byte_size = size_t(r.width)*r.height*4;
 auto b = GetReadBuffer(d, byte_size); auto c=BatchCommand(q);auto enc=[c computeCommandEncoder];if(!b||!enc){e="color read allocation failed";return false;}
 int32_t o[2]={sample,swap};[enc setComputePipelineState:ps];[enc setTexture:t atIndex:0];[enc setBuffer:b offset:0 atIndex:0];[enc setBytes:&r length:sizeof(r) atIndex:1];[enc setBytes:o length:sizeof(o) atIndex:2];[enc dispatchThreads:MTLSizeMake(r.width,r.height,1) threadsPerThreadgroup:MTLSizeMake(8,8,1)];[enc endEncoding];if(!Finish(c,e))return false;words.resize(size_t(r.width)*r.height);std::memcpy(words.data(),b.contents,words.size()*4);return true;
 }
}
bool ResolveColorGpu(void* dp,void* qp,void* sp,void* tp,void* bp,Rect r,uint32_t dx,uint32_t dy,
                     int32_t sample,bool swap,uint32_t base,uint32_t endian,
                     const std::vector<uint32_t>& offsets,std::string& e,void* cached_offsets,
                     bool defer){
 @autoreleasepool {
 timing::Scope val_timing(timing::ResolveCpuValidationEncoding);
 auto d=(__bridge id<MTLDevice>)dp;auto q=(__bridge id<MTLCommandQueue>)qp;
 auto source=(__bridge id<MTLTexture>)sp;auto target=(__bridge id<MTLTexture>)tp;auto guest=(__bridge id<MTLBuffer>)bp;
 if(!Bounds(source,r)||!target||!guest||source.pixelFormat!=MTLPixelFormatRGBA8Unorm||target.pixelFormat!=MTLPixelFormatRGBA8Unorm||
    uint64_t(dx)+r.width>target.width||uint64_t(dy)+r.height>target.height||sample< -1||sample>=int32_t(source.sampleCount)||
    (endian!=0&&endian!=2)||offsets.size()!=size_t(r.width)*r.height){e="GPU color resolve contract invalid";return false;}
 if(!cached_offsets) {
   for(auto offset:offsets)if((offset&3)||uint64_t(base)+offset+4>guest.length){e="GPU color resolve guest bounds invalid";return false;}
 }
 bool ms=source.sampleCount>1;
 static std::map<std::pair<void*,bool>,id<MTLComputePipelineState>> pipelines;
 auto key=std::make_pair((__bridge void*)d,ms);auto pipeline=pipelines[key];
 if(!pipeline){
 NSString* text=@R"(#include <metal_stdlib>
using namespace metal;
void store(float4 c,uint2 p,constant uint4& r,constant uint4& dest,constant int2& options,
           device const uint* offsets,device uint* guest,texture2d<float,access::write> target){
 if(options.y)c=c.bgra;
 uint4 b=uint4(rint(clamp(c,0.0f,1.0f)*255.0f));
 uint word=b.x|(b.y<<8)|(b.z<<16)|(b.w<<24);
 target.write(float4(b)/255.0f,p+dest.xy);
 if(dest.w==2)word=((word&255)<<24)|((word&65280)<<8)|((word>>8)&65280)|(word>>24);
 guest[(dest.z+offsets[p.y*r.z+p.x])/4]=word;
}
kernel void single(texture2d<float,access::read> source [[texture(0)]],texture2d<float,access::write> target [[texture(1)]],
 device uint* guest [[buffer(0)]],device const uint* offsets [[buffer(1)]],constant uint4& r [[buffer(2)]],constant uint4& dest [[buffer(3)]],constant int2& options [[buffer(4)]],uint2 p [[thread_position_in_grid]]){
 if(p.x>=r.z||p.y>=r.w)return;store(source.read(p+r.xy),p,r,dest,options,offsets,guest,target);
}
kernel void multi(texture2d_ms<float,access::read> source [[texture(0)]],texture2d<float,access::write> target [[texture(1)]],
 device uint* guest [[buffer(0)]],device const uint* offsets [[buffer(1)]],constant uint4& r [[buffer(2)]],constant uint4& dest [[buffer(3)]],constant int2& options [[buffer(4)]],uint2 p [[thread_position_in_grid]]){
 if(p.x>=r.z||p.y>=r.w)return;float4 c=0;
 if(options.x>=0)c=source.read(p+r.xy,uint(options.x));else{for(uint i=0;i<source.get_num_samples();++i)c+=source.read(p+r.xy,i);c/=float(source.get_num_samples());}
 store(c,p,r,dest,options,offsets,guest,target);
})";
 auto library=Library(d,text,e);if(!library)return false;NSError* error=nil;
 pipeline=[d newComputePipelineStateWithFunction:[library newFunctionWithName:ms?@"multi":@"single"] error:&error];
 if(!pipeline){e=error.localizedDescription.UTF8String?:"GPU resolve pipeline failed";return false;}pipelines[key]=pipeline;
 }
 auto offset_buffer=(__bridge id<MTLBuffer>)cached_offsets;
 if(!offset_buffer)offset_buffer=[d newBufferWithBytes:offsets.data() length:offsets.size()*4 options:MTLResourceStorageModeShared];
 if(offset_buffer.length<offsets.size()*4){e="GPU resolve offset buffer too small";return false;}
 auto command=BatchCommand(q);auto encoder=[command computeCommandEncoder];
 if(!offset_buffer||!encoder){e="GPU resolve encoding allocation failed";return false;}
 uint32_t dest[4]={dx,dy,base,endian};int32_t options[2]={sample,swap};
 [encoder setComputePipelineState:pipeline];[encoder setTexture:source atIndex:0];[encoder setTexture:target atIndex:1];
 [encoder setBuffer:guest offset:0 atIndex:0];[encoder setBuffer:offset_buffer offset:0 atIndex:1];
 [encoder setBytes:&r length:sizeof(r) atIndex:2];[encoder setBytes:dest length:sizeof(dest) atIndex:3];[encoder setBytes:options length:sizeof(options) atIndex:4];
 [encoder dispatchThreads:MTLSizeMake(r.width,r.height,1) threadsPerThreadgroup:MTLSizeMake(8,8,1)];[encoder endEncoding];
 val_timing.Stop();
 if(defer) return FinishBatchCommand(command,e,true);
 timing::Scope wait_timing(timing::ResolveCompletionWait);
 return FinishBatchCommand(command,e,false);
 }
}
static id<MTLRenderPipelineState> GetRectPipeline(id<MTLDevice> d, id<MTLTexture> t, bool ds, std::string& e) {
  static id<MTLRenderPipelineState> s_color = nil;
  static id<MTLRenderPipelineState> s_depth = nil;
  if (ds && s_depth) return s_depth;
  if (!ds && s_color) return s_color;
  NSString* source=@R"(#include <metal_stdlib>
using namespace metal;
vertex float4 vs(uint i [[vertex_id]]) {float2 p[3]={float2(-1,-1),float2(3,-1),float2(-1,3)};return float4(p[i],0,1);}
fragment float4 color_ps(constant float4& c [[buffer(0)]]) {return c;}
struct O {float z [[depth(any)]];};
fragment O depth_ps(constant float& z [[buffer(0)]]) {return O{z};}
)";
  auto l=Library(d,source,e);if(!l)return nil;
  auto pd=[MTLRenderPipelineDescriptor new];pd.vertexFunction=[l newFunctionWithName:@"vs"];
  pd.fragmentFunction=[l newFunctionWithName:ds?@"depth_ps":@"color_ps"];pd.rasterSampleCount=t.sampleCount;
  if(ds)pd.depthAttachmentPixelFormat=pd.stencilAttachmentPixelFormat=t.pixelFormat;else pd.colorAttachments[0].pixelFormat=t.pixelFormat;
  NSError* n=nil;auto ps=[d newRenderPipelineStateWithDescriptor:pd error:&n];
  if(!ps){e="rectangle pipeline failed";return nil;}
  if(ds) s_depth = ps; else s_color = ps;
  return ps;
}
bool FillRect(void* dp,void* qp,void* tp,Rect r,const std::array<float,4>& color,bool depth,float z,bool stencil,uint8_t s,std::string& e){
 @autoreleasepool {
 timing::Scope clear_timing(timing::RectClear);
 auto d=(__bridge id<MTLDevice>)dp;auto q=(__bridge id<MTLCommandQueue>)qp;auto t=(__bridge id<MTLTexture>)tp;
 bool ds=t.pixelFormat==MTLPixelFormatDepth32Float_Stencil8;
 if(!Bounds(t,r)||(!ds&&t.pixelFormat!=MTLPixelFormatRGBA8Unorm)||(!ds&&(depth||stencil))||(ds&&!depth&&!stencil)||!std::isfinite(z)||(depth&&z!=0&&z!=1)){e="unsupported rectangular clear contract";return false;}
 for(float v:color)if(!std::isfinite(v)){e="nonfinite rectangle color";return false;}
 auto ps = GetRectPipeline(d, t, ds, e); if(!ps) return false;
 auto pass=[MTLRenderPassDescriptor renderPassDescriptor];
 if(ds){pass.depthAttachment.texture=t;pass.depthAttachment.loadAction=MTLLoadActionLoad;pass.depthAttachment.storeAction=MTLStoreActionStore;pass.stencilAttachment.texture=t;pass.stencilAttachment.loadAction=MTLLoadActionLoad;pass.stencilAttachment.storeAction=MTLStoreActionStore;}
 else {pass.colorAttachments[0].texture=t;pass.colorAttachments[0].loadAction=MTLLoadActionLoad;pass.colorAttachments[0].storeAction=MTLStoreActionStore;}
 auto c=BatchCommand(q);auto enc=[c renderCommandEncoderWithDescriptor:pass];if(!enc){e="rectangle encoder failed";return false;}[enc setRenderPipelineState:ps];[enc setCullMode:MTLCullModeNone];[enc setScissorRect:MTLScissorRect{r.x,r.y,r.width,r.height}];
 if(ds){auto desc=[MTLDepthStencilDescriptor new];desc.depthCompareFunction=MTLCompareFunctionAlways;desc.depthWriteEnabled=depth;
 if(stencil){auto st=[MTLStencilDescriptor new];st.stencilCompareFunction=MTLCompareFunctionAlways;st.stencilFailureOperation=st.depthFailureOperation=st.depthStencilPassOperation=MTLStencilOperationReplace;st.readMask=st.writeMask=255;desc.frontFaceStencil=desc.backFaceStencil=st;}
 auto state=[d newDepthStencilStateWithDescriptor:desc];[enc setDepthStencilState:state];[enc setStencilReferenceValue:s];[enc setFragmentBytes:&z length:4 atIndex:0];}
 else [enc setFragmentBytes:color.data() length:16 atIndex:0];
 [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];[enc endEncoding];return FinishBatchCommand(c,e,true);
 }
}
}

```

---

## File: `src/native_metal_depth_resolve.h`
*Linear packed D24S8 depth/stencil readback and GPU scatter resolve interfaces*

```cpp
#pragma once
#include <cstdint>
#include <string>
#include <vector>
namespace cosmic::metal {
// Reads exactly one native depth/stencil sample, packs D24S8 low-byte first.
// Output is linear; guest tiling and endian conversion are a separate step.
bool ReadDepthSample(void* device, void* queue, void* depth_texture,
                     uint32_t sample, uint32_t width, uint32_t height,
                     std::vector<uint32_t>& words, std::string& error);
bool ResolveDepthGpu(void* device, void* queue, void* depth_texture,
                     void* guest_buffer, uint32_t sample, uint32_t width,
                     uint32_t height, uint32_t base,
                     const std::vector<uint32_t>& offsets, void* cached_offsets,
                     std::string& error, bool defer = false);
}

```

---

## File: `src/native_metal_depth_resolve.mm`
*GPU depth resolve packing/scatter compute kernels and sample readback*

```objc
#include "native_metal_depth_resolve.h"
#include "native_metal_timing.h"
#include "native_metal_submission.h"
#import <Metal/Metal.h>
#include <cstring>
#include <algorithm>
namespace cosmic::metal {
static id<MTLComputePipelineState> GetDepthPipeline(id<MTLDevice> device, bool multisample, std::string& error) {
  static id<MTLComputePipelineState> s_pipe_single = nil;
  static id<MTLComputePipelineState> s_pipe_multi = nil;
  if(multisample && s_pipe_multi) return s_pipe_multi;
  if(!multisample && s_pipe_single) return s_pipe_single;
  NSString* source=[NSString stringWithFormat:@R"(#include <metal_stdlib>
using namespace metal;
kernel void pack(depth%@<float, access::read> d [[texture(0)]],
                 texture%@<uint, access::read> s [[texture(1)]],
                 device uint* out [[buffer(0)]], constant uint4& p [[buffer(1)]],
                 uint2 xy [[thread_position_in_grid]]) {
  if(xy.x>=p.x || xy.y>=p.y) return;
  float z=d.read(%@);
  // NativeX kDepthStencilPackedBody: UNORM24, half-up conversion.
  uint z24=min(uint(clamp(z,0.0f,1.0f)*16777215.0f+0.5f),0xFFFFFFu);
  out[xy.y*p.x+xy.x]=(z24<<8)|(s.read(%@).r&255u);
})",multisample?@"2d_ms":@"2d",multisample?@"2d_ms":@"2d",multisample?@"xy,p.z":@"xy",multisample?@"xy,p.z":@"xy"];
  NSError* failure=nil;auto options=[MTLCompileOptions new];options.fastMathEnabled=NO;
  auto library=[device newLibraryWithSource:source options:options error:&failure];
  auto pipeline=library?[device newComputePipelineStateWithFunction:[library newFunctionWithName:@"pack"] error:&failure]:nil;
  if(!pipeline){error="native depth pack compilation failed: "+std::string(failure.localizedDescription.UTF8String ?: "unknown");return nil;}
  if(multisample) s_pipe_multi = pipeline; else s_pipe_single = pipeline;
  return pipeline;
}

static id<MTLBuffer> s_depth_output_buffer = nil;
static size_t s_depth_output_capacity = 0;
id<MTLBuffer> GetDepthOutputBuffer(id<MTLDevice> device, size_t size) {
  if(!s_depth_output_buffer || s_depth_output_capacity < size) {
    s_depth_output_capacity = std::max(size, size_t(1024 * 1024 * 4));
    s_depth_output_buffer = [device newBufferWithLength:s_depth_output_capacity options:MTLResourceStorageModeShared];
  }
  return s_depth_output_buffer;
}

bool ReadDepthSample(void* device_ptr, void* queue_ptr, void* texture_ptr,
                     uint32_t sample, uint32_t width, uint32_t height,
                     std::vector<uint32_t>& words, std::string& error) {
  @autoreleasepool {
    timing::Scope readback_timing(timing::DepthReadback);
    id<MTLDevice> device=(__bridge id<MTLDevice>)device_ptr;
    id<MTLCommandQueue> queue=(__bridge id<MTLCommandQueue>)queue_ptr;
    id<MTLTexture> texture=(__bridge id<MTLTexture>)texture_ptr;
    if(!device||!queue||!texture||texture.pixelFormat!=MTLPixelFormatDepth32Float_Stencil8 ||
       (texture.textureType!=MTLTextureType2DMultisample&&texture.textureType!=MTLTextureType2D) || sample>=texture.sampleCount ||
       !width||!height||width>texture.width||height>texture.height) {
      error="invalid native depth sample resolve input";return false;
    }
    auto stencil=[texture newTextureViewWithPixelFormat:MTLPixelFormatX32_Stencil8];
    if(!stencil){error="native depth/stencil aspect view unavailable";return false;}
    const bool multisample=texture.textureType==MTLTextureType2DMultisample;
    auto pipeline = GetDepthPipeline(device, multisample, error);
    if(!pipeline) return false;
    size_t count=size_t(width)*height;
    size_t byte_size = count * 4;
    auto output = GetDepthOutputBuffer(device, byte_size);
    auto command=[queue commandBuffer];auto encoder=[command computeCommandEncoder];
    if(!output||!command||!encoder){error="native depth resolve allocation failed";return false;}
    uint32_t parameters[4]={width,height,sample,0};
    [encoder setComputePipelineState:pipeline];[encoder setTexture:texture atIndex:0];[encoder setTexture:stencil atIndex:1];
    [encoder setBuffer:output offset:0 atIndex:0];[encoder setBytes:parameters length:16 atIndex:1];
    [encoder dispatchThreads:MTLSizeMake(width,height,1) threadsPerThreadgroup:MTLSizeMake(8,8,1)];[encoder endEncoding];
    timing::Scope wait_timing(timing::GpuWait);
    [command commit];[command waitUntilCompleted];wait_timing.Stop();
    if(command.status==MTLCommandBufferStatusCompleted)timing::Gpu(command.GPUStartTime,command.GPUEndTime);
    if(command.status!=MTLCommandBufferStatusCompleted){error="native depth resolve GPU failure: "+std::string(command.error.localizedDescription.UTF8String ?: "unknown");return false;}
    words.resize(count);std::memcpy(words.data(),output.contents,count*4);return true;
  }
}

static id<MTLComputePipelineState> GetDepthScatterPipeline(id<MTLDevice> device, bool multisample, std::string& error) {
  static id<MTLComputePipelineState> s_pipe_scatter_single = nil;
  static id<MTLComputePipelineState> s_pipe_scatter_multi = nil;
  if(multisample && s_pipe_scatter_multi) return s_pipe_scatter_multi;
  if(!multisample && s_pipe_scatter_single) return s_pipe_scatter_single;
  NSString* source=[NSString stringWithFormat:@R"(#include <metal_stdlib>
using namespace metal;
kernel void pack_scatter(depth%@<float, access::read> d [[texture(0)]],
                         texture%@<uint, access::read> s [[texture(1)]],
                         device const uint* offsets [[buffer(0)]],
                         device uint* guest [[buffer(1)]],
                         constant uint4& p [[buffer(2)]],
                         uint2 xy [[thread_position_in_grid]]) {
  if(xy.x>=p.x || xy.y>=p.y) return;
  float z=d.read(%@);
  uint z24=min(uint(clamp(z,0.0f,1.0f)*16777215.0f+0.5f),0xFFFFFFu);
  uint word=(z24<<8)|(s.read(%@).r&255u);
  word=((word&255)<<24)|((word&65280)<<8)|((word>>8)&65280)|(word>>24);
  uint offset=offsets[xy.y*p.x+xy.x];
  guest[(p.w+offset)/4]=word;
})",multisample?@"2d_ms":@"2d",multisample?@"2d_ms":@"2d",multisample?@"xy,p.z":@"xy",multisample?@"xy,p.z":@"xy"];
  NSError* failure=nil;auto options=[MTLCompileOptions new];
  auto library=[device newLibraryWithSource:source options:options error:&failure];
  auto pipeline=library?[device newComputePipelineStateWithFunction:[library newFunctionWithName:@"pack_scatter"] error:&failure]:nil;
  if(!pipeline){error="native depth scatter pipeline failed: "+std::string(failure.localizedDescription.UTF8String ?: "unknown");return nil;}
  if(multisample) s_pipe_scatter_multi = pipeline; else s_pipe_scatter_single = pipeline;
  return pipeline;
}

bool ResolveDepthGpu(void* device_ptr, void* queue_ptr, void* depth_texture_ptr,
                     void* guest_buffer_ptr, uint32_t sample, uint32_t width,
                     uint32_t height, uint32_t base,
                     const std::vector<uint32_t>& offsets, void* cached_offsets,
                     std::string& error, bool defer) {
  @autoreleasepool {
    timing::Scope readback_timing(timing::DepthReadback);
    id<MTLDevice> device=(__bridge id<MTLDevice>)device_ptr;
    id<MTLCommandQueue> queue=(__bridge id<MTLCommandQueue>)queue_ptr;
    id<MTLTexture> texture=(__bridge id<MTLTexture>)depth_texture_ptr;
    id<MTLBuffer> guest=(__bridge id<MTLBuffer>)guest_buffer_ptr;
    if(!device||!queue||!texture||!guest||texture.pixelFormat!=MTLPixelFormatDepth32Float_Stencil8 ||
       (texture.textureType!=MTLTextureType2DMultisample&&texture.textureType!=MTLTextureType2D) || sample>=texture.sampleCount ||
       !width||!height||width>texture.width||height>texture.height||offsets.size()!=size_t(width)*height) {
      error="invalid native depth GPU resolve input";return false;
    }
    auto stencil=[texture newTextureViewWithPixelFormat:MTLPixelFormatX32_Stencil8];
    if(!stencil){error="native depth/stencil aspect view unavailable";return false;}
    const bool multisample=texture.textureType==MTLTextureType2DMultisample;
    auto pipeline = GetDepthScatterPipeline(device, multisample, error);
    if(!pipeline) return false;
    auto offset_buffer = (__bridge id<MTLBuffer>)cached_offsets;
    if(!offset_buffer) offset_buffer = [device newBufferWithBytes:offsets.data() length:offsets.size()*4 options:MTLResourceStorageModeShared];
    if(!offset_buffer || offset_buffer.length < offsets.size()*4){error="native depth resolve offset buffer allocation failed";return false;}
    auto command = BatchCommand(queue);
    auto encoder = [command computeCommandEncoder];
    if(!command||!encoder){error="native depth resolve encoding failed";return false;}
    uint32_t parameters[4]={width,height,sample,base};
    [encoder setComputePipelineState:pipeline];
    [encoder setTexture:texture atIndex:0];
    [encoder setTexture:stencil atIndex:1];
    [encoder setBuffer:offset_buffer offset:0 atIndex:0];
    [encoder setBuffer:guest offset:0 atIndex:1];
    [encoder setBytes:parameters length:sizeof(parameters) atIndex:2];
    [encoder dispatchThreads:MTLSizeMake(width,height,1) threadsPerThreadgroup:MTLSizeMake(8,8,1)];
    [encoder endEncoding];
    readback_timing.Stop();
    return FinishBatchCommand(command, error, defer);
  }
}
}

```

---

## File: `src/native_metal_present.h`
*Front-buffer fetch decoding, address validation, and fallback composition contracts*

```cpp
#pragma once
#include <array>
#include <cstdint>
#include <span>
#include <string>
#include <vector>

namespace cosmic::metal {
struct FrontBuffer {
  uint32_t virtual_address = 0, physical_address = 0;
  uint32_t width = 0, height = 0, pitch = 0, endian = 0, swizzle = 0;
  bool tiled = false;
};
// physical_address comes from Memory::GetPhysicalAddress, as in VdSwap.
bool DecodeFrontBuffer(const std::array<uint32_t,6>& fetch, uint32_t physical_address,
                       FrontBuffer& out, std::string& error);
bool FrontBufferAddresses(const FrontBuffer&, size_t memory_size,
                          std::vector<uint32_t>& addresses, std::string& error);
// Every texel must have a demonstrated guest color write. Padding is not read.
bool ReadFrontBuffer(const FrontBuffer&, std::span<const uint8_t> memory,
                     const std::vector<bool>& written, std::vector<uint8_t>& rgba,
                     std::string& error);
bool ValidateFrontBufferWrites(const FrontBuffer&,size_t memory_size,const std::vector<bool>& written,std::string& error);
bool ReadFrontBufferPixels(const FrontBuffer&,std::span<const uint8_t> memory,std::vector<uint8_t>& rgba,std::string& error);
// NativeX ComposePicture: swizzle, 8-bit display table, RGBA16F intermediate,
// bilinear stretch into an aspect-preserving integer rectangle, opaque black bars.
bool ComposeFrontBuffer(const FrontBuffer&, std::span<const uint8_t> rgba,
                        const std::array<uint32_t,256>& gamma, uint32_t width,
                        uint32_t height, std::vector<uint8_t>& bgra, std::string& error);
}

```

---

## File: `src/native_metal_present.cpp`
*Front-buffer layout decoding, cached relative tiled offsets, and host composition*

```cpp
#include "native_metal_present.h"
#include <rex/graphics/pipeline/texture/util.h>
#include <rex/graphics/xenos.h>
#include <algorithm>
#include <cmath>
#include <cstring>
#include <map>
#include <tuple>
#include <dispatch/dispatch.h>
namespace cosmic::metal {
bool DecodeFrontBuffer(const std::array<uint32_t,6>& words, uint32_t physical,
                       FrontBuffer& out, std::string& error) {
  rex::graphics::xenos::xe_gpu_texture_fetch_t f{};
  std::memcpy(&f,words.data(),sizeof(f));
  if (uint32_t(f.type)!=2 || uint32_t(f.format)!=6 || uint32_t(f.dimension)!=1 ||
      f.stacked || f.size_2d.stack_depth || f.num_format || f.exp_adjust ||
      uint32_t(f.sign_x) || uint32_t(f.sign_y) || uint32_t(f.sign_z) || uint32_t(f.sign_w) || f.mip_min_level ||
      f.mip_max_level || f.packed_mips || physical==UINT32_MAX) {
    error="unsupported Present fetch: requires unsigned base-level 2D RGBA8 and valid physical mapping";return false;
  }
  out={uint32_t(f.base_address)<<12,physical,uint32_t(f.size_2d.width)+1,uint32_t(f.size_2d.height)+1,
       uint32_t(f.pitch)<<5,uint32_t(f.endianness),uint32_t(f.swizzle),bool(f.tiled)};
  if (!out.pitch || out.width>out.pitch || out.width>8192 || out.height>8192 ||
      (physical&4095) || (!out.tiled && (out.pitch*4)%256)) {
    error="invalid Present dimensions/pitch/base alignment";return false;
  }
  return true;
}
bool FrontBufferAddresses(const FrontBuffer& f,size_t size,std::vector<uint32_t>& a,std::string& error) {
  if(!f.width||!f.height||f.width>f.pitch||f.pitch>16384||f.height>8192||f.width>8192){error="invalid front-buffer layout";return false;}
  static std::map<std::tuple<uint32_t,uint32_t,uint32_t,bool>, std::vector<uint32_t>> s_cached_relative;
  auto& rel = s_cached_relative[{f.pitch, f.width, f.height, f.tiled}];
  if (rel.empty()) {
    rel.resize(size_t(f.width)*f.height);
    for(uint32_t y=0;y<f.height;++y)for(uint32_t x=0;x<f.width;++x){
      uint64_t offset=f.tiled?rex::graphics::texture_util::GetTiledOffset2D(x,y,f.pitch,2):(uint64_t(y)*f.pitch+x)*4;
      rel[size_t(y)*f.width+x]=uint32_t(offset);
    }
  }
  a.resize(rel.size());
  for(size_t i=0;i<rel.size();++i){
    uint64_t address=uint64_t(f.physical_address)+rel[i];
    if(address+4>size||address+4>0x20000000ull||(address&3)){error="Present destination exceeds guest physical memory";a.clear();return false;}
    a[i]=uint32_t(address);
  }
  return true;
}
bool ReadFrontBuffer(const FrontBuffer& f,std::span<const uint8_t> memory,const std::vector<bool>& written,
                     std::vector<uint8_t>& rgba,std::string& error){
  return ValidateFrontBufferWrites(f,memory.size(),written,error) && ReadFrontBufferPixels(f,memory,rgba,error);
}
bool ValidateFrontBufferWrites(const FrontBuffer& f,size_t memory_size,const std::vector<bool>& written,std::string& error){
  std::vector<uint32_t> addresses;
  if(!FrontBufferAddresses(f,memory_size,addresses,error))return false;
  for(auto a:addresses)if(a/4>=written.size()||!written[a/4]){error="Present texel has no demonstrated guest color write at physical "+std::to_string(a);return false;}
  return true;
}
bool ReadFrontBufferPixels(const FrontBuffer& f,std::span<const uint8_t> memory,std::vector<uint8_t>& rgba,std::string& error){
  std::vector<uint32_t> addresses;
  if(!FrontBufferAddresses(f,memory.size(),addresses,error))return false;
  rgba.resize(addresses.size()*4);
  const uint8_t* mem_ptr = memory.data();
  uint32_t* dst_words = reinterpret_cast<uint32_t*>(rgba.data());
  const size_t num_texels = addresses.size();
  const auto endian = rex::graphics::xenos::Endian(f.endian);
  for(size_t i=0;i<num_texels;++i){
    uint32_t v = *reinterpret_cast<const uint32_t*>(mem_ptr + addresses[i]);
    dst_words[i] = rex::graphics::xenos::GpuSwap(v, endian);
  }
  return true;
}
bool ComposeFrontBuffer(const FrontBuffer& f,std::span<const uint8_t> rgba,const std::array<uint32_t,256>& gamma,
                        uint32_t width,uint32_t height,std::vector<uint8_t>& bgra,std::string& error){
  if(!width||!height||width>16384||height>16384||!f.width||!f.height||rgba.size()!=size_t(f.width)*f.height*4){error="Present compose dimensions/data invalid";return false;}
  alignas(16) static uint8_t s_lut_u8[256][4];
  static std::array<uint32_t,256> s_last_gamma{};
  static bool s_gamma_valid = false;
  if(!s_gamma_valid || s_last_gamma != gamma) {
    for(unsigned v=0;v<256;++v) {
      for(unsigned c=0;c<3;++c) {
        float f16_val = float(_Float16(float((gamma[v]>>(20-10*c))&1023)/1023.0f));
        s_lut_u8[v][c] = uint8_t(std::clamp(int(f16_val * 255.0f + 0.5f), 0, 255));
      }
      s_lut_u8[v][3] = 255;
    }
    s_last_gamma = gamma;
    s_gamma_valid = true;
  }

  const unsigned sw0 = (f.swizzle >> 0) & 7;
  const unsigned sw1 = (f.swizzle >> 3) & 7;
  const unsigned sw2 = (f.swizzle >> 6) & 7;

  // Single-buffer uint8_t linear intermediate (RGBA 4 bytes per pixel)
  static std::vector<uint32_t> s_linear;
  s_linear.resize(size_t(f.width)*f.height);
  const uint8_t* src_ptr = rgba.data();
  uint8_t* lin_ptr = reinterpret_cast<uint8_t*>(s_linear.data());
  const size_t total_src_pixels = size_t(f.width)*f.height;
  for(size_t i=0;i<total_src_pixels;++i, src_ptr += 4, lin_ptr += 4){
    unsigned v0 = sw0 < 4 ? src_ptr[sw0] : (sw0 & 1) * 255;
    unsigned v1 = sw1 < 4 ? src_ptr[sw1] : (sw1 & 1) * 255;
    unsigned v2 = sw2 < 4 ? src_ptr[sw2] : (sw2 & 1) * 255;
    lin_ptr[0] = s_lut_u8[v0][0];
    lin_ptr[1] = s_lut_u8[v1][1];
    lin_ptr[2] = s_lut_u8[v2][2];
    lin_ptr[3] = 255;
  }
  float scale=std::min(float(width)/f.width,float(height)/f.height);
  uint32_t w=uint32_t(float(f.width)*scale),h=uint32_t(float(f.height)*scale);
  if(!w||!h){error="Present letterbox has zero area";return false;}
  uint32_t left=(width-w)/2,top=(height-h)/2;
  bgra.assign(size_t(width)*height*4,0);for(size_t i=3;i<bgra.size();i+=4)bgra[i]=255;

  // Check if resolution matches directly (e.g. 1280x720 guest to 1280x720 host, or identical scale)
  if(w == f.width && h == f.height) {
    for(uint32_t y=0;y<h;++y){
      const uint8_t* src_row = reinterpret_cast<const uint8_t*>(&s_linear[size_t(y) * f.width]);
      uint8_t* dst_row = &bgra[(size_t(top+y)*width+left)*4];
      for(uint32_t x=0;x<w;++x){
        dst_row[x*4+2] = src_row[x*4+0];
        dst_row[x*4+1] = src_row[x*4+1];
        dst_row[x*4+0] = src_row[x*4+2];
      }
    }
    return true;
  }
  const float inv_w = float(f.width) / w;
  const float inv_h = float(f.height) / h;
  const int max_sx = int(f.width) - 1;
  const int max_sy = int(f.height) - 1;

  struct XSample { int sx0, sx1; float fx, om_fx; };
  static std::vector<XSample> s_x_samples;
  static uint32_t s_source_width = 0;
  if(s_x_samples.size() != w || s_source_width != f.width) {
    s_source_width = f.width;
    s_x_samples.resize(w);
    for(uint32_t x=0; x<w; ++x) {
      float u = (float(x) + 0.5f) * inv_w - 0.5f;
      int ix = int(std::floor(u)); float fx = u - ix;
      s_x_samples[x] = {std::clamp(ix, 0, max_sx) * 4, std::clamp(ix + 1, 0, max_sx) * 4, fx, 1.0f - fx};
    }
  }

  for(uint32_t y=0;y<h;++y){
    float v=(float(y)+0.5f)*inv_h-0.5f;
    int iy=int(std::floor(v)); float fy=v-iy;
    int sy0 = std::clamp(iy, 0, max_sy);
    int sy1 = std::clamp(iy + 1, 0, max_sy);
    const uint8_t* row0 = reinterpret_cast<const uint8_t*>(&s_linear[size_t(sy0) * f.width]);
    const uint8_t* row1 = reinterpret_cast<const uint8_t*>(&s_linear[size_t(sy1) * f.width]);
    uint8_t* dst_row = &bgra[(size_t(top+y)*width+left)*4];

    float w0_y = 1.0f - fy;
    float w1_y = fy;

    for(uint32_t x=0;x<w;++x){
      const auto& xs = s_x_samples[x];
      const uint8_t* p00 = row0 + xs.sx0;
      const uint8_t* p10 = row0 + xs.sx1;
      const uint8_t* p01 = row1 + xs.sx0;
      const uint8_t* p11 = row1 + xs.sx1;

      float w00 = xs.om_fx * w0_y;
      float w10 = xs.fx * w0_y;
      float w01 = xs.om_fx * w1_y;
      float w11 = xs.fx * w1_y;

      uint8_t* px = dst_row + x * 4;
      float v0 = float(p00[0]) * w00 + float(p10[0]) * w10 + float(p01[0]) * w01 + float(p11[0]) * w11;
      float v1 = float(p00[1]) * w00 + float(p10[1]) * w10 + float(p01[1]) * w01 + float(p11[1]) * w11;
      float v2 = float(p00[2]) * w00 + float(p10[2]) * w10 + float(p01[2]) * w01 + float(p11[2]) * w11;
      px[2] = uint8_t(std::clamp(int(v0 + 0.5f), 0, 255));
      px[1] = uint8_t(std::clamp(int(v1 + 0.5f), 0, 255));
      px[0] = uint8_t(std::clamp(int(v2 + 0.5f), 0, 255));
    }
  }
  return true;
}
}

```

---

## File: `src/native_metal_backend.h`
*CAMetalLayer drawable lifecycle management, PresentQuad, and completion callbacks*

```cpp
#pragma once

#include <cstdint>
#include <filesystem>
#include <memory>
#include <string>
#include <vector>
#include <span>
#include <array>
#include "native_metal_present.h"

namespace cosmic::metal {

struct Completion {
  uint64_t frame;
  uint32_t width, height;
  bool pixels_match;
  std::string error;
};

struct Stats {
  uint64_t submitted = 0, completed = 0, presented = 0;
  uint32_t in_flight = 0;
  uint64_t presentation_callbacks = 0;
  double last_presented_time = 0;
};

enum class SubmitResult { submitted, busy, suspended, error };

// Main-thread lifecycle probe; the borrowed NSView must outlive initialization.
class Backend {
 public:
  Backend();
  ~Backend();
  Backend(const Backend&) = delete;
  Backend& operator=(const Backend&) = delete;

  bool Initialize(void* borrowed_nsview, uint32_t width, uint32_t height,
                  std::string& error, bool inject_device_failure = false);
  bool Resize(uint32_t width, uint32_t height, std::string& error);
  // rgba is 0xRRGGBBAA. An empty capture path disables PPM output, not validation.
  SubmitResult ClearPresent(uint32_t rgba, const std::filesystem::path& capture,
                            std::string& error);
  // Exact drawable-sized BGRA8 guest composition. Same ownership and retirement
  // as the lifecycle probe; no clear is encoded on this path.
  SubmitResult PresentPixels(std::span<const uint8_t> bgra,
                             const std::filesystem::path& capture, std::string& error);
  SubmitResult PresentQuad(std::span<const uint8_t> rgba, uint32_t source_width,
                           uint32_t source_height, uint32_t swizzle,
                           const std::array<uint32_t,256>& gamma,
                           std::span<const float> letterbox_rect,
                           std::span<const uint8_t> expected_bgra,
                           const std::filesystem::path& capture, std::string& error,
                           const FrontBuffer* raw_front=nullptr,
                           void* front_texture=nullptr);
  bool WaitForPresentation(uint64_t before_callbacks, std::chrono::milliseconds timeout);
  std::vector<Completion> Poll();
  Stats statistics() const;
  std::string device_name() const;
  // Borrowed Objective-C handles, valid until Shutdown; no ownership transfer.
  void* borrowed_device() const;
  void* borrowed_queue() const;
  uint32_t window_number() const;
  std::string surface_description() const;
  bool Shutdown(std::string& error);

 private:
  SubmitResult Submit(uint32_t rgba, std::span<const uint8_t> bgra,
                      const std::filesystem::path& capture, std::string& error);
  struct Impl;
  std::unique_ptr<Impl> impl_;
};

}  // namespace cosmic::metal

```

---

## File: `src/native_metal_backend.mm`
*Main-thread CAMetalLayer drawable presentation, quad pipeline, and completion handlers*

```objc
#include "native_metal_backend.h"

#import <AppKit/AppKit.h>
#import <Metal/Metal.h>
#import <QuartzCore/CAMetalLayer.h>
#import <QuartzCore/CATransaction.h>

#include <array>
#include <condition_variable>
#include <exception>
#include <fstream>
#include <limits>
#include <mutex>
#include <sstream>
#include <utility>
#include <cstring>
#include <algorithm>

#if !__has_feature(objc_arc)
#error "native_metal_backend.mm requires target-local ARC"
#endif

namespace cosmic::metal {
namespace {

constexpr size_t kSlotCount = 2;
constexpr uint32_t kHardDimensionLimit = 16384;
constexpr size_t kRowAlignment = 256;

bool OnMainThread(std::string& error) {
  error.clear();
  if ([NSThread isMainThread]) return true;
  error = "Native Metal backend must be called on the AppKit main thread";
  return false;
}

std::string Text(NSString* text) {
  const char* utf8 = text.UTF8String;
  return utf8 ? utf8 : "";
}

// Callbacks retain bookkeeping, never backend resources.
struct Bookkeeping {
  struct Record {
    uint64_t frame = 0;
    bool done = false;
  };
  std::mutex mutex;
  std::condition_variable cv;
  uint64_t generation = 0;
  bool active = false;
  uint32_t pending_callbacks = 0;
  Stats stats;
  std::array<Record, kSlotCount> records{};
};

bool Layout(id<MTLDevice> device, uint32_t width, uint32_t height,
            size_t& row_bytes, size_t& byte_count, std::string& error) {
  // Metal exposes family limits rather than a maximum 2D texture dimension.
  const uint32_t device_limit =
      [device supportsFamily:MTLGPUFamilyApple3] ? kHardDimensionLimit : 8192;
  if (width > kHardDimensionLimit || height > kHardDimensionLimit ||
      width > device_limit || height > device_limit) {
    error = "Native Metal dimensions exceed the device/backend 2D texture limit (" +
            std::to_string(device_limit) + ")";
    return false;
  }
  row_bytes = byte_count = 0;
  // Validate both dimensions before treating a zero dimension as suspension.
  if (width == 0 || height == 0) return true;
  constexpr size_t max_size = std::numeric_limits<size_t>::max();
  if (static_cast<uint64_t>(width) > (max_size - (kRowAlignment - 1)) / 4) {
    error = "Native Metal readback row size overflows";
    return false;
  }
  row_bytes = (static_cast<size_t>(width) * 4 + kRowAlignment - 1) &
              ~(kRowAlignment - 1);
  if (height > max_size / row_bytes) {
    error = "Native Metal readback allocation size overflows";
    return false;
  }
  byte_count = row_bytes * height;
  if (byte_count > std::numeric_limits<NSUInteger>::max() ||
      byte_count > device.maxBufferLength) {
    error = "Native Metal readback exceeds the device buffer allocation limit";
    return false;
  }
  return true;
}

std::array<uint8_t, 4> BGRA(uint32_t rgba) {
  return {static_cast<uint8_t>(rgba >> 8), static_cast<uint8_t>(rgba >> 16),
          static_cast<uint8_t>(rgba >> 24), static_cast<uint8_t>(rgba)};
}

bool WritePPM(const std::filesystem::path& path, const uint8_t* pixels,
              uint32_t width, uint32_t height, size_t row_bytes,
              std::string& error) {
  if (path.empty()) return true;
  std::ofstream out(path, std::ios::binary | std::ios::trunc);
  if (!out) {
    error = "Native Metal capture could not open: " + path.string();
    return false;
  }
  out << "P6\n" << width << ' ' << height << "\n255\n";
  std::vector<uint8_t> rgb(static_cast<size_t>(width) * 3);
  for (uint32_t y = 0; y < height && out; ++y) {
    const uint8_t* row = pixels + static_cast<size_t>(y) * row_bytes;
    for (uint32_t x = 0; x < width; ++x) {
      const size_t source = static_cast<size_t>(x) * 4;
      const size_t target = static_cast<size_t>(x) * 3;
      rgb[target] = row[source + 2];
      rgb[target + 1] = row[source + 1];
      rgb[target + 2] = row[source];
    }
    out.write(reinterpret_cast<const char*>(rgb.data()),
              static_cast<std::streamsize>(rgb.size()));
  }
  out.close();
  if (!out) {
    error = "Native Metal capture write failed: " + path.string();
    return false;
  }
  return true;
}

}  // namespace

struct Backend::Impl {
  struct Slot {
    // ARC references retire after completion accounting; callbacks never own slots.
    id<CAMetalDrawable> drawable = nil;
    id<MTLCommandBuffer> command = nil;
    id<MTLBuffer> readback = nil;
    uint64_t frame = 0;
    uint32_t width = 0, height = 0, rgba = 0;
    size_t row_bytes = 0;
    uint8_t comparison_tolerance = 0;
    std::filesystem::path capture;
    std::vector<uint8_t> expected;
  };

  id<MTLDevice> device = nil;
  id<MTLCommandQueue> queue = nil;
  NSView* child = nil;
  CAMetalLayer* layer = nil;
  bool initialized = false;
  uint32_t width = 0, height = 0;
  size_t row_bytes = 0, byte_count = 0;
  uint64_t next_frame = 1;
  std::shared_ptr<Bookkeeping> book = std::make_shared<Bookkeeping>();
  std::array<Slot, kSlotCount> slots{};
  std::array<id<MTLTexture>, kSlotCount> present_sources{};
  std::array<id<MTLBuffer>, kSlotCount> present_raw{};
  std::vector<Completion> ready;

  // Retire in submission order even when callbacks arrive out of order.
  std::string Retire() {
    std::string first_error;
    for (;;) {
      size_t index = kSlotCount;
      for (size_t i = 0; i < kSlotCount; ++i) {
        if (slots[i].frame &&
            (index == kSlotCount || slots[i].frame < slots[index].frame))
          index = i;
      }
      if (index == kSlotCount) break;
      Slot& slot = slots[index];
      {
        std::lock_guard<std::mutex> lock(book->mutex);
        if (book->records[index].frame != slot.frame ||
            !book->records[index].done)
          break;
      }
      Completion result{slot.frame, slot.width, slot.height, false, {}};
      if (slot.command.status != MTLCommandBufferStatusCompleted) {
        result.error = "Native Metal command buffer failed: " +
                       Text(slot.command.error.localizedDescription);
        if (!slot.command.error)
          result.error += "unexpected status " +
                          std::to_string(static_cast<unsigned>(slot.command.status));
      } else if (!slot.capture.empty()) {
        const auto* pixels = static_cast<const uint8_t*>(slot.readback.contents);
        if (!pixels) {
          result.error = "Native Metal completed readback has no shared contents";
        } else {
          const auto expected = BGRA(slot.rgba);
          result.pixels_match = true;
          for (uint32_t y = 0; y < slot.height && result.pixels_match; ++y) {
            const uint8_t* row = pixels + static_cast<size_t>(y) * slot.row_bytes;
            if (slot.expected.empty()) {
              for (uint32_t x = 0; x < slot.width; ++x) {
                if (std::memcmp(row + size_t(x)*4, expected.data(), 4) != 0) {
                  result.pixels_match = false;
                  result.error = "Native Metal exact BGRA mismatch at row " + std::to_string(y);
                  break;
                }
              }
            } else {
              const uint8_t* wanted_row = slot.expected.data() + size_t(y) * slot.width * 4;
              bool mismatch=false;
              for(size_t i=0;i<size_t(slot.width)*4;++i)
                if(std::abs(int(row[i])-int(wanted_row[i]))>slot.comparison_tolerance){mismatch=true;break;}
              if (mismatch) {
                result.pixels_match = false;
                result.error = "Native Metal BGRA reference mismatch at row " + std::to_string(y) + " (tolerance " + std::to_string(slot.comparison_tolerance) + ")";
                break;
              }
            }
          }
          // A GPU-successful mismatch may still be captured for diagnosis.
          std::string capture_error;
          if (!WritePPM(slot.capture, pixels, slot.width, slot.height,
                        slot.row_bytes, capture_error)) {
            if (!result.error.empty()) result.error += "; ";
            result.error += capture_error;
          }
          if(!slot.expected.empty() && !slot.capture.empty()) {
            auto path=slot.capture;path.replace_extension("bgra");
            std::ofstream raw(path,std::ios::binary);
            for(uint32_t y=0;y<slot.height;++y)
              raw.write(reinterpret_cast<const char*>(pixels)+size_t(y)*slot.row_bytes,slot.width*4);
            raw.close();if(!raw)result.error+="Native Metal guest BGRA evidence write failed";
            if(!result.pixels_match){path=slot.capture;path.replace_extension(".expected.bgra");std::ofstream reference(path,std::ios::binary);reference.write(reinterpret_cast<const char*>(slot.expected.data()),slot.expected.size());}
          }
        }
      } else {
        result.pixels_match = true;
      }
      if (first_error.empty()) first_error = result.error;
      ready.push_back(std::move(result));
      {
        std::lock_guard<std::mutex> lock(book->mutex);
        book->records[index] = {};
        --book->stats.in_flight;
      }
      // Release command first, then drawable/readback; all GPU work is finished.
      slot.command = nil;
      slot.drawable = nil;
      slot.readback = nil;
      slot = Slot{};
    }
    return first_error;
  }
};

Backend::Backend() : impl_(std::make_unique<Impl>()) {}

Backend::~Backend() {
  // Async destructor cleanup could outlive the owner or deadlock main-thread drains.
  if (impl_->initialized && ![NSThread isMainThread]) std::terminate();
  std::string error;
  Shutdown(error);
}

bool Backend::Initialize(void* borrowed_nsview, uint32_t width, uint32_t height,
                         std::string& error, bool inject_device_failure) {
  if (!OnMainThread(error)) return false;
  @autoreleasepool {
    if (impl_->initialized) {
      error = "Native Metal backend is already initialized; call Shutdown first";
      return false;
    }
    if (!borrowed_nsview) {
      error = "Native Metal Initialize requires a non-null borrowed NSView";
      return false;
    }
    NSView* parent = (__bridge NSView*)borrowed_nsview;
    if (![parent isKindOfClass:[NSView class]]) {
      error = "Native Metal Initialize borrowed object is not an NSView";
      return false;
    }
    if (@available(macOS 10.15.4, *)) {
      // Required for positive presentedTime accounting without UI dispatch.
    } else {
      error = "Native Metal lifecycle backend requires macOS 10.15.4 or later";
      return false;
    }
    id<MTLDevice> device = inject_device_failure ? nil : MTLCreateSystemDefaultDevice();
    if (!device) {
      error = inject_device_failure ? "Native Metal device failure (injected)"
                                    : "Native Metal has no system default device";
      return false;
    }
    size_t row_bytes = 0, byte_count = 0;
    if (!Layout(device, width, height, row_bytes, byte_count, error)) return false;
    id<MTLCommandQueue> queue = [device newCommandQueue];
    if (!queue) {
      error = "Native Metal could not allocate a command queue";
      return false;
    }
    NSView* child = [[NSView alloc] initWithFrame:parent.bounds];
    CAMetalLayer* layer = [CAMetalLayer layer];
    if (!child || !layer) {
      error = "Native Metal could not allocate its child NSView/CAMetalLayer";
      return false;
    }
    layer.device = device;
    layer.pixelFormat = MTLPixelFormatBGRA8Unorm;
    layer.framebufferOnly = NO;
    layer.maximumDrawableCount = kSlotCount;
    layer.allowsNextDrawableTimeout = YES;  // CAMetalLayer's bounded 1s timeout.
    layer.presentsWithTransaction = NO;
    layer.displaySyncEnabled = NO;
    layer.contentsScale = parent.window ? parent.window.backingScaleFactor : 1.0;
    layer.opaque = YES;
    layer.colorspace = nullptr;
    layer.drawableSize = (width && height) ? CGSizeMake(width, height)
                                           : CGSizeMake(1, 1);
    child.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    child.wantsLayer = YES;
    child.layer = layer;
    layer.frame = child.bounds;
    child.hidden = (width == 0 || height == 0);
    // No assignment to parent.wantsLayer, parent.layer, or the parent's frame.
    [parent addSubview:child];
    [CATransaction flush];
    impl_->device = device;
    impl_->queue = queue;
    impl_->child = child;
    impl_->layer = layer;
    impl_->width = width;
    impl_->height = height;
    impl_->row_bytes = row_bytes;
    impl_->byte_count = byte_count;
    {
      std::lock_guard<std::mutex> lock(impl_->book->mutex);
      ++impl_->book->generation;
      impl_->book->active = true;
      impl_->book->stats = {};
      impl_->book->records = {};
      impl_->book->pending_callbacks = 0;
    }
    impl_->initialized = true;
    return true;
  }
}

bool Backend::Resize(uint32_t width, uint32_t height, std::string& error) {
  if (!OnMainThread(error)) return false;
  @autoreleasepool {
    if (!impl_->initialized) {
      error = "Native Metal Resize requires Initialize";
      return false;
    }
    if (!impl_->child.superview || impl_->child.layer != impl_->layer) {
      error = "Native Metal owned child view/layer is detached or replaced";
      return false;
    }
    size_t row_bytes = 0, byte_count = 0;
    if (!Layout(impl_->device, width, height, row_bytes, byte_count, error)) return false;
    // Existing slots retain their own drawable, dimensions and aligned buffer.
    if (width && height) impl_->layer.drawableSize = CGSizeMake(width, height);
    impl_->layer.contentsScale = impl_->child.window ? impl_->child.window.backingScaleFactor : 1.0;
    impl_->child.hidden = (width == 0 || height == 0);
    impl_->layer.frame = impl_->child.bounds;
    impl_->width = width;
    impl_->height = height;
    impl_->row_bytes = row_bytes;
    impl_->byte_count = byte_count;
    return true;
  }
}

SubmitResult Backend::ClearPresent(uint32_t rgba,
                                   const std::filesystem::path& capture,
                                   std::string& error) {
  return Submit(rgba, {}, capture, error);
}

SubmitResult Backend::PresentPixels(std::span<const uint8_t> bgra,
                                   const std::filesystem::path& capture,
                                   std::string& error) {
  if (bgra.empty() || bgra.size()!=size_t(impl_->width)*impl_->height*4) {
    error="Native Metal guest composition size differs from drawable";
    return SubmitResult::error;
  }
  return Submit(0,bgra,capture,error);
}

SubmitResult Backend::PresentQuad(std::span<const uint8_t> rgba, uint32_t source_width,
                                  uint32_t source_height, uint32_t swizzle,
                                  const std::array<uint32_t,256>& gamma,
                                  std::span<const float> letterbox_rect,
                                  std::span<const uint8_t> expected_bgra,
                                  const std::filesystem::path& capture, std::string& error,
                                  const FrontBuffer* raw_front,
                                  void* front_texture) {
  if (!source_width || !source_height || (!front_texture && !raw_front && rgba.size()!=size_t(source_width)*source_height*4) ||
      letterbox_rect.size()!=4 || (!capture.empty() && expected_bgra.size()!=size_t(impl_->width)*impl_->height*4)) {
    error="Native Metal PresentQuad invalid source or capture reference";
    return SubmitResult::error;
  }
  if(!front_texture && raw_front){
    FrontBuffer relative=*raw_front;relative.physical_address=0;
    std::vector<uint32_t> checked;
    if(relative.width!=source_width || relative.height!=source_height ||
       !FrontBufferAddresses(relative,rgba.size(),checked,error)) {
      if(error.empty())error="Presentation raw layout differs from source dimensions";
      return SubmitResult::error;
    }
  }
  if (!OnMainThread(error)) return SubmitResult::error;
  @autoreleasepool {
    if (!impl_->initialized) {
      error = "Native Metal PresentQuad requires Initialize";
      return SubmitResult::error;
    }
    if (impl_->width == 0 || impl_->height == 0) return SubmitResult::suspended;
    size_t index = 0;
    while (index < kSlotCount && impl_->slots[index].frame) ++index;
    if (index == kSlotCount) {
      error = "Native Metal busy: two in-flight slots; call Poll to retire them";
      return SubmitResult::busy;
    }
    id<CAMetalDrawable> drawable = [impl_->layer nextDrawable];
    if (!drawable) {
      error = "Native Metal nextDrawable unavailable; pump AppKit and retry";
      return SubmitResult::busy;
    }
    id<MTLTexture> target_tex = drawable.texture;
    id<MTLTexture> src_tex = nil;
    if (front_texture) {
      src_tex = (__bridge id<MTLTexture>)front_texture;
      if (src_tex.width < source_width || src_tex.height < source_height ||
          src_tex.pixelFormat != MTLPixelFormatRGBA8Unorm) {
        error = "Native Metal presentation source texture invalid";
        return SubmitResult::error;
      }
    } else {
      src_tex = impl_->present_sources[index];
      if (!src_tex || src_tex.width!=source_width || src_tex.height!=source_height) {
        auto td=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:source_width height:source_height mipmapped:NO];
        td.storageMode=MTLStorageModePrivate;td.usage=MTLTextureUsageShaderRead|MTLTextureUsageShaderWrite;
        src_tex=[impl_->device newTextureWithDescriptor:td];
        if(!src_tex){error="Native Metal presentation source allocation failed";return SubmitResult::error;}
        impl_->present_sources[index]=src_tex;
      }
      auto raw_buffer=impl_->present_raw[index];
      if(!raw_buffer || raw_buffer.length<rgba.size()) {
        raw_buffer=[impl_->device newBufferWithLength:rgba.size() options:MTLResourceStorageModeShared];
        impl_->present_raw[index]=raw_buffer;
      }
      if(!raw_buffer){error="Presentation staging allocation failed";return SubmitResult::error;}
      std::memcpy(raw_buffer.contents,rgba.data(),rgba.size());
    }

    static id<MTLRenderPipelineState> s_quad_pso = nil;
    static id<MTLComputePipelineState> s_decode_pso = nil;
    if (!s_quad_pso) {
      NSString* src = @R"(
        #include <metal_stdlib>
        using namespace metal;
        kernel void decode(device const uint* source [[buffer(0)]],constant uint4& p [[buffer(1)]],
                           texture2d<float,access::write> target [[texture(0)]],uint2 xy [[thread_position_in_grid]]) {
          if(xy.x>=target.get_width() || xy.y>=target.get_height())return;
          uint x=xy.x,y=xy.y,offset;
          if(p.y) {
            uint pitch=(p.x+31)&~31u;
            uint macro=((x>>5)+(y>>5)*(pitch>>5))<<9;
            uint micro=((x&7)+((y&14)<<2))<<2;
            uint o=macro+((micro&~15u)<<1)+(micro&15)+((y&1)<<4);
            offset=((o&~511u)<<3)+((y&16)<<7)+((o&448)<<2)+(((((y&8)>>2)+(x>>3))&3)<<6)+(o&63);
          } else offset=(y*p.x+x)*4;
          if(offset/4>=p.w)return;
          uint v=source[offset/4];
          if(p.z==1)v=((v<<8)&0xff00ff00u)|((v>>8)&0x00ff00ffu);
          else if(p.z==2)v=((v&255)<<24)|((v&65280)<<8)|((v>>8)&65280)|(v>>24);
          else if(p.z==3)v=(v>>16)|(v<<16);
          target.write(float4(v&255,(v>>8)&255,(v>>16)&255,v>>24)/255.0f,xy);
        }
        struct VertexOut { float4 pos [[position]]; float2 uv; };
        vertex VertexOut vs(uint vid [[vertex_id]]) {
          float2 pos[4] = { float2(-1, 1), float2(1, 1), float2(-1, -1), float2(1, -1) };
          float2 uv[4]  = { float2(0, 0), float2(1, 0), float2(0, 1), float2(1, 1) };
          VertexOut out;
          out.pos = float4(pos[vid], 0, 1);
          out.uv = uv[vid];
          return out;
        }
        float4 corrected(texture2d<float,access::read> tex, int2 p, constant uint* lut, uint sw) {
          p=clamp(p,int2(0),int2(tex.get_width()-1,tex.get_height()-1));
          float4 c=tex.read(uint2(p));
          uint3 index;
          for(uint i=0;i<3;i++) { uint s=(sw>>(3*i))&7; index[i]=s<4 ? uint(round(c[s]*255.0f)) : ((s&1)*255); }
          return float4(float(lut[index.x*4])/255.0f,float(lut[index.y*4+1])/255.0f,float(lut[index.z*4+2])/255.0f,1);
        }
        fragment float4 ps(VertexOut in [[stage_in]], texture2d<float,access::read> tex [[texture(0)]],
                           constant uint* lut [[buffer(0)]], constant uint& sw [[buffer(1)]]) {
          float2 pos=in.uv*float2(tex.get_width(),tex.get_height())-0.5f;
          int2 p=int2(floor(pos));float2 f=fract(pos);
          return mix(mix(corrected(tex,p,lut,sw),corrected(tex,p+int2(1,0),lut,sw),f.x),
                     mix(corrected(tex,p+int2(0,1),lut,sw),corrected(tex,p+int2(1,1),lut,sw),f.x),f.y);
        }
      )";
      NSError* n = nil;
      auto opt = [MTLCompileOptions new];
      auto lib = [impl_->device newLibraryWithSource:src options:opt error:&n];
      if (!lib) { error = "Quad presentation library compilation failed: " + Text(n.localizedDescription); return SubmitResult::error; }
      s_decode_pso=[impl_->device newComputePipelineStateWithFunction:[lib newFunctionWithName:@"decode"] error:&n];
      if(!s_decode_pso){error="Presentation decode pipeline failed: "+Text(n.localizedDescription);return SubmitResult::error;}
      auto pd = [MTLRenderPipelineDescriptor new];
      pd.vertexFunction = [lib newFunctionWithName:@"vs"];
      pd.fragmentFunction = [lib newFunctionWithName:@"ps"];
      pd.colorAttachments[0].pixelFormat = target_tex.pixelFormat;
      s_quad_pso = [impl_->device newRenderPipelineStateWithDescriptor:pd error:&n];
      if (!s_quad_pso) { error = "Quad presentation PSO creation failed: " + Text(n.localizedDescription); return SubmitResult::error; }
    }

    id<MTLCommandBuffer> command = [impl_->queue commandBuffer];
    if (!front_texture) {
      auto compute=[command computeCommandEncoder];
      [compute setComputePipelineState:s_decode_pso];
      uint32_t decode_params[4]={raw_front?raw_front->pitch:source_width,raw_front?uint32_t(raw_front->tiled):0,raw_front?raw_front->endian:0,uint32_t(rgba.size()/4)};
      [compute setBuffer:impl_->present_raw[index] offset:0 atIndex:0];
      [compute setBytes:decode_params length:sizeof(decode_params) atIndex:1];
      [compute setTexture:src_tex atIndex:0];
      [compute dispatchThreads:MTLSizeMake(source_width,source_height,1) threadsPerThreadgroup:MTLSizeMake(8,8,1)];
      [compute endEncoding];
    }
    MTLRenderPassDescriptor* pass = [MTLRenderPassDescriptor renderPassDescriptor];
    pass.colorAttachments[0].texture = target_tex;
    pass.colorAttachments[0].loadAction = MTLLoadActionClear;
    pass.colorAttachments[0].storeAction = MTLStoreActionStore;
    pass.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 1);
    auto enc = [command renderCommandEncoderWithDescriptor:pass];
    [enc setRenderPipelineState:s_quad_pso];
    if (letterbox_rect.size() >= 4) {
      [enc setViewport:{letterbox_rect[0], letterbox_rect[1], letterbox_rect[2], letterbox_rect[3], 0.0, 1.0}];
    }
    [enc setFragmentTexture:src_tex atIndex:0];
    std::array<uint32_t,1024> lut{};
    for(unsigned v=0;v<256;++v)for(unsigned c=0;c<3;++c){
      float half_value=float(_Float16(float((gamma[v]>>(20-10*c))&1023)/1023.0f));
      lut[v*4+c]=uint32_t(std::clamp(int(half_value*255.0f+0.5f),0,255));
    }
    [enc setFragmentBytes:lut.data() length:sizeof(lut) atIndex:0];
    [enc setFragmentBytes:&swizzle length:sizeof(swizzle) atIndex:1];
    [enc drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
    [enc endEncoding];

    id<MTLBuffer> readback = nil;
    if (!capture.empty()) {
      static id<MTLBuffer> s_readback_buffers[kSlotCount] = {nil, nil};
      if (!s_readback_buffers[index]) s_readback_buffers[index] = [impl_->device newBufferWithLength:impl_->byte_count options:MTLResourceStorageModeShared];
      readback = s_readback_buffers[index];
      auto blit = [command blitCommandEncoder];
      [blit copyFromTexture:target_tex sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0,0,0)
                 sourceSize:MTLSizeMake(impl_->width, impl_->height, 1) toBuffer:readback destinationOffset:0
     destinationBytesPerRow:impl_->row_bytes destinationBytesPerImage:impl_->byte_count];
      [blit endEncoding];
    }

    Impl::Slot& slot = impl_->slots[index];
    slot.capture = capture;
    slot.drawable = drawable;
    slot.command = command;
    slot.readback = readback;
    slot.width = impl_->width;
    slot.height = impl_->height;
    slot.rgba = 0;
    slot.expected.assign(expected_bgra.begin(),expected_bgra.end());
    // GPU interpolation and UNORM conversion can differ from CPU float
    // evaluation by one quantization step. Other paths remain exact.
    slot.comparison_tolerance=1;
    slot.row_bytes = impl_->row_bytes;
    slot.frame = impl_->next_frame++;
    const uint64_t frame = slot.frame;
    const std::shared_ptr<Bookkeeping> book = impl_->book;
    uint64_t generation;
    {
      std::lock_guard<std::mutex> lock(book->mutex);
      generation = book->generation;
      book->records[index] = {frame, false};
      ++book->pending_callbacks;
      ++book->stats.submitted;
      ++book->stats.in_flight;
    }
    [command addCompletedHandler:^(id<MTLCommandBuffer> completed) {
      (void)completed;
      {
        std::lock_guard<std::mutex> lock(book->mutex);
        if (!book->active || book->generation != generation) return;
        for (auto& record : book->records) {
          if (record.frame == frame && !record.done) {
            record.done = true;
            ++book->stats.completed;
            --book->pending_callbacks;
            break;
          }
        }
      }
      book->cv.notify_all();
    }];
    const std::weak_ptr<Bookkeeping> weak_book = book;
    [drawable addPresentedHandler:^(id<MTLDrawable> presented) {
      const auto state = weak_book.lock();
      if (!state) return;
      std::lock_guard<std::mutex> lock(state->mutex);
      if (state->active && state->generation == generation) {
        ++state->stats.presentation_callbacks;
        state->stats.last_presented_time=presented.presentedTime;
        if(presented.presentedTime>0)++state->stats.presented;
      }
    }];
    [command presentDrawable:drawable];
    [command commit];
    [CATransaction flush];
    return SubmitResult::submitted;
  }
}

SubmitResult Backend::Submit(uint32_t rgba, std::span<const uint8_t> bgra,
                            const std::filesystem::path& capture,
                            std::string& error) {
  if (!OnMainThread(error)) return SubmitResult::error;
  @autoreleasepool {
    if (!impl_->initialized) {
      error = "Native Metal ClearPresent requires Initialize";
      return SubmitResult::error;
    }
    if (impl_->width == 0 || impl_->height == 0) return SubmitResult::suspended;
    size_t index = 0;
    while (index < kSlotCount && impl_->slots[index].frame) ++index;
    if (index == kSlotCount) {
      error = "Native Metal busy: two in-flight slots; call Poll to retire them";
      return SubmitResult::busy;
    }
    if (!impl_->child.superview || impl_->child.layer != impl_->layer ||
        impl_->layer.device != impl_->device ||
        impl_->layer.pixelFormat != MTLPixelFormatBGRA8Unorm ||
        impl_->layer.framebufferOnly || !impl_->layer.allowsNextDrawableTimeout ||
        impl_->layer.drawableSize.width != impl_->width ||
        impl_->layer.drawableSize.height != impl_->height) {
      error = "Native Metal child/layer configuration is detached, replaced, or invalid";
      return SubmitResult::error;
    }
    if (impl_->next_frame == std::numeric_limits<uint64_t>::max()) {
      error = "Native Metal frame identifiers are exhausted";
      return SubmitResult::error;
    }
    // A nil drawable cannot distinguish occlusion from timeout or resource pressure.
    id<CAMetalDrawable> drawable = [impl_->layer nextDrawable];
    if (!drawable) {
      error = "Native Metal nextDrawable unavailable (bounded timeout, occlusion, "
              "or resource pressure); pump AppKit and retry";
      return SubmitResult::busy;
    }
    id<MTLTexture> texture = drawable.texture;
    if (!texture || texture.width != impl_->width || texture.height != impl_->height ||
        texture.pixelFormat != MTLPixelFormatBGRA8Unorm) {
      error = "Native Metal drawable has a missing or unexpected texture/size/format";
      return SubmitResult::error;
    }
    static id<MTLBuffer> s_readback_buffers[kSlotCount] = {nil, nil};
    static size_t s_readback_capacity = 0;
    if (!s_readback_buffers[index] || s_readback_capacity < impl_->byte_count) {
      s_readback_capacity = std::max(impl_->byte_count, size_t(2560 * 1440 * 4));
      s_readback_buffers[index] = [impl_->device newBufferWithLength:s_readback_capacity
                                                             options:MTLResourceStorageModeShared];
    }
    id<MTLBuffer> readback = s_readback_buffers[index];
    if (!readback || !readback.contents) {
      error = "Native Metal could not allocate shared aligned readback storage";
      return SubmitResult::error;
    }
    id<MTLCommandBuffer> command = [impl_->queue commandBuffer];
    if (!command) {
      error = "Native Metal could not allocate a command buffer";
      return SubmitResult::error;
    }
    if (bgra.empty()) {
    MTLRenderPassDescriptor* pass = [MTLRenderPassDescriptor renderPassDescriptor];
    MTLRenderPassColorAttachmentDescriptor* color = pass.colorAttachments[0];
    if (!pass || !color) {
      error = "Native Metal could not allocate a render pass/attachment descriptor";
      return SubmitResult::error;
    }
    color.texture = texture;
    color.loadAction = MTLLoadActionClear;
    color.storeAction = MTLStoreActionStore;
    color.clearColor = MTLClearColorMake(((rgba >> 24) & 255) / 255.0,
                                        ((rgba >> 16) & 255) / 255.0,
                                        ((rgba >> 8) & 255) / 255.0,
                                        (rgba & 255) / 255.0);
    id<MTLRenderCommandEncoder> render = [command renderCommandEncoderWithDescriptor:pass];
    if (!render) {
      error = "Native Metal could not allocate a clear render encoder";
      return SubmitResult::error;
    }
    [render endEncoding];
    }
    id<MTLBlitCommandEncoder> blit = [command blitCommandEncoder];
    if (!blit) {
      error = "Native Metal could not allocate a readback blit encoder";
      return SubmitResult::error;
    }
    if (!bgra.empty()) {
      static id<MTLBuffer> s_upload_buffer = nil;
      static size_t s_upload_capacity = 0;
      if (!s_upload_buffer || s_upload_capacity < impl_->byte_count) {
        s_upload_capacity = std::max(impl_->byte_count, size_t(2560 * 1440 * 4));
        s_upload_buffer = [impl_->device newBufferWithLength:s_upload_capacity options:MTLResourceStorageModeShared];
      }
      id<MTLBuffer> upload = s_upload_buffer;
      if(!upload || !upload.contents){error="Native Metal guest upload allocation failed";return SubmitResult::error;}
      for(uint32_t y=0;y<impl_->height;++y)
        std::memcpy(static_cast<uint8_t*>(upload.contents)+y*impl_->row_bytes,bgra.data()+size_t(y)*impl_->width*4,impl_->width*4);
      [blit copyFromBuffer:upload sourceOffset:0 sourceBytesPerRow:impl_->row_bytes sourceBytesPerImage:impl_->byte_count
                sourceSize:MTLSizeMake(impl_->width,impl_->height,1) toTexture:texture destinationSlice:0 destinationLevel:0 destinationOrigin:MTLOriginMake(0,0,0)];
    }
    if (!capture.empty()) {
      [blit copyFromTexture:texture sourceSlice:0 sourceLevel:0
              sourceOrigin:MTLOriginMake(0, 0, 0)
                sourceSize:MTLSizeMake(impl_->width, impl_->height, 1)
                  toBuffer:readback destinationOffset:0
     destinationBytesPerRow:impl_->row_bytes
   destinationBytesPerImage:impl_->byte_count];
    }
    [blit endEncoding];

    Impl::Slot& slot = impl_->slots[index];
    slot.capture = capture;
    slot.drawable = drawable;
    slot.command = command;
    slot.readback = readback;
    slot.width = impl_->width;
    slot.height = impl_->height;
    slot.rgba = rgba;
    slot.expected.assign(bgra.begin(),bgra.end());
    slot.row_bytes = impl_->row_bytes;
    slot.frame = impl_->next_frame++;
    const uint64_t frame = slot.frame;
    const std::shared_ptr<Bookkeeping> book = impl_->book;
    uint64_t generation;
    {
      std::lock_guard<std::mutex> lock(book->mutex);
      generation = book->generation;
      book->records[index] = {frame, false};
      ++book->pending_callbacks;
      ++book->stats.submitted;
      ++book->stats.in_flight;
    }
    [command addCompletedHandler:^(id<MTLCommandBuffer> completed) {
      (void)completed;
      {
        std::lock_guard<std::mutex> lock(book->mutex);
        if (!book->active || book->generation != generation) return;
        for (auto& record : book->records) {
          if (record.frame == frame && !record.done) {
            record.done = true;
            ++book->stats.completed;
            --book->pending_callbacks;
            break;
          }
        }
      }
      book->cv.notify_all();
    }];
    const std::weak_ptr<Bookkeeping> weak_book = book;
    [drawable addPresentedHandler:^(id<MTLDrawable> presented) {
      // Capturing the drawable would create a retain cycle and exhaust the pool.
      const auto state = weak_book.lock();
      if (!state) return;
      std::lock_guard<std::mutex> lock(state->mutex);
      if (state->active && state->generation == generation) {
        ++state->stats.presentation_callbacks;
        state->stats.last_presented_time=presented.presentedTime;
        if(presented.presentedTime>0)++state->stats.presented;
      }
    }];
    [command presentDrawable:drawable];
    [command commit];
    [CATransaction flush];
    return SubmitResult::submitted;
  }
}

std::vector<Completion> Backend::Poll() {
  // A fabricated completion cannot report caller-thread errors.
  if (![NSThread isMainThread]) std::terminate();
  @autoreleasepool {
    impl_->Retire();
    std::vector<Completion> result;
    result.swap(impl_->ready);
    return result;
  }
}

bool Backend::WaitForPresentation(uint64_t before_callbacks, std::chrono::milliseconds timeout) {
  std::unique_lock<std::mutex> lock(impl_->book->mutex);
  return impl_->book->cv.wait_for(lock, timeout, [&] {
    return impl_->book->stats.presentation_callbacks > before_callbacks || !impl_->book->active;
  });
}

Stats Backend::statistics() const {
  std::lock_guard<std::mutex> lock(impl_->book->mutex);
  return impl_->book->stats;
}

void* Backend::borrowed_device() const { return (__bridge void*)impl_->device; }
void* Backend::borrowed_queue() const { return (__bridge void*)impl_->queue; }
uint32_t Backend::window_number() const { return uint32_t(impl_->child.window.windowNumber); }
std::string Backend::surface_description() const {
  return Text([NSString stringWithFormat:@"window=%@ visible=%d occlusion=%lu\nchild=%@ hidden=%d bounds=%@\nparent=%@\nparent children=%@\nparent layer=%@ sublayers=%@\nowned layer=%@ sublayers=%@\n",
      impl_->child.window,impl_->child.window.visible,(unsigned long)impl_->child.window.occlusionState,
      impl_->child,impl_->child.hidden,NSStringFromRect(impl_->child.bounds),impl_->child.superview,
      impl_->child.superview.subviews,impl_->child.superview.layer,impl_->child.superview.layer.sublayers,
      impl_->layer,impl_->layer.sublayers]) + "layer frame=" + Text(NSStringFromRect(NSRectFromCGRect(impl_->layer.frame))) +
      " bounds=" + Text(NSStringFromRect(NSRectFromCGRect(impl_->layer.bounds))) +
      "\nwindow frame=" + Text(NSStringFromRect(impl_->child.window.frame)) +
      " screen frame=" + Text(NSStringFromRect(impl_->child.window.screen.frame)) + "\n";
}

std::string Backend::device_name() const {
  return Text(impl_->device.name);
}

bool Backend::Shutdown(std::string& error) {
  if (!OnMainThread(error)) return false;
  @autoreleasepool {
    if (!impl_->initialized) return true;
    // GPU execution completion alone does not prove the accounting callback ran.
    for (auto& slot : impl_->slots)
      if (slot.command) [slot.command waitUntilCompleted];
    {
      std::unique_lock<std::mutex> lock(impl_->book->mutex);
      impl_->book->cv.wait(lock, [&] { return impl_->book->pending_callbacks == 0; });
    }
    error = impl_->Retire();  // Check/capture and release slots before detaching.
    {
      std::lock_guard<std::mutex> lock(impl_->book->mutex);
      impl_->book->active = false;
      ++impl_->book->generation;
    }
    // Skipped drawables may never present; late callbacks use weak generation checks.
    [impl_->child removeFromSuperview];
    impl_->child.layer = nil;
    impl_->layer.device = nil;
    impl_->child = nil;
    impl_->layer = nil;
    impl_->queue = nil;
    impl_->device = nil;
    impl_->width = impl_->height = 0;
    impl_->row_bytes = impl_->byte_count = 0;
    impl_->initialized = false;
    return error.empty();
  }
}

}  // namespace cosmic::metal

```

---

## File: `src/native_metal_guest.h`
*External guest command executor lifecycle and configuration*

```cpp
#pragma once
#include <filesystem>
#include <memory>
#include <string>
#include <cstdint>
#include <functional>
#include <span>
namespace native_x_renderer { struct Command; }
namespace cosmic::metal {
struct FrontBuffer;
// Authentic captured commands only. Deliberately separate from ClearPresent.
class GuestExecutor {
 public:
  GuestExecutor();
  ~GuestExecutor();
  bool Initialize(void* borrowed_device, void* borrowed_queue,
                  const std::filesystem::path&, std::string&);
  // Borrowed guest physical memory base; required for live draws.
  void SetGuestMemory(const uint8_t* physical_base);
  using GuestWriter = std::function<bool(uint32_t, std::span<const uint8_t>, std::string&)>;
  void SetGuestWriter(GuestWriter writer);
  using DirectWriter = std::function<bool(uint32_t address, uint32_t word)>;
  void SetGuestDirectWriter(DirectWriter writer);
  using AddressTranslator = std::function<uint32_t(uint32_t)>;
  using Presenter = std::function<bool(const FrontBuffer&, std::span<const uint8_t>,
                                       void* front_texture,
                                       const std::filesystem::path&, bool& displayed, std::string&)>;
  void SetPresenter(AddressTranslator translator, Presenter presenter);
  // Bounded by default: bulky per-command dumps are retained for the first
  // kRetainedPerKind commands of each kind, any Present with a window capture,
  // and the failing command (pruning happens only after success). Small JSON,
  // draw inputs and the command log are always kept. true keeps everything.
  void SetRetainAllEvidence(bool retain_all);
  void SetFastPath(bool fast_path);
  void SetDeferColorResolve(bool defer);
  bool Execute(const native_x_renderer::Command&, std::string&);
 private:
  struct Impl;
  std::unique_ptr<Impl> impl_;
};
}

```

---

## File: `src/native_metal_guest.mm`
*Authentic guest command decoding, fast-path batching, direct GPU presentation ownership, and frame timing*

```objc
#include "native_metal_guest.h"
#include "native_metal_submission.h"
#include "commands.h"
#include "native_metal_depth_resolve.h"
#include "native_metal_color_ops.h"
#include "native_metal_draw.h"
#include "native_metal_present.h"
#include "native_metal_edram.h"
#include "native_metal_timing.h"
#include <rex/graphics/register_file.h>
#include "state.h"
#include <rex/graphics/pipeline/texture/util.h>
#include <rex/graphics/xenos.h>
#import <Metal/Metal.h>
#include <fstream>
#include <map>
#include <tuple>
#include <cmath>
#include <nlohmann/json.hpp>

namespace cosmic::metal {
using native_x_renderer::Command;
using native_x_renderer::GuestSurface;
struct GuestExecutor::Impl {
  SubmissionBatch submission;
  ~Impl(){std::string error;submission.Flush(error);}
  id<MTLDevice> device;
  id<MTLCommandQueue> queue;
  std::filesystem::path directory;
  std::ofstream events;
  std::ofstream timing_events;
  timing::Frame frame_timing;
  timing::Clock::time_point frame_start=timing::Clock::now();
  uint64_t timing_frame=0;
  void WriteTiming(bool complete,const std::string& error) {
    auto now=timing::Clock::now();double interval=timing::Milliseconds(now-frame_start);
    nlohmann::json wall=nlohmann::json::object(),calls=nlohmann::json::object();
    for(unsigned i=0;i<timing::Count;++i){wall[std::string(timing::names[i])]=frame_timing.wall_ms[i];calls[std::string(timing::names[i])]=frame_timing.calls[i];}
    double accounted=0;for(unsigned i=timing::Draw;i<=timing::Prune;++i)accounted+=frame_timing.wall_ms[i];
    timing_events<<nlohmann::json({{"frame",timing_frame++},{"last_sequence",sequence-1},{"complete_present",complete},{"error",error},
      {"interval_ms",interval},{"guest_present_fps",complete&&interval>0?1000/interval:0},{"first_interval",timing_frame==1},
      {"cpu_wall_ms_inclusive",wall},{"calls",calls},{"snapshot_bytes",frame_timing.snapshot_bytes},
      {"outside_executor_ms",std::max(0.0,interval-accounted)},
      {"gpu_execution_ms",frame_timing.gpu_execution_ms},{"gpu_completed_buffers",frame_timing.gpu_completed_buffers},
      {"gpu_timestamped_buffers",frame_timing.gpu_timestamped_buffers},
      {"gpu_scope","executor buffers only; excludes drawable submission on UI thread"},
      {"note","CPU scopes are inclusive; child scopes overlap. GPU time overlaps CPU waits. Diagnostic, not benchmark."}}).dump()<<'\n';
    timing_events.flush();frame_timing={};frame_start=timing::Clock::now();
  }
  uint64_t sequence = 0;
  bool failed = false, tiled = false;
  uint32_t width = 0, height = 0;
  using Key = std::tuple<uint32_t,uint32_t,uint32_t,uint32_t,bool>;
  std::map<Key,id<MTLTexture>> targets;
  GuestWriter writer;
  DirectWriter direct_writer;
  const uint8_t* guest_memory=nullptr;
  id<MTLBuffer> resolve_guest_buffer=nil;
  std::map<std::tuple<uint32_t,uint32_t,uint32_t,uint32_t,uint32_t>,id<MTLBuffer>> gpu_resolve_offsets;
  std::map<std::tuple<uint32_t,uint32_t,uint32_t,uint32_t,uint32_t,uint32_t>,bool> resolved_write_coverage;
  rex::graphics::RegisterFile registers{};
  std::vector<ResolvedTexture> resolved;
  std::vector<id<MTLTexture>> resolved_owners;
  uint32_t draws=0;
  uint32_t presents=0;
  uint32_t present_commands=0;
  AddressTranslator translator;
  Presenter presenter;
  std::vector<bool> color_written;
  ClearedEdram cleared_edram;
  static ClearedEdram::Layout EdramLayout(const GuestSurface& s) {
    return {s.edram_base(),s.pitch(),s.msaa(),s.depth};
  }
  bool RecordColorClear(const GuestSurface& s,id<MTLTexture> t,Rect r,const std::array<float,4>& color,std::string& error) {
    // UNORM endpoints have an exact representation, independent of rounding.
    // In fast mode, compute exact UNORM8 clear value directly without stalling for GPU readback.
    if(fast_path && !retain_all && t.pixelFormat==MTLPixelFormatRGBA8Unorm) {
      uint32_t value=0;
      for(unsigned i=0;i<4;++i){
        uint32_t c = uint32_t(std::clamp(int(color[i]*255.0f+0.5f), 0, 255));
        value |= (c << (8*i));
      }
      cleared_edram.Update(EdramLayout(s),r.x,r.y,r.width,r.height,true,value);
      return true;
    }
    // Record actual GPU results, not the requested clear value or a black
    // allocation default. Every native sample must agree for this narrow seam.
    std::vector<uint32_t> words;
    uint32_t value=0;
    for(uint32_t sample=0;sample<t.sampleCount;++sample){
      if(!ReadColor((__bridge void*)device,(__bridge void*)queue,(__bridge void*)t,r,t.sampleCount>1?int32_t(sample):-1,false,words,error))return false;
      if(!sample)value=words.front();
      if(!std::all_of(words.begin(),words.end(),[&](uint32_t w){return w==value;})){
        error="guest clear readback is not uniform across pixels/samples";return false;
      }
    }
    cleared_edram.Update(EdramLayout(s),r.x,r.y,r.width,r.height,true,value);
    return true;
  }
  // Bounded diagnostic retention (see header). Pruning runs only after a
  // command succeeded, so the failing command's evidence is never removed.
  static constexpr uint32_t kRetainedPerKind=4;
  bool retain_all=false;
  std::map<unsigned,uint32_t> kind_counts;
  uint64_t pruned_bytes=0,pruned_files=0;
  void Remove(const std::filesystem::path& p){
    std::error_code ec;if(!std::filesystem::is_regular_file(p,ec))return;
    auto n=std::filesystem::file_size(p,ec);if(std::filesystem::remove(p,ec)){pruned_bytes+=n;++pruned_files;}
  }
  bool fast_path = true;
  bool defer_color_resolve = false;
  void InvalidateResolvedCpuWrite(uint32_t address, uint32_t size) {
    for(auto& r : resolved) {
      if(address < r.address + uint64_t(r.width) * r.height * 4 && address + size > r.address) {
        r.dirty_by_cpu = true;
      }
    }
  }
  void Prune(const Command& c,uint64_t seq){
    if(retain_all||++kind_counts[unsigned(c.type)]<=kRetainedPerKind)return;
    const auto s=std::to_string(seq);
    switch(c.type){
      case Command::Type::kClear:for(int i=0;i<4;++i)Remove(directory/("clear-"+s+"-rt"+std::to_string(i)+".rgba"));break;
      case Command::Type::kResolve:
        for(const char* k:{"color-resolve-","depth-resolve-"}){Remove(directory/(k+s+".packed"));Remove(directory/(k+s+".writes"));}
        for(int i=0;i<2;++i)for(const char* k:{"-color-sample","-depth-sample"})Remove(directory/("post-resolve-"+s+k+std::to_string(i)+".packed"));
        break;
      case Command::Type::kDraw:
        for(const char* f:{"target-before.rgba","target-after.rgba","target-before.packed","target-after.packed"})Remove(directory/("draw-"+s)/f);
        break;
      case Command::Type::kPresent:{
        auto d=directory/("present-"+s);std::error_code ec;
        if(std::filesystem::exists(d/"window.png",ec)||std::filesystem::exists(d/"window-positive.png",ec)||std::filesystem::exists(d/"window-content.png",ec)||std::filesystem::exists(d/"window-video.png",ec)||std::filesystem::exists(d/"window-title.png",ec))break;
        for(const char* f:{"drawable.bgra","drawable.ppm","front-buffer.rgba"})Remove(d/f);
        break;}
      default:break;
    }
  }
  bool RetainResolved(const Command& c,const std::vector<uint32_t>& words,uint32_t dx,uint32_t dy,uint32_t width,uint32_t height,std::string& error){
    uint32_t address=c.dest_base&0x1fffffff,pitch=c.dest_pitch&0x3fff,dh=(c.dest_pitch>>16)&0x3fff;
    ResolvedTexture* existing=nullptr;
    for(auto& r:resolved)if(r.address==address)existing=&r;
    if(!existing){
      auto td=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:pitch height:dh mipmapped:NO];
      td.storageMode=MTLStorageModeShared;td.usage=MTLTextureUsageShaderRead|MTLTextureUsagePixelFormatView;
      auto texture=[device newTextureWithDescriptor:td];if(!texture){error="resolved texture allocation failed";return false;}
      resolved_owners.push_back(texture);resolved.push_back({address,6,pitch,dh,(__bridge void*)texture,c.dest_info&7});existing=&resolved.back();
    }
    if(existing->width!=pitch||existing->height!=dh||existing->endian!=(c.dest_info&7)){error="resolved texture size changed";return false;}
    // Host view preserves the guest-memory byte order: words are pre-endian
    // linear RGBA, matching RGBA8 sampling after the guest's 8-in-32 fetch.
    [(__bridge id<MTLTexture>)existing->texture replaceRegion:MTLRegionMake2D(dx,dy,width,height) mipmapLevel:0 withBytes:words.data() bytesPerRow:width*4];
    return true;
  }
  bool Draw(const Command& c,std::string& error){
    if(!c.programs[0]||!c.programs[1]||!guest_memory){error="draw lacks guest programs or guest memory";return false;}
    // Preserve authentic inputs before any unsupported-state guard. Otherwise a
    // blocked draw loses the inline vertices needed to reproduce its contract.
    const auto inputs=directory/("draw-input-"+std::to_string(sequence));
    if(!fast_path || retain_all) {
    std::filesystem::create_directories(inputs);
    auto save=[&](const std::filesystem::path& name,const void* bytes,size_t size){
      std::ofstream f(inputs/name,std::ios::binary);f.write(static_cast<const char*>(bytes),size);f.close();return bool(f);
    };
    if(!save("registers.bin",registers.values,sizeof(registers.values)) ||
       !save("vertex.ucode.be",c.programs[0]->ucode.data(),c.programs[0]->ucode.size()*4) ||
       !save("pixel.ucode.be",c.programs[1]->ucode.data(),c.programs[1]->ucode.size()*4)) {
      error="draw input evidence write failed";return false;
    }
    nlohmann::json inline_inputs=nlohmann::json::array();
    for(uint32_t i=0;i<c.copy_count;++i){
      if(i>=c.copies.size()||uint64_t(c.copies[i].offset)+c.copies[i].size>c.data.size()){error="draw input copy bounds invalid";return false;}
      auto name="inline-"+std::to_string(i)+".bin";
      if(!save(name,c.data.data()+c.copies[i].offset,c.copies[i].size)){error="draw inline evidence write failed";return false;}
      inline_inputs.push_back({{"address",c.copies[i].address},{"size",c.copies[i].size},{"file",name}});
    }
    std::ofstream metadata(inputs/"inputs.json");
    metadata<<nlohmann::json({{"synthetic",false},{"sequence",sequence},{"vertex_hash",c.programs[0]->hash},{"pixel_hash",c.programs[1]->hash},{"copies",inline_inputs}}).dump(2);
    metadata.close();if(!metadata){error="draw input metadata write failed";return false;}
    }
    for(uint32_t i=0;i<c.copy_count;++i)
      if(i>=c.copies.size()||uint64_t(c.copies[i].offset)+c.copies[i].size>c.data.size()){error="draw input copy bounds invalid";return false;}
    if(!c.surfaces[0] && c.surfaces[4]){
      for(uint32_t i=1;i<4;++i)if(c.surfaces[i]){error="stencil-only draw has unsupported color attachments";return false;}
      const auto& s=c.surfaces[4];auto target=Existing(s);
      if(!s.depth||s.format()!=0||!target){error="stencil-only depth/stencil target was not initialized or has unsupported format";return false;}
      std::vector<InlineCopy> copies;
      for(uint32_t i=0;i<c.copy_count;++i)copies.push_back({c.copies[i].address,c.data.data()+c.copies[i].offset,c.copies[i].size});
      DrawResult result;auto dir=directory/("draw-"+std::to_string(sequence));
      std::filesystem::create_directories(dir);
      if(!ExecuteStencilDraw((__bridge void*)device,(__bridge void*)queue,(__bridge void*)target,guest_memory,registers,
          c.programs[0]->hash,c.programs[0]->ucode,c.programs[1]->hash,c.programs[1]->ucode,copies,dir,result,error,!fast_path||retain_all))return false;
      if(result.passing_samples)cleared_edram.Update(EdramLayout(s),0,0,target.width,target.height,false);
      ++draws;return true;
    }
    auto target=Existing(c.surfaces[0]);
    bool undefined = !target;
    if(!target){
      target=Target(c.surfaces[0],error);if(!target)return false;
      std::vector<uint32_t> inherited;
      if(cleared_edram.Read(EdramLayout(c.surfaces[0]),target.width,target.height,inherited)){
        auto upload=[device newBufferWithBytes:inherited.data() length:inherited.size()*4 options:MTLResourceStorageModeShared];
        auto command=BatchCommand(queue);auto blit=[command blitCommandEncoder];
        if(!upload||!command||!blit){error="EDRAM clear transfer allocation failed";return false;}
        [blit copyFromBuffer:upload sourceOffset:0 sourceBytesPerRow:target.width*4 sourceBytesPerImage:inherited.size()*4 sourceSize:MTLSizeMake(target.width,target.height,1) toTexture:target destinationSlice:0 destinationLevel:0 destinationOrigin:MTLOriginMake(0,0,0)];
        [blit endEncoding];if(!Complete(command,error))return false;
        std::vector<uint32_t> verified;
        if(!ReadColor((__bridge void*)device,(__bridge void*)queue,(__bridge void*)target,{0,0,uint32_t(target.width),uint32_t(target.height)},-1,false,verified,error))return false;
        if(verified!=inherited){error="EDRAM inherited clear readback mismatch";return false;}
        std::ofstream evidence(directory/("draw-"+std::to_string(sequence)+"-edram-inheritance.json"));
        evidence<<nlohmann::json({{"source","completed guest clear GPU readback at physical EDRAM words"},{"texels",inherited.size()},{"all_words_known",true},{"readback_matches",true},{"destination_msaa",c.surfaces[0].msaa()}}).dump(2);
        evidence.close();if(!evidence){error="EDRAM transfer evidence write failed";return false;}
        undefined=false;
      }
    }
    if(undefined){
      // Guest-undefined new allocation: make lack of coverage observable.
      if(!FillRect((__bridge void*)device,(__bridge void*)queue,(__bridge void*)target,{0,0,uint32_t(target.width),uint32_t(target.height)},{1,0,1,1},false,0,false,0,error))return false;
      std::ofstream(directory/("draw-"+std::to_string(sequence)+"-undefined-target-sentinel.txt"))<<"rgba8=ff00ffff\nreason=never-written guest target; diagnostic only\n";
    }
    for(uint32_t i=1;i<5;++i)if(c.surfaces[i]){error="multiple render targets/depth attachment for draw unsupported";return false;}
    std::vector<InlineCopy> copies;
    for(uint32_t i=0;i<c.copy_count;++i){
      if(uint64_t(c.copies[i].offset)+c.copies[i].size>c.data.size()){error="captured inline copy bounds invalid";return false;}
      copies.push_back({c.copies[i].address,c.data.data()+c.copies[i].offset,c.copies[i].size});
    }
    DrawResult result;
    auto dir=directory/("draw-"+std::to_string(sequence));
    std::filesystem::create_directories(dir);
    if(!ExecuteDraw((__bridge void*)device,(__bridge void*)queue,(__bridge void*)target,guest_memory,registers,
        c.programs[0]->hash,c.programs[0]->ucode,c.programs[1]->hash,c.programs[1]->ucode,resolved,copies,dir,result,error,!fast_path||retain_all,undefined||!fast_path||retain_all))return false;
    const bool accepted=!undefined || result.changed_pixels==target.width*target.height;
    if(!fast_path||retain_all){std::ofstream validation(dir/"draw-validation.json");
    validation<<nlohmann::json({{"target_initialized_before",!undefined},{"gpu_completed",true},
      {"changed_pixels",result.changed_pixels},{"passing_samples",result.passing_samples},
      {"accepted",accepted},{"rule","initialized attachments may retain identical values; undefined attachments must replace every sentinel texel"}}).dump(2);
    validation.close();if(!validation){error="draw validation evidence write failed";return false;}}
    // Completion is not a color difference: identical writes and guest culling
    // are valid on initialized attachments. Keep undefined data fail-closed.
    if(undefined && result.changed_pixels!=target.width*target.height){error="draw left diagnostic sentinel/undefined destination texels; resolve/present prohibited";return false;}
    if(result.pending||result.passing_samples)cleared_edram.Update(EdramLayout(c.surfaces[0]),0,0,target.width,target.height,false);
    ++draws;return true;
  }
  id<MTLTexture> Existing(GuestSurface s) {
    if(tiled){s.width=std::max(s.width,width);s.height=std::max(s.height,height);}
    auto it=targets.find(Key{s.surface_info,s.info,s.width,s.height,s.depth});
    return it==targets.end()?nil:it->second;
  }
  bool ResolveColor(const Command& c,std::string& error) {
    timing::Scope val_timing(timing::ResolveCpuValidationEncoding);
    const uint32_t flags=c.r[1],fragments=(flags>>4)&15,endian=c.dest_info&7;
    auto source=Existing(c.surfaces[0]);
    id<MTLTexture> depth=(flags&0x200)?Existing(c.surfaces[4]):nil;
    uint32_t pitch=c.dest_pitch&0x3fff, dh=(c.dest_pitch>>16)&0x3fff;
    // RB_COPY_DEST_INFO: endian 0..2, non-array, k_8_8_8_8, zero bias.
    if(!source||((flags&0x200)&&!depth)||c.surfaces[0].depth||c.surfaces[0].format()!=0||
       source.sampleCount>2||(flags&~0x3F0u)||(flags&7)||(fragments&(fragments-1))||
       (fragments&&__builtin_ctz(fragments)>=source.sampleCount)||
       !c.has_dest_packet||(endian!=0&&endian!=2)||(c.dest_info&0x78)||((c.dest_info>>7)&0x3f)!=6||
       ((c.dest_info>>16)&0x3f)||(c.dest_info&~0x013F3F7Fu)||(c.fetch[1]&63)!=6||
       ((flags&0x100)&&!c.has_color)||c.r[5]||c.r[6]||!pitch||!dh||(!writer&&!direct_writer)||((flags&0x200)&&c.f1!=0.0&&c.f1!=1.0)) {
      error="unsupported color resolve packet (flags="+std::to_string(flags)+", dest_info="+std::to_string(c.dest_info)+", samples="+std::to_string(source?source.sampleCount:0)+")";return false;
    }
    int32_t x=0,y=0,w=int32_t(c.surfaces[0].width),h=int32_t(c.surfaces[0].height);
    if(c.has_source_rect){x=c.source_rect[0];y=c.source_rect[1];w=c.source_rect[2]-x;h=c.source_rect[3]-y;}
    int32_t dx=c.has_dest_point?c.dest_point[0]:0,dy=c.has_dest_point?c.dest_point[1]:0;
    if(x<0||y<0||w<=0||h<=0||dx<0||dy<0||uint64_t(x)+w>source.width||uint64_t(y)+h>source.height||
       (depth&&(uint64_t(x)+w>depth.width||uint64_t(y)+h>depth.height))||uint64_t(dx)+w>pitch||uint64_t(dy)+h>dh) {
      error="color resolve rectangle outside source/destination";return false;
    }
    Rect rect{uint32_t(x),uint32_t(y),uint32_t(w),uint32_t(h)};
    uint32_t base=c.dest_base&0x1fffffff;
    val_timing.Stop();

    timing::Scope offset_timing(timing::ResolveOffsetHandling);
    static std::map<std::tuple<uint32_t,uint32_t,uint32_t,uint32_t,uint32_t>, std::pair<std::vector<uint32_t>, uint32_t>> s_color_offsets;
    auto& [offsets, max_offset] = s_color_offsets[{uint32_t(dx),uint32_t(dy),pitch,uint32_t(w),uint32_t(h)}];
    if (offsets.empty()) {
      offsets.resize(size_t(w)*h);
      uint32_t m = 0;
      for(int32_t j=0;j<h;++j)for(int32_t i=0;i<w;++i){
        uint32_t offset=rex::graphics::texture_util::GetTiledOffset2D(dx+i,dy+j,pitch,2);
        offsets[size_t(j)*w+i]=offset;
        if(offset > m) m = offset;
      }
      max_offset = m;
    }
    const uint32_t* offset_ptr = offsets.data();
    const size_t num_words = offsets.size();
    if(uint64_t(base) + max_offset + 4 > 0x20000000ull) { error="color destination exceeds guest memory"; return false; }
    offset_timing.Stop();

    timing::Scope encode_timing(timing::ResolveCpuValidationEncoding);
    std::vector<uint32_t> words;
    const int32_t sample=fragments?int32_t(__builtin_ctz(fragments)):-1;  // NativeX: no mask averages.
    if(fast_path&&!retain_all){
      ResolvedTexture* target=nullptr;
      for(auto& r:resolved)if(r.address==base)target=&r;
      if(!target){
        auto td=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:pitch height:dh mipmapped:NO];
        td.storageMode=MTLStorageModePrivate;td.usage=MTLTextureUsageShaderRead|MTLTextureUsageShaderWrite|MTLTextureUsagePixelFormatView;
        auto texture=[device newTextureWithDescriptor:td];if(!texture){error="GPU resolved texture allocation failed";return false;}
        resolved_owners.push_back(texture);
        resolved.push_back({base,6,pitch,dh,(__bridge void*)texture,endian,
                            uint32_t(dx),uint32_t(dy),uint32_t(dx+w),uint32_t(dy+h),sequence,false});
        target=&resolved.back();
      } else {
        target->covered_min_x = std::min(target->covered_min_x, uint32_t(dx));
        target->covered_min_y = std::min(target->covered_min_y, uint32_t(dy));
        target->covered_max_x = std::max(target->covered_max_x, uint32_t(dx+w));
        target->covered_max_y = std::max(target->covered_max_y, uint32_t(dy+h));
        target->last_resolve_sequence = sequence;
        target->dirty_by_cpu = false;
      }
      if(target->width!=pitch||target->height!=dh||target->endian!=endian){error="resolved texture size/endian changed";return false;}
      if(!resolve_guest_buffer)resolve_guest_buffer=[device newBufferWithBytesNoCopy:const_cast<uint8_t*>(guest_memory) length:512u<<20 options:MTLResourceStorageModeShared deallocator:nil];
      if(!resolve_guest_buffer){error="GPU resolve guest-memory mapping failed";return false;}
      auto offset_key=std::make_tuple(uint32_t(dx),uint32_t(dy),pitch,uint32_t(w),uint32_t(h));
      auto& gpu_offsets=gpu_resolve_offsets[offset_key];
      if(!gpu_offsets)gpu_offsets=[device newBufferWithBytes:offsets.data() length:offsets.size()*4 options:MTLResourceStorageModeShared];
      if(!gpu_offsets){error="GPU resolve offset allocation failed";return false;}
      const bool defer_resolve = defer_color_resolve;
      encode_timing.Stop();
      if(!ResolveColorGpu((__bridge void*)device,(__bridge void*)queue,(__bridge void*)source,target->texture,(__bridge void*)resolve_guest_buffer,
          rect,dx,dy,sample,(c.dest_info>>24)&1,base,endian,offsets,error,(__bridge void*)gpu_offsets,defer_resolve))return false;
      if(color_written.empty())color_written.resize(0x20000000u/4,false);
      auto coverage_key=std::make_tuple(base,uint32_t(dx),uint32_t(dy),pitch,uint32_t(w),uint32_t(h));
      if(!resolved_write_coverage[coverage_key]){
        for(auto offset:offsets)color_written[(base+offset)/4]=true;
        resolved_write_coverage[coverage_key]=true;
      }
    }else{
    encode_timing.Stop();
    if(!ReadColor((__bridge void*)device,(__bridge void*)queue,(__bridge void*)source,rect,sample,(c.dest_info>>24)&1,words,error))return false;
    if(!RetainResolved(c,words,dx,dy,w,h,error))return false;
    timing::Scope writeback_timing(timing::ResolveWriteback);
    if(retain_all || (!fast_path && kind_counts[unsigned(c.type)] < kRetainedPerKind)) {
      std::ofstream packed(directory/("color-resolve-"+std::to_string(sequence)+".packed"),std::ios::binary);
      packed.write(reinterpret_cast<const char*>(words.data()),words.size()*4);
      std::ofstream writes(directory/("color-resolve-"+std::to_string(sequence)+".writes"),std::ios::binary);
      for(size_t i=0;i<num_words;++i){
        uint32_t addr = base + offset_ptr[i];
        auto word=rex::graphics::xenos::GpuSwap(words[i],rex::graphics::xenos::Endian(endian));
        writes.write(reinterpret_cast<const char*>(&addr),4);writes.write(reinterpret_cast<const char*>(&word),4);
      }
    }
    if(color_written.empty())color_written.resize(0x20000000u/4,false);
    if(endian == 0) {
      uint8_t* mem_base = (uint8_t*)guest_memory;
      for(size_t i=0;i<num_words;++i){
        uint32_t addr = base + offset_ptr[i];
        *reinterpret_cast<uint32_t*>(mem_base + addr) = words[i];
        color_written[addr/4]=true;
      }
    } else {
      uint8_t* mem_base = (uint8_t*)guest_memory;
      auto e_val = rex::graphics::xenos::Endian(endian);
      for(size_t i=0;i<num_words;++i){
        uint32_t addr = base + offset_ptr[i];
        *reinterpret_cast<uint32_t*>(mem_base + addr) = rex::graphics::xenos::GpuSwap(words[i], e_val);
        color_written[addr/4]=true;
      }
    }
    writeback_timing.Stop();
    }
    // ResolveClears: copied SOURCE rectangle only, after the copy.
    if((flags&0x100)&&!FillRect((__bridge void*)device,(__bridge void*)queue,(__bridge void*)source,rect,c.color,false,0,false,0,error))return false;
    if((flags&0x200)&&!FillRect((__bridge void*)device,(__bridge void*)queue,(__bridge void*)depth,rect,{},true,float(c.f1),true,uint8_t(c.clear_stencil),error))return false;
    if((flags&0x100)&&!RecordColorClear(c.surfaces[0],source,rect,c.color,error))return false;
    if(flags&0x200)cleared_edram.Update(EdramLayout(c.surfaces[4]),rect.x,rect.y,rect.width,rect.height,false);
    timing::Scope post_timing(timing::PostResolveEvidence);
    if(retain_all || (!fast_path && kind_counts[unsigned(c.type)] < kRetainedPerKind)) {
      for(uint32_t s=0;s<source.sampleCount;++s){
        std::vector<uint32_t> colors;
        if(!ReadColor((__bridge void*)device,(__bridge void*)queue,(__bridge void*)source,{0,0,uint32_t(source.width),uint32_t(source.height)},source.sampleCount>1?int32_t(s):-1,false,colors,error))return false;
        std::ofstream out(directory/("post-resolve-"+std::to_string(sequence)+"-color-sample"+std::to_string(s)+".packed"),std::ios::binary);
        out.write(reinterpret_cast<const char*>(colors.data()),colors.size()*4);
        if(depth){std::vector<uint32_t> z;if(!ReadDepthSample((__bridge void*)device,(__bridge void*)queue,(__bridge void*)depth,s,depth.width,depth.height,z,error))return false;
          std::ofstream zo(directory/("post-resolve-"+std::to_string(sequence)+"-depth-sample"+std::to_string(s)+".packed"),std::ios::binary);zo.write(reinterpret_cast<const char*>(z.data()),z.size()*4);}
      }
    }
    return true;
  }
  bool ResolveDepth(const Command& c, std::string& error) {
    const auto& s=c.surfaces[0];
    // ReXGlue SanitizeCopySampleSelect normalizes every 1x resolve to sample 0.
    // Keep the previously proven 2x explicit-sample-0 packet separate.
    const bool sample0=(s.samples()==1&&c.r[1]==0x4)||(s.samples()==2&&c.r[1]==0x14);
    const uint32_t pitch=c.dest_pitch&0x3fff, dest_height=(c.dest_pitch>>16)&0x3fff;
    if(!s.depth || s.format()!=0 || !sample0 ||
       !c.has_dest_packet || !pitch || !dest_height || c.r[5] || c.r[6] ||
       c.has_source_rect || c.has_dest_point || (c.dest_info&7)!=2 ||
       (c.dest_info&8) || (c.fetch[1]&63)!=22 || (!writer && !direct_writer)) {
      error="depth resolve outside observed 1x-implicit/2x-explicit sample-0 D24S8 tiled 8-in-32 contract";return false;
    }
    // Packet base is already physical. The header is a CPU virtual address:
    // ReXGlue PhysicalHeap's E0000000 view adds 4 KB (also used by VdSwap).
    uint32_t base=c.dest_base&0x1fffffff;
    if(s.width>pitch || s.height>dest_height) {
      error="depth resolve exceeds destination pitch/height";return false;
    }
    GuestSurface full=s;
    if(tiled){full.width=std::max(full.width,width);full.height=std::max(full.height,height);}
    auto existing=targets.find(Key{full.surface_info,full.info,full.width,full.height,full.depth});
    if(existing==targets.end()){error="depth resolve source was never initialized";return false;}
    auto source=existing->second;
    // SDK's exact tiled address utility, not a host-linear substitute.
    static std::map<std::pair<uint32_t,uint32_t>, std::vector<uint32_t>> s_depth_offsets;
    auto& offsets = s_depth_offsets[{pitch, (s.width << 16) | s.height}];
    if (offsets.empty()) {
      offsets.resize(size_t(s.width) * s.height);
      for(uint32_t y=0;y<s.height;++y)for(uint32_t x=0;x<s.width;++x) {
        uint32_t offset=rex::graphics::texture_util::GetTiledOffset2D(x,y,pitch,2);
        offsets[size_t(y)*s.width+x]=offset;
      }
    }
    if(fast_path && !retain_all){
      if(!resolve_guest_buffer)resolve_guest_buffer=[device newBufferWithBytesNoCopy:const_cast<uint8_t*>(guest_memory) length:512u<<20 options:MTLResourceStorageModeShared deallocator:nil];
      if(!resolve_guest_buffer){error="GPU depth resolve guest-memory mapping failed";return false;}
      static std::map<std::pair<uint32_t,uint32_t>, id<MTLBuffer>> s_gpu_depth_offsets;
      auto& gpu_offsets = s_gpu_depth_offsets[{pitch, (s.width << 16) | s.height}];
      if(!gpu_offsets) gpu_offsets = [device newBufferWithBytes:offsets.data() length:offsets.size()*4 options:MTLResourceStorageModeShared];
      const bool defer_depth = defer_color_resolve;
      if(!ResolveDepthGpu((__bridge void*)device,(__bridge void*)queue,(__bridge void*)source,(__bridge void*)resolve_guest_buffer,0,s.width,s.height,base,offsets,(__bridge void*)gpu_offsets,error,defer_depth))return false;
      return true;
    }
    std::vector<uint32_t> words;
    if(!ReadDepthSample((__bridge void*)device,(__bridge void*)queue,
        (__bridge void*)source,0,s.width,s.height,words,error))return false;
    timing::Scope writeback_timing(timing::ResolveWriteback);
    if(retain_all || (!fast_path && kind_counts[unsigned(c.type)] < kRetainedPerKind)) {
      std::ofstream linear(directory/("depth-resolve-"+std::to_string(sequence)+".packed"),std::ios::binary);
      linear.write(reinterpret_cast<const char*>(words.data()),words.size()*4);
      std::ofstream writes(directory/("depth-resolve-"+std::to_string(sequence)+".writes"),std::ios::binary);
      for(size_t i=0;i<words.size();++i) {
        uint32_t physical=base+offsets[i];
        uint32_t swapped=rex::graphics::xenos::GpuSwap(words[i],rex::graphics::xenos::Endian::k8in32);
        writes.write(reinterpret_cast<const char*>(&physical),4);writes.write(reinterpret_cast<const char*>(&swapped),4);
      }
    }
    uint8_t* mem_base = (uint8_t*)guest_memory;
    for(size_t i=0;i<words.size();++i) {
      uint32_t physical=base+offsets[i];
      uint32_t swapped=rex::graphics::xenos::GpuSwap(words[i],rex::graphics::xenos::Endian::k8in32);
      if(writer && (!fast_path||retain_all)) {
        if(!writer(physical,{reinterpret_cast<const uint8_t*>(&swapped),4},error))return false;
      } else *reinterpret_cast<uint32_t*>(mem_base + physical) = swapped;
    }
    return true;
  }

  id<MTLTexture> Target(GuestSurface s, std::string& error) {
    if (tiled) { s.width = std::max(s.width,width); s.height = std::max(s.height,height); }
    if (!s || !s.width || !s.height || s.width > 8192 || s.height > 8192 ||
        s.msaa() > 2 || s.format() != 0) {
      error = "surface format/dimensions unsupported (RGBA8 or D24S8 required)"; return nil;
    }
    if (![device supportsTextureSampleCount:s.samples()]) {
      error = "device lacks guest MSAA sample count"; return nil;
    }
    Key key{s.surface_info,s.info,s.width,s.height,s.depth};
    if (auto it=targets.find(key); it!=targets.end()) return it->second;
    MTLTextureDescriptor* d = [MTLTextureDescriptor new];
    d.width=s.width; d.height=s.height; d.sampleCount=s.samples();
    d.textureType=s.samples()>1 ? MTLTextureType2DMultisample : MTLTextureType2D;
    // Apple has no D24S8. D32FloatS8 is valid for clears; depth draws must
    // implement guest quantization before this mapping can be generalized.
    d.pixelFormat=s.depth ? MTLPixelFormatDepth32Float_Stencil8 : MTLPixelFormatRGBA8Unorm;
    d.storageMode=MTLStorageModePrivate;
    d.usage=MTLTextureUsageRenderTarget|MTLTextureUsageShaderRead;
    id<MTLTexture> texture=[device newTextureWithDescriptor:d];
    if (!texture) { error="Metal surface allocation failed"; return nil; }
    targets.emplace(key,texture); return texture;
  }
  bool Complete(id<MTLCommandBuffer> command,std::string& error) {
    return FinishBatchCommand(command,error);
  }
  bool Run(const Command& c,std::string& error) {
    if(c.type==Command::Type::kPresent || c.type==Command::Type::kEndTiling || c.type==Command::Type::kFrameEnd ||
       (c.type==Command::Type::kResolve && c.surfaces[0].depth && (!fast_path || retain_all)) ||
       (c.type==Command::Type::kDraw && !c.surfaces[0]))
      if(!submission.Flush(error))return false;
    native_x_renderer::ApplyRecord(c.registers.data(),c.registers.size(),registers.values);
    switch(c.type) {
      case Command::Type::kBeginTiling:
        if(tiled || !c.count || c.count>32 || !c.width || !c.height) {error="invalid/nested tiling";return false;}
        tiled=true;width=c.width;height=c.height;return true;
      case Command::Type::kClear: {
        if(c.r[1]&~0x3Fu) {error="unknown clear flags";return false;}
        // Validate ALL attachments before encoding any operation.
        std::array<id<MTLTexture>,5> textures{};
        for(uint32_t i=0;i<5;++i) {
          if(!(c.r[1]&(i==4?0x30u:1u<<i)) || !c.surfaces[i]) continue;
          textures[i]=Target(c.surfaces[i],error);if(!textures[i])return false;
          if(c.has_rect && (c.rect[0]!=0 || c.rect[1]!=0 ||
             c.rect[2]!=int32_t(textures[i].width) || c.rect[3]!=int32_t(textures[i].height))) {
            error="partial ClearF not implemented (resolve-owned partial clears supported)";return false;
          }
          if(i<4 && !c.has_color) {error="clear color absent";return false;}
        }
        // Float depth mapping is exact only for the observed endpoint clears.
        if(textures[4] && (c.r[1]&0x10) && c.f1!=0.0 && c.f1!=1.0) {
          error="D24S8 nonendpoint depth quantization";return false;
        }
        for(float v:c.color)if(!std::isfinite(v)){error="nonfinite clear color";return false;}
        auto command=BatchCommand(queue);
        std::array<id<MTLBuffer>,4> captures{};
        std::array<size_t,4> rows{};
        if(fast_path && !retain_all) {
          auto pass=[MTLRenderPassDescriptor renderPassDescriptor];
          bool any=false;
          for(uint32_t i=0;i<4;++i) if(textures[i]) {
            any=true;
            auto a=pass.colorAttachments[i];a.texture=textures[i];a.loadAction=MTLLoadActionClear;a.storeAction=MTLStoreActionStore;
            a.clearColor=MTLClearColorMake(c.color[0],c.color[1],c.color[2],c.color[3]);
          }
          if(textures[4]) {
            any=true;
            auto d=pass.depthAttachment;d.texture=textures[4];d.loadAction=c.r[1]&0x10?MTLLoadActionClear:MTLLoadActionLoad;d.storeAction=MTLStoreActionStore;d.clearDepth=c.f1;
            auto s=pass.stencilAttachment;s.texture=textures[4];s.loadAction=c.r[1]&0x20?MTLLoadActionClear:MTLLoadActionLoad;s.storeAction=MTLStoreActionStore;s.clearStencil=c.r[5]&255;
          }
          if(any){
            auto encoder=[command renderCommandEncoderWithDescriptor:pass];
            if(!encoder){error="Metal clear encoder allocation failed";return false;}[encoder endEncoding];
          }
        } else {
          for(uint32_t i=0;i<5;++i) if(textures[i]) {
            id<MTLTexture> readable=textures[i];
            auto pass=[MTLRenderPassDescriptor renderPassDescriptor];
            if(i<4) {
              auto a=pass.colorAttachments[0];a.texture=textures[i];a.loadAction=MTLLoadActionClear;a.storeAction=MTLStoreActionStore;
              a.clearColor=MTLClearColorMake(c.color[0],c.color[1],c.color[2],c.color[3]);
              if(textures[i].sampleCount>1) {
                auto rd=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:textures[i].width height:textures[i].height mipmapped:NO];
                rd.storageMode=MTLStorageModePrivate;rd.usage=MTLTextureUsageRenderTarget;
                readable=[device newTextureWithDescriptor:rd];
                a.resolveTexture=readable;a.storeAction=MTLStoreActionStoreAndMultisampleResolve;
                if(!readable){error="clear diagnostic resolve allocation failed";return false;}
              }
            } else {
              auto d=pass.depthAttachment;d.texture=textures[i];d.loadAction=c.r[1]&0x10?MTLLoadActionClear:MTLLoadActionLoad;d.storeAction=MTLStoreActionStore;d.clearDepth=c.f1;
              auto s=pass.stencilAttachment;s.texture=textures[i];s.loadAction=c.r[1]&0x20?MTLLoadActionClear:MTLLoadActionLoad;s.storeAction=MTLStoreActionStore;s.clearStencil=c.r[5]&255;
            }
            auto encoder=[command renderCommandEncoderWithDescriptor:pass];
            if(!encoder){error="Metal clear encoder allocation failed";return false;}[encoder endEncoding];
            if(i<4) {
              rows[i]=(textures[i].width*4+255)&~size_t(255);
              captures[i]=[device newBufferWithLength:rows[i]*textures[i].height options:MTLResourceStorageModeShared];
              auto blit=[command blitCommandEncoder];
              if(!captures[i]||!blit){error="clear readback allocation failed";return false;}
              [blit copyFromTexture:readable sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0,0,0) sourceSize:MTLSizeMake(readable.width,readable.height,1) toBuffer:captures[i] destinationOffset:0 destinationBytesPerRow:rows[i] destinationBytesPerImage:rows[i]*readable.height];
              [blit endEncoding];
            }
          }
        }
        if(!FinishBatchCommand(command,error,fast_path&&!retain_all))return false;
        for(uint32_t i=0;i<5;++i)if(textures[i]){
          if(i<4){if(!RecordColorClear(c.surfaces[i],textures[i],{0,0,uint32_t(textures[i].width),uint32_t(textures[i].height)},c.color,error))return false;}
          else cleared_edram.Update(EdramLayout(c.surfaces[i]),0,0,textures[i].width,textures[i].height,false);
        }
        for(uint32_t i=0;i<4;++i) if(captures[i]) {
          std::ofstream out(directory/("clear-"+std::to_string(sequence)+"-rt"+std::to_string(i)+".rgba"),std::ios::binary);
          for(size_t y=0;y<textures[i].height;++y)out.write(static_cast<const char*>(captures[i].contents)+y*rows[i],textures[i].width*4);
          out.close();if(!out){error="clear readback write failed";return false;}
        }
        return true;
      }
      case Command::Type::kResolve:
        if(c.surfaces[0].depth)return ResolveDepth(c,error);
        return ResolveColor(c,error);
      case Command::Type::kEndTiling:
        if(!tiled||c.on){error="EndTiling destination or unmatched boundary";return false;}
        tiled=false;width=height=0;return true;
      case Command::Type::kDraw:
        for(uint32_t i=0;i<2;++i)if(c.programs[i]) {
          std::ofstream shader(directory/(i?"blocked-pixel.ucode.be":"blocked-vertex.ucode.be"),std::ios::binary);
          shader.write(reinterpret_cast<const char*>(c.programs[i]->ucode.data()),c.programs[i]->ucode.size()*4);
          if(!shader){error="draw shader evidence write failed";return false;}
        }
        return Draw(c,error);
      case Command::Type::kPresent: {
        if(!c.has_texture||!guest_memory||!translator||!presenter){error="Present lacks fetch/memory/translator/drawable owner";return false;}
        FrontBuffer f;
        if(!DecodeFrontBuffer(c.fetch,translator(c.fetch[1]&0xfffff000u),f,error))return false;
        void* front_tex = nullptr;
        for(auto& r : resolved) {
          if(r.address == f.physical_address &&
             r.format == 6 &&
             r.endian == f.endian &&
             !r.dirty_by_cpu &&
             r.width >= f.width &&
             r.height >= f.height &&
             r.covered_min_x == 0 && r.covered_min_y == 0 &&
             r.covered_max_x >= f.width && r.covered_max_y >= f.height) {
            front_tex = r.texture;
            break;
          }
        }
        std::vector<uint8_t> rgba;
        if(!front_tex) {
          if(!ValidateFrontBufferWrites(f,0x20000000u,color_written,error))return false;
        }
        if(!fast_path||retain_all)
          if(!ReadFrontBufferPixels(f,{guest_memory,0x20000000u},rgba,error))return false;
        auto dir=directory/("present-"+std::to_string(sequence));
        std::filesystem::create_directories(dir);
        if(!fast_path || retain_all) {
          std::ofstream raw(dir/"front-buffer.rgba",std::ios::binary);raw.write(reinterpret_cast<const char*>(rgba.data()),rgba.size());raw.close();
          std::ofstream contract(dir/"contract.json");contract<<nlohmann::json({{"virtual_address",f.virtual_address},{"physical_address",f.physical_address},{"width",f.width},{"height",f.height},{"pitch",f.pitch},{"tiled",f.tiled},{"endian",f.endian},{"swizzle",f.swizzle},{"all_texels_written",true},{"source",front_tex?"gpu resolved texture":"guest physical memory"}}).dump(2);contract.close();
          if(!raw||!contract){error="front buffer evidence write failed";return false;}
        }
        bool displayed=false;
        if(!presenter(f,rgba,front_tex,dir,displayed,error))return false;
        ++present_commands;if(displayed)++presents;return true;
      }
      case Command::Type::kFrameEnd: return true;
      default: error="guest command type "+std::to_string(unsigned(c.type))+" not implemented";return false;
    }
  }
};
GuestExecutor::GuestExecutor():impl_(std::make_unique<Impl>()){}
GuestExecutor::~GuestExecutor()=default;
bool GuestExecutor::Initialize(void* device,void* queue,const std::filesystem::path& dir,std::string& error) {
  if(!device||!queue||dir.empty()){error="guest executor requires lifecycle device/queue and run directory";return false;}
  impl_->device=(__bridge id<MTLDevice>)device;impl_->queue=(__bridge id<MTLCommandQueue>)queue;
  if(impl_->queue.device!=impl_->device){error="guest queue/device mismatch";return false;}
  std::filesystem::create_directories(dir);impl_->directory=dir;impl_->events.open(dir/"guest-commands.jsonl");
  impl_->timing_events.open(dir/"frame-timing.jsonl");impl_->frame_start=timing::Clock::now();
  if(!impl_->events||!impl_->timing_events){error="cannot open guest evidence/timing";return false;}return true;
}
void GuestExecutor::SetGuestMemory(const uint8_t* base) { impl_->guest_memory=base; }
void GuestExecutor::SetGuestWriter(GuestWriter writer) { impl_->writer=std::move(writer); }
void GuestExecutor::SetGuestDirectWriter(DirectWriter writer) { impl_->direct_writer=std::move(writer); }
void GuestExecutor::SetRetainAllEvidence(bool all){impl_->retain_all=all;}
void GuestExecutor::SetPresenter(AddressTranslator translator,Presenter presenter){impl_->translator=std::move(translator);impl_->presenter=std::move(presenter);}
void GuestExecutor::SetFastPath(bool fp){impl_->fast_path=fp;}
void GuestExecutor::SetDeferColorResolve(bool defer){impl_->defer_color_resolve=defer;}
bool GuestExecutor::Execute(const Command& c,std::string& error) {
  @autoreleasepool {
    error.clear();
    timing::Activate active(impl_->frame_timing);
    SubmissionScope submission(impl_->fast_path&&!impl_->retain_all?&impl_->submission:nullptr);
    timing::Metric kind=c.type==Command::Type::kDraw?timing::Draw:c.type==Command::Type::kClear?timing::Clear:c.type==Command::Type::kResolve?timing::Resolve:c.type==Command::Type::kPresent?timing::Present:timing::OtherCommand;
    timing::Scope operation(kind);
    bool ok=false;
    if(impl_->failed)error="executor already failed; no subsequent GPU progress permitted";
    else if(!impl_->device)error="guest executor uninitialized";
    else ok=impl_->Run(c,error);
    if(!ok){std::string batch_error;if(!impl_->submission.Flush(batch_error)&&error.empty())error=batch_error;}
    operation.Stop();
    {timing::Scope prune(timing::Prune);if(ok)impl_->Prune(c,impl_->sequence);}
    timing::Scope evidence(timing::Evidence);
    if(impl_->fast_path) {
      uint64_t current_seq = impl_->sequence++;
      if(!ok || c.type==Command::Type::kPresent) {
        if(!ok)impl_->failed=true;
        std::ofstream result(impl_->directory/"metal-guest.json");result<<nlohmann::json({{"success",ok&&impl_->presents>0},{"milestone_complete",false},{"synthetic",false},{"guest_commands",current_seq},{"first_unsupported",error},{"draws",impl_->draws},{"present_commands_completed",impl_->present_commands},{"presented",impl_->presents},{"evidence_retention",impl_->retain_all?"all":"first-4-per-kind+window-captured-presents+failure"},{"pruned_files",impl_->pruned_files},{"pruned_bytes",impl_->pruned_bytes}}).dump(2)<<'\n';
      }
      if(!ok||c.type==Command::Type::kPresent){
        impl_->WriteTiming(ok&&c.type==Command::Type::kPresent,error);
        if(!impl_->timing_events){impl_->failed=true;ok=false;error="frame timing evidence write failed";}
      }
      return ok;
    }
    nlohmann::json surfaces=nlohmann::json::array();
    for(const auto& s:c.surfaces)surfaces.push_back({{"object",s.object},{"surface_info",s.surface_info},{"info",s.info},{"width",s.width},{"height",s.height},{"depth",s.depth}});
    nlohmann::json event={{"sequence",impl_->sequence++},{"synthetic",false},{"type",unsigned(c.type)},{"completed",ok},{"error",error},{"registers",c.registers},{"surfaces",surfaces},{"arguments",c.r},{"fetch",c.fetch},{"rect",c.rect},{"source_rect",c.source_rect},{"dest_info",c.dest_info},{"dest_base",c.dest_base},{"dest_pitch",c.dest_pitch},{"has_dest_packet",c.has_dest_packet},{"has_source_rect",c.has_source_rect},{"has_dest_point",c.has_dest_point},{"dest_point",c.dest_point},{"clear_stencil",c.clear_stencil},{"color",c.color},{"depth",c.f1},{"tile_count",c.count},{"tiling_width",c.width},{"tiling_height",c.height}};
    impl_->events<<event.dump()<<'\n';impl_->events.flush();
    if(!impl_->events){ok=false;error="guest evidence write failed";}
    if(!ok || c.type==Command::Type::kPresent){
      if(!ok)impl_->failed=true;
      std::ofstream result(impl_->directory/"metal-guest.json");result<<nlohmann::json({{"success",ok&&impl_->presents>0},{"milestone_complete",false},{"synthetic",false},{"guest_commands",impl_->sequence},{"first_unsupported",error},{"draws",impl_->draws},{"present_commands_completed",impl_->present_commands},{"presented",impl_->presents},{"evidence_retention",impl_->retain_all?"all":"first-4-per-kind+window-captured-presents+failure"},{"pruned_files",impl_->pruned_files},{"pruned_bytes",impl_->pruned_bytes}}).dump(2)<<'\n';
    }
    evidence.Stop();
    if(!ok||c.type==Command::Type::kPresent){
      impl_->WriteTiming(ok&&c.type==Command::Type::kPresent,error);
      if(!impl_->timing_events){impl_->failed=true;ok=false;error="frame timing evidence write failed";}
    }
    return ok;
  }
}
}

```
