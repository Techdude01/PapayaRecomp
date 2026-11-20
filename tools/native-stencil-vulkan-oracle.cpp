// Independent Vulkan execution of the same captured guest VS and inline bytes.
// Translation, system constants and fixed-function state follow active NativeX.
#include "spirv_patch.h"
#include "blit.h"
#include "pass_targets.h"
#include <rex/graphics/pipeline/shader/spirv_translator.h>
#include <rex/graphics/pipeline/shader/spirv.h>
#include <rex/graphics/util/draw.h>
#include <rex/graphics/registers.h>
#include <rex/string/buffer.h>
#include "EngineFactoryVk.h"
#include "RenderDevice.h"
#include "DeviceContext.h"
#include "Texture.h"
#include "TextureView.h"
#include "Shader.h"
#include "PipelineState.h"
#include "Buffer.h"
#include "BufferView.h"
#include "RefCntAutoPtr.hpp"
#include <nlohmann/json.hpp>
#include <xxhash.h>
#include <fstream>
#include <filesystem>
#include <iostream>
#include <cstring>
#include <stdexcept>
using namespace Diligent;
using Json=nlohmann::json;
namespace rg=rex::graphics;namespace x=rg::xenos;
static void Check(bool b,const std::string& e){if(!b)throw std::runtime_error(e);}
static std::vector<uint8_t> Read(const std::filesystem::path& p){std::ifstream f(p,std::ios::binary);Check(bool(f),"missing "+p.string());return {std::istreambuf_iterator<char>(f),{}};}
int main(int argc,char** argv)try{
 Check(argc==4,"usage: native_stencil_vulkan_oracle <draw-input directory> <Metal test directory> <new output directory>");
 std::filesystem::path input=argv[1],metal=argv[2],out=argv[3];Check(std::filesystem::create_directory(out),"new output required");
 auto meta=Json::parse(std::ifstream(input/"inputs.json"));auto regs=std::make_unique<rg::RegisterFile>();auto rb=Read(input/"registers.bin");Check(rb.size()==sizeof(regs->values),"register size");std::memcpy(regs->values,rb.data(),rb.size());
 auto vb=Read(input/"vertex.ucode.be");std::vector<uint32_t> words(vb.size()/4);std::memcpy(words.data(),vb.data(),vb.size());
 uint64_t hash=XXH3_64bits(vb.data(),vb.size());Check(hash==meta["vertex_hash"],"guest VS identity mismatch");
 rg::SpirvShader vs(x::ShaderType::kVertex,hash,words.data(),words.size());rex::string::StringBuffer disasm;vs.AnalyzeUcode(disasm);
 Check(vs.is_ucode_analyzed()&&!vs.memexport_eM_written(),"VS analysis/memexport");
 using S=rg::SpirvShaderTranslator;S::Features features(false);features.spirv_version=spv::Spv_1_5;features.max_storage_buffer_range=UINT32_MAX;features.full_draw_index_uint32=true;features.image_view_format_swizzle=false;
 S translator(features,true,true,false);translator.SetFractionalResolutionScale(1,1);
 S::Modification modification(translator.GetDefaultVertexShaderModification(vs.GetDynamicAddressableRegisterCount(regs->Get<rg::reg::SQ_PROGRAM_CNTL>().vs_num_reg)));
 modification.vertex.interpolator_mask=0;modification.vertex.point_ps_ucp_mode=regs->Get<rg::reg::PA_CL_CLIP_CNTL>().ps_ucp_mode;
 auto* translation=vs.GetOrCreateTranslation(modification.value);Check(translator.TranslateAnalyzedShader(*translation)&&translation->is_valid(),"guest VS SPIR-V translation");
 Check(vs.constant_register_map().float_count==0&&vs.GetTextureBindingsAfterTranslation().empty()&&vs.GetSamplerBindingsAfterTranslation().empty(),"VS resource contract changed");
 const auto& raw=translation->translated_binary();auto spv=native_x_renderer::spirv::PrepareForDiligent(reinterpret_cast<const uint32_t*>(raw.data()),raw.size()/4);
 std::ofstream(out/"vertex.spv",std::ios::binary).write(reinterpret_cast<const char*>(spv.data()),spv.size()*4);
 auto depth=rg::draw_util::GetNormalizedDepthControl(*regs);auto masks=regs->Get<rg::reg::RB_STENCILREFMASK>();auto mode=regs->Get<rg::reg::PA_SU_SC_MODE_CNTL>();
 Check(regs->Get<rg::reg::RB_MODECONTROL>().edram_mode==x::EdramMode::kDepthOnly&&!depth.z_enable&&depth.stencil_enable&&!depth.backface_enable,"not stencil-only");
 rg::draw_util::ViewportInfo vp;rg::draw_util::GetHostViewportInfo(*regs,1,1,true,16384,16384,true,depth,false,false,false,vp);rg::draw_util::Scissor sc;rg::draw_util::GetScissor(*regs,sc);
 S::SystemConstants system{};auto vte=regs->Get<rg::reg::PA_CL_VTE_CNTL>();system.flags=S::kSysFlag_PrimitivePolygonal;
 if(vte.vtx_xy_fmt)system.flags|=S::kSysFlag_XYDividedByW;if(vte.vtx_z_fmt)system.flags|=S::kSysFlag_ZDividedByW;if(vte.vtx_w0_fmt)system.flags|=S::kSysFlag_WNotReciprocal;
 system.vertex_index_endian=x::Endian::kNone;system.vertex_base_index=regs->Get<int32_t>(rg::XE_GPU_REG_VGT_INDX_OFFSET);
 system.vertex_index_min=(*regs)[rg::XE_GPU_REG_VGT_MIN_VTX_INDX];system.vertex_index_max=(*regs)[rg::XE_GPU_REG_VGT_MAX_VTX_INDX];
 system.tessellation_factor_range_min=regs->Get<float>(rg::XE_GPU_REG_VGT_HOS_MIN_TESS_LEVEL)+1;system.tessellation_factor_range_max=regs->Get<float>(rg::XE_GPU_REG_VGT_HOS_MAX_TESS_LEVEL)+1;
 for(unsigned i=0;i<3;++i){system.ndc_scale[i]=vp.ndc_scale[i];system.ndc_offset[i]=vp.ndc_offset[i];}
 std::vector<uint8_t> memory(512u<<20,0);for(auto& copy:meta["copies"]){auto b=Read(input/copy["file"].get<std::string>());uint32_t a=copy["address"].get<uint32_t>()&0x1fffffff;Check(uint64_t(a)+b.size()<=memory.size(),"inline bounds");std::memcpy(memory.data()+a,b.data(),b.size());}
 EngineVkCreateInfo ci;ci.EnableValidation=false;ci.Features.TextureSubresourceViews=DEVICE_FEATURE_STATE_ENABLED;
 RefCntAutoPtr<IRenderDevice> d;RefCntAutoPtr<IDeviceContext> c;GetEngineFactoryVk()->CreateDeviceAndContextsVk(ci,&d,&c);Check(d&&c,"Vulkan unavailable");
 ShaderCreateInfo si;si.Desc.ShaderType=SHADER_TYPE_VERTEX;si.Desc.Name="authentic stencil VS";si.Desc.UseCombinedTextureSamplers=false;si.ByteCode=spv.data();si.ByteCodeSize=spv.size()*4;si.EntryPoint="main";RefCntAutoPtr<IShader> host;d->CreateShader(si,&host);Check(host!=nullptr,"guest VS creation");
 auto buffer=[&](const char* name,const void* data,size_t size,bool storage){BufferDesc b;b.Name=name;b.Size=size;b.Usage=USAGE_IMMUTABLE;b.BindFlags=storage?BIND_SHADER_RESOURCE:BIND_UNIFORM_BUFFER;if(storage){b.Mode=BUFFER_MODE_STRUCTURED;b.ElementByteStride=4;}BufferData bd{data,size};RefCntAutoPtr<IBuffer> result;d->CreateBuffer(b,&bd,&result);Check(result!=nullptr,"buffer allocation");return result;};
 uint32_t unused[4]={};auto shared=buffer("XeSharedMemory",memory.data(),memory.size(),true);auto constants=buffer("XeSystemConstants",&system,sizeof(system),false);
 auto floats=buffer("XeFloatConstants",unused,sizeof(unused),false);auto bools=buffer("XeBoolLoopConstants",&(*regs)[rg::XE_GPU_REG_SHADER_CONSTANT_BOOL_000_031],160,false);
 auto fetch=buffer("XeFetchConstants",&(*regs)[rg::XE_GPU_REG_SHADER_CONSTANT_FETCH_00_0],768,false);
 constexpr auto needed=BIND_DEPTH_STENCIL|BIND_SHADER_RESOURCE;bool d24=(d->GetTextureFormatInfoExt(TEX_FORMAT_D24_UNORM_S8_UINT).BindFlags&needed)==needed;
 auto format=d24?TEX_FORMAT_D24_UNORM_S8_UINT:TEX_FORMAT_D32_FLOAT_S8X24_UINT;
 TextureDesc td;td.Name="stencil-only oracle depth";td.Type=RESOURCE_DIM_TEX_2D;td.Width=td.Height=1024;td.Format=format;td.BindFlags=needed;RefCntAutoPtr<ITexture> target;d->CreateTexture(td,nullptr,&target);Check(target!=nullptr,"depth target");
 GraphicsPipelineStateCreateInfo pi;pi.PSODesc.PipelineType=PIPELINE_TYPE_GRAPHICS;pi.PSODesc.ResourceLayout.DefaultVariableType=SHADER_RESOURCE_VARIABLE_TYPE_STATIC;pi.pVS=host;pi.pPS=nullptr;
 auto& g=pi.GraphicsPipeline;g.NumRenderTargets=0;g.DSVFormat=format;g.PrimitiveTopology=PRIMITIVE_TOPOLOGY_TRIANGLE_LIST;g.RasterizerDesc.CullMode=mode.cull_front?CULL_MODE_FRONT:mode.cull_back?CULL_MODE_BACK:CULL_MODE_NONE;g.RasterizerDesc.FrontCounterClockwise=!mode.face;g.RasterizerDesc.ScissorEnable=true;
 g.DepthStencilDesc.DepthEnable=depth.z_enable;g.DepthStencilDesc.DepthWriteEnable=depth.z_enable&&depth.z_write_enable;g.DepthStencilDesc.DepthFunc=COMPARISON_FUNC_ALWAYS;g.DepthStencilDesc.StencilEnable=true;g.DepthStencilDesc.StencilReadMask=masks.stencilmask;g.DepthStencilDesc.StencilWriteMask=masks.stencilwritemask;
 auto& front=g.DepthStencilDesc.FrontFace;front.StencilFailOp=STENCIL_OP(uint32_t(depth.stencilfail)+1);front.StencilDepthFailOp=STENCIL_OP(uint32_t(depth.stencilzfail)+1);front.StencilPassOp=STENCIL_OP(uint32_t(depth.stencilzpass)+1);front.StencilFunc=COMPARISON_FUNCTION(uint32_t(depth.stencilfunc)+1);g.DepthStencilDesc.BackFace=front;
 RefCntAutoPtr<IPipelineState> pipeline;d->CreateGraphicsPipelineState(pi,&pipeline);Check(pipeline!=nullptr,"stencil pipeline");
 auto bind=[&](const char* name,IDeviceObject* object,bool required){auto* variable=pipeline->GetStaticVariableByName(SHADER_TYPE_VERTEX,name);Check(variable||!required,std::string("missing shader resource ")+name);if(variable)variable->Set(object);};
 bind("XeSharedMemory",shared->GetDefaultView(BUFFER_VIEW_SHADER_RESOURCE),true);bind("XeSystemConstants",constants,true);bind("XeFloatConstants",floats,false);bind("XeBoolLoopConstants",bools,false);bind("XeFetchConstants",fetch,true);
 RefCntAutoPtr<IShaderResourceBinding> bindings;pipeline->CreateShaderResourceBinding(&bindings,true);
 native_x_renderer::Blitter blit;Check(blit.Initialize(d),"active NativeX blitter");
 TextureViewDesc sv;sv.ViewType=TEXTURE_VIEW_SHADER_RESOURCE;sv.Format=d24?TEX_FORMAT_X24_TYPELESS_G8_UINT:TEX_FORMAT_X32_TYPELESS_G8X24_UINT;RefCntAutoPtr<ITextureView> stencil;target->CreateView(sv,&stencil);Check(stencil!=nullptr,"stencil SRV");
 auto readback=[&](){TextureDesc od;od.Type=RESOURCE_DIM_TEX_2D;od.Width=od.Height=1024;od.Format=TEX_FORMAT_RGBA8_UNORM;od.BindFlags=BIND_RENDER_TARGET|BIND_SHADER_RESOURCE;RefCntAutoPtr<ITexture> output;d->CreateTexture(od,nullptr,&output);native_x_renderer::Blitter::Options opts;opts.stencil=stencil;
  blit.Copy(c,target->GetDefaultView(TEXTURE_VIEW_SHADER_RESOURCE),native_x_renderer::Blitter::Source::kDepthStencilPacked,{0,0,1024,1024},output->GetDefaultView(TEXTURE_VIEW_RENDER_TARGET),{0,0,1024,1024},opts);
  od.Usage=USAGE_STAGING;od.BindFlags=BIND_NONE;od.CPUAccessFlags=CPU_ACCESS_READ;RefCntAutoPtr<ITexture> read;d->CreateTexture(od,nullptr,&read);CopyTextureAttribs copy;copy.pSrcTexture=output;copy.pDstTexture=read;copy.SrcTextureTransitionMode=copy.DstTextureTransitionMode=RESOURCE_STATE_TRANSITION_MODE_TRANSITION;c->CopyTexture(copy);c->WaitForIdle();MappedTextureSubresource map;c->MapTextureSubresource(read,0,0,MAP_READ,MAP_FLAG_NONE,nullptr,map);Check(map.pData!=nullptr,"packed readback");std::vector<uint8_t> bytes(1024*1024*4);for(unsigned y=0;y<1024;++y)std::memcpy(bytes.data()+y*4096,static_cast<uint8_t*>(map.pData)+y*map.Stride,4096);c->UnmapTextureSubresource(read,0,0);native_x_renderer::pass_targets::Unbind(c);return bytes;};
 Json results=Json::array();
 for(unsigned ref:{0u,0xa7u}){
  auto* view=target->GetDefaultView(TEXTURE_VIEW_DEPTH_STENCIL);native_x_renderer::pass_targets::Set(c,0,nullptr,view);
  c->ClearDepthStencil(view,CLEAR_DEPTH_FLAG|CLEAR_STENCIL_FLAG,1.0f,0x5a,RESOURCE_STATE_TRANSITION_MODE_TRANSITION);
  c->SetPipelineState(pipeline);c->CommitShaderResources(bindings,RESOURCE_STATE_TRANSITION_MODE_TRANSITION);c->SetStencilRef(ref);
  Viewport viewport{float(vp.xy_offset[0]),float(vp.xy_offset[1]),float(vp.xy_extent[0]),float(vp.xy_extent[1]),vp.z_min,vp.z_max};Rect rect{int(sc.offset[0]),int(sc.offset[1]),int(sc.offset[0]+sc.extent[0]),int(sc.offset[1]+sc.extent[1])};c->SetViewports(1,&viewport,0,0);c->SetScissorRects(1,&rect,0,0);
  DrawAttribs draw;draw.NumVertices=3;c->Draw(draw);auto actual=readback();auto expected=Read(metal/(ref?"reference-a7":"pattern")/"draw-1/target-after.packed");Check(actual.size()==expected.size(),"packed dimensions");
  std::ofstream(out/(ref?"reference-a7.packed":"reference-0.packed"),std::ios::binary).write(reinterpret_cast<const char*>(actual.data()),actual.size());
  size_t mismatch=0;for(size_t i=0;i<actual.size();++i)mismatch+=actual[i]!=expected[i];results.push_back({{"reference",ref},{"different_bytes",mismatch}});Check(mismatch==0,"authentic Vulkan/Metal stencil/depth mismatch: "+std::to_string(mismatch));
 }
 std::ofstream(out/"comparison.json")<<Json({{"depth_format",d24?"D24_UNORM_S8":"D32_FLOAT_S8 fallback (NativeX policy)"},{"vertex_hash",hash},{"vertex_modification",modification.value},{"pixel_stage",false},{"results",results}}).dump(2);
 std::cout<<"Authentic guest VS Vulkan stencil oracle matches Metal exactly for references 0 and A7\n";return 0;
}catch(const std::exception& e){std::cerr<<e.what()<<'\n';return 1;}
