// Executes NativeX's unchanged Vulkan depth/stencil packing shader.
#include "blit.h"
#include "EngineFactoryVk.h"
#include "RenderDevice.h"
#include "DeviceContext.h"
#include "Texture.h"
#include "TextureView.h"
#include "RefCntAutoPtr.hpp"
#include <filesystem>
#include <fstream>
#include <iostream>
#include <stdexcept>
using namespace Diligent;
int main(int argc,char** argv) try {
 if(argc!=2)throw std::runtime_error("usage: native_depth_vulkan_oracle <new directory>");
 std::filesystem::path dir=argv[1];if(!std::filesystem::create_directory(dir))throw std::runtime_error("directory exists");
 EngineVkCreateInfo ci;ci.EnableValidation=false;ci.Features.TextureSubresourceViews=DEVICE_FEATURE_STATE_ENABLED;
 RefCntAutoPtr<IRenderDevice> device;RefCntAutoPtr<IDeviceContext> ctx;
 GetEngineFactoryVk()->CreateDeviceAndContextsVk(ci,&device,&ctx);if(!device||!ctx)throw std::runtime_error("Vulkan unavailable");
 native_x_renderer::Blitter blit;if(!blit.Initialize(device))throw std::runtime_error("blitter init failed");
 TextureDesc dd;dd.Type=RESOURCE_DIM_TEX_2D;dd.Width=dd.Height=1;dd.Format=TEX_FORMAT_D32_FLOAT_S8X24_UINT;dd.BindFlags=BIND_DEPTH_STENCIL|BIND_SHADER_RESOURCE;
 RefCntAutoPtr<ITexture> depth;device->CreateTexture(dd,nullptr,&depth);
 TextureViewDesc sv;sv.ViewType=TEXTURE_VIEW_SHADER_RESOURCE;sv.Format=TEX_FORMAT_X32_TYPELESS_G8X24_UINT;
 RefCntAutoPtr<ITextureView> stencil;depth->CreateView(sv,&stencil);if(!stencil)throw std::runtime_error("stencil view failed");
 TextureDesc td=dd;td.Format=TEX_FORMAT_RGBA8_UNORM;td.BindFlags=BIND_RENDER_TARGET|BIND_SHADER_RESOURCE;
 RefCntAutoPtr<ITexture> packed;device->CreateTexture(td,nullptr,&packed);
 td.Usage=USAGE_STAGING;td.BindFlags=BIND_NONE;td.CPUAccessFlags=CPU_ACCESS_READ;
 RefCntAutoPtr<ITexture> read;device->CreateTexture(td,nullptr,&read);
 float values[]={0.f,1.f,0.5f,1.f/16777215.f,0.25f,0.99999994f,1.f};
 std::ofstream out(dir/"oracle.packed",std::ios::binary);
 for(unsigned i=0;i<7;++i){
  // Separate resources prevent retained attachment state from reusing a prior
  // completed readback pass as the next clear's attachment.
  depth.Release();stencil.Release();packed.Release();read.Release();
  dd.Width=i==6?1280:1;dd.Height=i==6?384:1;
  device->CreateTexture(dd,nullptr,&depth);depth->CreateView(sv,&stencil);
  TextureDesc target=dd;target.Format=TEX_FORMAT_RGBA8_UNORM;target.BindFlags=BIND_RENDER_TARGET|BIND_SHADER_RESOURCE;
  device->CreateTexture(target,nullptr,&packed);target.Usage=USAGE_STAGING;target.BindFlags=BIND_NONE;target.CPUAccessFlags=CPU_ACCESS_READ;device->CreateTexture(target,nullptr,&read);
  ctx->ClearDepthStencil(depth->GetDefaultView(TEXTURE_VIEW_DEPTH_STENCIL),CLEAR_DEPTH_FLAG|CLEAR_STENCIL_FLAG,values[i],i==6?0:0xA0+i,RESOURCE_STATE_TRANSITION_MODE_TRANSITION);
  native_x_renderer::Blitter::Options options;options.stencil=stencil;
  blit.Copy(ctx,depth->GetDefaultView(TEXTURE_VIEW_SHADER_RESOURCE),native_x_renderer::Blitter::Source::kDepthStencilPacked,{0,0,dd.Width,dd.Height},packed->GetDefaultView(TEXTURE_VIEW_RENDER_TARGET),{0,0,dd.Width,dd.Height},options);
  CopyTextureAttribs copy;copy.pSrcTexture=packed;copy.pDstTexture=read;copy.SrcTextureTransitionMode=copy.DstTextureTransitionMode=RESOURCE_STATE_TRANSITION_MODE_TRANSITION;ctx->CopyTexture(copy);ctx->WaitForIdle();
  MappedTextureSubresource map;ctx->MapTextureSubresource(read,0,0,MAP_READ,MAP_FLAG_NONE,nullptr,map);if(!map.pData)throw std::runtime_error("oracle readback failed");if(i==6){
   std::ofstream startup(dir/"startup.packed",std::ios::binary);
   for(unsigned y=0;y<dd.Height;++y)startup.write(static_cast<char*>(map.pData)+y*map.Stride,dd.Width*4);
  }else out.write(static_cast<char*>(map.pData),4);
  ctx->UnmapTextureSubresource(read,0,0);
 }
 std::cout<<"NativeX Vulkan packing shader executed on "<<device->GetAdapterInfo().Description<<'\n';return 0;
} catch(const std::exception& e){std::cerr<<e.what()<<'\n';return 1;}
