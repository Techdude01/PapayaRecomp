// Coverage-only production VS replay. No game/display or pixel-fidelity claim.
#include "native_metal_draw.h"
#include "native_metal_color_ops.h"
#include "native_metal_tiling.h"
#include <rex/graphics/registers.h>
#include <rex/graphics/util/draw.h>
#import <Metal/Metal.h>
#include <nlohmann/json.hpp>
#include <fstream>
#include <iostream>
#include <cstring>
#include <stdexcept>
namespace rg=rex::graphics;namespace x=rg::xenos;using Json=nlohmann::json;
static void Check(bool b,const std::string& s){if(!b)throw std::runtime_error(s);}
static std::vector<uint8_t> Read(const std::filesystem::path& p){std::ifstream f(p,std::ios::binary);Check(bool(f),"missing "+p.string());return {std::istreambuf_iterator<char>(f),{}};}
int main(int argc,char** argv)try{@autoreleasepool{
  Check(argc==3,"usage: native_metal_scene_coverage_test <draw-input directory> <new output>");
  std::filesystem::path input=argv[1],out=argv[2];Check(std::filesystem::create_directory(out),"new output required");
  auto meta=Json::parse(std::ifstream(input/"inputs.json"));auto dir=input.parent_path()/("draw-"+std::to_string(meta.at("sequence").get<unsigned>()));
  auto original=std::make_unique<rg::RegisterFile>();auto raw=Read(input/"registers.bin");Check(raw.size()==sizeof(original->values),"register extent");std::memcpy(original->values,raw.data(),raw.size());
  auto vb=Read(input/"vertex.ucode.be");std::vector<uint32_t> vs(vb.size()/4);std::memcpy(vs.data(),vb.data(),vb.size());
  {
    auto regs=*original;
    rg::draw_util::Scissor before,whole;rg::draw_util::GetScissor(regs,before);
    {cosmic::metal::ScopedTiledDrawWindow window(regs,true,1280,720);rg::draw_util::GetScissor(regs,whole);
      Check(whole.offset[0]==0 && whole.offset[1]==0 && whole.extent[0]>=1280 && whole.extent[1]>=720,"whole-image tiled target must retain full screen coverage before attachment bounds clamping");
      Check(regs[rg::XE_GPU_REG_PA_SC_SCREEN_SCISSOR_BR]==(*original)[rg::XE_GPU_REG_PA_SC_SCREEN_SCISSOR_BR],"screen scissor must be preserved");
      Check(regs[rg::XE_GPU_REG_RB_SURFACE_INFO]==(*original)[rg::XE_GPU_REG_RB_SURFACE_INFO],"MSAA state must be preserved");
    }
    Check(std::memcmp(regs.values,original->values,sizeof(regs.values))==0,"tiled overrides must restore guest registers");
    {cosmic::metal::ScopedTiledDrawWindow window(regs,false);Check(std::memcmp(regs.values,original->values,sizeof(regs.values))==0,"untiled draw registers must remain intact");}
    std::cout<<"tile scissor "<<before.extent[0]<<'x'<<before.extent[1]<<" -> "<<whole.extent[0]<<'x'<<whole.extent[1]<<'\n';
  }
  std::vector<uint8_t> memory(512u<<20);
  auto restore=[&](uint32_t a,const std::vector<uint8_t>& b){Check(uint64_t(a)+b.size()<=memory.size(),"memory bounds");std::memcpy(memory.data()+a,b.data(),b.size());};
  for(const auto& r:Json::parse(std::ifstream(dir/"vertex-fetches.json")))restore(r.at("address"),Read(dir/r.at("file").get<std::string>()));
  for(const auto& c:meta.at("copies"))restore(c.at("address").get<uint32_t>()&0x1fffffff,Read(input/c.at("file").get<std::string>()));
  if(original->Get<rg::reg::VGT_DRAW_INITIATOR>().source_select==x::SourceSelect::kDMA)restore(original->values[rg::XE_GPU_REG_VGT_DMA_BASE]&0x1fffffff,Read(dir/"indices-guest.bin"));
  auto d=MTLCreateSystemDefaultDevice();auto q=[d newCommandQueue];Check(d&&q,"Metal unavailable");Json results=Json::array();
  for(unsigned samples:{1u,2u})for(bool no_cull:{false,true})for(unsigned stencil_case=0;stencil_case<4;++stencil_case){
    auto regs=*original;regs.values[rg::XE_GPU_REG_RB_MODECONTROL]=uint32_t(x::EdramMode::kColorDepth);regs.values[rg::XE_GPU_REG_RB_COLOR_MASK]=15;regs.values[rg::XE_GPU_REG_RB_DEPTHCONTROL]=0x76 | ((stencil_case>=2)?1:0) | ((stencil_case%2)?(7u<<8):0);
    regs.values[rg::XE_GPU_REG_RB_SURFACE_INFO]=(regs.values[rg::XE_GPU_REG_RB_SURFACE_INFO]&~(3u<<16))|((samples==2?1u:0u)<<16);
    if(no_cull)regs.values[rg::XE_GPU_REG_PA_SU_SC_MODE_CNTL]&=~3u;
    auto td=[MTLTextureDescriptor new];td.width=1280;td.height=720;td.pixelFormat=MTLPixelFormatDepth32Float_Stencil8;td.sampleCount=samples;td.textureType=samples>1?MTLTextureType2DMultisample:MTLTextureType2D;td.storageMode=MTLStorageModePrivate;td.usage=MTLTextureUsageRenderTarget|MTLTextureUsageShaderRead;
    auto depth=[d newTextureWithDescriptor:td];Check(depth!=nil,"depth allocation");std::string error;
    Check(cosmic::metal::FillRect((__bridge void*)d,(__bridge void*)q,(__bridge void*)depth,{0,0,1280,720},{},true,1,true,0,error),error);
    td.pixelFormat=MTLPixelFormatRGBA8Unorm;auto color=[d newTextureWithDescriptor:td];Check(color!=nil,"color allocation");
    cosmic::metal::DrawResult result;bool ok=cosmic::metal::ExecuteDraw((__bridge void*)d,(__bridge void*)q,(__bridge void*)color,memory.data(),regs,meta.at("vertex_hash"),vs,0,{}, {},{}, {},result,error,false,false,(__bridge void*)depth,2);
    results.push_back({{"stencil_enabled",stencil_case>=2},{"stencil_always",bool(stencil_case%2)},{"samples_per_pixel",samples},{"no_cull",no_cull},{"success",ok},{"error",error},{"passing_samples",result.passing_samples}});
  }
  std::ofstream(out/"coverage.json")<<results.dump(2);std::cout<<results.dump(2)<<'\n';
  for(size_t i=0;i<results.size();i+=4){
    auto count=[&](size_t j){Check(results[j].at("success"),results[j].at("error"));return results[j].at("passing_samples").get<uint64_t>();};
    auto disabled_never=count(i),disabled_always=count(i+1),enabled_never=count(i+2),enabled_always=count(i+3);
    Check(disabled_never>0,"expected visible scene geometry has no Metal coverage");
    Check(disabled_never==disabled_always && disabled_never==enabled_always,"disabled stencil must ignore retained compare registers");
    Check(enabled_never==0,"enabled Never stencil must reject fragments");
  }return 0;
}}catch(const std::exception& e){std::cerr<<e.what()<<'\n';return 1;}
