// Coverage-only oracle: authentic guest VS, no fragment shader, depth-only
// target, occlusion query. This does not claim fragment/color fidelity.
#include "spirv_patch.h"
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
#include "Query.h"
#include "RefCntAutoPtr.hpp"
#include <nlohmann/json.hpp>
#include <xxhash.h>
#include <fstream>
#include <filesystem>
#include <iostream>
#include <cstring>
#include <stdexcept>
using namespace Diligent;
using Json = nlohmann::json;
namespace rg = rex::graphics;
namespace x = rg::xenos;
static void Check(bool b, const std::string& e) { if (!b) throw std::runtime_error(e); }
static std::vector<uint8_t> Read(const std::filesystem::path& p) {
  std::ifstream f(p,std::ios::binary); Check(bool(f),"missing "+p.string());
  return {std::istreambuf_iterator<char>(f),{}};
}
int main(int argc,char** argv) try {
  Check(argc==3,"usage: native_coverage_vulkan_oracle <draw-input directory> <new output>");
  std::filesystem::path input=argv[1],out=argv[2]; Check(std::filesystem::create_directory(out),"new output required");
  auto meta=Json::parse(std::ifstream(input/"inputs.json"));
  auto regs=std::make_unique<rg::RegisterFile>(); auto rb=Read(input/"registers.bin");
  Check(rb.size()==sizeof(regs->values),"register size"); std::memcpy(regs->values,rb.data(),rb.size());
  auto vb=Read(input/"vertex.ucode.be"); std::vector<uint32_t> words(vb.size()/4); std::memcpy(words.data(),vb.data(),vb.size());
  uint64_t hash=XXH3_64bits(vb.data(),vb.size()); Check(hash==meta["vertex_hash"],"VS identity mismatch");
  rg::SpirvShader vs(x::ShaderType::kVertex,hash,words.data(),words.size()); rex::string::StringBuffer disasm; vs.AnalyzeUcode(disasm);
  Check(vs.is_ucode_analyzed()&&!vs.memexport_eM_written(),"VS analysis/memexport");
  using S=rg::SpirvShaderTranslator;
  S::Features features(false); features.spirv_version=spv::Spv_1_5; features.max_storage_buffer_range=UINT32_MAX; features.full_draw_index_uint32=true; features.image_view_format_swizzle=false;
  S translator(features,true,true,false); translator.SetFractionalResolutionScale(1,1);
  S::Modification modification(translator.GetDefaultVertexShaderModification(vs.GetDynamicAddressableRegisterCount(regs->Get<rg::reg::SQ_PROGRAM_CNTL>().vs_num_reg)));
  modification.vertex.interpolator_mask=0; modification.vertex.point_ps_ucp_mode=regs->Get<rg::reg::PA_CL_CLIP_CNTL>().ps_ucp_mode;
  auto* translation=vs.GetOrCreateTranslation(modification.value);
  Check(translator.TranslateAnalyzedShader(*translation)&&translation->is_valid(),"VS translation");
  Check(vs.GetTextureBindingsAfterTranslation().empty()&&vs.GetSamplerBindingsAfterTranslation().empty(),"VS texture resources unsupported");
  const auto& raw=translation->translated_binary(); auto spv=native_x_renderer::spirv::PrepareForDiligent(reinterpret_cast<const uint32_t*>(raw.data()),raw.size()/4);
  std::ofstream(out/"vertex.spv",std::ios::binary).write(reinterpret_cast<const char*>(spv.data()),spv.size()*4);
  auto depth=rg::draw_util::GetNormalizedDepthControl(*regs); auto mode=regs->Get<rg::reg::PA_SU_SC_MODE_CNTL>();
  rg::draw_util::ViewportInfo vp; rg::draw_util::GetHostViewportInfo(*regs,1,1,true,16384,16384,true,depth,false,false,false,vp);
  rg::draw_util::Scissor sc; rg::draw_util::GetScissor(*regs,sc);
  S::SystemConstants system{}; auto vte=regs->Get<rg::reg::PA_CL_VTE_CNTL>(); system.flags=S::kSysFlag_PrimitivePolygonal;
  if(vte.vtx_xy_fmt)system.flags|=S::kSysFlag_XYDividedByW;
  if(vte.vtx_z_fmt)system.flags|=S::kSysFlag_ZDividedByW;
  if(vte.vtx_w0_fmt)system.flags|=S::kSysFlag_WNotReciprocal;
  system.vertex_index_endian=x::Endian::kNone; system.vertex_base_index=regs->Get<int32_t>(rg::XE_GPU_REG_VGT_INDX_OFFSET);
  system.vertex_index_min=(*regs)[rg::XE_GPU_REG_VGT_MIN_VTX_INDX]; system.vertex_index_max=(*regs)[rg::XE_GPU_REG_VGT_MAX_VTX_INDX];
  system.tessellation_factor_range_min=regs->Get<float>(rg::XE_GPU_REG_VGT_HOS_MIN_TESS_LEVEL)+1;
  system.tessellation_factor_range_max=regs->Get<float>(rg::XE_GPU_REG_VGT_HOS_MAX_TESS_LEVEL)+1;
  for(unsigned i=0;i<3;++i){system.ndc_scale[i]=vp.ndc_scale[i];system.ndc_offset[i]=vp.ndc_offset[i];}
  std::vector<uint8_t> memory(512u<<20,0);
  for(auto& copy:meta["copies"]){auto b=Read(input/copy["file"].get<std::string>());uint32_t a=copy["address"].get<uint32_t>()&0x1fffffff;Check(uint64_t(a)+b.size()<=memory.size(),"inline bounds");std::memcpy(memory.data()+a,b.data(),b.size());}
  const auto captured_draw=input.parent_path()/("draw-"+std::to_string(meta.at("sequence").get<uint32_t>()));
  if(std::filesystem::exists(captured_draw/"vertex-fetches.json")){
    auto ranges=Json::parse(std::ifstream(captured_draw/"vertex-fetches.json"));
    for(const auto& range:ranges){auto b=Read(captured_draw/range.at("file").get<std::string>());uint32_t a=range.at("address");Check(uint64_t(a)+b.size()<=memory.size(),"vertex range bounds");std::memcpy(memory.data()+a,b.data(),b.size());}
  }
  auto draw_init=regs->Get<rg::reg::VGT_DRAW_INITIATOR>();
  const bool auto_quads=draw_init.prim_type==x::PrimitiveType::kQuadList && draw_init.source_select==x::SourceSelect::kAutoIndex;
  const bool indexed=draw_init.source_select==x::SourceSelect::kDMA || auto_quads;
  std::vector<uint8_t> index_bytes;
  if(auto_quads){
    Check(draw_init.num_indices%4==0,"quad count");
    std::vector<uint32_t> converted;for(uint32_t q=0;q<draw_init.num_indices;q+=4)for(uint32_t i:{q,q+1,q+2,q,q+2,q+3})converted.push_back(i);
    index_bytes.resize(converted.size()*4);std::memcpy(index_bytes.data(),converted.data(),index_bytes.size());
  } else if(indexed){
    index_bytes=Read(captured_draw/"indices-guest.bin");
    const bool is16=draw_init.index_size==x::IndexFormat::kInt16;
    Check(index_bytes.size()==size_t(draw_init.num_indices)*(is16?2:4),"index extent");
    auto endian=regs->Get<rg::reg::VGT_DMA_SIZE>().swap_mode;
    for(size_t i=0;i<index_bytes.size();i+=is16?2:4){
      if(is16){uint16_t v;std::memcpy(&v,index_bytes.data()+i,2);v=x::GpuSwap(v,endian);std::memcpy(index_bytes.data()+i,&v,2);}
      else{uint32_t v;std::memcpy(&v,index_bytes.data()+i,4);v=x::GpuSwap(v,endian)&x::kVertexIndexMask;std::memcpy(index_bytes.data()+i,&v,4);}
    }
  }
  std::vector<uint32_t> packed_floats;
  const auto& cm=vs.constant_register_map();
  for(unsigned i=0;i<256;++i)if(cm.float_bitmap[i/64]&(uint64_t(1)<<(i%64)))
    for(unsigned k=0;k<4;++k)packed_floats.push_back((*regs)[rg::XE_GPU_REG_SHADER_CONSTANT_000_X+4*i+k]);
  if(packed_floats.empty())packed_floats.resize(4);
  EngineVkCreateInfo ci;ci.EnableValidation=false;ci.Features.OcclusionQueries=DEVICE_FEATURE_STATE_ENABLED;
  RefCntAutoPtr<IRenderDevice> d;RefCntAutoPtr<IDeviceContext> c;
  GetEngineFactoryVk()->CreateDeviceAndContextsVk(ci,&d,&c);Check(d&&c,"Vulkan unavailable");
  ShaderCreateInfo si;si.Desc.ShaderType=SHADER_TYPE_VERTEX;si.Desc.Name="captured coverage VS";si.Desc.UseCombinedTextureSamplers=false;si.ByteCode=spv.data();si.ByteCodeSize=spv.size()*4;si.EntryPoint="main";
  RefCntAutoPtr<IShader> host;d->CreateShader(si,&host);Check(host!=nullptr,"VS creation");
  auto buffer=[&](const char* name,const void* data,size_t size,bool storage){BufferDesc b;b.Name=name;b.Size=size;b.Usage=USAGE_IMMUTABLE;b.BindFlags=storage?BIND_SHADER_RESOURCE:BIND_UNIFORM_BUFFER;if(storage){b.Mode=BUFFER_MODE_STRUCTURED;b.ElementByteStride=4;}BufferData bd{data,size};RefCntAutoPtr<IBuffer> result;d->CreateBuffer(b,&bd,&result);Check(result!=nullptr,"buffer");return result;};
  auto shared=buffer("XeSharedMemory",memory.data(),memory.size(),true);
  auto constants=buffer("XeSystemConstants",&system,sizeof(system),false);
  auto floats=buffer("XeFloatConstants",packed_floats.data(),packed_floats.size()*4,false);
  auto bools=buffer("XeBoolLoopConstants",&(*regs)[rg::XE_GPU_REG_SHADER_CONSTANT_BOOL_000_031],160,false);
  auto fetch=buffer("XeFetchConstants",&(*regs)[rg::XE_GPU_REG_SHADER_CONSTANT_FETCH_00_0],768,false);
  RefCntAutoPtr<IBuffer> indices;
  if(indexed){BufferDesc bd;bd.Size=index_bytes.size();bd.Usage=USAGE_IMMUTABLE;bd.BindFlags=BIND_INDEX_BUFFER;BufferData data{index_bytes.data(),index_bytes.size()};d->CreateBuffer(bd,&data,&indices);Check(indices!=nullptr,"index buffer");}
  TextureDesc td;td.Type=RESOURCE_DIM_TEX_2D;td.Width=1280;td.Height=720;td.Format=TEX_FORMAT_D32_FLOAT;td.BindFlags=BIND_DEPTH_STENCIL;
  RefCntAutoPtr<ITexture> target;d->CreateTexture(td,nullptr,&target);Check(target!=nullptr,"depth target");
  Json results=Json::array();
  for(const std::string variant:{"active-nativex","inverted-front","no-cull","no-cull-full-window"}){
    GraphicsPipelineStateCreateInfo pi;pi.PSODesc.PipelineType=PIPELINE_TYPE_GRAPHICS;pi.PSODesc.ResourceLayout.DefaultVariableType=SHADER_RESOURCE_VARIABLE_TYPE_STATIC;pi.pVS=host;
    auto& g=pi.GraphicsPipeline;g.NumRenderTargets=0;g.DSVFormat=td.Format;g.PrimitiveTopology=(draw_init.prim_type==x::PrimitiveType::kTriangleList||auto_quads)?PRIMITIVE_TOPOLOGY_TRIANGLE_LIST:PRIMITIVE_TOPOLOGY_TRIANGLE_STRIP;
    Check(draw_init.prim_type==x::PrimitiveType::kTriangleList||draw_init.prim_type==x::PrimitiveType::kTriangleStrip||auto_quads,"coverage oracle topology not implemented");
    g.RasterizerDesc.CullMode=variant.starts_with("no-cull")?CULL_MODE_NONE:mode.cull_front?CULL_MODE_FRONT:mode.cull_back?CULL_MODE_BACK:CULL_MODE_NONE;
    g.RasterizerDesc.FrontCounterClockwise=variant=="inverted-front"?bool(mode.face):!mode.face;
    g.RasterizerDesc.ScissorEnable=true;g.DepthStencilDesc.DepthEnable=true;g.DepthStencilDesc.DepthWriteEnable=true;g.DepthStencilDesc.DepthFunc=COMPARISON_FUNC_ALWAYS;
    RefCntAutoPtr<IPipelineState> pipeline;d->CreateGraphicsPipelineState(pi,&pipeline);Check(pipeline!=nullptr,"pipeline");
    auto bind=[&](const char* name,IDeviceObject* obj,bool required){auto* v=pipeline->GetStaticVariableByName(SHADER_TYPE_VERTEX,name);Check(v||!required,std::string("missing ")+name);if(v)v->Set(obj);};
    bind("XeSharedMemory",shared->GetDefaultView(BUFFER_VIEW_SHADER_RESOURCE),true);bind("XeSystemConstants",constants,true);bind("XeFloatConstants",floats,cm.float_count>0);bind("XeBoolLoopConstants",bools,false);bind("XeFetchConstants",fetch,true);
    RefCntAutoPtr<IShaderResourceBinding> bindings;pipeline->CreateShaderResourceBinding(&bindings,true);
    c->SetRenderTargets(0,nullptr,target->GetDefaultView(TEXTURE_VIEW_DEPTH_STENCIL),RESOURCE_STATE_TRANSITION_MODE_TRANSITION);
    c->ClearDepthStencil(target->GetDefaultView(TEXTURE_VIEW_DEPTH_STENCIL),CLEAR_DEPTH_FLAG,1,0,RESOURCE_STATE_TRANSITION_MODE_TRANSITION);
    c->SetPipelineState(pipeline);c->CommitShaderResources(bindings,RESOURCE_STATE_TRANSITION_MODE_TRANSITION);
    Viewport viewport{float(vp.xy_offset[0]),float(vp.xy_offset[1]),float(vp.xy_extent[0]),float(vp.xy_extent[1]),vp.z_min,vp.z_max};
    Rect rect{int(sc.offset[0]),int(sc.offset[1]),int(sc.offset[0]+sc.extent[0]),int(sc.offset[1]+sc.extent[1])};c->SetViewports(1,&viewport,0,0);c->SetScissorRects(1,&rect,0,0);
    if(variant=="no-cull-full-window"){Rect full{0,0,1280,720};c->SetScissorRects(1,&full,0,0);}
    QueryDesc qd;qd.Type=QUERY_TYPE_OCCLUSION;RefCntAutoPtr<IQuery> query;d->CreateQuery(qd,&query);Check(query!=nullptr,"query");
    c->BeginQuery(query);
    if(indexed){c->SetIndexBuffer(indices,0,RESOURCE_STATE_TRANSITION_MODE_TRANSITION);DrawIndexedAttribs draw;draw.NumIndices=auto_quads?draw_init.num_indices/4*6:draw_init.num_indices;draw.IndexType=auto_quads||draw_init.index_size!=x::IndexFormat::kInt16?VT_UINT32:VT_UINT16;c->DrawIndexed(draw);}
    else{DrawAttribs draw;draw.NumVertices=draw_init.num_indices;c->Draw(draw);}
    c->EndQuery(query);c->WaitForIdle();
    QueryDataOcclusion data{};Check(query->GetData(&data,sizeof(data)),"query unavailable");
    results.push_back({{"variant",variant},{"samples",data.NumSamples},{"front_ccw",bool(g.RasterizerDesc.FrontCounterClockwise)}});
  }
  std::ofstream(out/"coverage.json")<<Json({{"vertex_hash",hash},{"float_count",cm.float_count},{"face",uint32_t(mode.face)},{"results",results},{"coverage_only",true}}).dump(2);
  std::cout<<results.dump(2)<<'\n';return 0;
}catch(const std::exception& e){std::cerr<<e.what()<<'\n';return 1;}
