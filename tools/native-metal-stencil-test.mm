// Authentic captured stencil-only VS and vertices through the guest executor.
// Patterned attachment initialization is a test control, never runtime output.
#include "native_metal_guest.h"
#include "native_metal_draw.h"
#include "native_metal_depth_resolve.h"
#include "native_metal_submission.h"
#include "native_metal_shader.h"
#include "commands.h"
#include <rex/graphics/registers.h>
#include <rex/graphics/util/draw.h>
#include <rex/graphics/pipeline/texture/util.h>
#import <Metal/Metal.h>
#include <nlohmann/json.hpp>
#include <fstream>
#include <iostream>
#include <cstring>
#include <stdexcept>
using Json=nlohmann::json;
using native_x_renderer::Command;
namespace rg=rex::graphics;
static void Check(bool ok,const std::string& e){if(!ok)throw std::runtime_error(e);}
static std::vector<uint8_t> Read(const std::filesystem::path& p){std::ifstream f(p,std::ios::binary);Check(bool(f),"missing "+p.string());return {std::istreambuf_iterator<char>(f),{}};}
static std::vector<uint32_t> Words(const std::filesystem::path& p){auto b=Read(p);Check(b.size()%4==0,"word alignment");std::vector<uint32_t> w(b.size()/4);std::memcpy(w.data(),b.data(),b.size());return w;}
int main(int argc,char** argv)try{
 Check(argc==3,"usage: native_metal_stencil_test <input-capture diagnostics> <new output directory>");
 std::filesystem::path in=argv[1],out=argv[2];Check(std::filesystem::create_directory(out),"new output required");
 std::ifstream events(in/"guest-commands.jsonl");std::string line;Json draw,depth_resolve;
 while(std::getline(events,line)){auto r=Json::parse(line);if(draw.is_null()&&r["type"]==1&&r["surfaces"][0]["object"]==0&&r["surfaces"][4]["object"]!=0)draw=r;
  if(!draw.is_null()&&r["type"]==3&&r["surfaces"][0]["depth"]==true&&r["surfaces"][0]["object"]==draw["surfaces"][4]["object"]){depth_resolve=r;break;}}
 Check(!draw.is_null(),"no captured draw with only depth bound");
 auto input=in/("draw-input-"+std::to_string(draw["sequence"].get<unsigned>()));
 auto meta=Json::parse(std::ifstream(input/"inputs.json"));
 auto regs=std::make_unique<rg::RegisterFile>();auto bytes=Read(input/"registers.bin");Check(bytes.size()==sizeof(regs->values),"register snapshot size");std::memcpy(regs->values,bytes.data(),bytes.size());
 auto depth=rg::draw_util::GetNormalizedDepthControl(*regs);auto mode=regs->Get<rg::reg::RB_MODECONTROL>();auto init=regs->Get<rg::reg::VGT_DRAW_INITIATOR>();auto masks=regs->Get<rg::reg::RB_STENCILREFMASK>();
 std::ofstream(out/"decoded.json")<<Json({{"sequence",draw["sequence"]},{"edram_mode",uint32_t(mode.edram_mode)},{"depth_control",depth.value},{"depth_enabled",uint32_t(depth.z_enable)},{"raw_depth_write",uint32_t(depth.z_write_enable)},{"effective_depth_write",bool(depth.z_enable&&depth.z_write_enable)},{"stencil_enabled",uint32_t(depth.stencil_enable)},{"stencil_func",uint32_t(depth.stencilfunc)},{"stencil_pass",uint32_t(depth.stencilzpass)},{"backface_enabled",uint32_t(depth.backface_enable)},{"stencil_reference",uint32_t(masks.stencilref)},{"stencil_read_mask",uint32_t(masks.stencilmask)},{"stencil_write_mask",uint32_t(masks.stencilwritemask)},{"primitive",uint32_t(init.prim_type)},{"vertices",uint32_t(init.num_indices)},{"source_select",uint32_t(init.source_select)},{"copies",meta["copies"]}}).dump(2);
 Check(mode.edram_mode==rg::xenos::EdramMode::kDepthOnly&&!depth.z_enable&&depth.stencil_enable,"capture is not the observed stencil-only contract");
 Check(depth.stencilfunc==rg::xenos::CompareFunction::kAlways&&depth.stencilzpass==rg::xenos::StencilOp::kReplace&&!depth.backface_enable,"capture stencil operation changed");
 // The capture sets the raw depth-write bit with depth testing disabled.
 // Clear that inert bit in the fixture to exercise the dedicated stencil path.
 auto& stencil_control = reinterpret_cast<rg::reg::RB_DEPTHCONTROL&>(regs->values[rg::XE_GPU_REG_RB_DEPTHCONTROL]);
 stencil_control.z_write_enable = 0;
 native_x_renderer::StateTracker::Program vp{},pp{};vp.ucode=Words(input/"vertex.ucode.be");pp.ucode=Words(input/"pixel.ucode.be");vp.hash=meta["vertex_hash"];pp.hash=meta["pixel_hash"];
 cosmic::metal::TranslatedPair translated;std::string error;
 Check(cosmic::metal::TranslateGuestPair(*regs,vp.hash,vp.ucode,pp.hash,pp.ucode,out/"inspection",translated,error),error);
 Check(!translated.pixel_present&&translated.vertex_textures.empty()&&translated.vertex_samplers.empty(),"SDK shader/resource decision differs from plan");
 Command c;c.type=Command::Type::kDraw;c.programs[0]=&vp;c.programs[1]=&pp;
 const auto& s=draw["surfaces"][4];c.surfaces[4]={s["object"],s["surface_info"],s["info"],s["width"],s["height"],s["depth"]};
 auto record=[&](const rg::RegisterFile& r){c.registers={0x02000000u|uint32_t(std::size(r.values)),0};c.registers.insert(c.registers.end(),std::begin(r.values),std::end(r.values));};record(*regs);
 for(const auto& copy:meta["copies"]){unsigned i=c.copy_count++;Check(i<c.copies.size(),"inline count");auto b=Read(input/copy["file"].get<std::string>());Check(b.size()==copy["size"],"inline size");c.copies[i]={copy["address"],uint32_t(c.data.size()),uint32_t(b.size())};c.data.insert(c.data.end(),b.begin(),b.end());}
 Check(c.copy_count>0,"observed inline vertices were not preserved");
 std::vector<uint8_t> memory(512u<<20,0);
 @autoreleasepool {
  auto d=MTLCreateSystemDefaultDevice();auto q=[d newCommandQueue];Check(d&&q,"Metal unavailable");
  cosmic::metal::GuestExecutor e;e.SetRetainAllEvidence(true);Check(e.Initialize((__bridge void*)d,(__bridge void*)q,out/"pattern",error),error);e.SetGuestMemory(memory.data());
  Command clear;clear.type=Command::Type::kClear;clear.surfaces[4]=c.surfaces[4];clear.r[1]=0x30;clear.r[5]=0x5a;clear.f1=1.0;
  Check(e.Execute(clear,error),error);
  Check(e.Execute(c,error),"captured stencil draw: "+error);
  auto before=Words(out/"pattern/draw-1/target-before.packed"),after=Words(out/"pattern/draw-1/target-after.packed");
  Check(before.size()==1024*1024&&after.size()==before.size(),"depth/stencil readback dimensions");
  uint32_t changed=0;
  for(size_t i=0;i<before.size();++i){Check(before[i]==0xffffff5a,"pattern control changed");Check(after[i]==0xffffff00||after[i]==0xffffff5a,"stencil replace/depth preservation");changed+=before[i]!=after[i];}
  auto measured=Json::parse(std::ifstream(out/"pattern/draw-1/draw.json"));Check(changed>0&&changed<1024*1024&&measured["passing_samples"]==changed&&measured["changed_pixels"]==changed&&measured["changed_depth_pixels"]==0,"authentic triangle coverage/write count");
  Check(!depth_resolve.is_null(),"capture must contain the following single-sample depth resolve");
  Command resolve;resolve.type=Command::Type::kResolve;resolve.surfaces[0]=c.surfaces[4];
  resolve.r=depth_resolve["arguments"].get<std::array<uint32_t,8>>();resolve.fetch=depth_resolve["fetch"].get<std::array<uint32_t,6>>();resolve.has_texture=true;
  resolve.dest_base=depth_resolve["dest_base"];resolve.dest_pitch=depth_resolve["dest_pitch"];resolve.dest_info=depth_resolve["dest_info"];resolve.has_dest_packet=depth_resolve["has_dest_packet"];
  Check(resolve.r[1]==4&&resolve.has_dest_packet&&(resolve.dest_info&7)==2,"single-sample resolve contract changed");
  std::vector<bool> allowed(memory.size()/4,false),touched(memory.size()/4,false);
  std::vector<uint32_t> destination(after.size());uint32_t base=resolve.dest_base&0x1fffffff,pitch=resolve.dest_pitch&0x3fff;
  for(uint32_t y=0;y<1024;++y)for(uint32_t x=0;x<1024;++x){uint32_t a=base+rg::texture_util::GetTiledOffset2D(x,y,pitch,2);Check(uint64_t(a)+4<=memory.size(),"captured resolve bounds");allowed[a/4]=true;destination[y*1024+x]=a;std::memset(memory.data()+a,0xcd,4);}
  e.SetGuestWriter([&](uint32_t a,std::span<const uint8_t> b,std::string&){Check(b.size()==4&&a%4==0&&uint64_t(a)+4<=memory.size()&&allowed[a/4],"resolve wrote outside destination texels");std::memcpy(memory.data()+a,b.data(),4);touched[a/4]=true;return true;});
  Check(e.Execute(resolve,error),"single-sample stencil/depth consumer: "+error);
  for(size_t i=0;i<after.size();++i){uint32_t a=destination[i],v;Check(touched[a/4],"resolve missed a texel");std::memcpy(&v,memory.data()+a,4);Check(rg::xenos::GpuSwap(v,rg::xenos::Endian::k8in32)==after[i],"resolved tiled/endian guest bytes differ from actual stencil/depth output");}
  // Change only the reference: Replace must write it, rather than hardcoded 0.
  auto altered=std::make_unique<rg::RegisterFile>(*regs);altered->values[rg::XE_GPU_REG_RB_STENCILREFMASK]=(masks.value&~255u)|0xa7;
  record(*altered);cosmic::metal::GuestExecutor reference;reference.SetRetainAllEvidence(true);
  Check(reference.Initialize((__bridge void*)d,(__bridge void*)q,out/"reference-a7",error),error);reference.SetGuestMemory(memory.data());
  Check(reference.Execute(clear,error),error);Check(reference.Execute(c,error),error);
  auto a7=Words(out/"reference-a7/draw-1/target-after.packed");Check(a7.size()==after.size(),"reference dimensions");
  for(size_t i=0;i<a7.size();++i)Check(a7[i]==(after[i]==0xffffff00?0xffffffa7:0xffffff5a),"reference-dependent replacement or preserved bounds");
  // Unsupported stencil operations must fail on the dedicated path.
  auto& altered_control = reinterpret_cast<rg::reg::RB_DEPTHCONTROL&>(altered->values[rg::XE_GPU_REG_RB_DEPTHCONTROL]);
  altered_control.stencilzpass = rg::xenos::StencilOp::kInvert;
  record(*altered);
  Check(!reference.Execute(c,error)&&error.find("stencil-only")!=std::string::npos,"unsupported stencil operation was accepted");
  Check(!reference.Execute(c,error)&&error.find("already failed")!=std::string::npos,"failed stencil executor resumed");

  auto descriptor = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatDepth32Float_Stencil8
                                                                       width:1024 height:1024 mipmapped:NO];
  descriptor.storageMode = MTLStorageModePrivate;
  descriptor.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead | MTLTextureUsagePixelFormatView;
  auto texture = [d newTextureWithDescriptor:descriptor];
  Check(texture!=nil,"deferred stencil target allocation");
  auto pass = [MTLRenderPassDescriptor renderPassDescriptor];
  pass.depthAttachment.texture = texture;
  pass.depthAttachment.loadAction = MTLLoadActionClear;
  pass.depthAttachment.storeAction = MTLStoreActionStore;
  pass.depthAttachment.clearDepth = 1;
  pass.stencilAttachment.texture = texture;
  pass.stencilAttachment.loadAction = MTLLoadActionClear;
  pass.stencilAttachment.storeAction = MTLStoreActionStore;
  pass.stencilAttachment.clearStencil = 0x5a;
  auto cmd = [q commandBuffer];
  auto enc = [cmd renderCommandEncoderWithDescriptor:pass];
  Check(enc!=nil,"deferred stencil target initialization encoder");
  [enc endEncoding];
  [cmd commit];
  [cmd waitUntilCompleted];
  Check(cmd.status==MTLCommandBufferStatusCompleted,"deferred stencil target initialization");
  std::vector<cosmic::metal::InlineCopy> copies;
  for (unsigned i=0;i<c.copy_count;++i)
    copies.push_back({c.copies[i].address,c.data.data()+c.copies[i].offset,c.copies[i].size});
  cosmic::metal::SubmissionBatch batch;
  altered_control.stencilzpass = rg::xenos::StencilOp::kReplace;
  {
    cosmic::metal::SubmissionScope submission(&batch);
    auto draw_deferred = [&](const rg::RegisterFile& draw_regs) {
      cosmic::metal::DrawResult result;
      Check(cosmic::metal::ExecuteStencilDraw((__bridge void*)d,(__bridge void*)q,
            (__bridge void*)texture,memory.data(),draw_regs,vp.hash,vp.ucode,pp.hash,pp.ucode,
            copies,{},result,error,false),error);
      Check(result.pending,"stencil draw did not join the deferred batch");
    };
    draw_deferred(*regs);
    const auto first_batch = batch.batch_id;
    const size_t first_root_offset = batch.encoder_state.bound_root_offset;
    draw_deferred(*altered);
    const bool distinct_bindings = batch.batch_id==first_batch &&
                                   batch.encoder_state.bound_root_offset!=first_root_offset;
    Check(batch.Flush(error),error);
    Check(distinct_bindings,"stencil draws in the same batch shared mutable root arguments");
  }
  std::vector<uint32_t> deferred;
  Check(cosmic::metal::ReadDepthSample((__bridge void*)d,(__bridge void*)q,(__bridge void*)texture,
        0,1024,1024,deferred,error),error);
  Check(deferred==a7,"deferred stencil draws differed from synchronous stencil and depth output");
 }
 std::cout<<"Authentic stencil triangle, reference dependence, preserved depth/bounds and unsupported-state rejection passed\n";return 0;
}catch(const std::exception& e){std::cerr<<e.what()<<'\n';return 1;}
