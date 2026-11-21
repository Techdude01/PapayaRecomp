#include "native_metal_guest.h"
#include "commands.h"
#include "native_metal_depth_resolve.h"
#include "native_metal_submission.h"
#include <rex/graphics/pipeline/texture/util.h>
#include <rex/graphics/xenos.h>
#include <cstring>
#import <Metal/Metal.h>
#include <filesystem>
#include <fstream>
#include <iostream>
#include <stdexcept>
using native_x_renderer::Command;
static void Require(bool ok,const std::string& message){if(!ok)throw std::runtime_error(message);}
int main(int argc,char** argv) try {
  Require(argc==2,"usage: native_metal_guest_test <new evidence directory>");
  std::filesystem::path root=argv[1];Require(!std::filesystem::exists(root),"evidence directory must be new");
  @autoreleasepool {
    id<MTLDevice> device=MTLCreateSystemDefaultDevice();id<MTLCommandQueue> queue=[device newCommandQueue];
    Require(device&&queue,"Metal unavailable");
     std::vector<uint8_t> guest(0x20000,0xCD);
     auto init=[&](cosmic::metal::GuestExecutor& executor,const char* name){std::string error;Require(executor.Initialize((__bridge void*)device,(__bridge void*)queue,root/name,error),error);executor.SetFastPath(false);executor.SetRetainAllEvidence(true);};
    cosmic::metal::GuestExecutor e;init(e,"clear");std::string error;
    Command begin;begin.type=Command::Type::kBeginTiling;begin.count=2;begin.width=64;begin.height=32;
    Require(e.Execute(begin,error),error);
    Command clear;clear.type=Command::Type::kClear;clear.r[1]=0x31;clear.r[5]=0xA7;
    clear.has_color=true;clear.color={1,0,0,1};clear.f1=1;
    clear.has_rect=true;clear.rect={0,0,64,32};
    clear.surfaces[0]={1,64|(1u<<16),0,64,32,false};
    clear.surfaces[4]={2,64|(1u<<16),768,64,32,true};
    Require(e.Execute(clear,error),error);
    std::ifstream f(root/"clear/clear-1-rt0.rgba",std::ios::binary);
    std::vector<unsigned char> bytes{std::istreambuf_iterator<char>(f),{}};
    Require(bytes.size()==64*32*4,"clear readback size");
    for(size_t i=0;i<bytes.size();i+=4)Require(bytes[i]==255&&bytes[i+1]==0&&bytes[i+2]==0&&bytes[i+3]==255,"native MSAA clear readback mismatch");
    Command resolve;resolve.type=Command::Type::kResolve;resolve.surfaces[0]=clear.surfaces[4];resolve.r[1]=0x14;resolve.fetch[1]=22;
    resolve.has_dest_packet=true;resolve.dest_base=0x10000;resolve.dest_pitch=(32<<16)|64;resolve.dest_info=0x302;
    std::vector<bool> touched(guest.size(),false);
    e.SetGuestWriter([&](uint32_t a,std::span<const uint8_t> bytes,std::string&){Require(a+bytes.size()<=guest.size(),"write range");for(size_t i=0;i<bytes.size();++i){guest[a+i]=bytes[i];touched[a+i]=true;}return true;});
    Require(e.Execute(resolve,error),error);
    for(uint32_t y=0;y<32;++y)for(uint32_t x=0;x<64;++x){
      auto a=0x10000+rex::graphics::texture_util::GetTiledOffset2D(x,y,64,2);
      Require(guest[a]==255&&guest[a+1]==255&&guest[a+2]==255&&guest[a+3]==0xA7,"actual tiled endian destination bytes");
    }
    for(size_t i=0;i<guest.size();++i)if(!touched[i])Require(guest[i]==0xCD,"resolve overwrote outside destination texels");
    Command color_resolve; color_resolve.type=Command::Type::kResolve;
    color_resolve.surfaces[0]=clear.surfaces[0];color_resolve.surfaces[4]=clear.surfaces[4];
    color_resolve.r[1]=0x300;color_resolve.dest_info=0x1000302;color_resolve.has_dest_packet=true;
    color_resolve.dest_base=0x10000;color_resolve.dest_pitch=(32<<16)|64;color_resolve.fetch[1]=6;
    color_resolve.has_source_rect=color_resolve.has_dest_point=true;
    color_resolve.source_rect={0,0,64,16};color_resolve.dest_point={0,0};
    color_resolve.has_color=true;color_resolve.color={0,0,0,0};color_resolve.f1=1;color_resolve.clear_stencil=0x22;
    std::fill(guest.begin(),guest.end(),0xCD);std::fill(touched.begin(),touched.end(),false);
    Require(e.Execute(color_resolve,error),error);
    for(uint32_t y=0;y<32;++y)for(uint32_t x=0;x<64;++x){
      auto a=0x10000+rex::graphics::texture_util::GetTiledOffset2D(x,y,64,2);
      if(y<16)Require(guest[a]==255&&guest[a+1]==255&&guest[a+2]==0&&guest[a+3]==0,"packed color band destination/endian/swap");
      else Require(guest[a]==0xCD&&guest[a+1]==0xCD&&guest[a+2]==0xCD&&guest[a+3]==0xCD,"color band overwrote untouched destination");
    }
    for(size_t i=0;i<guest.size();++i)if(!touched[i])Require(guest[i]==0xCD,"color destination sentinel");
    resolve.r[1]=0x24;
    Require(!e.Execute(resolve,error),"unsupported sample packet must fail explicitly");
    Require(!e.Execute(clear,error)&&error.find("already failed")!=std::string::npos,"failed executor must never resume GPU progress");
    // Exercise native MSAA source samples and UNORM conversion boundaries.
    auto desc=[MTLTextureDescriptor new];desc.width=desc.height=1;desc.sampleCount=2;
    desc.textureType=MTLTextureType2DMultisample;desc.pixelFormat=MTLPixelFormatDepth32Float_Stencil8;
    desc.storageMode=MTLStorageModePrivate;desc.usage=MTLTextureUsageRenderTarget|MTLTextureUsageShaderRead;
    auto texture=[device newTextureWithDescriptor:desc];
    float values[]={0.f,1.f,0.5f,1.f/16777215.f,0.25f,0.99999994f};
    std::ofstream native(root/"native.packed",std::ios::binary);
    for(unsigned i=0;i<6;++i){
      auto pass=[MTLRenderPassDescriptor renderPassDescriptor];pass.depthAttachment.texture=texture;pass.depthAttachment.loadAction=MTLLoadActionClear;pass.depthAttachment.storeAction=MTLStoreActionStore;pass.depthAttachment.clearDepth=values[i];
      pass.stencilAttachment.texture=texture;pass.stencilAttachment.loadAction=MTLLoadActionClear;pass.stencilAttachment.storeAction=MTLStoreActionStore;pass.stencilAttachment.clearStencil=0xA0+i;
      auto cmd=[queue commandBuffer];auto enc=[cmd renderCommandEncoderWithDescriptor:pass];[enc endEncoding];[cmd commit];[cmd waitUntilCompleted];
      for(unsigned sample=0;sample<2;++sample){std::vector<uint32_t> w;Require(cosmic::metal::ReadDepthSample((__bridge void*)device,(__bridge void*)queue,(__bridge void*)texture,sample,1,1,w,error),error);if(!sample)native.write(reinterpret_cast<char*>(w.data()),4);}
    }
    native.close();
    // Distinct per-sample depth, so an average or the wrong sample cannot pass.
    NSString* code=@R"(#include <metal_stdlib>
using namespace metal;
vertex float4 vs(uint id [[vertex_id]]) { float2 p[3]={float2(-1,-1),float2(3,-1),float2(-1,3)};return float4(p[id],0,1); }
struct Output { float depth [[depth(any)]]; };
fragment Output ps(uint sample [[sample_id]]) { return Output{sample==0?0.25f:0.75f}; })";
    NSError* failure=nil;auto lib=[device newLibraryWithSource:code options:nil error:&failure];Require(lib!=nil,std::string("sample shader compile: ")+(failure.localizedDescription.UTF8String ?: "unknown"));
    auto pd=[MTLRenderPipelineDescriptor new];pd.vertexFunction=[lib newFunctionWithName:@"vs"];pd.fragmentFunction=[lib newFunctionWithName:@"ps"];pd.rasterSampleCount=2;pd.depthAttachmentPixelFormat=pd.stencilAttachmentPixelFormat=MTLPixelFormatDepth32Float_Stencil8;
    auto pipeline=[device newRenderPipelineStateWithDescriptor:pd error:&failure];Require(pipeline!=nil,"sample pipeline");
    auto ds=[MTLDepthStencilDescriptor new];ds.depthCompareFunction=MTLCompareFunctionAlways;ds.depthWriteEnabled=YES;
    auto state=[device newDepthStencilStateWithDescriptor:ds];
    auto pass=[MTLRenderPassDescriptor renderPassDescriptor];pass.depthAttachment.texture=texture;pass.depthAttachment.loadAction=MTLLoadActionClear;pass.depthAttachment.storeAction=MTLStoreActionStore;pass.stencilAttachment.texture=texture;pass.stencilAttachment.loadAction=MTLLoadActionClear;pass.stencilAttachment.storeAction=MTLStoreActionStore;pass.stencilAttachment.clearStencil=0x5A;
    auto cmd=[queue commandBuffer];auto enc=[cmd renderCommandEncoderWithDescriptor:pass];[enc setRenderPipelineState:pipeline];[enc setDepthStencilState:state];[enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];[enc endEncoding];[cmd commit];[cmd waitUntilCompleted];
    std::vector<uint32_t> w0,w1;Require(cosmic::metal::ReadDepthSample((__bridge void*)device,(__bridge void*)queue,(__bridge void*)texture,0,1,1,w0,error),error);Require(cosmic::metal::ReadDepthSample((__bridge void*)device,(__bridge void*)queue,(__bridge void*)texture,1,1,1,w1,error),error);
    std::cout<<"sample0="<<std::hex<<w0[0]<<" sample1="<<w1[0]<<std::dec<<'\n';
    Require(w0[0]==0x4000005A && w1[0]==0xC000005A,"distinct native sample values not preserved");
    // Cross a read-only deferred encoder before sampling both attachment aspects.
    pass.depthAttachment.loadAction=MTLLoadActionLoad;
    pass.stencilAttachment.loadAction=MTLLoadActionLoad;
    pass.depthAttachment.storeAction=MTLStoreActionUnknown;
    pass.stencilAttachment.storeAction=MTLStoreActionUnknown;
    cmd=[queue commandBuffer];
    cosmic::metal::SubmissionBatch read_only;
    read_only.render_encoder=[cmd renderCommandEncoderWithDescriptor:pass];
    Require(read_only.render_encoder!=nil,"read-only depth/stencil encoder");
    read_only.current_depth_target=texture;
    read_only.EndRender();
    [cmd commit];
    [cmd waitUntilCompleted];
    Require(cmd.status==MTLCommandBufferStatusCompleted,"read-only depth/stencil pass");
    std::vector<uint32_t> preserved;
    Require(cosmic::metal::ReadDepthSample((__bridge void*)device,(__bridge void*)queue,(__bridge void*)texture,1,1,1,preserved,error),error);
    Require(preserved==w1,"read-only pass discarded depth or stencil");
    cmd=[queue commandBuffer];
    read_only.render_encoder=[cmd renderCommandEncoderWithDescriptor:pass];
    Require(read_only.render_encoder!=nil,"depth discard test encoder");
    read_only.current_depth_target=texture;
    read_only.EndRender(true,false);
    pass.depthAttachment.loadAction=MTLLoadActionClear;
    pass.depthAttachment.storeAction=MTLStoreActionStore;
    pass.depthAttachment.clearDepth=0.25f;
    pass.stencilAttachment.storeAction=MTLStoreActionStore;
    enc=[cmd renderCommandEncoderWithDescriptor:pass];
    Require(enc!=nil,"full depth clear after discard");
    [enc endEncoding];
    [cmd commit];
    [cmd waitUntilCompleted];
    Require(cmd.status==MTLCommandBufferStatusCompleted,"depth discard/clear pass");
    Require(cosmic::metal::ReadDepthSample((__bridge void*)device,(__bridge void*)queue,(__bridge void*)texture,1,1,1,preserved,error),error);
    Require(preserved.size()==1&&preserved[0]==0x4000005A,"discard before depth-only clear lost the retained stencil");
    cosmic::metal::GuestExecutor partial;init(partial,"partial");clear.rect[2]=32;
    Require(partial.Execute(clear,error),std::string("partial clear failed: ") + error);
    cosmic::metal::GuestExecutor unknown;init(unknown,"unknown");Command query;query.type=Command::Type::kQuery;
    Require(!unknown.Execute(query,error),"query may not fake success");
    cosmic::metal::GuestExecutor depth;init(depth,"depth");clear.has_rect=false;clear.f1=0.5;
    Require(depth.Execute(clear,error),"nonendpoint depth clear must succeed");
  }
  std::cout<<"native Metal guest contract tests passed\n";return 0;
} catch(const std::exception& e){std::cerr<<e.what()<<'\n';return 1;}
