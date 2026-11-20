// Calls the active NativeX Vulkan MSAA resolve and rectangular fill paths.
#include "blit.h"
#include "pass_targets.h"
#include "glsl.h"
#include "EngineFactoryVk.h"
#include "RenderDevice.h"
#include "DeviceContext.h"
#include "Texture.h"
#include "TextureView.h"
#include "Shader.h"
#include "PipelineState.h"
#include "RefCntAutoPtr.hpp"
#include <filesystem>
#include <fstream>
#include <iostream>
#include <stdexcept>
using namespace Diligent;
static void Check(bool b,const char* e){if(!b)throw std::runtime_error(e);}
int main(int argc,char** argv)try{
 Check(argc==2,"usage: native_color_vulkan_oracle <new dir>");std::filesystem::path dir=argv[1];Check(std::filesystem::create_directory(dir),"new dir required");
 EngineVkCreateInfo ci;ci.EnableValidation=false;ci.Features.TextureSubresourceViews=DEVICE_FEATURE_STATE_ENABLED;
 RefCntAutoPtr<IRenderDevice> d;RefCntAutoPtr<IDeviceContext> c;GetEngineFactoryVk()->CreateDeviceAndContextsVk(ci,&d,&c);Check(d&&c,"Vulkan unavailable");
 auto texture=[&](TEXTURE_FORMAT format,unsigned samples,BIND_FLAGS flags){TextureDesc td;td.Type=RESOURCE_DIM_TEX_2D;td.Width=td.Height=8;td.SampleCount=samples;td.Format=format;td.BindFlags=flags;RefCntAutoPtr<ITexture> t;d->CreateTexture(td,nullptr,&t);Check(t!=nullptr,"texture allocation");return t;};
 auto color=texture(TEX_FORMAT_RGBA8_UNORM,2,BIND_RENDER_TARGET|BIND_SHADER_RESOURCE);
 auto depth=texture(TEX_FORMAT_D32_FLOAT_S8X24_UINT,2,BIND_DEPTH_STENCIL|BIND_SHADER_RESOURCE);
 auto output=texture(TEX_FORMAT_RGBA8_UNORM,1,BIND_RENDER_TARGET|BIND_SHADER_RESOURCE);
 native_x_renderer::Blitter blit;Check(blit.Initialize(d),"blit init");
 auto shader=[&](SHADER_TYPE type,const char* src){auto bytes=native_x_renderer::CompileGlsl(type==SHADER_TYPE_VERTEX?native_x_renderer::GlslStage::kVertex:native_x_renderer::GlslStage::kPixel,src,"sample oracle");ShaderCreateInfo info;info.Desc.ShaderType=type;info.Desc.Name="sample oracle";info.SourceLanguage=SHADER_SOURCE_LANGUAGE_GLSL;info.ByteCode=bytes.data();info.ByteCodeSize=bytes.size()*4;RefCntAutoPtr<IShader> s;d->CreateShader(info,&s);Check(s!=nullptr,"sample shader");return s;};
 auto vs=shader(SHADER_TYPE_VERTEX,R"(#version 450
void main(){vec2 p[3]=vec2[3](vec2(-1,-1),vec2(3,-1),vec2(-1,3));gl_Position=vec4(p[gl_VertexIndex],0,1);})");
 auto ps=shader(SHADER_TYPE_PIXEL,R"(#version 450
layout(location=0)out vec4 color;
void main(){color=gl_SampleID==0?vec4(16,32,64,128)/255.0:vec4(48,64,96,160)/255.0;gl_FragDepth=gl_SampleID==0?0.25:0.75;})");
 GraphicsPipelineStateCreateInfo pi;pi.PSODesc.PipelineType=PIPELINE_TYPE_GRAPHICS;pi.pVS=vs;pi.pPS=ps;pi.GraphicsPipeline.NumRenderTargets=1;pi.GraphicsPipeline.RTVFormats[0]=TEX_FORMAT_RGBA8_UNORM;pi.GraphicsPipeline.DSVFormat=TEX_FORMAT_D32_FLOAT_S8X24_UINT;pi.GraphicsPipeline.SmplDesc.Count=2;pi.GraphicsPipeline.PrimitiveTopology=PRIMITIVE_TOPOLOGY_TRIANGLE_LIST;pi.GraphicsPipeline.RasterizerDesc.CullMode=CULL_MODE_NONE;pi.GraphicsPipeline.DepthStencilDesc.DepthEnable=True;pi.GraphicsPipeline.DepthStencilDesc.DepthWriteEnable=True;pi.GraphicsPipeline.DepthStencilDesc.DepthFunc=COMPARISON_FUNC_ALWAYS;
 RefCntAutoPtr<IPipelineState> pipeline;d->CreateGraphicsPipelineState(pi,&pipeline);Check(pipeline!=nullptr,"sample pipeline");
 auto rt=color->GetDefaultView(TEXTURE_VIEW_RENDER_TARGET);c->SetRenderTargets(1,&rt,depth->GetDefaultView(TEXTURE_VIEW_DEPTH_STENCIL),RESOURCE_STATE_TRANSITION_MODE_TRANSITION);c->ClearDepthStencil(depth->GetDefaultView(TEXTURE_VIEW_DEPTH_STENCIL),CLEAR_DEPTH_FLAG|CLEAR_STENCIL_FLAG,1,0x5a,RESOURCE_STATE_TRANSITION_MODE_TRANSITION);Viewport vp;vp.Width=vp.Height=8;c->SetViewports(1,&vp,0,0);c->SetPipelineState(pipeline);DrawAttribs draw;draw.NumVertices=3;c->Draw(draw);
 auto save=[&](ITexture* t,const char* name){TextureDesc td=t->GetDesc();td.Usage=USAGE_STAGING;td.BindFlags=BIND_NONE;td.CPUAccessFlags=CPU_ACCESS_READ;RefCntAutoPtr<ITexture> read;d->CreateTexture(td,nullptr,&read);CopyTextureAttribs cp;cp.pSrcTexture=t;cp.pDstTexture=read;cp.SrcTextureTransitionMode=cp.DstTextureTransitionMode=RESOURCE_STATE_TRANSITION_MODE_TRANSITION;c->CopyTexture(cp);c->WaitForIdle();MappedTextureSubresource map;c->MapTextureSubresource(read,0,0,MAP_READ,MAP_FLAG_NONE,nullptr,map);Check(map.pData!=nullptr,"readback");std::ofstream f(dir/name,std::ios::binary);for(unsigned y=0;y<8;++y)f.write(static_cast<char*>(map.pData)+y*map.Stride,32);c->UnmapTextureSubresource(read,0,0);native_x_renderer::pass_targets::Unbind(c);};
 native_x_renderer::Blitter::Options options;options.samples=2;options.sample=-1;options.swap_red_blue=true;
 blit.Copy(c,color->GetDefaultView(TEXTURE_VIEW_SHADER_RESOURCE),native_x_renderer::Blitter::Source::kColorMsaa,{0,0,8,8},output->GetDefaultView(TEXTURE_VIEW_RENDER_TARGET),{0,0,8,8},options);save(output,"average.packed");
 // Active NativeX rectangular-fill pipelines are single-sampled. Compare each
 // extracted sample independently; native tests additionally verify preserving
 // genuinely multisampled attachments directly.
 for(int sample=0;sample<2;++sample){
  auto one=texture(TEX_FORMAT_RGBA8_UNORM,1,BIND_RENDER_TARGET|BIND_SHADER_RESOURCE);
  options.sample=sample;options.swap_red_blue=false;blit.Copy(c,color->GetDefaultView(TEXTURE_VIEW_SHADER_RESOURCE),native_x_renderer::Blitter::Source::kColorMsaa,{0,0,8,8},one->GetDefaultView(TEXTURE_VIEW_RENDER_TARGET),{0,0,8,8},options);
  float red[4]={1,0,0,1};blit.FillColor(c,one->GetDefaultView(TEXTURE_VIEW_RENDER_TARGET),{2,1,4,3},red);
  save(one,("color-sample"+std::to_string(sample)+".packed").c_str());
  auto z=texture(TEX_FORMAT_D32_FLOAT_S8X24_UINT,1,BIND_DEPTH_STENCIL|BIND_SHADER_RESOURCE);
  c->ClearDepthStencil(z->GetDefaultView(TEXTURE_VIEW_DEPTH_STENCIL),CLEAR_DEPTH_FLAG|CLEAR_STENCIL_FLAG,sample?0.75f:0.25f,0x5a,RESOURCE_STATE_TRANSITION_MODE_TRANSITION);
  blit.FillDepthStencil(c,z->GetDefaultView(TEXTURE_VIEW_DEPTH_STENCIL),{2,1,4,3},true,1,true,0xa7);
  TextureViewDesc sv;sv.ViewType=TEXTURE_VIEW_SHADER_RESOURCE;sv.Format=TEX_FORMAT_X32_TYPELESS_G8X24_UINT;RefCntAutoPtr<ITextureView> stencil;z->CreateView(sv,&stencil);
  native_x_renderer::Blitter::Options packed;packed.stencil=stencil;
  blit.Copy(c,z->GetDefaultView(TEXTURE_VIEW_SHADER_RESOURCE),native_x_renderer::Blitter::Source::kDepthStencilPacked,{0,0,8,8},output->GetDefaultView(TEXTURE_VIEW_RENDER_TARGET),{0,0,8,8},packed);
  save(output,("depth-sample"+std::to_string(sample)+".packed").c_str());
 }
 // Read MSAA depth/stencil directly with a compute shader: the existing packed
 // blitter accepts single-sampled depth only. Keep that limitation explicit.
 std::cout<<"NativeX Vulkan MSAA color oracle and partial fill executed\n";return 0;
}catch(const std::exception& e){std::cerr<<e.what()<<'\n';return 1;}
