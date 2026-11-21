#include "native_metal_color_ops.h"
#include "native_metal_submission.h"
#include "native_metal_depth_resolve.h"
#import <Metal/Metal.h>
#include <filesystem>
#include <fstream>
#include <iostream>
#include <stdexcept>
#include <cstring>
using namespace cosmic::metal;
static void Check(bool b,const std::string& e){if(!b)throw std::runtime_error(e);}
static void Save(const std::filesystem::path& p,const std::vector<uint32_t>& w){std::ofstream f(p,std::ios::binary);f.write(reinterpret_cast<const char*>(w.data()),w.size()*4);Check(bool(f),"write failed");}
int main(int argc,char** argv)try{
 Check(argc==2,"usage: native_metal_color_test <new dir>");std::filesystem::path root=argv[1];Check(std::filesystem::create_directory(root),"new dir required");
 @autoreleasepool{
 auto d=MTLCreateSystemDefaultDevice();auto q=[d newCommandQueue];std::string error;
 auto desc=[MTLTextureDescriptor new];desc.width=desc.height=8;desc.sampleCount=2;desc.textureType=MTLTextureType2DMultisample;desc.pixelFormat=MTLPixelFormatRGBA8Unorm;desc.storageMode=MTLStorageModePrivate;desc.usage=MTLTextureUsageRenderTarget|MTLTextureUsageShaderRead;
 auto color=[d newTextureWithDescriptor:desc];desc.pixelFormat=MTLPixelFormatDepth32Float_Stencil8;auto depth=[d newTextureWithDescriptor:desc];
 NSString* code=@R"(#include <metal_stdlib>
using namespace metal;
vertex float4 vs(uint i [[vertex_id]]){float2 p[3]={float2(-1,-1),float2(3,-1),float2(-1,3)};return float4(p[i],0,1);}
struct O{float4 c [[color(0)]];float z [[depth(any)]];};
fragment O ps(uint s [[sample_id]]){return O{s==0?float4(16,32,64,128)/255.0:float4(48,64,96,160)/255.0,s==0?0.25f:0.75f};})";
 NSError* n=nil;auto l=[d newLibraryWithSource:code options:nil error:&n];Check(l!=nil,"sample shader failed");
 auto pd=[MTLRenderPipelineDescriptor new];pd.vertexFunction=[l newFunctionWithName:@"vs"];pd.fragmentFunction=[l newFunctionWithName:@"ps"];pd.rasterSampleCount=2;pd.colorAttachments[0].pixelFormat=MTLPixelFormatRGBA8Unorm;pd.depthAttachmentPixelFormat=pd.stencilAttachmentPixelFormat=MTLPixelFormatDepth32Float_Stencil8;auto ps=[d newRenderPipelineStateWithDescriptor:pd error:&n];Check(ps!=nil,"sample pipeline failed");
 auto pass=[MTLRenderPassDescriptor renderPassDescriptor];pass.colorAttachments[0].texture=color;pass.colorAttachments[0].loadAction=MTLLoadActionClear;pass.colorAttachments[0].storeAction=MTLStoreActionStore;pass.depthAttachment.texture=depth;pass.depthAttachment.loadAction=MTLLoadActionClear;pass.depthAttachment.storeAction=MTLStoreActionStore;pass.stencilAttachment.texture=depth;pass.stencilAttachment.loadAction=MTLLoadActionClear;pass.stencilAttachment.storeAction=MTLStoreActionStore;pass.stencilAttachment.clearStencil=0x5a;
 auto ds=[MTLDepthStencilDescriptor new];ds.depthCompareFunction=MTLCompareFunctionAlways;ds.depthWriteEnabled=YES;auto state=[d newDepthStencilStateWithDescriptor:ds];auto c=[q commandBuffer];auto enc=[c renderCommandEncoderWithDescriptor:pass];[enc setRenderPipelineState:ps];[enc setDepthStencilState:state];[enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];[enc endEncoding];[c commit];[c waitUntilCompleted];
 auto dp=(__bridge void*)d;auto qp=(__bridge void*)q;auto cp=(__bridge void*)color;auto zp=(__bridge void*)depth;
 cosmic::metal::Rect all{0,0,8,8},band{2,1,4,3};std::vector<uint32_t> avg,s0,s1;
 Check(ReadColor(dp,qp,cp,all,-1,true,avg,error),error);for(auto w:avg)Check(w==0x90203050,"distinct sample average / RB swap wrong");Save(root/"average.packed",avg);
 Check(ReadColor(dp,qp,cp,all,0,false,s0,error),error);Check(ReadColor(dp,qp,cp,all,1,false,s1,error),error);for(auto w:s0)Check(w==0x80402010,"sample0 color");for(auto w:s1)Check(w==0xA0604030,"sample1 color");
 auto resolved_desc=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:8 height:8 mipmapped:NO];
 resolved_desc.storageMode=MTLStorageModePrivate;resolved_desc.usage=MTLTextureUsageShaderRead|MTLTextureUsageShaderWrite|MTLTextureUsageRenderTarget;
 auto resolved=[d newTextureWithDescriptor:resolved_desc];auto guest=[d newBufferWithLength:1024 options:MTLResourceStorageModeShared];
 auto second_resolve = [d newTextureWithDescriptor:resolved_desc];
 Check(HardwareResolveColorPrivate(dp, qp, cp, (__bridge void*)resolved, error, false), error);
 Check(HardwareResolveColorPrivate(dp, qp, cp, (__bridge void*)second_resolve, error, false), error);
 std::vector<uint32_t> retained_samples;
 Check(ReadColor(dp, qp, cp, all, 1, false, retained_samples, error), error);
 Check(retained_samples == s1, "hardware resolve discarded the multisample source");
 Check(ReadColor(dp, qp, (__bridge void*)resolved, all, -1, false, retained_samples, error), error);
 for (auto word : retained_samples) Check(word == 0x90503020, "first hardware resolve destination changed");
 Check(ReadColor(dp, qp, (__bridge void*)second_resolve, all, -1, false, retained_samples, error), error);
 for (auto word : retained_samples) Check(word == 0x90503020, "second hardware resolve lost source contents");
 std::vector<uint32_t> offsets(64);for(unsigned i=0;i<64;++i)offsets[i]=(63-i)*4;
 for(bool direct:{false,true})for(int selected:{-1,0,1})for(unsigned endian:{0u,2u})for(bool swap:{false,true}){
   std::memset(guest.contents,0x5a,guest.length);
   std::vector<uint32_t> reference,actual;Check(ReadColor(dp,qp,cp,all,selected,swap,reference,error),error);
   Check(ResolveColorGpu(dp,qp,cp,(__bridge void*)resolved,(__bridge void*)guest,all,0,0,selected,swap,256,endian,offsets,error,nullptr,false,1,direct),error);
   Check(ReadColor(dp,qp,(__bridge void*)resolved,all,-1,false,actual,error),error);
   Check(actual==reference,"GPU-resident resolve differs from readback reference");
   auto* data=static_cast<const uint32_t*>(guest.contents);
   for(unsigned i=0;i<64;++i){uint32_t word=reference[i];if(endian==2)word=__builtin_bswap32(word);Check(data[(256+offsets[i])/4]==word,"GPU guest resolve scatter/endian differs");}
   for(unsigned i=0;i<256;++i)if(i<64||i>=128)Check(data[i]==0x5a5a5a5a,"GPU resolve overwrote guest bytes outside destination");
 }
 // Exhaust every UNORM8 value/channel at 1x and 2x. Validate the direct
 // candidate against the legacy kernel, host texels and all guest guard bytes.
 for(uint32_t scale:{1u,2u})for(bool swap:{false,true})for(uint32_t endian:{0u,2u}){
  constexpr uint32_t gw=256,gh=8;const uint32_t hw=gw*scale,hh=gh*scale;
  auto td=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:hw height:hh mipmapped:NO];
  td.storageMode=MTLStorageModeShared;td.usage=MTLTextureUsageShaderRead|MTLTextureUsageShaderWrite;
  auto source=[d newTextureWithDescriptor:td],legacy=[d newTextureWithDescriptor:td],direct=[d newTextureWithDescriptor:td],vec4_tex=[d newTextureWithDescriptor:td];
  std::vector<uint32_t> pattern(hw*hh),sentinel(hw*hh,0x193B5D7Fu);
  for(uint32_t y=0;y<hh;++y)for(uint32_t x=0;x<hw;++x)
   pattern[y*hw+x]=(x&255)|(((255-x)&255)<<8)|(((x+y)&255)<<16)|(((x*17+y*31)&255)<<24);
  [source replaceRegion:MTLRegionMake2D(0,0,hw,hh) mipmapLevel:0 withBytes:pattern.data() bytesPerRow:hw*4];
  [legacy replaceRegion:MTLRegionMake2D(0,0,hw,hh) mipmapLevel:0 withBytes:sentinel.data() bytesPerRow:hw*4];
  [direct replaceRegion:MTLRegionMake2D(0,0,hw,hh) mipmapLevel:0 withBytes:sentinel.data() bytesPerRow:hw*4];
  [vec4_tex replaceRegion:MTLRegionMake2D(0,0,hw,hh) mipmapLevel:0 withBytes:sentinel.data() bytesPerRow:hw*4];
  auto a=[d newBufferWithLength:65536 options:MTLResourceStorageModeShared],b=[d newBufferWithLength:65536 options:MTLResourceStorageModeShared];
  std::memset(a.contents,0xCD,a.length);std::memset(b.contents,0xCD,b.length);
  cosmic::metal::Rect rect{0,1,256,4};std::vector<uint32_t> positions(256*4);
  for(size_t i=0;i<positions.size();++i)positions[i]=uint32_t((positions.size()-1-i)*4);
  Check(ResolveColorGpu(dp,qp,(__bridge void*)source,(__bridge void*)legacy,(__bridge void*)a,rect,0,2,0,swap,1024,endian,positions,error,nullptr,false,scale,false),error);
  Check(ResolveColorGpu(dp,qp,(__bridge void*)source,(__bridge void*)direct,(__bridge void*)b,rect,0,2,0,swap,1024,endian,positions,error,nullptr,false,scale,true),error);
  Check(ResolveColorGpu(dp,qp,(__bridge void*)source,(__bridge void*)vec4_tex,(__bridge void*)b,rect,0,2,0,swap,1024,endian,positions,error,nullptr,false,scale,true,false),error);
  std::vector<uint32_t> la,da,va;cosmic::metal::Rect whole{0,0,hw,hh};
  Check(ReadColor(dp,qp,(__bridge void*)legacy,whole,-1,false,la,error),error);
  Check(ReadColor(dp,qp,(__bridge void*)direct,whole,-1,false,da,error),error);
  Check(ReadColor(dp,qp,(__bridge void*)vec4_tex,whole,-1,false,va,error),error);
  Check(la==da,"direct RGBA8 UNORM round-trip differs from legacy");
  Check(da==va,"vectorized RGBA8 UNORM round-trip differs from direct");
  Check(!std::memcmp(a.contents,b.contents,a.length),"direct guest scatter/guards differ from legacy");
  for(uint32_t y=0;y<hh;++y)for(uint32_t x=0;x<hw;++x){
   uint32_t expected=sentinel[y*hw+x];
   if(y>=2*scale&&y<6*scale){expected=pattern[(y-scale)*hw+x];if(swap)expected=(expected&0xFF00FF00u)|((expected&255)<<16)|((expected>>16)&255);}
   Check(da[y*hw+x]==expected,"direct native detail, crop or untouched texels changed");
  }
 }
 cosmic::metal::SubmissionBatch batch;
 {
 cosmic::metal::SubmissionScope batch_scope(&batch);
 Check(FillRect(dp,qp,cp,band,{1,0,0,1},false,0,false,0,error),error);
 Check(batch.command && batch.command.status==MTLCommandBufferStatusNotEnqueued,"clear submitted before dependency boundary");
 std::vector<uint32_t> observed;
 Check(ReadColor(dp,qp,cp,band,0,false,observed,error),error);
 Check(!batch.command,"readback did not drain pending clear");
 for(auto word:observed)Check(word==0xff0000ff,"batched clear/readback ordering lost");
 }
  Check(FillRect(dp,qp,zp,band,{},true,1,true,0xA7,error),error);
  for(unsigned sample=0;sample<2;++sample){std::vector<uint32_t> colors,z;
  Check(ReadColor(dp,qp,cp,all,sample,false,colors,error),error);Check(ReadDepthSample(dp,qp,zp,sample,8,8,z,error),error);
  for(unsigned y=0;y<8;++y)for(unsigned x=0;x<8;++x){bool inside=x>=2&&x<6&&y>=1&&y<4;size_t i=y*8+x;Check(colors[i]==(inside?0xFF0000FF:sample?0xA0604030:0x80402010),"partial color clear changed untouched sample");Check(z[i]==(inside?0xFFFFFFA7:sample?0xC000005A:0x4000005A),"partial depth/stencil clear preservation");}
  Save(root/("color-sample"+std::to_string(sample)+".packed"),colors);Save(root/("depth-sample"+std::to_string(sample)+".packed"),z);
  }
  // Clear only stencil in another region; depth bits must survive.
  cosmic::metal::Rect small{3,2,2,1};Check(FillRect(dp,qp,zp,small,{},false,0,true,0x33,error),error);
  for(unsigned sample=0;sample<2;++sample){std::vector<uint32_t> z;Check(ReadDepthSample(dp,qp,zp,sample,8,8,z,error),error);for(unsigned y=0;y<8;++y)for(unsigned x=0;x<8;++x){bool band_in=x>=2&&x<6&&y>=1&&y<4;bool small_in=x>=3&&x<5&&y==2;uint32_t expect=band_in?0xFFFFFFA7:sample?0xC000005A:0x4000005A;if(small_in)expect=(expect&0xffffff00)|0x33;Check(z[y*8+x]==expect,"stencil-only aspect preservation");}}
  // Clear depth only, preserving stencil.
  Check(FillRect(dp,qp,zp,small,{},true,0,false,0,error),error);
  for(unsigned sample=0;sample<2;++sample){std::vector<uint32_t> z;Check(ReadDepthSample(dp,qp,zp,sample,8,8,z,error),error);Check(z[2*8+3]==0x33,"depth-only clear changed stencil");}
  // Single-sample (1x) FillRect after 2x MSAA FillRect verifies sampleCount-keyed GetRectPipeline
  // and cached depth/stencil state reuse with differing stencil reference values.
  {
    auto desc1x=[MTLTextureDescriptor new];desc1x.width=desc1x.height=4;desc1x.sampleCount=1;
    desc1x.textureType=MTLTextureType2D;desc1x.pixelFormat=MTLPixelFormatRGBA8Unorm;
    desc1x.storageMode=MTLStorageModePrivate;desc1x.usage=MTLTextureUsageRenderTarget|MTLTextureUsageShaderRead;
    auto color1x=[d newTextureWithDescriptor:desc1x];
    desc1x.pixelFormat=MTLPixelFormatDepth32Float_Stencil8;
    auto depth1x=[d newTextureWithDescriptor:desc1x];
    cosmic::metal::Rect r1x{0,0,4,4};
    Check(FillRect(dp,qp,(__bridge void*)color1x,r1x,{0,0,1,1},false,0,false,0,error),error);
    Check(FillRect(dp,qp,(__bridge void*)depth1x,r1x,{},true,0.25f,true,0x19,error),error);
    Check(FillRect(dp,qp,(__bridge void*)depth1x,r1x,{},false,0,true,0x42,error),error);
    std::vector<uint32_t> c1x,z1x;
    Check(ReadColor(dp,qp,(__bridge void*)color1x,r1x,-1,false,c1x,error),error);
    Check(ReadDepthSample(dp,qp,(__bridge void*)depth1x,0,4,4,z1x,error),error);
    for(unsigned i=0;i<16;++i){Check(c1x[i]==0xffff0000,"1x FillRect color mismatch");Check(z1x[i]==0x40000042,"1x FillRect cached DSS/stencil ref mismatch");}
  }
  // A retained render encoder is ended exactly at the submission boundary.
  // Its command buffer must complete before a dependent readback observes it.
  {
    SubmissionBatch persistent;
    SubmissionScope persistent_scope(&persistent);
    auto pass=[MTLRenderPassDescriptor renderPassDescriptor];
    pass.colorAttachments[0].texture=color;
    pass.colorAttachments[0].loadAction=MTLLoadActionClear;
    pass.colorAttachments[0].storeAction=MTLStoreActionStore;
    pass.colorAttachments[0].clearColor=MTLClearColorMake(0,1,0,1);
    pass.depthAttachment.texture=depth;pass.depthAttachment.loadAction=MTLLoadActionClear;
    pass.depthAttachment.storeAction=MTLStoreActionStore;
    pass.stencilAttachment.texture=depth;pass.stencilAttachment.loadAction=MTLLoadActionClear;
    pass.stencilAttachment.storeAction=MTLStoreActionStore;
    persistent.command=[q commandBuffer];persistent.queue=q;
    persistent.render_encoder=[persistent.command renderCommandEncoderWithDescriptor:pass];
    persistent.current_render_target=color;
    Check(persistent.render_encoder!=nil,"persistent render encoder allocation");
    auto retained=persistent.render_encoder;
    [retained setRenderPipelineState:ps];[retained setDepthStencilState:state];
    [retained drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    // The draw path's same-target fast branch calls BatchCommand(q, true).
    Check(BatchCommand(q,true)==persistent.command&&persistent.render_encoder==retained&&
          persistent.current_render_target==color,"same-target draw lost persistent encoder");
    [retained drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    // A non-render command boundary must close the encoder before a later pass.
    Check(BatchCommand(q)==persistent.command&&!persistent.render_encoder&&
          !persistent.current_render_target,"command boundary retained render encoder");
    persistent.render_encoder=[persistent.command renderCommandEncoderWithDescriptor:pass];
    persistent.current_render_target=color;
    Check(persistent.render_encoder!=nil,"second persistent render encoder allocation");
    [persistent.render_encoder setRenderPipelineState:ps];
    [persistent.render_encoder setDepthStencilState:state];
    [persistent.render_encoder drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    auto submitted=persistent.command;
    Check(persistent.Flush(error),error);
    Check(!persistent.render_encoder&&!persistent.current_render_target,
          "submission boundary retained render encoder/target");
    Check(submitted.status==MTLCommandBufferStatusCompleted,"encoder boundary did not drain command buffer");
    std::vector<uint32_t> output;
    Check(ReadColor(dp,qp,cp,all,-1,true,output,error),error);
    for(auto word:output)Check(word==0x90203050,"persistent encoder GPU output mismatch");
  }
  // Exercise more batches than the three-slot asynchronous resource bank.
  // Prepare must wait before a bank slot is reused; Drain must complete every
  // outstanding command and leave the last GPU clear readable.
  {
    SubmissionBatch asynchronous;
    std::array<id<MTLCommandBuffer>,6> submitted{};
    for(unsigned i=0;i<submitted.size();++i){
      Check(asynchronous.Prepare(error),error);
      auto pass=[MTLRenderPassDescriptor renderPassDescriptor];
      pass.colorAttachments[0].texture=color;
      pass.colorAttachments[0].loadAction=MTLLoadActionClear;
      pass.colorAttachments[0].storeAction=MTLStoreActionStore;
      pass.colorAttachments[0].clearColor=MTLClearColorMake(i/5.0,0,0,1);
      asynchronous.command=[q commandBuffer];asynchronous.queue=q;
      auto encoder=[asynchronous.command renderCommandEncoderWithDescriptor:pass];
      Check(encoder!=nil,"async clear encoder allocation");[encoder endEncoding];
      submitted[i]=asynchronous.command;
      Check(asynchronous.Flush(error,true),error);
      Check(submitted[i].status!=MTLCommandBufferStatusNotEnqueued,
            "async batch was not committed");
    }
    Check(asynchronous.Drain(error),error);
    for(auto command:submitted)
      Check(command.status==MTLCommandBufferStatusCompleted,"Drain left async command incomplete");
    std::vector<uint32_t> output;
    Check(ReadColor(dp,qp,cp,all,-1,false,output,error),error);
    for(auto word:output)Check(word==0xff0000ff,"async resource-bank GPU output mismatch");
  }
 }
 std::cout<<"color resolve and partial-clear sample preservation passed\n";return 0;
}catch(const std::exception& e){std::cerr<<e.what()<<'\n';return 1;}
