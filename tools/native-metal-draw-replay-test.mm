// Replays the actual first two startup draws through GuestExecutor, including
// target lifetime, clears and resolves. Display is explicitly outside this test.
#include "native_metal_guest.h"
#include "native_metal_present.h"
#include "native_metal_color_ops.h"
#include "commands.h"
#include <rex/graphics/register_file.h>
#include <rex/graphics/registers.h>
#import <Metal/Metal.h>
#include <nlohmann/json.hpp>
#include <fstream>
#include <iostream>
#include <stdexcept>
#include <cstring>
using native_x_renderer::Command;
using Json=nlohmann::json;
static void Check(bool ok,const std::string& e){if(!ok)throw std::runtime_error(e);}
static std::vector<uint8_t> Read(const std::filesystem::path& p){std::ifstream f(p,std::ios::binary);Check(bool(f),"missing "+p.string());return {std::istreambuf_iterator<char>(f),{}};}
static std::vector<uint32_t> Words(const std::filesystem::path& p){auto b=Read(p);Check(b.size()&&b.size()%4==0,"bad shader words");std::vector<uint32_t> w(b.size()/4);std::memcpy(w.data(),b.data(),b.size());return w;}
int main(int argc,char** argv)try{
 Check(argc==3,"usage: native_metal_draw_replay_test <44b7da diagnostics> <new output directory>");
 std::filesystem::path in=argv[1],out=argv[2];Check(std::filesystem::create_directory(out),"output must be new");
 std::ifstream events(in/"guest-commands.jsonl");Check(bool(events),"events missing");
 std::vector<Json> records;std::string line;while(std::getline(events,line))records.push_back(Json::parse(line));
 Check(records.size()==17&&records.back()["sequence"]==16,"requires the authentic sequence-16 reproduction");
 auto vs=Words(in/"blocked-vertex.ucode.be"),ps=Words(in/"blocked-pixel.ucode.be");
 std::vector<uint8_t> memory(512u<<20,0);
 @autoreleasepool {
  auto device=MTLCreateSystemDefaultDevice();auto queue=[device newCommandQueue];Check(device&&queue,"Metal unavailable");
   auto replay=[&](bool cull_first,bool cull_second,uint32_t scale=1){
   std::string error;cosmic::metal::GuestExecutor e;auto dir=out/(cull_first?"undefined-culled":cull_second?"initialized-culled":"authentic");
    if(scale==2)dir=out/"authentic-native-1440p";
   Check(e.Initialize((__bridge void*)device,(__bridge void*)queue,dir,error),error);e.SetGuestMemory(memory.data());
    if(scale==2){e.SetFastPath(true);Check(e.SetRenderScale(scale,error),error);}
   e.SetGuestWriter([&](uint32_t a,std::span<const uint8_t> b,std::string& error){if(uint64_t(a)+b.size()>memory.size()){error="replay write bounds";return false;}std::memcpy(memory.data()+a,b.data(),b.size());return std::memcmp(memory.data()+a,b.data(),b.size())==0;});
   unsigned present_calls=0;
   e.SetPresenter([](uint32_t a){return (a&0x1fffffff)+(((a>>20)+0x200)&0x1000);},
      [&](const cosmic::metal::FrontBuffer& f,std::span<const uint8_t> rgba,void* texture,const std::filesystem::path&,bool& displayed,std::string&){
      Check(f.physical_address==0xf018000&&f.width==1280&&f.height==720,"authentic front layout");
       if(scale==2){
        auto source=(__bridge id<MTLTexture>)texture;
        Check(source&&source.width==2560&&source.height==1440,"executor Present lost native source extent");
        std::vector<uint32_t> words;
        Check(cosmic::metal::ReadColor((__bridge void*)device,(__bridge void*)queue,texture,{0,0,2560,1440},-1,false,words,error),error);
        for(auto word:words)Check(word==0,"native startup black output changed");
       }else{
        Check(rgba.size()==1280*720*4,"authentic front size");for(auto b:rgba)Check(b==0,"first front should be authentic black");
       }
      displayed=false;++present_calls;return true; // No display claim or replacement pixels.
     });
   auto shadow=std::make_unique<rex::graphics::RegisterFile>();
   std::memset(shadow->values,0,sizeof(shadow->values));
   unsigned draws=0;
   for(const auto& r:records){
    // Missing-clear variant retains resolves but moves the first draw to
    // genuinely unwritten EDRAM, rather than treating a new view as undefined.
    Command c;c.type=Command::Type(r["type"].get<unsigned>());
    c.registers=r["registers"].get<std::vector<uint32_t>>();c.r=r["arguments"].get<std::array<uint32_t,8>>();
    native_x_renderer::ApplyRecord(c.registers.data(),c.registers.size(),shadow->values);
    for(unsigned i=0;i<5;++i){const auto& s=r["surfaces"][i];c.surfaces[i]={s["object"],s["surface_info"],s["info"],s["width"],s["height"],s["depth"]};}
    c.fetch=r["fetch"].get<std::array<uint32_t,6>>();c.has_texture=c.fetch[0]!=0;
    c.dest_info=r["dest_info"];c.dest_base=r["dest_base"];c.dest_pitch=r["dest_pitch"];
    c.has_dest_packet=r["has_dest_packet"];c.has_source_rect=r["has_source_rect"];c.has_dest_point=r["has_dest_point"];
    c.source_rect=r["source_rect"].get<std::array<int32_t,4>>();c.dest_point=r["dest_point"].get<std::array<int32_t,2>>();
    c.rect=r["rect"].get<std::array<int32_t,4>>();c.has_rect=c.rect[2]!=0||c.rect[3]!=0;
    c.color=r["color"].get<std::array<float,4>>();c.f1=r["depth"];c.clear_stencil=r["clear_stencil"];
    c.has_color=(c.type==Command::Type::kClear&&(c.r[1]&15))||(c.type==Command::Type::kResolve&&(c.r[1]&0x100));
    c.count=r["tile_count"];c.width=r["tiling_width"];c.height=r["tiling_height"];
    native_x_renderer::StateTracker::Program vp{},pp{};
    if(c.type==Command::Type::kDraw){
     auto source=in/("draw-"+std::to_string(r["sequence"].get<unsigned>()));auto meta=Json::parse(std::ifstream(source/"draw.json"));
     vp.hash=meta["vertex_hash"];vp.ucode=vs;pp.hash=meta["pixel_hash"];pp.ucode=ps;c.programs[0]=&vp;c.programs[1]=&pp;
     for(const auto& copy:meta["inline_copies"]){unsigned i=c.copy_count++;Check(i<c.copies.size(),"inline count");uint32_t address=copy["address"];auto b=Read(source/("inline-"+std::to_string(address)+".bin"));Check(b.size()==copy["size"].get<size_t>(),"inline size");c.copies[i]={address,uint32_t(c.data.size()),uint32_t(b.size())};c.data.insert(c.data.end(),b.begin(),b.end());}
     if(cull_first&&draws==0){c.surfaces[0].info=(c.surfaces[0].info&~0xfffu)|2047u;}
     if(cull_second&&draws==1){c.registers.insert(c.registers.end(),{0x02000001,rex::graphics::XE_GPU_REG_PA_SU_SC_MODE_CNTL,shadow->values[rex::graphics::XE_GPU_REG_PA_SU_SC_MODE_CNTL]^4});}
     ++draws;
    }
    bool ok=e.Execute(c,error);
    if(cull_first&&c.type==Command::Type::kDraw){Check(!ok&&error.find("sentinel")!=std::string::npos,"undefined culled target accepted or failed for wrong reason: "+error);Check(!e.Execute(c,error)&&error.find("already failed")!=std::string::npos,"failed sentinel guard resumed");return;}
    Check(ok,"sequence "+std::to_string(r["sequence"].get<unsigned>())+": "+error);
   }
   Check(draws==2&&present_calls==1,"replay did not reach both draws and Present");
    if(scale==2){Check(e.Synchronize(error),error);return;}
   auto measured=Json::parse(std::ifstream(dir/"draw-16/draw.json"));
   Check(measured["gpu_completed"]==true&&measured["passing_samples"]==(cull_second?1280*720:0)&&measured["changed_pixels"]==0,"second draw sample/difference measurements");
   auto inheritance=Json::parse(std::ifstream(dir/"draw-6-edram-inheritance.json"));
   Check(inheritance["all_words_known"]==true&&inheritance["texels"]==1280*720,"guest clear inheritance missing");
   Check(Read(dir/"draw-16/target-before.rgba")==Read(dir/"draw-16/target-after.rgba"),"identical-output invariant");
  };
  replay(false,false);replay(false,true);replay(true,false);
   replay(false,false,2);
 }
 std::cout<<"Authentic two-draw executor replay and undefined-target rejection passed; no display tested\n";return 0;
}catch(const std::exception& e){std::cerr<<e.what()<<'\n';return 1;}
