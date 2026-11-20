// Offscreen captured draw replay using NativeX's exact Diligent Vulkan backend.
#include "replay-io.h"
#include "glsl.h"
#include "spirv_patch.h"
#include "EngineFactoryVk.h"
#include "RenderDevice.h"
#include "DeviceContext.h"
#include "Buffer.h"
#include "BufferView.h"
#include "Shader.h"
#include "PipelineState.h"
#include "Texture.h"
#include "TextureView.h"
#include "Sampler.h"
#include "RefCntAutoPtr.hpp"
#include <rex/graphics/vulkan/diagnostic_storage_buffer.h>
#include <array>
#include <iostream>
using namespace Diligent;
namespace {
using DiagnosticTransport = rex::graphics::vulkan::VulkanDiagnosticStorageBuffer;
constexpr const char* kGuestBufferNames[] = {
    "XeSharedMemory", "XeSystemConstants", "XeFloatConstants", "XeBoolLoopConstants", "XeFetchConstants"};
// V3 supports the captured buffer-only VS, not vertex textures or memexport.
// Check reflection rather than silently leaving any extra resource unbound.
void VerifyVertexResources(IShader* shader) {
  for(Uint32 i=0;i<shader->GetResourceCount();++i) {
    ShaderResourceDesc r;shader->GetResourceDesc(i,r);
    SHADER_RESOURCE_TYPE expected=SHADER_RESOURCE_TYPE_UNKNOWN;
    if(r.Name) {
      for(const char* name:kGuestBufferNames)
        if(std::strcmp(r.Name,name)==0)
          expected=std::strcmp(name,"XeSharedMemory")==0 ? SHADER_RESOURCE_TYPE_BUFFER_SRV : SHADER_RESOURCE_TYPE_CONSTANT_BUFFER;
      if(std::strcmp(r.Name,"XeDiagnostics")==0)expected=SHADER_RESOURCE_TYPE_BUFFER_UAV;
    }
    if(expected==SHADER_RESOURCE_TYPE_UNKNOWN || r.Type!=expected || r.ArraySize!=1)
      throw std::runtime_error(std::string("unsupported vertex resource ")+(r.Name?r.Name:"<unnamed>"));
  }
}
// Match NativeXRenderer's pipelines.cpp, including the translator's filter
// overrides in the sampler name (not the resolved Diligent filter values).
std::string TextureResourceName(const native_x_renderer::offline_draw::Texture& t) {
  return "xe_texture" + std::to_string(t.fetch) + "_2d" + (t.is_signed ? "_s" : "_u");
}
std::string SamplerResourceName(const native_x_renderer::offline_draw::Sampler& s) {
  constexpr char suffixes[] = {'p', 'l', 'b', 'f'};
  // xenos::TextureFilter: point=0, linear=1, base=2, fetch=3;
  // xenos::AnisoFilter: disabled=0, 1..16=1..5, fetch=7.
  if(s.mag_override>3 || s.min_override>3 || s.mip_override>3 ||
     (s.aniso_override>5 && s.aniso_override!=7))
    throw std::runtime_error("invalid captured sampler overrides");
  std::string name="xe_sampler"+std::to_string(s.fetch)+"_";
  name+=suffixes[s.mag_override];name+=suffixes[s.min_override];name+=suffixes[s.mip_override];
  if(s.aniso_override!=7)
    name+="_a"+std::to_string(s.aniso_override ? 1u<<(s.aniso_override-1) : 0u);
  return name;
}
}
int main(int argc,char** argv) try {
  if(argc<2 || argc>3)throw std::runtime_error("usage: msc_replay_vulkan <captured fixture dir> [--float|--coverage|--vertex-output]");
  const bool floating=argc==3 && std::string(argv[2])=="--float";
  const bool coverage=argc==3 && std::string(argv[2])=="--coverage";
  const bool vertex_output=argc==3 && std::string(argv[2])=="--vertex-output";
  if(argc==3 && !floating && !coverage && !vertex_output)throw std::runtime_error("unknown replay mode");
  std::filesystem::path dir=argv[1];const auto s=fixture::Load(dir);
  const bool guest_vertex=s.version==3,textured=s.version>=2;
  if(vertex_output && !guest_vertex)throw std::runtime_error("--vertex-output requires a V3 guest vertex fixture");
  const auto resources=textured ? fixture::LoadResources(dir) : native_x_renderer::offline_draw::Resources{};
  const auto vertex_inputs=guest_vertex ? fixture::LoadVertexInputs(dir) : native_x_renderer::offline_draw::VertexInputs{};
  auto* factory=GetEngineFactoryVk();
  factory->SetMessageCallback([](DEBUG_MESSAGE_SEVERITY level,const Char* msg,const Char*,const Char*,Int32){
    if(level>=DEBUG_MESSAGE_SEVERITY_WARNING)std::cerr<<msg<<'\n';
  });
  EngineVkCreateInfo ci;ci.EnableValidation=false;
  if(guest_vertex)ci.Features.VertexPipelineUAVWritesAndAtomics=DEVICE_FEATURE_STATE_ENABLED;
  if(textured && !coverage) {
    ci.Features.TextureCompressionBC=DEVICE_FEATURE_STATE_ENABLED;
    ci.Features.TextureComponentSwizzle=DEVICE_FEATURE_STATE_ENABLED;
    ci.Features.TextureSubresourceViews=DEVICE_FEATURE_STATE_ENABLED;
  }
  RefCntAutoPtr<IRenderDevice> device;RefCntAutoPtr<IDeviceContext> context;
  factory->CreateDeviceAndContextsVk(ci,&device,&context);
  if(!device || !context)throw std::runtime_error("Vulkan device creation failed");
  std::cout<<"Vulkan adapter: "<<device->GetAdapterInfo().Description<<'\n';
  const char* source=R"(#version 450
struct V { vec4 position; vec4 a; vec4 b; vec4 c; vec4 d; };
layout(std430,set=0,binding=0) readonly buffer CapturedVertices { V vertices[]; };
layout(location=0) out vec4 a;
layout(location=1) out vec4 b;
layout(location=2) out vec4 c;
layout(location=3) out vec4 d;
void main(){ V v=vertices[gl_VertexIndex]; gl_Position=v.position; a=v.a;b=v.b;c=v.c;d=v.d; }
)";
  std::vector<uint32_t> vs_code;
  if(guest_vertex) {
    // Already prepared by the live pipeline, including diagnostic version 15.
    // Do not translate, patch, or replace the authentic captured guest VS.
    const auto bytes=fixture::Read(dir/"vertex.spv");
    if(bytes.size()<20 || bytes.size()%4)throw std::runtime_error("invalid captured vertex SPIR-V size");
    vs_code.resize(bytes.size()/4);std::memcpy(vs_code.data(),bytes.data(),bytes.size());
    if(vs_code[0]!=0x07230203)throw std::runtime_error("invalid captured vertex SPIR-V magic");
  } else {
    vs_code=native_x_renderer::CompileGlsl(native_x_renderer::GlslStage::kVertex,source,"captured passthrough");
    vs_code=native_x_renderer::spirv::PrepareForDiligent(vs_code.data(),vs_code.size());
  }
  auto ps_code=fixture::Read(dir/"pixel.spv");
  fixture::VerifyUnusedBuffers(ps_code,textured);
  auto shader=[&](SHADER_TYPE stage,const void* code,size_t size){
    ShaderCreateInfo info;info.Desc.ShaderType=stage;
    info.Desc.Name=stage==SHADER_TYPE_VERTEX?(guest_vertex?"captured guest VS":"captured passthrough"):"captured guest PS";
    info.Desc.UseCombinedTextureSamplers=false;
    info.ByteCode=code;info.ByteCodeSize=size;info.EntryPoint="main";
    RefCntAutoPtr<IShader> result;device->CreateShader(info,&result);
    if(!result)throw std::runtime_error("shader creation failed");return result;
  };
  auto vs=shader(SHADER_TYPE_VERTEX,vs_code.data(),vs_code.size()*4);
  if(guest_vertex)VerifyVertexResources(vs);
  auto ps=shader(SHADER_TYPE_PIXEL,ps_code.data(),ps_code.size());
  if(coverage) {
    auto code=native_x_renderer::CompileGlsl(native_x_renderer::GlslStage::kPixel,
        "#version 450\nlayout(location=0) out vec4 color;void main(){color=vec4(1);}","coverage control");
    code=native_x_renderer::spirv::PrepareForDiligent(code.data(),code.size());
    ps=shader(SHADER_TYPE_PIXEL,code.data(),code.size()*4);
  }
  auto buffer=[&](const char* name,const std::vector<uint8_t>& bytes,bool storage){
    BufferDesc d;d.Name=name;d.Size=bytes.size();d.Usage=USAGE_IMMUTABLE;
    d.BindFlags=storage?BIND_SHADER_RESOURCE:BIND_UNIFORM_BUFFER;
    if(storage){d.Mode=BUFFER_MODE_STRUCTURED;d.ElementByteStride=4;}
    BufferData data{bytes.data(),bytes.size()};RefCntAutoPtr<IBuffer> b;device->CreateBuffer(d,&data,&b);
    if(!b)throw std::runtime_error("buffer creation failed");return b;
  };
  // Retain all captured bytes until the draw and readback have completed.
  const auto vertex_bytes=guest_vertex ? std::vector<uint8_t>{} : fixture::Read(dir/"vertices.bin");
  const auto system_bytes=fixture::Read(dir/"system.spirv.bin");
  const auto float_bytes=fixture::Read(dir/"pixel-floats.bin");
  const auto vertex_float_bytes=guest_vertex ? fixture::Read(dir/"vertex-floats.bin") : std::vector<uint8_t>{};
  const auto bool_loop_bytes=textured ? fixture::Read(dir/"bool-loop.bin") : std::vector<uint8_t>{};
  const auto fetch_bytes=textured ? fixture::Read(dir/"fetch.bin") : std::vector<uint8_t>{};
  const auto vertex_shared_bytes=guest_vertex ? fixture::VertexSharedMemory(dir,vertex_inputs) : std::vector<uint8_t>{};
  const auto index_bytes=guest_vertex && vertex_inputs.indexed ? fixture::Read(dir/"indices.bin") : std::vector<uint8_t>{};
  const std::vector<uint8_t> unused_bytes(768,0),shared_bytes(16,0);
  auto vertices=guest_vertex ? RefCntAutoPtr<IBuffer>{} : buffer("CapturedVertices",vertex_bytes,true);
  auto system=buffer("XeSystemConstants",system_bytes,false);
  auto floats=buffer("XeFloatConstants",float_bytes,false);
  auto vertex_floats=guest_vertex ? buffer("VS XeFloatConstants",vertex_float_bytes,false) : RefCntAutoPtr<IBuffer>{};
  auto unused=s.version==1 ? buffer("unused declared uniform buffers",unused_bytes,false) : RefCntAutoPtr<IBuffer>{};
  auto bool_loop=textured ? buffer("XeBoolLoopConstants",bool_loop_bytes,false) : unused;
  auto fetch=textured ? buffer("XeFetchConstants",fetch_bytes,false) : unused;
  auto unused_shared=buffer("unused declared shared buffer",shared_bytes,true);
  auto vertex_shared=guest_vertex ? buffer("VS XeSharedMemory",vertex_shared_bytes,true) : RefCntAutoPtr<IBuffer>{};
  RefCntAutoPtr<IBuffer> diagnostics,indices;
  if(guest_vertex) {
    std::vector<uint8_t> zero(sizeof(DiagnosticTransport::Header)+
        size_t(DiagnosticTransport::kMaxRecords)*sizeof(DiagnosticTransport::Record),0);
    DiagnosticTransport::Header header{};
    header.capacity=DiagnosticTransport::kMaxRecords;header.abi_version=DiagnosticTransport::kAbiVersion;
    // Keep diagnostic writes active in final, float, coverage and vertex-output modes.
    header.recording_enabled=1;std::memcpy(zero.data(),&header,sizeof(header));
    BufferDesc d;d.Name="XeDiagnostics";d.Size=zero.size();d.Usage=USAGE_DEFAULT;
    d.BindFlags=BIND_UNORDERED_ACCESS;d.Mode=BUFFER_MODE_STRUCTURED;d.ElementByteStride=4;
    BufferData data{zero.data(),zero.size()};device->CreateBuffer(d,&data,&diagnostics);
    if(!diagnostics)throw std::runtime_error("vertex diagnostic buffer creation failed");
    if(vertex_inputs.indexed) {
      BufferDesc id;id.Name="captured host indices";id.Size=index_bytes.size();id.Usage=USAGE_IMMUTABLE;
      id.BindFlags=BIND_INDEX_BUFFER;BufferData data{index_bytes.data(),index_bytes.size()};
      device->CreateBuffer(id,&data,&indices);
      if(!indices)throw std::runtime_error("index buffer creation failed");
    }
  }
  std::array<std::string,2> texture_names;
  std::string sampler_name;
  std::array<std::vector<std::vector<uint8_t>>,2> texture_bytes;
  std::array<std::vector<TextureSubResData>,2> texture_subresources;
  std::array<RefCntAutoPtr<ITexture>,2> textures;
  std::array<RefCntAutoPtr<ITextureView>,2> texture_views;
  RefCntAutoPtr<ISampler> sampler;
  if(textured && !coverage) {
    for(uint32_t i=0;i<resources.texture_count;++i) {
      const auto& t=resources.textures[i];
      texture_names[i]=TextureResourceName(t);
      auto& bytes=texture_bytes[i];auto& subs=texture_subresources[i];
      const uint32_t count=t.slices*t.mips;bytes.resize(count);subs.resize(count);
      for(uint32_t slice=0;slice<t.slices;++slice)
        for(uint32_t mip=0;mip<t.mips;++mip) {
          const uint32_t index=slice*t.mips+mip;
          const uint32_t stride=fixture::TextureRowBytes(t,mip),rows=fixture::TextureRows(t,mip);
          bytes[index]=fixture::Read(dir/fixture::TextureName(i,slice,mip));
          if(bytes[index].size()!=size_t(stride)*rows)
            throw std::runtime_error("texture subresource size mismatch");
          // Stride is a row of compressed BC1 blocks, not a texel row.
          subs[index]=TextureSubResData{bytes[index].data(),stride,uint64_t(stride)*rows};
        }
      TextureDesc d;d.Name=texture_names[i].c_str();d.Type=RESOURCE_DIM_TEX_2D_ARRAY;
      d.Width=t.width;d.Height=t.height;d.ArraySize=t.slices;d.MipLevels=t.mips;
      d.Format=TEXTURE_FORMAT(t.format);d.Usage=USAGE_IMMUTABLE;d.BindFlags=BIND_SHADER_RESOURCE;
      TextureData data{subs.data(),count,context};device->CreateTexture(d,&data,&textures[i]);
      if(!textures[i])throw std::runtime_error("texture creation failed: "+texture_names[i]);
      TextureViewDesc v;v.Name=texture_names[i].c_str();v.ViewType=TEXTURE_VIEW_SHADER_RESOURCE;
      v.TextureDim=RESOURCE_DIM_TEX_2D_ARRAY;v.Format=TEXTURE_FORMAT(t.format);
      v.MostDetailedMip=t.first_mip;v.NumMipLevels=t.mip_count;
      v.FirstArraySlice=t.first_slice;v.NumArraySlices=t.slice_count;
      for(uint32_t c=0;c<4;++c)v.Swizzle[c]=TEXTURE_COMPONENT_SWIZZLE(t.swizzle[c]);
      textures[i]->CreateView(v,&texture_views[i]);
      if(!texture_views[i])throw std::runtime_error("texture view creation failed: "+texture_names[i]);
    }
    const auto& captured=resources.sampler;sampler_name=SamplerResourceName(captured);
    SamplerDesc d;d.Name=sampler_name.c_str();
    d.MinFilter=FILTER_TYPE(captured.min_filter);d.MagFilter=FILTER_TYPE(captured.mag_filter);
    d.MipFilter=FILTER_TYPE(captured.mip_filter);
    d.AddressU=TEXTURE_ADDRESS_MODE(captured.address_u);d.AddressV=TEXTURE_ADDRESS_MODE(captured.address_v);
    d.AddressW=TEXTURE_ADDRESS_MODE(captured.address_w);d.Flags=SAMPLER_FLAGS(captured.flags);
    d.MaxAnisotropy=captured.max_anisotropy;d.ComparisonFunc=COMPARISON_FUNCTION(captured.comparison);
    d.MipLODBias=captured.bias;d.MinLOD=captured.min_lod;d.MaxLOD=captured.max_lod;
    std::memcpy(d.BorderColor,captured.border,sizeof(d.BorderColor));
    device->CreateSampler(d,&sampler);
    if(!sampler)throw std::runtime_error("sampler creation failed: "+sampler_name);
  }
  GraphicsPipelineStateCreateInfo p;p.PSODesc.Name=guest_vertex?"offline captured guest draw":"offline captured pixel stage";
  p.PSODesc.PipelineType=PIPELINE_TYPE_GRAPHICS;
  p.PSODesc.ResourceLayout.DefaultVariableType=SHADER_RESOURCE_VARIABLE_TYPE_STATIC;
  std::vector<ShaderResourceVariableDesc> variables;
  if(guest_vertex) {
    // As in pipelines.cpp, keep same-named VS/PS buffers stage-local, notably
    // the distinct packed float constants and real VS versus unused PS memory.
    variables.emplace_back(SHADER_TYPE_VERTEX,"XeDiagnostics",SHADER_RESOURCE_VARIABLE_TYPE_STATIC);
    for(SHADER_TYPE stage:{SHADER_TYPE_VERTEX,SHADER_TYPE_PIXEL}) {
      if(stage==SHADER_TYPE_PIXEL && coverage)continue;
      for(const char* name:kGuestBufferNames)
        variables.emplace_back(stage,name,SHADER_RESOURCE_VARIABLE_TYPE_STATIC);
    }
    p.PSODesc.ResourceLayout.Variables=variables.data();
    p.PSODesc.ResourceLayout.NumVariables=Uint32(variables.size());
  }
  p.pVS=vs;p.pPS=ps;auto& g=p.GraphicsPipeline;
  g.NumRenderTargets=1;g.RTVFormats[0]=floating?TEX_FORMAT_RGBA32_FLOAT:TEXTURE_FORMAT(s.format);g.PrimitiveTopology=PRIMITIVE_TOPOLOGY(s.topology);
  g.DepthStencilDesc.DepthEnable=false;g.DepthStencilDesc.DepthWriteEnable=false;
  g.RasterizerDesc.CullMode=CULL_MODE(s.cull);g.RasterizerDesc.FrontCounterClockwise=s.front_ccw;
  g.RasterizerDesc.ScissorEnable=true;
  auto& b=g.BlendDesc.RenderTargets[0];b.BlendEnable=s.blend;
  b.SrcBlend=BLEND_FACTOR(s.src);b.DestBlend=BLEND_FACTOR(s.dst);b.BlendOp=BLEND_OPERATION(s.op);
  b.SrcBlendAlpha=BLEND_FACTOR(s.src_alpha);b.DestBlendAlpha=BLEND_FACTOR(s.dst_alpha);b.BlendOpAlpha=BLEND_OPERATION(s.op_alpha);
  b.RenderTargetWriteMask=COLOR_MASK(s.write_mask);
  if(floating || coverage){b.BlendEnable=false;b.RenderTargetWriteMask=COLOR_MASK_ALL;}
  RefCntAutoPtr<IPipelineState> pipeline;device->CreateGraphicsPipelineState(p,&pipeline);
  if(!pipeline)throw std::runtime_error("pipeline creation failed");
  auto bind=[&](SHADER_TYPE stage,const char* name,IDeviceObject* object){
    auto* v=pipeline->GetStaticVariableByName(stage,name);
    if(!v || !object)throw std::runtime_error(std::string("missing resource or binding ")+name);v->Set(object);
  };
  if(guest_vertex) {
    bind(SHADER_TYPE_VERTEX,"XeSystemConstants",system);bind(SHADER_TYPE_VERTEX,"XeFloatConstants",vertex_floats);
    bind(SHADER_TYPE_VERTEX,"XeBoolLoopConstants",bool_loop);bind(SHADER_TYPE_VERTEX,"XeFetchConstants",fetch);
    bind(SHADER_TYPE_VERTEX,"XeSharedMemory",vertex_shared->GetDefaultView(BUFFER_VIEW_SHADER_RESOURCE));
    bind(SHADER_TYPE_VERTEX,"XeDiagnostics",diagnostics->GetDefaultView(BUFFER_VIEW_UNORDERED_ACCESS));
  } else bind(SHADER_TYPE_VERTEX,"CapturedVertices",vertices->GetDefaultView(BUFFER_VIEW_SHADER_RESOURCE));
  if(!coverage){
    bind(SHADER_TYPE_PIXEL,"XeSystemConstants",system);bind(SHADER_TYPE_PIXEL,"XeFloatConstants",floats);
    bind(SHADER_TYPE_PIXEL,"XeBoolLoopConstants",bool_loop);bind(SHADER_TYPE_PIXEL,"XeFetchConstants",fetch);
    bind(SHADER_TYPE_PIXEL,"XeSharedMemory",unused_shared->GetDefaultView(BUFFER_VIEW_SHADER_RESOURCE));
    if(textured) {
      for(uint32_t i=0;i<resources.texture_count;++i)
        bind(SHADER_TYPE_PIXEL,texture_names[i].c_str(),texture_views[i]);
      // The SPIR-V declares a separate sampler; do not attach it to an SRV.
      bind(SHADER_TYPE_PIXEL,sampler_name.c_str(),sampler);
    }
  }
  RefCntAutoPtr<IShaderResourceBinding> bindings;pipeline->CreateShaderResourceBinding(&bindings,true);
  TextureDesc td;td.Name="fixture target";td.Type=RESOURCE_DIM_TEX_2D;td.Width=s.width;td.Height=s.height;
  td.Format=g.RTVFormats[0];td.BindFlags=BIND_RENDER_TARGET;
  uint32_t pixel_bytes=floating?16:4;
  auto initial=(floating || coverage)?std::vector<uint8_t>(size_t(s.width)*s.height*pixel_bytes,0):fixture::Read(dir/"initial.rgba");
  TextureSubResData sub{initial.data(),s.width*pixel_bytes};TextureData init{&sub,1};
  RefCntAutoPtr<ITexture> target;device->CreateTexture(td,&init,&target);
  if(!target)throw std::runtime_error("target creation failed");
  auto* view=target->GetDefaultView(TEXTURE_VIEW_RENDER_TARGET);context->SetRenderTargets(1,&view,nullptr,RESOURCE_STATE_TRANSITION_MODE_TRANSITION);
  context->SetPipelineState(pipeline);context->CommitShaderResources(bindings,RESOURCE_STATE_TRANSITION_MODE_TRANSITION);
  Viewport vp{s.viewport[0],s.viewport[1],s.viewport[2],s.viewport[3],s.viewport[4],s.viewport[5]};
  Rect rect{s.scissor[0],s.scissor[1],s.scissor[2],s.scissor[3]};
  context->SetViewports(1,&vp,0,0);context->SetScissorRects(1,&rect,0,0);context->SetBlendFactors(s.blend_constant);
  if(guest_vertex && vertex_inputs.indexed) {
    // indices.bin is the actual native index_source slice at index_source_offset,
    // placed at host offset zero. Endian/base/clamp remain in captured constants
    // and the guest VS; applying them again here would change gl_VertexIndex.
    context->SetIndexBuffer(indices,0,RESOURCE_STATE_TRANSITION_MODE_TRANSITION);
    context->DrawIndexed(DrawIndexedAttribs{s.vertex_count,vertex_inputs.index32?VT_UINT32:VT_UINT16,
                                          DRAW_FLAG_VERIFY_ALL,1,0,0,0});
  } else context->Draw(DrawAttribs{s.vertex_count,DRAW_FLAG_VERIFY_ALL});
  td.Name="fixture readback";td.Usage=USAGE_STAGING;td.BindFlags=BIND_NONE;td.CPUAccessFlags=CPU_ACCESS_READ;
  RefCntAutoPtr<ITexture> staging;device->CreateTexture(td,nullptr,&staging);
  CopyTextureAttribs copy;copy.pSrcTexture=target;copy.pDstTexture=staging;
  copy.SrcTextureTransitionMode=copy.DstTextureTransitionMode=RESOURCE_STATE_TRANSITION_MODE_TRANSITION;
  context->CopyTexture(copy);context->WaitForIdle();MappedTextureSubresource map;
  context->MapTextureSubresource(staging,0,0,MAP_READ,MAP_FLAG_DO_NOT_WAIT,nullptr,map);
  if(!map.pData)throw std::runtime_error("readback failed");
  std::vector<uint8_t> output(size_t(s.width)*s.height*pixel_bytes);
  for(uint32_t y=0;y<s.height;++y)std::memcpy(output.data()+size_t(y)*s.width*pixel_bytes,static_cast<const uint8_t*>(map.pData)+size_t(y)*map.Stride,s.width*pixel_bytes);
  context->UnmapTextureSubresource(staging,0,0);
  fixture::Write(dir/(floating?"vulkan.f32":coverage?"coverage-vulkan.rgba":vertex_output?"vertex-vulkan.rgba":"vulkan.rgba"),output.data(),output.size());
  if(vertex_output) {
    BufferDesc d;d.Name="vertex diagnostics readback";d.Size=diagnostics->GetDesc().Size;
    d.Usage=USAGE_STAGING;d.BindFlags=BIND_NONE;d.CPUAccessFlags=CPU_ACCESS_READ;
    RefCntAutoPtr<IBuffer> readback;device->CreateBuffer(d,nullptr,&readback);
    if(!readback)throw std::runtime_error("vertex diagnostics readback creation failed");
    context->CopyBuffer(diagnostics,0,RESOURCE_STATE_TRANSITION_MODE_TRANSITION,readback,0,d.Size,
                        RESOURCE_STATE_TRANSITION_MODE_TRANSITION);
    context->WaitForIdle();void* mapped=nullptr;
    context->MapBuffer(readback,MAP_READ,MAP_FLAG_NONE,mapped);
    if(!mapped)throw std::runtime_error("vertex diagnostics readback failed");
    std::vector<uint8_t> bytes(d.Size);std::memcpy(bytes.data(),mapped,bytes.size());
    context->UnmapBuffer(readback,MAP_READ);
    DiagnosticTransport::Header header;std::memcpy(&header,bytes.data(),sizeof(header));
    if(header.capacity!=DiagnosticTransport::kMaxRecords || header.abi_version!=DiagnosticTransport::kAbiVersion ||
       header.recording_enabled!=1 || header.overflow || !header.valid || !header.count || header.count>header.capacity)
      throw std::runtime_error("invalid vertex diagnostic transport");
    for(uint32_t i=0;i<header.count;++i) {
      DiagnosticTransport::Record record;
      std::memcpy(&record,bytes.data()+sizeof(header)+size_t(i)*sizeof(record),sizeof(record));
      if(record.validity!=1)throw std::runtime_error("incomplete vertex diagnostic record");
    }
    // Same raw ABI and used-record extent as the live post-vs.bin capture.
    fixture::Write(dir/"vertex-vulkan.bin",bytes.data(),sizeof(header)+size_t(header.count)*sizeof(DiagnosticTransport::Record));
    std::cout<<"Vertex diagnostics: "<<header.count<<" records, ABI "<<header.abi_version<<'\n';
  }
  return 0;
} catch(const std::exception& e){std::cerr<<e.what()<<'\n';return 1;}
