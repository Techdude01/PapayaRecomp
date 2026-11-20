#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#define IR_PRIVATE_IMPLEMENTATION
#include <metal_irconverter_runtime.h>
#include "xenia/gpu/metal/metal_binding_layout.h"
#include "replay-io.h"
#include "BlendState.h"
#include "RasterizerState.h"
#include "Sampler.h"
#include <array>
#include <cmath>
#include <iostream>
using namespace Diligent;

static MTLTextureSwizzle Swizzle(uint32_t value, uint32_t component) {
  // metal-swizzle.bin is already composed by the frontend. Do not apply the
  // captured Diligent view or SPIR-V texture swizzle a second time here.
  static constexpr MTLTextureSwizzle identity[] = {
      MTLTextureSwizzleRed, MTLTextureSwizzleGreen,
      MTLTextureSwizzleBlue, MTLTextureSwizzleAlpha};
  switch (value) {
    case 0: return identity[component];
    case 1: return MTLTextureSwizzleZero;
    case 2: return MTLTextureSwizzleOne;
    case 3: return MTLTextureSwizzleRed;
    case 4: return MTLTextureSwizzleGreen;
    case 5: return MTLTextureSwizzleBlue;
    case 6: return MTLTextureSwizzleAlpha;
    default: throw std::runtime_error("invalid MSC Metal-view swizzle");
  }
}

static MTLSamplerAddressMode Address(uint32_t value) {
  switch (value) {
    case TEXTURE_ADDRESS_WRAP: return MTLSamplerAddressModeRepeat;
    case TEXTURE_ADDRESS_MIRROR: return MTLSamplerAddressModeMirrorRepeat;
    case TEXTURE_ADDRESS_CLAMP: return MTLSamplerAddressModeClampToEdge;
    case TEXTURE_ADDRESS_BORDER: return MTLSamplerAddressModeClampToBorderColor;
    case TEXTURE_ADDRESS_MIRROR_ONCE: return MTLSamplerAddressModeMirrorClampToEdge;
    default: throw std::runtime_error("unsupported captured sampler address mode");
  }
}

static MTLCompareFunction Comparison(uint32_t value) {
  switch (value) {
    case COMPARISON_FUNC_NEVER: return MTLCompareFunctionNever;
    case COMPARISON_FUNC_LESS: return MTLCompareFunctionLess;
    case COMPARISON_FUNC_EQUAL: return MTLCompareFunctionEqual;
    case COMPARISON_FUNC_LESS_EQUAL: return MTLCompareFunctionLessEqual;
    case COMPARISON_FUNC_GREATER: return MTLCompareFunctionGreater;
    case COMPARISON_FUNC_NOT_EQUAL: return MTLCompareFunctionNotEqual;
    case COMPARISON_FUNC_GREATER_EQUAL: return MTLCompareFunctionGreaterEqual;
    case COMPARISON_FUNC_ALWAYS: return MTLCompareFunctionAlways;
    default: throw std::runtime_error("unsupported captured sampler comparison function");
  }
}

static MTLSamplerMinMagFilter Filter(uint32_t value) {
  switch (value) {
    case FILTER_TYPE_POINT: return MTLSamplerMinMagFilterNearest;
    case FILTER_TYPE_LINEAR:
    case FILTER_TYPE_ANISOTROPIC: return MTLSamplerMinMagFilterLinear;
    default: throw std::runtime_error("unsupported BC1 sampler filter (comparison/reduction/unknown)");
  }
}

static MTLSamplerDescriptor* SamplerDescriptor(
    const native_x_renderer::offline_draw::Sampler& s) {
  if (s.fetch != 0 || s.flags != SAMPLER_FLAG_NONE)
    throw std::runtime_error("unsupported captured sampler fetch or flags");
  if (!std::isfinite(s.bias) || !std::isfinite(s.min_lod) ||
      !std::isfinite(s.max_lod) || s.min_lod < 0 || s.max_lod < s.min_lod)
    throw std::runtime_error("unsupported captured sampler LOD range or bias");
  const bool anisotropic = s.min_filter == FILTER_TYPE_ANISOTROPIC ||
      s.mag_filter == FILTER_TYPE_ANISOTROPIC || s.mip_filter == FILTER_TYPE_ANISOTROPIC;
  if (anisotropic && (s.min_filter != FILTER_TYPE_ANISOTROPIC ||
      s.mag_filter != FILTER_TYPE_ANISOTROPIC || s.mip_filter != FILTER_TYPE_ANISOTROPIC))
    throw std::runtime_error("mixed anisotropic sampler filters are unsupported");
  if ((anisotropic && (!s.max_anisotropy || s.max_anisotropy > 16)) ||
      (!anisotropic && s.max_anisotropy > 1))
    throw std::runtime_error("unsupported captured maxAnisotropy for sampler filters");
  MTLSamplerDescriptor* d = [MTLSamplerDescriptor new];
  d.minFilter = Filter(s.min_filter);
  d.magFilter = Filter(s.mag_filter);
  switch (s.mip_filter) {
    case FILTER_TYPE_POINT: d.mipFilter = MTLSamplerMipFilterNearest; break;
    case FILTER_TYPE_LINEAR:
    case FILTER_TYPE_ANISOTROPIC: d.mipFilter = MTLSamplerMipFilterLinear; break;
    default: throw std::runtime_error("unsupported BC1 sampler mip filter");
  }
  // Diligent's zero MaxAnisotropy on a regular sampler means disabled; Metal
  // represents disabled anisotropy as 1. Never clamp an active captured value.
  d.maxAnisotropy = anisotropic ? s.max_anisotropy : 1;
  d.sAddressMode = Address(s.address_u);
  d.tAddressMode = Address(s.address_v);
  d.rAddressMode = Address(s.address_w);
  d.compareFunction = Comparison(s.comparison);
  if (s.border[0] == 0 && s.border[1] == 0 && s.border[2] == 0 && s.border[3] == 0)
    d.borderColor = MTLSamplerBorderColorTransparentBlack;
  else if (s.border[0] == 0 && s.border[1] == 0 && s.border[2] == 0 && s.border[3] == 1)
    d.borderColor = MTLSamplerBorderColorOpaqueBlack;
  else if (s.border[0] == 1 && s.border[1] == 1 && s.border[2] == 1 && s.border[3] == 1)
    d.borderColor = MTLSamplerBorderColorOpaqueWhite;
  else
    throw std::runtime_error("custom captured sampler border color is unsupported by Metal");
  d.normalizedCoordinates = YES;
  d.lodMinClamp = s.min_lod;
  d.lodMaxClamp = s.max_lod;
  // Bias is encoded losslessly by IRDescriptorTableSetSampler, not by the
  // newer, quantized Metal sampler lodBias property (and never by both).
  d.supportArgumentBuffers = YES;
  return d;
}

static std::vector<uint8_t> DescriptorIndices(const std::filesystem::path& dir) {
  auto bytes = fixture::Read(dir / "descriptor-indices.bin");
  if (bytes.empty() || bytes.size() > 32 * sizeof(uint32_t) || bytes.size() % 16)
    throw std::runtime_error("captured descriptor-index ABI size mismatch");
  std::vector<uint32_t> indices(bytes.size() / sizeof(uint32_t));
  std::memcpy(indices.data(), bytes.data(), bytes.size());
  uint32_t signed_texture_indices = 0;
  for (uint32_t index : indices) {
    if (index > 1) throw std::runtime_error("captured descriptor index exceeds fixture heaps");
    signed_texture_indices += index == 1;
  }
  if (signed_texture_indices != 1)
    throw std::runtime_error("unsupported captured descriptor-index assignments");
  return bytes;
}

static std::array<uint32_t, 8> MetalSwizzles(const std::filesystem::path& dir) {
  auto bytes = fixture::Read(dir / "metal-swizzle.bin");
  std::array<uint32_t, 8> values{};
  if (bytes.size() != sizeof(values)) throw std::runtime_error("MSC Metal-view swizzle ABI size mismatch");
  std::memcpy(values.data(), bytes.data(), bytes.size());
  for (uint32_t value : values)
    if (value > 6) throw std::runtime_error("invalid MSC Metal-view swizzle");
  return values;
}

static id<MTLTexture> UploadTexture(id<MTLDevice> device,
    const std::filesystem::path& dir, uint32_t binding,
    const native_x_renderer::offline_draw::Texture& t) {
  uint32_t max_mips = 1;
  for (uint32_t extent = std::max(t.width, t.height); extent > 1; extent >>= 1) ++max_mips;
  if (t.mips > max_mips) throw std::runtime_error("captured texture has too many mip levels");
  MTLTextureDescriptor* d = [MTLTextureDescriptor new];
  d.textureType = MTLTextureType2DArray;
  d.pixelFormat = MTLPixelFormatBC1_RGBA;
  d.width = t.width; d.height = t.height; d.depth = 1;
  d.mipmapLevelCount = t.mips; d.arrayLength = t.slices;
  d.storageMode = MTLStorageModeShared;
  d.usage = MTLTextureUsageShaderRead | MTLTextureUsagePixelFormatView;
  id<MTLTexture> texture = [device newTextureWithDescriptor:d];
  if (!texture) throw std::runtime_error("Metal BC1 array texture allocation failed");
  for (uint32_t slice = 0; slice < t.slices; ++slice) {
    for (uint32_t mip = 0; mip < t.mips; ++mip) {
      auto bytes = fixture::Read(dir / fixture::TextureName(binding, slice, mip));
      const NSUInteger row_bytes = fixture::TextureRowBytes(t, mip);
      const NSUInteger image_bytes = row_bytes * fixture::TextureRows(t, mip);
      if (bytes.size() != image_bytes) throw std::runtime_error("BC1 compressed subresource size mismatch");
      // Region uses texels; pitches use 4x4 BC1 blocks, including sub-4 tail
      // mips. No decoding, resampling, mip generation, or endian conversion.
      [texture replaceRegion:MTLRegionMake2D(0, 0, std::max(1u, t.width >> mip),
                                                std::max(1u, t.height >> mip))
                 mipmapLevel:mip slice:slice withBytes:bytes.data()
                 bytesPerRow:row_bytes bytesPerImage:image_bytes];
    }
  }
  return texture;
}
static MTLBlendFactor Factor(uint32_t v) {
  switch(v){
    case BLEND_FACTOR_ZERO:return MTLBlendFactorZero;
    case BLEND_FACTOR_ONE:return MTLBlendFactorOne;
    case BLEND_FACTOR_SRC_COLOR:return MTLBlendFactorSourceColor;
    case BLEND_FACTOR_INV_SRC_COLOR:return MTLBlendFactorOneMinusSourceColor;
    case BLEND_FACTOR_SRC_ALPHA:return MTLBlendFactorSourceAlpha;
    case BLEND_FACTOR_INV_SRC_ALPHA:return MTLBlendFactorOneMinusSourceAlpha;
    case BLEND_FACTOR_DEST_ALPHA:return MTLBlendFactorDestinationAlpha;
    case BLEND_FACTOR_INV_DEST_ALPHA:return MTLBlendFactorOneMinusDestinationAlpha;
    case BLEND_FACTOR_DEST_COLOR:return MTLBlendFactorDestinationColor;
    case BLEND_FACTOR_INV_DEST_COLOR:return MTLBlendFactorOneMinusDestinationColor;
    case BLEND_FACTOR_SRC_ALPHA_SAT:return MTLBlendFactorSourceAlphaSaturated;
    case BLEND_FACTOR_BLEND_FACTOR:return MTLBlendFactorBlendColor;
    case BLEND_FACTOR_INV_BLEND_FACTOR:return MTLBlendFactorOneMinusBlendColor;
    default:throw std::runtime_error("unsupported blend factor");
  }
}
static MTLBlendOperation Operation(uint32_t v) {
  switch(v){case BLEND_OPERATION_ADD:return MTLBlendOperationAdd;
    case BLEND_OPERATION_SUBTRACT:return MTLBlendOperationSubtract;
    case BLEND_OPERATION_REV_SUBTRACT:return MTLBlendOperationReverseSubtract;
    case BLEND_OPERATION_MIN:return MTLBlendOperationMin;
    case BLEND_OPERATION_MAX:return MTLBlendOperationMax;
    default:throw std::runtime_error("unsupported blend operation");}
}
struct VertexDiagnosticHeader {
  uint32_t count = 0, overflow = 0, capacity = 4096, reserved = 0;
};
struct VertexDiagnosticRecord {
  uint32_t host_index, valid, reserved[2];
  float clip[4], varying[4][4];
};
static_assert(sizeof(VertexDiagnosticHeader) == 16);
static_assert(sizeof(VertexDiagnosticRecord) == 96);

static id<MTLFunction> LoadVertexFunction(id<MTLDevice> device,
    const std::filesystem::path& path) {
  NSError* error = nil;
  id<MTLLibrary> library = [device newLibraryWithURL:
      [NSURL fileURLWithPath:@(path.c_str())] error:&error];
  if (!library) throw std::runtime_error("cannot load " + path.string() + ": " +
      (error ? error.localizedDescription.UTF8String : "unknown Metal error"));
  id<MTLFunction> vertex = nil;
  for (NSString* name in library.functionNames) {
    id<MTLFunction> function = [library newFunctionWithName:name];
    if (function.functionType != MTLFunctionTypeVertex) continue;
    if (vertex) throw std::runtime_error("ambiguous vertex library: " + path.string());
    vertex = function;
  }
  if (!vertex) throw std::runtime_error("missing vertex function: " + path.string());
  return vertex;
}

static void VerifyVertexSystemConstants(const std::vector<uint8_t>& bytes,
    const native_x_renderer::offline_draw::VertexInputs& inputs) {
  struct Prefix {
    uint32_t flags;
    float tessellation_factor_range[2];
    uint32_t line_loop_closing_index, vertex_index_endian, vertex_index_offset;
    uint32_t vertex_index_min, vertex_index_max;
  } system{};
  static_assert(sizeof(Prefix) == 32);
  if (bytes.size() < sizeof(system)) throw std::runtime_error("missing vertex system constants");
  std::memcpy(&system, bytes.data(), sizeof(system));
  if (system.flags & 1u)
    throw std::runtime_error("vertex fixture requires shared-memory SRV, not memexport UAV");
  if (uint32_t(system.vertex_index_endian) != inputs.index_endian ||
      system.vertex_index_offset != inputs.base_index ||
      system.vertex_index_min != inputs.min_index ||
      system.vertex_index_max != inputs.max_index)
    throw std::runtime_error("vertex system/index metadata mismatch");
}

int main(int argc,char** argv) { @autoreleasepool { try {
  if(argc<2 || argc>4)throw std::runtime_error("usage: msc_replay_metal <captured fixture dir> [--float|--coverage] [--vertex-output]");
  bool floating=false,coverage=false,vertex_output=false;
  for(int i=2;i<argc;++i){
    const std::string mode=argv[i];
    if(mode=="--float" && !floating && !coverage)floating=true;
    else if(mode=="--coverage" && !coverage && !floating)coverage=true;
    else if(mode=="--vertex-output" && !vertex_output)vertex_output=true;
    else throw std::runtime_error("unknown or conflicting replay mode");
  }
  const std::filesystem::path dir=argv[1];auto s=fixture::Load(dir);
  if(vertex_output && s.version!=3)throw std::runtime_error("--vertex-output requires a V3 fixture");
  native_x_renderer::offline_draw::VertexInputs vertex_inputs{};
  if(s.version==3)vertex_inputs=fixture::LoadVertexInputs(dir);
  auto psbytes=fixture::Read(dir/"pixel.spv");
  fixture::VerifyUnusedBuffers(psbytes, s.version>=2);
  native_x_renderer::offline_draw::Resources resources{};
  std::vector<uint8_t> index_bytes;
  std::array<uint32_t, 8> swizzles{};
  MTLSamplerDescriptor* sampler_descriptor=nil;
  if(s.version>=2){
    resources=fixture::LoadResources(dir);
    index_bytes=DescriptorIndices(dir);
    swizzles=MetalSwizzles(dir);
    sampler_descriptor=SamplerDescriptor(resources.sampler);
  }
  id<MTLDevice> device=MTLCreateSystemDefaultDevice();
  if(!device)throw std::runtime_error("no Metal device");
  std::cout<<"Metal device: "<<device.name.UTF8String<<'\n';
  NSError* error=nil;
  id<MTLLibrary> library=[device newLibraryWithURL:[NSURL fileURLWithPath:@((dir/"shader.metallib").c_str())] error:&error];
  if(!library)throw std::runtime_error(error.localizedDescription.UTF8String);
  id<MTLFunction> pixel=nil;
  for(NSString* name in library.functionNames){id<MTLFunction> f=[library newFunctionWithName:name];if(f.functionType==MTLFunctionTypeFragment){
    if(pixel)throw std::runtime_error("ambiguous fragment library");pixel=f;}}
  if(!pixel)throw std::runtime_error("missing fragment function");
  NSString* source=@R"(#include <metal_stdlib>
using namespace metal;
struct V { float4 position; float4 a,b,c,d; };
struct O { float4 position [[position]]; float4 a [[user(texcoord0)]]; float4 b [[user(texcoord1)]];
 float4 c [[user(texcoord2)]]; float4 d [[user(texcoord3)]]; };
vertex O captured_vertex(uint i [[vertex_id]],device const V* v [[buffer(0)]]) {
 O o; o.position=v[i].position;o.a=v[i].a;o.b=v[i].b;o.c=v[i].c;o.d=v[i].d;return o;
}
fragment float4 coverage_pixel(){return float4(1);}
)";
  id<MTLLibrary> passthrough=[device newLibraryWithSource:source options:nil error:&error];
  if(!passthrough)throw std::runtime_error(error.localizedDescription.UTF8String);
  if(coverage)pixel=[passthrough newFunctionWithName:@"coverage_pixel"];
  id<MTLFunction> vertex=s.version==3?
      LoadVertexFunction(device,dir/(vertex_output?"vertex-diagnostic.metallib":"vertex.metallib")):
      [passthrough newFunctionWithName:@"captured_vertex"];
  MTLRenderPipelineDescriptor* pd=[MTLRenderPipelineDescriptor new];
  // The guest VS fetches raw shared memory using SV_VertexID. MSC's runtime
  // supplies draw uniforms; there are no Metal vertex-descriptor attributes.
  pd.vertexFunction=vertex;pd.fragmentFunction=pixel;
  auto attachment=pd.colorAttachments[0];attachment.pixelFormat=floating?MTLPixelFormatRGBA32Float:MTLPixelFormatRGBA8Unorm;
  attachment.blendingEnabled=s.blend && !floating && !coverage;
  if(s.blend){attachment.sourceRGBBlendFactor=Factor(s.src);attachment.destinationRGBBlendFactor=Factor(s.dst);
    attachment.rgbBlendOperation=Operation(s.op);attachment.sourceAlphaBlendFactor=Factor(s.src_alpha);
    attachment.destinationAlphaBlendFactor=Factor(s.dst_alpha);attachment.alphaBlendOperation=Operation(s.op_alpha);}
  attachment.writeMask=MTLColorWriteMaskNone;
  if(s.write_mask&1)attachment.writeMask|=MTLColorWriteMaskRed;
  if(s.write_mask&2)attachment.writeMask|=MTLColorWriteMaskGreen;
  if(s.write_mask&4)attachment.writeMask|=MTLColorWriteMaskBlue;
  if(s.write_mask&8)attachment.writeMask|=MTLColorWriteMaskAlpha;
  if(floating || coverage)attachment.writeMask=MTLColorWriteMaskAll;
  id<MTLRenderPipelineState> pipeline=[device newRenderPipelineStateWithDescriptor:pd error:&error];
  if(!pipeline)throw std::runtime_error(error.localizedDescription.UTF8String);
  auto buffer=[&](const std::vector<uint8_t>& b){
    if(b.empty())throw std::runtime_error("empty captured Metal buffer");
    id<MTLBuffer> result=[device newBufferWithBytes:b.data() length:b.size() options:MTLResourceStorageModeShared];
    if(!result)throw std::runtime_error("Metal buffer allocation failed");return result;};
  id<MTLBuffer> vertices=nil;
  if(s.version!=3)vertices=buffer(fixture::Read(dir/"vertices.bin"));
  auto system_bytes=fixture::Read(dir/"system.dxbc.bin");
  if(s.version==3)VerifyVertexSystemConstants(system_bytes,vertex_inputs);
  auto system=buffer(system_bytes);
  auto floats=buffer(fixture::Read(dir/"pixel-floats.bin"));
  auto null_buffer=buffer(std::vector<uint8_t>(4096,0));
  id<MTLBuffer> shared_memory=null_buffer,vertex_floats=null_buffer,draw_indices=nil;
  if(s.version==3){
    shared_memory=buffer(fixture::VertexSharedMemory(dir,vertex_inputs));
    vertex_floats=buffer(fixture::Read(dir/"vertex-floats.bin"));
    if(vertex_inputs.indexed)draw_indices=buffer(fixture::Read(dir/"indices.bin"));
  }
  id<MTLBuffer> diagnostic=nil;
  if(vertex_output){
    const VertexDiagnosticHeader header{};
    std::vector<uint8_t> bytes(sizeof(header)+
        size_t(header.capacity)*sizeof(VertexDiagnosticRecord),0);
    std::memcpy(bytes.data(),&header,sizeof(header));
    diagnostic=buffer(bytes);
  }
  auto view_heap=buffer(std::vector<uint8_t>(s.version>=2?2*sizeof(IRDescriptorTableEntry):4096,0));
  auto sampler_heap=buffer(std::vector<uint8_t>(s.version>=2?sizeof(IRDescriptorTableEntry):4096,0));
  auto table=buffer(std::vector<uint8_t>(3*sizeof(IRDescriptorTableEntry),0));
  auto* entries=static_cast<IRDescriptorTableEntry*>(table.contents);
  for(int i=0;i<3;++i)IRDescriptorTableSetBuffer(entries+i,null_buffer.gpuAddress,null_buffer.length);
  IRDescriptorTableSetBuffer(entries,shared_memory.gpuAddress,shared_memory.length);
  if(vertex_output)IRDescriptorTableSetBuffer(entries+1,diagnostic.gpuAddress,diagnostic.length);
  id<MTLBuffer> bool_loop=null_buffer,fetch=null_buffer,indices=null_buffer;
  id<MTLSamplerState> sampler=nil;
  NSMutableArray<id<MTLTexture>>* sampled_resources=[NSMutableArray new];
  if(s.version>=2){
    if(!device.supportsBCTextureCompression)throw std::runtime_error("Metal device does not support BC1 textures");
    bool_loop=buffer(fixture::Read(dir/"bool-loop.bin"));
    fetch=buffer(fixture::Read(dir/"fetch.bin"));
    indices=buffer(index_bytes);
    sampler=[device newSamplerStateWithDescriptor:sampler_descriptor];
    if(!sampler || !sampler.gpuResourceID._impl)
      throw std::runtime_error("Metal argument-buffer sampler allocation failed");
    IRDescriptorTableSetSampler(static_cast<IRDescriptorTableEntry*>(sampler_heap.contents),
                                sampler,resources.sampler.bias);
    auto* texture_entries=static_cast<IRDescriptorTableEntry*>(view_heap.contents);
    for(uint32_t i=0;i<resources.texture_count;++i){
      const auto& t=resources.textures[i];
      id<MTLTexture> base=UploadTexture(device,dir,i,t);
      MTLTextureSwizzleChannels channels=MTLTextureSwizzleChannelsMake(
          Swizzle(swizzles[i*4],0),Swizzle(swizzles[i*4+1],1),
          Swizzle(swizzles[i*4+2],2),Swizzle(swizzles[i*4+3],3));
      // Both unsigned/signed bindings are captured Diligent format 71, not a
      // fabricated SNORM interpretation. Keep their independent bytes/views.
      id<MTLTexture> view=[base newTextureViewWithPixelFormat:MTLPixelFormatBC1_RGBA
          textureType:MTLTextureType2DArray levels:NSMakeRange(0,t.mips)
          slices:NSMakeRange(0,t.slices) swizzle:channels];
      if(!view || !view.gpuResourceID._impl)
        throw std::runtime_error("Metal BC1 swizzled array view allocation failed");
      [sampled_resources addObject:base];[sampled_resources addObject:view];
      IRDescriptorTableSetTexture(texture_entries+i,view,0.0f,0);
    }
  }
  using namespace xe::gpu::metal;
  MetalBindingAddresses addresses;
  addresses.null_buffer=null_buffer.gpuAddress;addresses.view_heap=view_heap.gpuAddress;
  addresses.sampler_heap=sampler_heap.gpuAddress;addresses.shared_memory_srv=table.gpuAddress;
  // With memexport=false, kUavSpace0 selects null_uav. In diagnostic mode its
  // descriptor points at a separate writable buffer, never the fetch SRV or
  // shared_memory_uav. Do not set SharedMemoryIsUAV to enable instrumentation.
  addresses.null_uav=table.gpuAddress+sizeof(IRDescriptorTableEntry);
  addresses.shared_memory_uav=table.gpuAddress+2*sizeof(IRDescriptorTableEntry);
  addresses.system_constants=system.gpuAddress;addresses.float_vertex=vertex_floats.gpuAddress;
  addresses.bool_loop=bool_loop.gpuAddress;addresses.fetch=fetch.gpuAddress;
  // V3's fixed ordinary 8A VS is verified by the frontend to have no texture
  // or sampler bindings and no memexport. No placeholder for actual VS inputs.
  addresses.descriptor_indices_vertex=null_buffer.gpuAddress;
  addresses.float_pixel=floats.gpuAddress;addresses.descriptor_indices_pixel=indices.gpuAddress;
  auto ab=BuildMetalTopLevelArgumentBuffer(addresses,true,false);
  id<MTLBuffer> root=[device newBufferWithBytes:ab.data() length:sizeof(ab) options:MTLResourceStorageModeShared];
  if(!root)throw std::runtime_error("Metal root argument buffer allocation failed");
  auto td=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:attachment.pixelFormat width:s.width height:s.height mipmapped:NO];
  td.storageMode=MTLStorageModeShared;td.usage=MTLTextureUsageRenderTarget;
  id<MTLTexture> texture=[device newTextureWithDescriptor:td];
  if(!texture)throw std::runtime_error("Metal target allocation failed");
  uint32_t pixel_bytes=floating?16:4;
  auto initial=(floating || coverage)?std::vector<uint8_t>(size_t(s.width)*s.height*pixel_bytes,0):fixture::Read(dir/"initial.rgba");
  [texture replaceRegion:MTLRegionMake2D(0,0,s.width,s.height) mipmapLevel:0 withBytes:initial.data() bytesPerRow:s.width*pixel_bytes];
  id<MTLCommandQueue> queue=[device newCommandQueue];id<MTLCommandBuffer> command=[queue commandBuffer];
  auto pass=[MTLRenderPassDescriptor renderPassDescriptor];pass.colorAttachments[0].texture=texture;
  pass.colorAttachments[0].loadAction=MTLLoadActionLoad;pass.colorAttachments[0].storeAction=MTLStoreActionStore;
  auto encoder=[command renderCommandEncoderWithDescriptor:pass];[encoder setRenderPipelineState:pipeline];
  if(s.version==3){
    [encoder setVertexBuffer:root offset:0 atIndex:kIRArgumentBufferBindPoint];
    [encoder setVertexBuffer:view_heap offset:0 atIndex:kIRDescriptorHeapBindPoint];
    [encoder setVertexBuffer:sampler_heap offset:0 atIndex:kIRSamplerHeapBindPoint];
    [encoder useResource:shared_memory usage:MTLResourceUsageRead stages:MTLRenderStageVertex];
    [encoder useResource:vertex_floats usage:MTLResourceUsageRead stages:MTLRenderStageVertex];
    if(draw_indices)[encoder useResource:draw_indices usage:MTLResourceUsageRead stages:MTLRenderStageVertex];
    if(diagnostic)[encoder useResource:diagnostic usage:MTLResourceUsageRead|MTLResourceUsageWrite stages:MTLRenderStageVertex];
  }else{
    [encoder setVertexBuffer:vertices offset:0 atIndex:0];
  }
  [encoder setFragmentBuffer:root offset:0 atIndex:kIRArgumentBufferBindPoint];
  [encoder setFragmentBuffer:view_heap offset:0 atIndex:kIRDescriptorHeapBindPoint];
  [encoder setFragmentBuffer:sampler_heap offset:0 atIndex:kIRSamplerHeapBindPoint];
  const MTLRenderStages constant_stages=s.version==3?
      MTLRenderStageVertex|MTLRenderStageFragment:MTLRenderStageFragment;
  for(id<MTLBuffer> r : {system,null_buffer,view_heap,sampler_heap,table,root,bool_loop,fetch})
    [encoder useResource:r usage:MTLResourceUsageRead stages:constant_stages];
  for(id<MTLBuffer> r : {floats,indices})
    [encoder useResource:r usage:MTLResourceUsageRead stages:MTLRenderStageFragment];
  for(id<MTLTexture> r in sampled_resources)
    [encoder useResource:r usage:MTLResourceUsageRead stages:MTLRenderStageFragment];
  // Samplers are not MTLResources. This direct binding retains the sampler on
  // the encoder; MSC actually addresses it through its separate descriptor heap.
  if(sampler)[encoder setFragmentSamplerState:sampler atIndex:0];
  [encoder setViewport:MTLViewport{s.viewport[0],s.viewport[1],s.viewport[2],s.viewport[3],s.viewport[4],s.viewport[5]}];
  int x=std::max(0,s.scissor[0]),y=std::max(0,s.scissor[1]);
  int right=std::min(int(s.width),s.scissor[2]),bottom=std::min(int(s.height),s.scissor[3]);
  if(right<=x || bottom<=y)throw std::runtime_error("empty captured scissor");
  [encoder setScissorRect:MTLScissorRect{NSUInteger(x),NSUInteger(y),NSUInteger(right-x),NSUInteger(bottom-y)}];
  [encoder setCullMode:s.cull==CULL_MODE_NONE?MTLCullModeNone:s.cull==CULL_MODE_FRONT?MTLCullModeFront:MTLCullModeBack];
  [encoder setFrontFacingWinding:s.front_ccw?MTLWindingCounterClockwise:MTLWindingClockwise];
  [encoder setBlendColorRed:s.blend_constant[0] green:s.blend_constant[1] blue:s.blend_constant[2] alpha:s.blend_constant[3]];
  const MTLPrimitiveType primitive=s.topology==PRIMITIVE_TOPOLOGY_TRIANGLE_STRIP?
      MTLPrimitiveTypeTriangleStrip:MTLPrimitiveTypeTriangle;
  if(s.version==3){
    // Host processing has already produced indices.bin; guest index endian,
    // base offset and clamp are applied by the authentic VS/system constants.
    // API baseVertex/vertexStart and indexBufferOffset must therefore stay zero.
    if(vertex_inputs.indexed){
      IRRuntimeDrawIndexedPrimitives(encoder,primitive,s.vertex_count,
          vertex_inputs.index32?MTLIndexTypeUInt32:MTLIndexTypeUInt16,
          draw_indices,0,1,0,0);
    }else{
      IRRuntimeDrawPrimitives(encoder,primitive,0,s.vertex_count,1,0);
    }
  }else{
    [encoder drawPrimitives:primitive vertexStart:0 vertexCount:s.vertex_count];
  }
  [encoder endEncoding];[command commit];[command waitUntilCompleted];
  if(command.status!=MTLCommandBufferStatusCompleted)throw std::runtime_error(command.error.localizedDescription.UTF8String);
  // Keep diagnostic strongly owned through GPU completion, then preserve the
  // complete raw ABI (including header and unused records) for the comparator.
  if(vertex_output)fixture::Write(dir/"vertex-metal.bin",diagnostic.contents,diagnostic.length);
  std::vector<uint8_t> output(size_t(s.width)*s.height*pixel_bytes);
  [texture getBytes:output.data() bytesPerRow:s.width*pixel_bytes fromRegion:MTLRegionMake2D(0,0,s.width,s.height) mipmapLevel:0];
  fixture::Write(dir/(floating?(vertex_output?"metal-vertex.f32":"metal.f32"):
      coverage?(vertex_output?"coverage-metal-vertex.rgba":"coverage-metal.rgba"):
      vertex_output?"metal-vertex.rgba":"metal.rgba"),output.data(),output.size());
  if(s.version==3)std::cout<<"vertex="<<vertex.name.UTF8String<<' ';
  std::cout<<"fragment="<<pixel.name.UTF8String<<" vertices="<<s.vertex_count<<'\n';return 0;
} catch(const std::exception& e){std::cerr<<e.what()<<'\n';return 1;} } }
