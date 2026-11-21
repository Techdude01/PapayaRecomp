// Focused live-draw contract test. Inputs: authentic guest command/shader
// evidence from a managed run (ignored, user-owned derived data). The resolved
// texture is replaced by a distinct pattern so sampling/swizzle are measurable.
#include "native_metal_draw.h"
#include "native_metal_submission.h"
#include "state.h"
#import <Metal/Metal.h>
#include <nlohmann/json.hpp>
#include <filesystem>
#include <fstream>
#include <iostream>
#include <stdexcept>
using namespace cosmic::metal;
namespace rg=rex::graphics;
static void Check(bool b,const std::string& e){if(!b)throw std::runtime_error(e);}
static std::vector<uint8_t> Read(const std::filesystem::path& p){std::ifstream f(p,std::ios::binary);return {std::istreambuf_iterator<char>(f),{}};}
static std::vector<uint32_t> Words(const std::filesystem::path& p){auto b=Read(p);Check(b.size()&&b.size()%4==0,"bad "+p.string());std::vector<uint32_t> w(b.size()/4);std::memcpy(w.data(),b.data(),b.size());return w;}
int main(int argc,char** argv)try{
 ResolvedTexture coverage;coverage.dirty_by_cpu=true;
 coverage.IncludeCoverage(0,0,4,4);
 Check(coverage.covered_min_x==0&&coverage.covered_min_y==0&&coverage.covered_max_x==4&&coverage.covered_max_y==4,
       "CPU-dirty texture coverage did not restart");
 coverage.IncludeCoverage(4,0,8,4);
 Check(coverage.covered_min_x==0&&coverage.covered_min_y==0&&coverage.covered_max_x==8&&coverage.covered_max_y==4,
       "adjacent resolved coverage did not form a full rectangle");
 coverage.IncludeCoverage(0,8,4,12);
 Check(coverage.covered_max_x==8&&coverage.covered_max_y==4,
       "disjoint resolved coverage was incorrectly promoted across a hole");
 coverage.dirty_by_cpu=true;coverage.IncludeCoverage(2,2,3,3);
 Check(coverage.covered_min_x==2&&coverage.covered_min_y==2&&coverage.covered_max_x==3&&coverage.covered_max_y==3,
       "CPU write did not invalidate prior coverage");
 Check(argc==3,"usage: native_metal_draw_test <run diagnostics> <new output dir>");
 std::filesystem::path in=argv[1],out=argv[2];Check(std::filesystem::create_directory(out),"output must be new");
 auto regs=std::make_unique<rg::RegisterFile>();std::memset(regs->values,0,sizeof(regs->values));
 nlohmann::json draw;std::ifstream events(in/"guest-commands.jsonl");std::string line;
 while(std::getline(events,line)){auto x=nlohmann::json::parse(line);auto r=x["registers"].get<std::vector<uint32_t>>();
  native_x_renderer::ApplyRecord(r.data(),r.size(),regs->values);if(x["type"]==1){draw=x;break;}}
 Check(!draw.is_null(),"no draw command");
  // Startup's first quad has face=1 and is culled by the corrected winding
  // mapping. For this sampling/coverage stimulus select the opposite face.
  // Authentic unmodified command ordering is covered by draw_replay_test.
  regs->values[rg::XE_GPU_REG_PA_SU_SC_MODE_CNTL]^=4;
 auto vs=Words(in/"blocked-vertex.ucode.be"),ps=Words(in/"blocked-pixel.ucode.be");
 auto meta=nlohmann::json::parse(std::ifstream(in/("draw-"+std::to_string(draw["sequence"].get<int>()))/"draw.json"));
 auto inline_file=in/("draw-"+std::to_string(draw["sequence"].get<int>()))/("inline-"+std::to_string(meta["inline_copies"][0]["address"].get<uint32_t>())+".bin");
 auto inline_bytes=Read(inline_file);std::vector<InlineCopy> copies{{meta["inline_copies"][0]["address"],inline_bytes.data(),uint32_t(inline_bytes.size())}};
 std::vector<uint8_t> memory(512u<<20,0);
 @autoreleasepool{
  auto d=MTLCreateSystemDefaultDevice();auto q=[d newCommandQueue];
  const uint32_t w=1280,h=720;
  auto td=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:w height:h mipmapped:NO];
  td.storageMode=MTLStorageModeShared;td.usage=MTLTextureUsageShaderRead|MTLTextureUsagePixelFormatView;
  auto source=[d newTextureWithDescriptor:td];
  std::vector<uint32_t> pattern(w*h);for(uint32_t y=0;y<h;++y)for(uint32_t x=0;x<w;++x)pattern[y*w+x]=(x&255)|((y&255)<<8)|(((x^y)&255)<<16)|(uint32_t((x*7+y*3)&255)<<24);
  [source replaceRegion:MTLRegionMake2D(0,0,w,h) mipmapLevel:0 withBytes:pattern.data() bytesPerRow:w*4];
  auto fetch=regs->GetTextureFetch(0);
  std::vector<ResolvedTexture> resolved{{uint32_t(fetch.base_address)<<12,6,w,h,(__bridge void*)source,uint32_t(fetch.endianness)}};
  resolved[0].IncludeCoverage(0,0,w,h);
  td.usage=MTLTextureUsageRenderTarget|MTLTextureUsageShaderRead;td.storageMode=MTLStorageModeShared;
  auto run=[&](rg::RegisterFile& r,const char* name,DrawResult& result,std::string& e,const std::vector<ResolvedTexture>& res){
   auto target=[d newTextureWithDescriptor:td];std::vector<uint32_t> magenta(w*h,0xffff00ff);
   [target replaceRegion:MTLRegionMake2D(0,0,w,h) mipmapLevel:0 withBytes:magenta.data() bytesPerRow:w*4];
   bool ok=ExecuteDraw((__bridge void*)d,(__bridge void*)q,(__bridge void*)target,memory.data(),r,meta["vertex_hash"].get<uint64_t>(),vs,meta["pixel_hash"].get<uint64_t>(),ps,res,copies,out/name,result,e);
   std::vector<uint32_t> pixels(w*h);[target getBytes:pixels.data() bytesPerRow:w*4 fromRegion:MTLRegionMake2D(0,0,w,h) mipmapLevel:0];return std::make_pair(ok,pixels);};
   // The controlled opposite-face sampling stimulus covers the full target.
  DrawResult result;std::string e;
  auto [ok,pixels]=run(*regs,"pattern",result,e,resolved);Check(ok,"pattern diagnostic draw failed: "+e);
  // Guest swizzle 0x60A (B,G,R,A) on the RGBA host view; PS multiplies by
  // vertex color 0xFFFFFFFF. Expected exact texel copy with channel swap.
  uint32_t mismatches=0,first=UINT32_MAX;
  for(uint32_t i=0;i<w*h;++i){uint32_t s=pattern[i];uint32_t ex=((s>>16)&255)|(s&0xff00)|((s&255)<<16)|(s&0xff000000);if(pixels[i]!=ex){if(first==UINT32_MAX)first=i;++mismatches;}}
  std::ofstream(out/"pattern-result.json")<<nlohmann::json({{"changed",result.changed_pixels},{"mismatches",mismatches},{"first_mismatch",first},
    {"first_got",first==UINT32_MAX?0:pixels[first]},{"first_source",first==UINT32_MAX?0:pattern[first]}}).dump(2);
  Check(result.changed_pixels==w*h,"draw did not cover the full target");
  Check(result.passing_samples==w*h,"authentic patterned draw sample count");
  Check(mismatches==0,"sampled swizzled texel copy mismatches: "+std::to_string(mismatches));
   auto deferred_target=[d newTextureWithDescriptor:td];
   std::vector<uint32_t> initial(w*h,0xffff00ff);
   [deferred_target replaceRegion:MTLRegionMake2D(0,0,w,h) mipmapLevel:0
                         withBytes:initial.data() bytesPerRow:w*4];
   for (const auto& copy : copies) {
     const uint32_t address = copy.address & 0x1fffffffu;
     Check(uint64_t(address) + copy.size <= memory.size(),"deferred vertex test range");
     std::memcpy(memory.data() + address, copy.data, copy.size);
   }
   SubmissionBatch deferred;DrawResult first_deferred,second_deferred;
   {
    SubmissionScope scope(&deferred);
    Check(ExecuteDraw((__bridge void*)d,(__bridge void*)q,(__bridge void*)deferred_target,
                      memory.data(),*regs,meta["vertex_hash"].get<uint64_t>(),vs,
                      meta["pixel_hash"].get<uint64_t>(),ps,resolved,{},
                      out/"deferred-first",first_deferred,e,false,false),
          "first deferred draw failed: "+e);
    Check(first_deferred.pending&&deferred.render_encoder&&deferred.current_render_target==deferred_target,
          "first deferred draw did not retain its render encoder/target");
    auto* reused_encoder=(__bridge void*)deferred.render_encoder;
    const size_t first_upload_end = deferred.vertex_offset;
    Check(ExecuteDraw((__bridge void*)d,(__bridge void*)q,(__bridge void*)deferred_target,
                      memory.data(),*regs,meta["vertex_hash"].get<uint64_t>(),vs,
                      meta["pixel_hash"].get<uint64_t>(),ps,resolved,{},
                      out/"deferred-second",second_deferred,e,false,false),
          "second deferred draw failed: "+e);
    Check(second_deferred.pending&&(__bridge void*)deferred.render_encoder==reused_encoder,
          "same-target deferred draw did not reuse the active encoder");
    const bool reused_upload = first_upload_end != 0 && deferred.vertex_offset == first_upload_end;
    DrawResult overlay;
    Check(ExecuteDraw((__bridge void*)d,(__bridge void*)q,(__bridge void*)deferred_target,
                      memory.data(),*regs,meta["vertex_hash"].get<uint64_t>(),vs,
                      meta["pixel_hash"].get<uint64_t>(),ps,resolved,copies,
                      out/"deferred-overlay",overlay,e,false,false),
          "inline overlay draw failed: "+e);
    const bool separate_overlay = deferred.vertex_offset > first_upload_end;
    Check(deferred.Drain(e),"deferred draw drain failed: "+e);
    Check(reused_upload,"identical vertex streams used additional ring space");
    Check(separate_overlay,"inline vertex overlay reused an unmodified ring slice");
   }
   Check(!deferred.render_encoder&&!deferred.current_render_target,
         "draining deferred draws retained encoder state");
   std::vector<uint32_t> deferred_pixels(w*h);
   [deferred_target getBytes:deferred_pixels.data() bytesPerRow:w*4
                   fromRegion:MTLRegionMake2D(0,0,w,h) mipmapLevel:0];
   Check(deferred_pixels==pixels,"deferred repeated draw differs from synchronous output");
   // Distinct alternating host texels prove native 2560x1440 rasterization.
   {
    constexpr uint32_t hw=w*2,hh=h*2;
    auto high_desc=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:hw height:hh mipmapped:NO];
    high_desc.storageMode=MTLStorageModeShared;
    high_desc.usage=MTLTextureUsageShaderRead|MTLTextureUsagePixelFormatView;
    auto high_source=[d newTextureWithDescriptor:high_desc];
    std::vector<uint32_t> high_pattern(hw*hh);
    for(uint32_t y=0;y<hh;++y)for(uint32_t x=0;x<hw;++x)
      high_pattern[y*hw+x]=(x&1?0xFF17395Bu:0xFFB36D21u)^(uint32_t(y&1)<<8);
    [high_source replaceRegion:MTLRegionMake2D(0,0,hw,hh) mipmapLevel:0 withBytes:high_pattern.data() bytesPerRow:hw*4];
    auto high_resolved=resolved;high_resolved[0].texture=(__bridge void*)high_source;high_resolved[0].render_scale=2;
    high_desc.usage=MTLTextureUsageRenderTarget|MTLTextureUsageShaderRead;
    auto high_target=[d newTextureWithDescriptor:high_desc];
    std::vector<uint32_t> high_pixels(hw*hh,0xffff00ff);
    [high_target replaceRegion:MTLRegionMake2D(0,0,hw,hh) mipmapLevel:0 withBytes:high_pixels.data() bytesPerRow:hw*4];
    DrawResult high_result;
    Check(ExecuteDraw((__bridge void*)d,(__bridge void*)q,(__bridge void*)high_target,memory.data(),*regs,
      meta["vertex_hash"].get<uint64_t>(),vs,meta["pixel_hash"].get<uint64_t>(),ps,high_resolved,copies,
      out/"native-1440p",high_result,e,true,true,nullptr,0,2),"2x authentic draw failed: "+e);
    [high_target getBytes:high_pixels.data() bytesPerRow:hw*4 fromRegion:MTLRegionMake2D(0,0,hw,hh) mipmapLevel:0];
    Check(high_result.changed_pixels==hw*hh&&high_result.passing_samples==hw*hh,"2x draw did not rasterize full native target");
    for(size_t i=0;i<high_pixels.size();++i){
      uint32_t v=high_pattern[i];uint32_t ex=((v>>16)&255)|(v&0xff00)|((v&255)<<16)|(v&0xff000000);
      Check(high_pixels[i]==ex,"2x native texel detail or swizzle differs at "+std::to_string(i));
    }
   }
   // Same captured quad expressed as the newly observed auto-index triangle
  // list. This diagnostic expansion preserves strip winding and all VS/PS data.
  auto triangles=std::make_unique<rg::RegisterFile>(*regs);
  triangles->values[rg::XE_GPU_REG_VGT_DRAW_INITIATOR]=(triangles->values[rg::XE_GPU_REG_VGT_DRAW_INITIATOR]&0x0000ffc0u)|4u|(6u<<16);
  auto original_bytes=inline_bytes;auto original_copies=copies;
  std::vector<uint8_t> list_bytes;for(unsigned i:{0u,1u,2u,2u,1u,3u})list_bytes.insert(list_bytes.end(),original_bytes.begin()+i*24,original_bytes.begin()+(i+1)*24);
  copies={{original_copies[0].address,list_bytes.data(),uint32_t(list_bytes.size())}};
  DrawResult list_result;e.clear();auto [list_ok,list_pixels]=run(*triangles,"triangle-list",list_result,e,resolved);
  Check(list_ok&&list_result.passing_samples==w*h&&list_pixels==pixels,"triangle list differs from equivalent strip: "+e);
  copies=original_copies;
  // Guest winding inversion must cull the strip (proves winding is applied).
  auto flipped=std::make_unique<rg::RegisterFile>(*regs);flipped->values[rg::XE_GPU_REG_PA_SU_SC_MODE_CNTL]^=4;
  DrawResult culled;auto [ok2,unused]=run(*flipped,"flipped-face",culled,e,resolved);Check(ok2&&culled.changed_pixels==0&&culled.passing_samples==0,"opposite guest face was not culled");
  // Fail-closed state and binding contracts.
  auto depth=std::make_unique<rg::RegisterFile>(*regs);depth->values[rg::XE_GPU_REG_RB_DEPTHCONTROL]|=2;DrawResult x;e.clear();
  Check(!run(*depth,"depth",x,e,resolved).first&&e.find("depth")!=std::string::npos,"depth test must fail explicitly");
  e.clear();std::vector<ResolvedTexture> none;Check(!run(*regs,"missing",x,e,none).first&&e.find("resolve")!=std::string::npos,"unresolved texture must fail explicitly");
  auto wrong=resolved;wrong[0].endian^=2;e.clear();Check(!run(*regs,"endian",x,e,wrong).first,"endian-mismatched resolve must not bind");
  auto vs_bad=vs;vs_bad[0]^=1;e.clear();
  auto t=[d newTextureWithDescriptor:td];Check(!ExecuteDraw((__bridge void*)d,(__bridge void*)q,(__bridge void*)t,memory.data(),*regs,meta["vertex_hash"].get<uint64_t>(),vs_bad,meta["pixel_hash"].get<uint64_t>(),ps,resolved,copies,out/"identity",x,e)&&e.find("identity")!=std::string::npos,"shader identity mismatch must fail");
 }
 std::cout<<"live guest draw contract tests passed\n";return 0;
}catch(const std::exception& e){std::cerr<<e.what()<<'\n';return 1;}
