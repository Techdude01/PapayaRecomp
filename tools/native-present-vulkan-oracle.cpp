// Executes the active NativeX gamma and scaling pipelines, without changing them.
#include "blit.h"
#include "pass_targets.h"
#include "EngineFactoryVk.h"
#include "RenderDevice.h"
#include "DeviceContext.h"
#include "Texture.h"
#include "TextureView.h"
#include "RefCntAutoPtr.hpp"
#include <filesystem>
#include <fstream>
#include <iostream>
#include <vector>
#include <cstring>
#include <stdexcept>
using namespace Diligent;
static void Check(bool ok,const char* e){if(!ok)throw std::runtime_error(e);}
static std::vector<uint8_t> Read(const std::filesystem::path& p){std::ifstream f(p,std::ios::binary);Check(bool(f),"input missing");return {std::istreambuf_iterator<char>(f),{}};}
int main(int argc,char** argv)try{
 Check(argc==2,"usage: native_present_vulkan_oracle <present test directory>");std::filesystem::path dir=argv[1];
 EngineVkCreateInfo ci;ci.EnableValidation=false;
 RefCntAutoPtr<IRenderDevice> d;RefCntAutoPtr<IDeviceContext> c;GetEngineFactoryVk()->CreateDeviceAndContextsVk(ci,&d,&c);Check(d&&c,"Vulkan unavailable");
 auto texture=[&](unsigned w,unsigned h,TEXTURE_FORMAT fmt,BIND_FLAGS flags,const void* bytes=nullptr,size_t stride=0){TextureDesc td;td.Type=RESOURCE_DIM_TEX_2D;td.Width=w;td.Height=h;td.Format=fmt;td.BindFlags=flags;TextureSubResData sub;sub.pData=bytes;sub.Stride=stride;TextureData data;data.pSubResources=&sub;data.NumSubresources=1;RefCntAutoPtr<ITexture> t;d->CreateTexture(td,bytes?&data:nullptr,&t);Check(t!=nullptr,"texture allocation");return t;};
 auto source=Read(dir/"source.rgba"),table=Read(dir/"gamma.bin");Check(source.size()==256&&table.size()==1024,"input dimensions");
 auto input=texture(8,8,TEX_FORMAT_RGBA8_UNORM,BIND_SHADER_RESOURCE,source.data(),32);
 std::vector<uint8_t> ramp_data(4096,0);std::memcpy(ramp_data.data(),table.data(),1024);
 auto ramp=texture(256,4,TEX_FORMAT_R32_UINT,BIND_SHADER_RESOURCE,ramp_data.data(),1024);
 auto linear=texture(8,8,TEX_FORMAT_RGBA16_FLOAT,BIND_RENDER_TARGET|BIND_SHADER_RESOURCE);
 native_x_renderer::Blitter blit;Check(blit.Initialize(d),"NativeX blitter init");
 native_x_renderer::Blitter::Options options;options.swizzle=0x60a;options.ramp=ramp->GetDefaultView(TEXTURE_VIEW_SHADER_RESOURCE);
 blit.Copy(c,input->GetDefaultView(TEXTURE_VIEW_SHADER_RESOURCE),native_x_renderer::Blitter::Source::kColorGamma,{0,0,8,8},linear->GetDefaultView(TEXTURE_VIEW_RENDER_TARGET),{0,0,8,8},options);
 for(auto [w,h]:{std::pair{8u,8u},{19u,13u}}){
  auto output=texture(w,h,TEX_FORMAT_RGBA8_UNORM,BIND_RENDER_TARGET|BIND_SHADER_RESOURCE);auto rt=output->GetDefaultView(TEXTURE_VIEW_RENDER_TARGET);float black[4]={0,0,0,1};c->SetRenderTargets(1,&rt,nullptr,RESOURCE_STATE_TRANSITION_MODE_TRANSITION);c->ClearRenderTarget(rt,black,RESOURCE_STATE_TRANSITION_MODE_TRANSITION);
  // Same integer letterbox as ComposePicture for an 8x8 front.
  blit.Copy(c,linear->GetDefaultView(TEXTURE_VIEW_SHADER_RESOURCE),native_x_renderer::Blitter::Source::kColorScaled,{0,0,8,8},rt,{int32_t((w-h)/2),0,h,h},{});
  TextureDesc td=output->GetDesc();td.Usage=USAGE_STAGING;td.BindFlags=BIND_NONE;td.CPUAccessFlags=CPU_ACCESS_READ;RefCntAutoPtr<ITexture> read;d->CreateTexture(td,nullptr,&read);
  CopyTextureAttribs cp;cp.pSrcTexture=output;cp.pDstTexture=read;cp.SrcTextureTransitionMode=cp.DstTextureTransitionMode=RESOURCE_STATE_TRANSITION_MODE_TRANSITION;c->CopyTexture(cp);c->WaitForIdle();MappedTextureSubresource map;c->MapTextureSubresource(read,0,0,MAP_READ,MAP_FLAG_NONE,nullptr,map);Check(map.pData!=nullptr,"readback missing");
  auto expected=Read(dir/(std::to_string(w)+"x"+std::to_string(h)+".bgra"));Check(expected.size()==w*h*4,"CPU composition size");std::vector<uint8_t> bgra(expected.size());unsigned max_error=0,mismatches=0;
  for(unsigned y=0;y<h;++y)for(unsigned x=0;x<w;++x)for(unsigned ch=0;ch<4;++ch){unsigned at=(y*w+x)*4+ch;auto p=static_cast<uint8_t*>(map.pData)+y*map.Stride+x*4;bgra[at]=p[ch<3?2-ch:ch];unsigned delta=unsigned(std::abs(int(bgra[at])-int(expected[at])));max_error=std::max(max_error,delta);mismatches+=delta!=0;}
  c->UnmapTextureSubresource(read,0,0);native_x_renderer::pass_targets::Unbind(c);
  std::ofstream(dir/("vulkan-"+std::to_string(w)+"x"+std::to_string(h)+".bgra"),std::ios::binary).write(reinterpret_cast<const char*>(bgra.data()),bgra.size());
  std::cout<<w<<'x'<<h<<" differing channels="<<mismatches<<" max error="<<max_error<<'\n';Check(max_error<=1,"NativeX Vulkan composition differs by more than UNORM rounding");if(w==8)Check(max_error==0,"unscaled NativeX Vulkan differs");
 }
 return 0;
}catch(const std::exception& e){std::cerr<<e.what()<<'\n';return 1;}
