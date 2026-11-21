#include "native_metal_depth_resolve.h"
#include "native_metal_timing.h"
#include "native_metal_submission.h"
#include "native_metal_scale.h"
#import <Metal/Metal.h>
#include <cstring>
#include <algorithm>
#include <map>
namespace cosmic::metal {
static MTLCompileOptions* MakeSafeCompileOptions() {
  auto options = [MTLCompileOptions new];
  if (@available(macOS 15.0, *)) {
    options.mathMode = MTLMathModeSafe;
  } else {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    options.fastMathEnabled = NO;
#pragma clang diagnostic pop
  }
  return options;
}

static id<MTLComputePipelineState> GetDepthPipeline(id<MTLDevice> device, bool multisample, std::string& error) {
  static id<MTLComputePipelineState> s_pipe_single = nil;
  static id<MTLComputePipelineState> s_pipe_multi = nil;
  if(multisample && s_pipe_multi) return s_pipe_multi;
  if(!multisample && s_pipe_single) return s_pipe_single;
  NSString* source=[NSString stringWithFormat:@R"(#include <metal_stdlib>
using namespace metal;
kernel void pack(depth%@<float, access::read> d [[texture(0)]],
                 texture%@<uint, access::read> s [[texture(1)]],
                 device uint* out [[buffer(0)]], constant uint4& p [[buffer(1)]],
                 constant uint4& r [[buffer(2)]],
                 uint2 xy [[thread_position_in_grid]]) {
  if(xy.x>=p.x || xy.y>=p.y) return;
  float z=d.read(%@);
  // NativeX kDepthStencilPackedBody: UNORM24, half-up conversion.
  uint z24=min(uint(saturate(z)*16777215.0f+0.5f),0xFFFFFFu);
  out[xy.y*p.x+xy.x]=(z24<<8)|(s.read(%@).r&255u);
})",multisample?@"2d_ms":@"2d",multisample?@"2d_ms":@"2d",multisample?@"xy+r.xy,p.z":@"xy+r.xy",multisample?@"xy+r.xy,p.z":@"xy+r.xy"];
  NSError* failure=nil;auto options=MakeSafeCompileOptions();
  auto library=[device newLibraryWithSource:source options:options error:&failure];
  auto pipeline=library?[device newComputePipelineStateWithFunction:[library newFunctionWithName:@"pack"] error:&failure]:nil;
  if(!pipeline){error="native depth pack compilation failed: "+std::string(failure.localizedDescription.UTF8String ?: "unknown");return nil;}
  if(multisample) s_pipe_multi = pipeline; else s_pipe_single = pipeline;
  return pipeline;
}

static id<MTLBuffer> s_depth_output_buffer = nil;
static size_t s_depth_output_capacity = 0;
id<MTLBuffer> GetDepthOutputBuffer(id<MTLDevice> device, size_t size) {
  if(!s_depth_output_buffer || s_depth_output_capacity < size) {
    s_depth_output_capacity = std::max(size, size_t(1024 * 1024 * 4));
    s_depth_output_buffer = [device newBufferWithLength:s_depth_output_capacity options:MTLResourceStorageModeShared];
  }
  return s_depth_output_buffer;
}

bool ReadDepthSample(void* device_ptr, void* queue_ptr, void* texture_ptr,
                     uint32_t sample, uint32_t width, uint32_t height,
                     std::vector<uint32_t>& words, std::string& error,
                     uint32_t sx, uint32_t sy) {
  @autoreleasepool {
    timing::Scope readback_timing(timing::DepthReadback);
    id<MTLDevice> device=(__bridge id<MTLDevice>)device_ptr;
    id<MTLCommandQueue> queue=(__bridge id<MTLCommandQueue>)queue_ptr;
    id<MTLTexture> texture=(__bridge id<MTLTexture>)texture_ptr;
    if(!device||!queue||!texture||texture.pixelFormat!=MTLPixelFormatDepth32Float_Stencil8 ||
       (texture.textureType!=MTLTextureType2DMultisample&&texture.textureType!=MTLTextureType2D) || sample>=texture.sampleCount ||
       !width||!height||uint64_t(sx)+width>texture.width||uint64_t(sy)+height>texture.height) {
      error="invalid native depth sample resolve input";return false;
    }
    auto stencil=[texture newTextureViewWithPixelFormat:MTLPixelFormatX32_Stencil8];
    if(!stencil){error="native depth/stencil aspect view unavailable";return false;}
    const bool multisample=texture.textureType==MTLTextureType2DMultisample;
    auto pipeline = GetDepthPipeline(device, multisample, error);
    if(!pipeline) return false;
    size_t count=size_t(width)*height;
    size_t byte_size = count * 4;
    auto output = GetDepthOutputBuffer(device, byte_size);
    auto command=[queue commandBuffer];auto encoder=[command computeCommandEncoder];
    if(!output||!command||!encoder){error="native depth resolve allocation failed";return false;}
    uint32_t parameters[4]={width,height,sample,0};
    uint32_t r_params[4]={sx,sy,0,0};
    [encoder setComputePipelineState:pipeline];[encoder setTexture:texture atIndex:0];[encoder setTexture:stencil atIndex:1];
    [encoder setBuffer:output offset:0 atIndex:0];[encoder setBytes:parameters length:16 atIndex:1];
    [encoder setBytes:r_params length:16 atIndex:2];
    [encoder dispatchThreads:MTLSizeMake(width,height,1) threadsPerThreadgroup:MTLSizeMake(8,8,1)];[encoder endEncoding];
    timing::Scope wait_timing(timing::GpuWait);
    [command commit];[command waitUntilCompleted];wait_timing.Stop();
    if(command.status==MTLCommandBufferStatusCompleted)timing::Gpu(command.GPUStartTime,command.GPUEndTime);
    if(command.status!=MTLCommandBufferStatusCompleted){error="native depth resolve GPU failure: "+std::string(command.error.localizedDescription.UTF8String ?: "unknown");return false;}
    words.resize(count);std::memcpy(words.data(),output.contents,count*4);return true;
  }
}

static id<MTLComputePipelineState> GetDepthScatterPipeline(id<MTLDevice> device, bool multisample, std::string& error) {
  static id<MTLComputePipelineState> s_pipe_scatter_single = nil;
  static id<MTLComputePipelineState> s_pipe_scatter_multi = nil;
  if(multisample && s_pipe_scatter_multi) return s_pipe_scatter_multi;
  if(!multisample && s_pipe_scatter_single) return s_pipe_scatter_single;
  NSString* source=[NSString stringWithFormat:@R"(#include <metal_stdlib>
using namespace metal;
kernel void pack_scatter(depth%@<float, access::read> d [[texture(0)]],
                         texture%@<uint, access::read> s [[texture(1)]],
                         texture2d<float, access::write> sampling [[texture(2)]],
                         device const uint* offsets [[buffer(0)]],
                         device uint* guest [[buffer(1)]],
                         constant uint4& r [[buffer(2)]],
                         constant uint4& dest [[buffer(3)]],
                         constant uint4& logical [[buffer(4)]],
                         uint2 xy [[thread_position_in_grid]]) {
  uint scale_x2 = logical.w;
  const bool write_sampling = logical.z != 0;
  uint2 dispatch_limit = write_sampling ? uint2(r.z, r.w) : uint2(dest.w, logical.z == 0 ? r.w : r.w);
  if(xy.x>=r.z || xy.y>=r.w) return;
  uint2 host_xy;
  if (write_sampling) {
    host_xy = xy + r.xy;
  } else {
    uint2 gpos = xy + r.xy;
    host_xy = ((scale_x2 & 1u) == 0u) ? (gpos * (scale_x2 >> 1u) + uint2(scale_x2 >> 2u)) : ((gpos * scale_x2 + 1u) >> 1u);
  }
  float z=d.read(%@);
  uint z24=min(uint(saturate(z)*16777215.0f+0.5f),0xFFFFFFu);
  if(write_sampling) sampling.write(float4(float(z24+(z24>>23u))*(1.0f/16777216.0f)),xy+logical.xy);
  uint2 guest_xy = xy;
  if (write_sampling) {
    if ((scale_x2 & 1u) == 0u) {
      uint s = scale_x2 >> 1u;
      if (any(xy %% s != uint2(s >> 1u))) return;
      guest_xy = xy / s;
    } else {
      guest_xy = (xy * 2u) / scale_x2;
      if (!all(((guest_xy * scale_x2 + 1u) >> 1u) == xy)) return;
    }
  }
  if(dest.z==0)return;
  uint word=(z24<<8)|(s.read(%@).r&255u);
  word=((word&255)<<24)|((word&65280)<<8)|((word>>8)&65280)|(word>>24);
  uint offset=offsets[guest_xy.y*dest.w+guest_xy.x];
  guest[(dest.y+offset)/4]=word;
})",multisample?@"2d_ms":@"2d",multisample?@"2d_ms":@"2d",multisample?@"host_xy,dest.x":@"host_xy",multisample?@"host_xy,dest.x":@"host_xy"];
  NSError* failure=nil;auto options=MakeSafeCompileOptions();
  auto library=[device newLibraryWithSource:source options:options error:&failure];
  auto pipeline=library?[device newComputePipelineStateWithFunction:[library newFunctionWithName:@"pack_scatter"] error:&failure]:nil;
  if(!pipeline){error="native depth scatter pipeline failed: "+std::string(failure.localizedDescription.UTF8String ?: "unknown");return nil;}
  if(multisample) s_pipe_scatter_multi = pipeline; else s_pipe_scatter_single = pipeline;
  return pipeline;
}

bool ResolveDepthGpu(void* device_ptr, void* queue_ptr, void* depth_texture_ptr,
                     void* guest_buffer_ptr, uint32_t sample, uint32_t width,
                     uint32_t height, uint32_t base,
                     const std::vector<uint32_t>& offsets, void* cached_offsets,
                     std::string& error, bool defer,
                     uint32_t sx, uint32_t sy,void* sampling_texture,uint32_t dx,uint32_t dy,
                     void* cached_stencil_view,uint32_t render_scale,
                     bool scatter_to_guest) {
  @autoreleasepool {
    timing::Scope readback_timing(timing::DepthReadback);
    id<MTLDevice> device=(__bridge id<MTLDevice>)device_ptr;
    id<MTLCommandQueue> queue=(__bridge id<MTLCommandQueue>)queue_ptr;
    id<MTLTexture> texture=(__bridge id<MTLTexture>)depth_texture_ptr;
    id<MTLBuffer> guest=(__bridge id<MTLBuffer>)guest_buffer_ptr;
    id<MTLTexture> sampling=(__bridge id<MTLTexture>)sampling_texture;
    const RenderScale rs{render_scale};
    Rect host{}, dst_host{};
    if(!rs.Rectangle({sx,sy,width,height},host) || !rs.Rectangle({dx,dy,width,height},dst_host)){
      error="invalid scaled depth source extent";return false;
    }
    if(sampling && (sampling.device!=device || sampling.pixelFormat!=MTLPixelFormatR32Float ||
       sampling.textureType!=MTLTextureType2D || !(sampling.usage&MTLTextureUsageShaderWrite) ||
       uint64_t(dst_host.x)+dst_host.width>sampling.width || uint64_t(dst_host.y)+dst_host.height>sampling.height)){
      error="invalid depth sampling destination";return false;
    }
    if(!device||!queue||!texture||!guest||texture.pixelFormat!=MTLPixelFormatDepth32Float_Stencil8 ||
       (texture.textureType!=MTLTextureType2DMultisample&&texture.textureType!=MTLTextureType2D) || sample>=texture.sampleCount ||
       uint64_t(host.x)+host.width>texture.width||uint64_t(host.y)+host.height>texture.height||offsets.size()!=size_t(width)*height) {
      error="invalid native depth GPU resolve input";return false;
    }
    id<MTLTexture> stencil = (__bridge id<MTLTexture>)cached_stencil_view;
    if (stencil) {
      if (stencil.device != device || stencil.parentTexture != texture ||
          stencil.pixelFormat != MTLPixelFormatX32_Stencil8 ||
          stencil.width != texture.width || stencil.height != texture.height ||
          stencil.sampleCount != texture.sampleCount) {
        error = "invalid cached depth/stencil aspect view";
        return false;
      }
      timing::CountStencilViewHit();
    } else {
      stencil = [texture newTextureViewWithPixelFormat:MTLPixelFormatX32_Stencil8];
      timing::CountStencilViewCreation();
    }
    if(!stencil){error="native depth/stencil aspect view unavailable";return false;}
    const bool multisample=texture.textureType==MTLTextureType2DMultisample;
    auto pipeline = GetDepthScatterPipeline(device, multisample, error);
    if(!pipeline) return false;
    auto offset_buffer = (__bridge id<MTLBuffer>)cached_offsets;
    if(!offset_buffer) offset_buffer = [device newBufferWithBytes:offsets.data() length:offsets.size()*4 options:MTLResourceStorageModeShared];
    if(!offset_buffer || offset_buffer.length < offsets.size()*4){error="native depth resolve offset buffer allocation failed";return false;}
    static id<MTLTexture> s_dummy_depth_sampling = nil;
    id<MTLTexture> output=sampling;
    if(!output){
      if(!s_dummy_depth_sampling || s_dummy_depth_sampling.device != device){
        auto td=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR32Float width:1 height:1 mipmapped:NO];
        td.storageMode=MTLStorageModePrivate;td.usage=MTLTextureUsageShaderWrite;
        s_dummy_depth_sampling=[device newTextureWithDescriptor:td];
      }
      output=s_dummy_depth_sampling;
    }
    if(!output){error="depth sampling allocation failed";return false;}
    auto command = BatchCommand(queue, /*keep_render=*/false, /*keep_compute=*/defer);
    id<MTLComputeCommandEncoder> encoder = nil;
    if (defer && active_submission && active_submission->compute_encoder) {
      encoder = active_submission->compute_encoder;
    }
    if (!encoder) {
      if (active_submission) active_submission->EndCompute();
      encoder = [command computeCommandEncoder];
      if (defer && active_submission) active_submission->compute_encoder = encoder;
      if (auto c=MetalGpuCensus::GetGlobalInstance(); c->IsEnabled()) {
        AttachmentSignature sig{};sig.width=host.width;sig.height=host.height;sig.sample_count=texture.sampleCount;
        sig.depth_pixel_format=texture.pixelFormat;
        c->LabelEncoder(encoder,EncoderRole::kDepthResolve,sig);
        c->RecordEncoderStart(MetalGpuCensus::encoding_frame_id,EncoderKind::kCompute,EncoderRole::kDepthResolve,
            EncoderBreakReason::kComputeResolve,ClearEligibility::kNone,sig);
      }
    }
    if(!command||!encoder){error="native depth resolve encoding failed";return false;}
    uint32_t r_params[4] = {sampling ? host.x : sx, sampling ? host.y : sy,
                            sampling ? host.width : width, sampling ? host.height : height};
    uint32_t d_params[4]={sample,base,scatter_to_guest?1u:0u,width};
    [encoder setComputePipelineState:pipeline];
    [encoder setTexture:texture atIndex:0];
    [encoder setTexture:stencil atIndex:1];
    [encoder setTexture:output atIndex:2];
    [encoder setBuffer:offset_buffer offset:0 atIndex:0];
    [encoder setBuffer:guest offset:0 atIndex:1];
    [encoder setBytes:r_params length:sizeof(r_params) atIndex:2];
    [encoder setBytes:d_params length:sizeof(d_params) atIndex:3];
    uint32_t logical[4]={dst_host.x,dst_host.y,sampling?1u:0u,rs.Num()};
    [encoder setBytes:logical length:sizeof(logical) atIndex:4];
    NSUInteger tg_w = 16, tg_h = 16;
    if (pipeline.maxTotalThreadsPerThreadgroup < 256) { tg_w = 8; tg_h = 8; }
    MTLSize dispatch_grid = sampling ? MTLSizeMake(host.width,host.height,1) : MTLSizeMake(width,height,1);
    [encoder dispatchThreads:dispatch_grid threadsPerThreadgroup:MTLSizeMake(tg_w,tg_h,1)];
    if (!defer || !active_submission) {
      [encoder endEncoding];
    }
    readback_timing.Stop();
    return FinishBatchCommand(command, error, defer);
  }
}

bool RenderResolveDepthPrivate(void* device_ptr, void* queue_ptr, void* depth_texture_ptr,
                               void* sampling_texture_ptr, uint32_t sx, uint32_t sy,
                               uint32_t width, uint32_t height, uint32_t dx, uint32_t dy,
                               uint32_t render_scale, std::string& error, bool defer) {
  @autoreleasepool {
    timing::Scope val_timing(timing::ResolveCpuValidationEncoding);
    id<MTLDevice> device = (__bridge id<MTLDevice>)device_ptr;
    id<MTLCommandQueue> queue = (__bridge id<MTLCommandQueue>)queue_ptr;
    id<MTLTexture> source = (__bridge id<MTLTexture>)depth_texture_ptr;
    id<MTLTexture> target = (__bridge id<MTLTexture>)sampling_texture_ptr;
    if (!device || !queue || !source || !target || source.sampleCount != 1 || target.sampleCount != 1 ||
        (source.pixelFormat != MTLPixelFormatDepth32Float_Stencil8 && source.pixelFormat != MTLPixelFormatDepth32Float) ||
        target.pixelFormat != MTLPixelFormatR32Float) {
      error = "Render depth resolve contract invalid";
      return false;
    }
    const RenderScale rs{render_scale};
    Rect host{};
    if (!rs.Rectangle({sx, sy, width, height}, host)) {
      error = "invalid scaled depth source extent";
      return false;
    }
    const uint32_t host_dx = rs.HostCoord(dx);
    const uint32_t host_dy = rs.HostCoord(dy);
    if (uint64_t(host.x) + host.width > source.width || uint64_t(host.y) + host.height > source.height ||
        uint64_t(host_dx) + host.width > target.width || uint64_t(host_dy) + host.height > target.height) {
      error = "depth resolve rectangle outside source/destination";
      return false;
    }
    static id<MTLRenderPipelineState> s_render_depth_pso = nil;
    if (!s_render_depth_pso) {
      NSString* text = @R"(#include <metal_stdlib>
using namespace metal;
struct VertexOut {
  float4 position [[position]];
};
vertex VertexOut depth_resolve_vs(uint vid [[vertex_id]]) {
  float2 pos = (vid == 0) ? float2(-1.0f, -1.0f) : (vid == 1 ? float2(3.0f, -1.0f) : float2(-1.0f, 3.0f));
  VertexOut out;
  out.position = float4(pos, 0.0f, 1.0f);
  return out;
}
fragment float4 depth_resolve_fs(VertexOut in [[stage_in]],
                                 depth2d<float, access::read> src [[texture(0)]],
                                 constant int2& src_origin [[buffer(0)]],
                                 constant int2& dst_origin [[buffer(1)]]) {
  int2 coord = int2(in.position.xy) - dst_origin + src_origin;
  float z = src.read(uint2(coord));
  uint z24 = min(uint(saturate(z) * 16777215.0f + 0.5f), 0xFFFFFFu);
  float val = float(z24 + (z24 >> 23u)) * (1.0f / 16777216.0f);
  return float4(val, 0.0f, 0.0f, 1.0f);
}
)";
      NSError* failure = nil;
      auto options = MakeSafeCompileOptions();
      auto library = [device newLibraryWithSource:text options:options error:&failure];
      if (!library) {
        error = "native render depth resolve shader compilation failed: " + std::string(failure.localizedDescription.UTF8String ?: "unknown");
        return false;
      }
      auto desc = [MTLRenderPipelineDescriptor new];
      desc.vertexFunction = [library newFunctionWithName:@"depth_resolve_vs"];
      desc.fragmentFunction = [library newFunctionWithName:@"depth_resolve_fs"];
      desc.colorAttachments[0].pixelFormat = MTLPixelFormatR32Float;
      s_render_depth_pso = [device newRenderPipelineStateWithDescriptor:desc error:&failure];
      if (!s_render_depth_pso) {
        error = "native render depth resolve PSO failed: " + std::string(failure.localizedDescription.UTF8String ?: "unknown");
        return false;
      }
    }
    auto command = BatchCommand(queue, /*keep_render=*/false, /*keep_compute=*/false);
    auto pass = [MTLRenderPassDescriptor renderPassDescriptor];
    const bool full_target = (host_dx == 0 && host_dy == 0 && host.width == target.width && host.height == target.height);
    pass.colorAttachments[0].texture = target;
    pass.colorAttachments[0].loadAction = full_target ? MTLLoadActionDontCare : MTLLoadActionLoad;
    pass.colorAttachments[0].storeAction = MTLStoreActionStore;
    auto encoder = [command renderCommandEncoderWithDescriptor:pass];
    if (!encoder) {
      error = "native render depth resolve encoder failed";
      return false;
    }
    if (auto c = MetalGpuCensus::GetGlobalInstance(); c->IsEnabled()) {
      AttachmentSignature sig{};
      sig.width = host.width;
      sig.height = host.height;
      sig.sample_count = 1;
      sig.color_pixel_format = target.pixelFormat;
      c->LabelEncoder(encoder, EncoderRole::kDepthResolve, sig);
      c->RecordEncoderStart(MetalGpuCensus::encoding_frame_id, EncoderKind::kRender, EncoderRole::kDepthResolve,
          EncoderBreakReason::kOther, ClearEligibility::kNone, sig);
    }
    [encoder setRenderPipelineState:s_render_depth_pso];
    MTLViewport vp = { double(host_dx), double(host_dy), double(host.width), double(host.height), 0.0, 1.0 };
    [encoder setViewport:vp];
    MTLScissorRect sc = { host_dx, host_dy, host.width, host.height };
    [encoder setScissorRect:sc];
    [encoder setFragmentTexture:source atIndex:0];
    struct Coord { int32_t x, y; };
    Coord src_orig = { int32_t(host.x), int32_t(host.y) };
    Coord dst_orig = { int32_t(host_dx), int32_t(host_dy) };
    [encoder setFragmentBytes:&src_orig length:sizeof(src_orig) atIndex:0];
    [encoder setFragmentBytes:&dst_orig length:sizeof(dst_orig) atIndex:1];
    [encoder drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    [encoder endEncoding];
    val_timing.Stop();
    return FinishBatchCommand(command, error, defer);
  }
}
}
