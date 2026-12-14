#include "native_metal_color_ops.h"
#include "native_metal_timing.h"
#include "native_metal_submission.h"
#include "native_metal_scale.h"
#import <Metal/Metal.h>
#include <algorithm>
#include <cstring>
#include <cmath>
#include <map>
#include <mutex>
#include <tuple>
namespace cosmic::metal {
namespace {
bool Finish(id<MTLCommandBuffer> c,std::string& e){return FinishBatchCommand(c,e);}
bool Bounds(id<MTLTexture> t,Rect r){return t&&r.width&&r.height&&uint64_t(r.x)+r.width<=t.width&&uint64_t(r.y)+r.height<=t.height;}
id<MTLLibrary> Library(id<MTLDevice> d,NSString* source,std::string& e){timing::Scope compile(timing::ShaderTranslateCompile);NSError* n=nil;auto o=[MTLCompileOptions new];if(@available(macOS 15.0,*)){o.mathMode=MTLMathModeFast;}else{
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
o.fastMathEnabled=YES;
#pragma clang diagnostic pop
}auto l=[d newLibraryWithSource:source options:o error:&n];if(!l)e=n.localizedDescription.UTF8String ?: "Metal compilation failed";return l;}
id<MTLComputePipelineState> GuestColorDetilePipeline(id<MTLDevice> device, std::string& error) {
  static std::mutex mutex;
  static id<MTLComputePipelineState> pipeline = nil;
  std::lock_guard lock(mutex);
  if (pipeline && pipeline.device == device) return pipeline;
  NSString* source = @R"(#include <metal_stdlib>
using namespace metal;
kernel void detile_guest_rgba(device const uint* guest [[buffer(0)]],
                              device const uint* offsets [[buffer(1)]],
                              constant uint& swap_endian [[buffer(2)]],
                              texture2d<float, access::write> output [[texture(0)]],
                              uint2 p [[thread_position_in_grid]]) {
  uint w = output.get_width();
  if (p.x >= w || p.y >= output.get_height()) return;
  uint word = guest[offsets[p.y * w + p.x]];
  if (swap_endian) {
    word = ((word & 255u) << 24) | ((word & 65280u) << 8) |
           ((word >> 8) & 65280u) | (word >> 24);
  }
  const uint4 channels = (uint4(word) >> uint4(0, 8, 16, 24)) & 255u;
  output.write(float4(channels) / 255.0f, p);
}
)";
  auto library = Library(device, source, error);
  if (!library) return nil;
  NSError* failure = nil;
  pipeline = [device newComputePipelineStateWithFunction:[library newFunctionWithName:@"detile_guest_rgba"]
                                                 error:&failure];
  if (!pipeline) error = failure.localizedDescription.UTF8String ?: "guest detile pipeline failed";
  return pipeline;
}

static id<MTLComputePipelineState> GetReadPipeline(id<MTLDevice> d, bool ms, std::string& e) {
  static id<MTLComputePipelineState> s_single = nil;
  static id<MTLComputePipelineState> s_multi = nil;
  if (ms && s_multi) return s_multi;
  if (!ms && s_single) return s_single;
  NSString* source=@R"(#include <metal_stdlib>
using namespace metal;
kernel void read_single(texture2d<float,access::read> t [[texture(0)]],device uint* out [[buffer(0)]],constant uint4& r [[buffer(1)]],constant int2& options [[buffer(2)]],uint2 p [[thread_position_in_grid]]) {
 if(p.x>=r.z||p.y>=r.w)return;
 float4 c=t.read(p+r.xy);if(options.y)c=c.bgra;
 uint4 b=uint4(rint(clamp(c,0.0f,1.0f)*255.0f));out[p.y*r.z+p.x]=b.x|(b.y<<8)|(b.z<<16)|(b.w<<24);
}
kernel void read_color(texture2d_ms<float,access::read> t [[texture(0)]],device uint* out [[buffer(0)]],constant uint4& r [[buffer(1)]],constant int2& options [[buffer(2)]],uint2 p [[thread_position_in_grid]]) {
 if(p.x>=r.z||p.y>=r.w)return;
 float4 c=0;
 if(options.x>=0)c=t.read(p+r.xy,uint(options.x));
 else {for(uint i=0;i<t.get_num_samples();++i)c+=t.read(p+r.xy,i);c/=float(t.get_num_samples());}
 if(options.y)c=c.bgra;
 uint4 b=uint4(rint(clamp(c,0.0f,1.0f)*255.0f));
 out[p.y*r.z+p.x]=b.x|(b.y<<8)|(b.z<<16)|(b.w<<24);
})";
  auto l=Library(d,source,e);if(!l)return nil;NSError* n=nil;
  auto ps=[d newComputePipelineStateWithFunction:[l newFunctionWithName:ms?@"read_color":@"read_single"] error:&n];
  if(!ps){e="color pipeline allocation failed";return nil;}
  if(ms) s_multi = ps; else s_single = ps;
  return ps;
}
static id<MTLBuffer> s_read_buffer = nil;
static size_t s_read_buffer_capacity = 0;
id<MTLBuffer> GetReadBuffer(id<MTLDevice> d, size_t size) {
  if (!s_read_buffer || s_read_buffer_capacity < size) {
    s_read_buffer_capacity = std::max(size, size_t(1280 * 720 * 4));
    s_read_buffer = [d newBufferWithLength:s_read_buffer_capacity options:MTLResourceStorageModeShared];
  }
  return s_read_buffer;
}
}
bool ReadColor(void* dp,void* qp,void* tp,Rect r,int32_t sample,bool swap,std::vector<uint32_t>& words,std::string& e){
 @autoreleasepool {
 timing::Scope readback_timing(timing::ColorReadback);
 auto d=(__bridge id<MTLDevice>)dp;auto q=(__bridge id<MTLCommandQueue>)qp;auto t=(__bridge id<MTLTexture>)tp;
 bool ms=t.textureType==MTLTextureType2DMultisample;
 if(!Bounds(t,r)||t.pixelFormat!=MTLPixelFormatRGBA8Unorm||(!ms&&t.textureType!=MTLTextureType2D)||sample < -1||sample>=int32_t(t.sampleCount)){e="unsupported color read contract";return false;}
 auto ps = GetReadPipeline(d, ms, e); if(!ps) return false;
 size_t byte_size = size_t(r.width)*r.height*4;
 auto b = GetReadBuffer(d, byte_size); auto c=BatchCommand(q);auto enc=[c computeCommandEncoder];if(!b||!enc){e="color read allocation failed";return false;}
 int32_t o[2]={sample,swap};[enc setComputePipelineState:ps];[enc setTexture:t atIndex:0];[enc setBuffer:b offset:0 atIndex:0];[enc setBytes:&r length:sizeof(r) atIndex:1];[enc setBytes:o length:sizeof(o) atIndex:2];[enc dispatchThreads:MTLSizeMake(r.width,r.height,1) threadsPerThreadgroup:MTLSizeMake(8,8,1)];[enc endEncoding];if(!Finish(c,e))return false;words.resize(size_t(r.width)*r.height);std::memcpy(words.data(),b.contents,words.size()*4);return true;
 }
}
bool ResolveColorGpu(void* dp,void* qp,void* sp,void* tp,void* bp,Rect r,uint32_t dx,uint32_t dy,
                     int32_t sample,bool swap,uint32_t base,uint32_t endian,
                     const std::vector<uint32_t>& offsets,std::string& e,void* cached_offsets,
                     bool defer,uint32_t render_scale,bool direct_single_copy,
                     bool scatter_to_guest){
 @autoreleasepool {
 timing::Scope val_timing(timing::ResolveCpuValidationEncoding);
 auto d=(__bridge id<MTLDevice>)dp;auto q=(__bridge id<MTLCommandQueue>)qp;
 auto source=(__bridge id<MTLTexture>)sp;auto target=(__bridge id<MTLTexture>)tp;auto guest=(__bridge id<MTLBuffer>)bp;
  const RenderScale rs{render_scale};
  Rect host{}, dst_host{};
  if(!rs.Rectangle(r,host)||!rs.Rectangle({dx,dy,r.width,r.height},dst_host)||!Bounds(source,host)||!target||!guest||source.pixelFormat!=MTLPixelFormatRGBA8Unorm||target.pixelFormat!=MTLPixelFormatRGBA8Unorm||
     uint64_t(dst_host.x)+dst_host.width>target.width||uint64_t(dst_host.y)+dst_host.height>target.height||sample< -1||sample>=int32_t(source.sampleCount)||
    (endian!=0&&endian!=2)||offsets.size()!=size_t(r.width)*r.height){e="GPU color resolve contract invalid";return false;}
 if(!cached_offsets) {
   for(auto offset:offsets)if((offset&3)||uint64_t(base)+offset+4>guest.length){e="GPU color resolve guest bounds invalid";return false;}
 }
 bool ms=source.sampleCount>1;
 const bool direct=direct_single_copy;
 const bool can_vec4=direct_single_copy && !scatter_to_guest;
 if(direct&&timing::active)++timing::active->counters.direct_single_color_resolves;
 static std::map<std::tuple<void*,bool,bool,bool>,id<MTLComputePipelineState>> pipelines;
 auto key=std::make_tuple((__bridge void*)d,ms,direct,can_vec4);auto pipeline=pipelines[key];
 if(!pipeline){
 NSString* text=@R"(#include <metal_stdlib>
using namespace metal;
 inline bool is_rep_texel(uint2 p, uint scale_x2, thread uint2& guest_p) {
   if ((scale_x2 & 1u) == 0u) {
     uint s = scale_x2 >> 1u;
     if (any(p % s != uint2(s >> 1u))) return false;
     guest_p = p / s;
     return true;
   }
   guest_p = (p * 2u) / scale_x2;
   return all(((guest_p * scale_x2 + 1u) >> 1u) == p);
 }
 void store(float4 c,uint2 p,constant uint4& hr,constant uint4& dest,constant int4& options,
           device const uint* offsets,device uint* guest,texture2d<float,access::write> target){
 if(options.y)c=c.bgra;
 uint4 b=uint4(rint(clamp(c,0.0f,1.0f)*255.0f));
 uint word=b.x|(b.y<<8)|(b.z<<16)|(b.w<<24);
  target.write(float4(b)/255.0f,p+dest.xy);
  if(options.w==0)return;
  uint2 guest_p;
  if(!is_rep_texel(p, uint(options.z), guest_p)) return;
  uint guest_w = uint(options.w);
  if(guest_p.x>=guest_w)return;
 if(dest.w==2)word=((word&255)<<24)|((word&65280)<<8)|((word>>8)&65280)|(word>>24);
  guest[(dest.z+offsets[guest_p.y*guest_w+guest_p.x])/4]=word;
}
kernel void single(texture2d<float,access::read> source [[texture(0)]],texture2d<float,access::write> target [[texture(1)]],
  device uint* guest [[buffer(0)]],device const uint* offsets [[buffer(1)]],constant uint4& hr [[buffer(2)]],constant uint4& dest [[buffer(3)]],constant int4& options [[buffer(4)]],uint2 p [[thread_position_in_grid]]){
  if(p.x>=hr.z||p.y>=hr.w)return;store(source.read(p+hr.xy),p,hr,dest,options,offsets,guest,target);
}
// Single-sample source is already RGBA8 UNORM. Preserve its exact normalized
// value directly; only guest RAM's representative texels need integer packing.
kernel void single_direct(texture2d<float,access::read> source [[texture(0)]],texture2d<float,access::write> target [[texture(1)]],
  device uint* guest [[buffer(0)]],device const uint* offsets [[buffer(1)]],constant uint4& hr [[buffer(2)]],constant uint4& dest [[buffer(3)]],constant int4& options [[buffer(4)]],uint2 p [[thread_position_in_grid]]){
  if(p.x>=hr.z||p.y>=hr.w)return;
  float4 c=source.read(p+hr.xy);if(options.y)c=c.bgra;
  target.write(c,p+dest.xy);
  if(options.w==0)return;
  uint2 guest_p;
  if(!is_rep_texel(p, uint(options.z), guest_p)) return;
  uint guest_w = uint(options.w);
  if(guest_p.x>=guest_w)return;
  uint4 b=uint4(rint(clamp(c,0.0f,1.0f)*255.0f));
  uint word=b.x|(b.y<<8)|(b.z<<16)|(b.w<<24);
  if(dest.w==2)word=((word&255)<<24)|((word&65280)<<8)|((word>>8)&65280)|(word>>24);
  guest[(dest.z+offsets[guest_p.y*guest_w+guest_p.x])/4]=word;
}
// Fast vectorized 4x1 unrolled kernel for offscreen resolves without guest RAM scatter.
kernel void single_direct_vec4(texture2d<half,access::read> source [[texture(0)]],
                               texture2d<half,access::write> target [[texture(1)]],
                               device uint* guest [[buffer(0)]],
                               device const uint* offsets [[buffer(1)]],
                               constant uint4& hr [[buffer(2)]],
                               constant uint4& dest [[buffer(3)]],
                               constant int4& options [[buffer(4)]],
                               uint2 gid [[thread_position_in_grid]]){
  const uint total_w = hr.z;
  const uint total_h = hr.w;
  const uint y = gid.y;
  if (y >= total_h) return;
  const uint x0 = gid.x * 4;
  if (x0 >= total_w) return;
  const uint src_y = y + hr.y;
  const uint dst_y = y + dest.y;
  const uint src_x = x0 + hr.x;
  const uint dst_x = x0 + dest.x;
  const bool swap = (options.y != 0);

  if (x0 + 3 < total_w) {
    half4 c0 = source.read(uint2(src_x + 0, src_y));
    half4 c1 = source.read(uint2(src_x + 1, src_y));
    half4 c2 = source.read(uint2(src_x + 2, src_y));
    half4 c3 = source.read(uint2(src_x + 3, src_y));
    if (swap) {
      c0 = c0.bgra;
      c1 = c1.bgra;
      c2 = c2.bgra;
      c3 = c3.bgra;
    }
    target.write(c0, uint2(dst_x + 0, dst_y));
    target.write(c1, uint2(dst_x + 1, dst_y));
    target.write(c2, uint2(dst_x + 2, dst_y));
    target.write(c3, uint2(dst_x + 3, dst_y));
  } else {
    for (uint i = 0; i < 4 && (x0 + i) < total_w; ++i) {
      half4 c = source.read(uint2(src_x + i, src_y));
      if (swap) c = c.bgra;
      target.write(c, uint2(dst_x + i, dst_y));
    }
  }
}
kernel void multi(texture2d_ms<float,access::read> source [[texture(0)]],texture2d<float,access::write> target [[texture(1)]],
  device uint* guest [[buffer(0)]],device const uint* offsets [[buffer(1)]],constant uint4& hr [[buffer(2)]],constant uint4& dest [[buffer(3)]],constant int4& options [[buffer(4)]],uint2 p [[thread_position_in_grid]]){
  if(p.x>=hr.z||p.y>=hr.w)return;float4 c=0;
  if(options.x>=0)c=source.read(p+hr.xy,uint(options.x));else{for(uint i=0;i<source.get_num_samples();++i)c+=source.read(p+hr.xy,i);c/=float(source.get_num_samples());}
 store(c,p,hr,dest,options,offsets,guest,target);
}
kernel void multi_direct(texture2d_ms<float,access::read> source [[texture(0)]],texture2d<float,access::write> target [[texture(1)]],
  device uint* guest [[buffer(0)]],device const uint* offsets [[buffer(1)]],constant uint4& hr [[buffer(2)]],constant uint4& dest [[buffer(3)]],constant int4& options [[buffer(4)]],uint2 p [[thread_position_in_grid]]){
  if(p.x>=hr.z||p.y>=hr.w)return;
  float4 c=0;
  if(options.x>=0)c=source.read(p+hr.xy,uint(options.x));
  else if(source.get_num_samples()==2)c=(source.read(p+hr.xy,0)+source.read(p+hr.xy,1))*0.5f;
  else{for(uint i=0;i<source.get_num_samples();++i)c+=source.read(p+hr.xy,i);c/=float(source.get_num_samples());}
  if(options.y)c=c.bgra;
  target.write(c,p+dest.xy);
  if(options.w==0)return;
  uint2 guest_p;
  if(!is_rep_texel(p, uint(options.z), guest_p)) return;
  uint guest_w = uint(options.w);
  if(guest_p.x>=guest_w)return;
  uint4 b=uint4(rint(clamp(c,0.0f,1.0f)*255.0f));
  uint word=b.x|(b.y<<8)|(b.z<<16)|(b.w<<24);
  if(dest.w==2)word=((word&255)<<24)|((word&65280)<<8)|((word>>8)&65280)|(word>>24);
  guest[(dest.z+offsets[guest_p.y*guest_w+guest_p.x])/4]=word;
}
kernel void multi_direct_vec4(texture2d_ms<half,access::read> source [[texture(0)]],
                              texture2d<half,access::write> target [[texture(1)]],
                              device uint* guest [[buffer(0)]],
                              device const uint* offsets [[buffer(1)]],
                              constant uint4& hr [[buffer(2)]],
                              constant uint4& dest [[buffer(3)]],
                              constant int4& options [[buffer(4)]],
                              uint2 gid [[thread_position_in_grid]]){
  const uint total_w = hr.z;
  const uint total_h = hr.w;
  const uint y = gid.y;
  if (y >= total_h) return;
  const uint x0 = gid.x * 4;
  if (x0 >= total_w) return;
  const uint src_y = y + hr.y;
  const uint dst_y = y + dest.y;
  const uint src_x = x0 + hr.x;
  const uint dst_x = x0 + dest.x;
  const bool swap = (options.y != 0);
  const int sample_idx = options.x;

  if (x0 + 3 < total_w) {
    half4 c0, c1, c2, c3;
    if (sample_idx >= 0) {
      c0 = source.read(uint2(src_x + 0, src_y), uint(sample_idx));
      c1 = source.read(uint2(src_x + 1, src_y), uint(sample_idx));
      c2 = source.read(uint2(src_x + 2, src_y), uint(sample_idx));
      c3 = source.read(uint2(src_x + 3, src_y), uint(sample_idx));
    } else if (source.get_num_samples() == 2) {
      c0 = (source.read(uint2(src_x + 0, src_y), 0) + source.read(uint2(src_x + 0, src_y), 1)) * 0.5h;
      c1 = (source.read(uint2(src_x + 1, src_y), 0) + source.read(uint2(src_x + 1, src_y), 1)) * 0.5h;
      c2 = (source.read(uint2(src_x + 2, src_y), 0) + source.read(uint2(src_x + 2, src_y), 1)) * 0.5h;
      c3 = (source.read(uint2(src_x + 3, src_y), 0) + source.read(uint2(src_x + 3, src_y), 1)) * 0.5h;
    } else {
      c0 = 0; c1 = 0; c2 = 0; c3 = 0;
      for (uint s = 0; s < source.get_num_samples(); ++s) {
        c0 += source.read(uint2(src_x + 0, src_y), s);
        c1 += source.read(uint2(src_x + 1, src_y), s);
        c2 += source.read(uint2(src_x + 2, src_y), s);
        c3 += source.read(uint2(src_x + 3, src_y), s);
      }
      half inv = 1.0h / half(source.get_num_samples());
      c0 *= inv; c1 *= inv; c2 *= inv; c3 *= inv;
    }
    if (swap) {
      c0 = c0.bgra;
      c1 = c1.bgra;
      c2 = c2.bgra;
      c3 = c3.bgra;
    }
    target.write(c0, uint2(dst_x + 0, dst_y));
    target.write(c1, uint2(dst_x + 1, dst_y));
    target.write(c2, uint2(dst_x + 2, dst_y));
    target.write(c3, uint2(dst_x + 3, dst_y));
  } else {
    for (uint i = 0; i < 4 && (x0 + i) < total_w; ++i) {
      half4 c;
      if (sample_idx >= 0) {
        c = source.read(uint2(src_x + i, src_y), uint(sample_idx));
      } else if (source.get_num_samples() == 2) {
        c = (source.read(uint2(src_x + i, src_y), 0) + source.read(uint2(src_x + i, src_y), 1)) * 0.5h;
      } else {
        c = 0;
        for (uint s = 0; s < source.get_num_samples(); ++s) c += source.read(uint2(src_x + i, src_y), s);
        c /= half(source.get_num_samples());
      }
      if (swap) c = c.bgra;
      target.write(c, uint2(dst_x + i, dst_y));
    }
  }
}
)";
 auto library=Library(d,text,e);if(!library)return false;NSError* error=nil;
 NSString* kName = can_vec4 ? (ms ? @"multi_direct_vec4" : @"single_direct_vec4")
                            : (ms ? (direct ? @"multi_direct" : @"multi") : (direct ? @"single_direct" : @"single"));
 pipeline=[d newComputePipelineStateWithFunction:[library newFunctionWithName:kName] error:&error];
 if(!pipeline){e=error.localizedDescription.UTF8String?:"GPU resolve pipeline failed";return false;}pipelines[key]=pipeline;
 }
 auto offset_buffer=(__bridge id<MTLBuffer>)cached_offsets;
 if(!offset_buffer)offset_buffer=[d newBufferWithBytes:offsets.data() length:offsets.size()*4 options:MTLResourceStorageModeShared];
 if(offset_buffer.length<offsets.size()*4){e="GPU resolve offset buffer too small";return false;}
 auto command=BatchCommand(q, /*keep_render=*/false, /*keep_compute=*/defer);
 id<MTLComputeCommandEncoder> encoder = nil;
 if (defer && active_submission && active_submission->compute_encoder) {
   encoder = active_submission->compute_encoder;
 }
 if (!encoder) {
   if (active_submission) active_submission->EndCompute();
   encoder = [command computeCommandEncoder];
   if (defer && active_submission) active_submission->compute_encoder = encoder;
   if (auto c=MetalGpuCensus::GetGlobalInstance(); c->IsEnabled()) {
     AttachmentSignature sig{};sig.width=host.width;sig.height=host.height;sig.sample_count=source.sampleCount;
     sig.color_pixel_format=source.pixelFormat;
     c->LabelEncoder(encoder,EncoderRole::kColorResolve,sig);
     c->RecordEncoderStart(MetalGpuCensus::encoding_frame_id,EncoderKind::kCompute,EncoderRole::kColorResolve,
         EncoderBreakReason::kComputeResolve,ClearEligibility::kNone,sig);
   }
 }
 if(!offset_buffer||!encoder){e="GPU resolve encoding allocation failed";return false;}
 uint32_t dest[4]={dst_host.x,dst_host.y,base,endian};int32_t options[4]={sample,swap,int32_t(rs.Num()),scatter_to_guest?int32_t(r.width):0};
 [encoder setComputePipelineState:pipeline];[encoder setTexture:source atIndex:0];[encoder setTexture:target atIndex:1];
 [encoder setBuffer:guest offset:0 atIndex:0];[encoder setBuffer:offset_buffer offset:0 atIndex:1];
 [encoder setBytes:&host length:sizeof(host) atIndex:2];[encoder setBytes:dest length:sizeof(dest) atIndex:3];[encoder setBytes:options length:sizeof(options) atIndex:4];
 NSUInteger tg_w = 16, tg_h = 16;
 if (pipeline.maxTotalThreadsPerThreadgroup < 256) { tg_w = 8; tg_h = 8; }
 const MTLSize grid_size = can_vec4 ? MTLSizeMake((host.width + 3) / 4, host.height, 1)
                                    : MTLSizeMake(host.width, host.height, 1);
 [encoder dispatchThreads:grid_size threadsPerThreadgroup:MTLSizeMake(tg_w,tg_h,1)];
 if (!defer || !active_submission) {
   [encoder endEncoding];
 }
 val_timing.Stop();
 if(defer) return FinishBatchCommand(command,e,true);
 timing::Scope wait_timing(timing::ResolveCompletionWait);
 return FinishBatchCommand(command,e,false);
 }
}

bool HardwareResolveColorPrivate(void* /*dp*/,void* qp,void* sp,void* tp,std::string& e,bool defer){
 @autoreleasepool {
 timing::Scope val_timing(timing::ResolveCpuValidationEncoding);
 auto q=(__bridge id<MTLCommandQueue>)qp;
 auto source=(__bridge id<MTLTexture>)sp;auto target=(__bridge id<MTLTexture>)tp;
 if(!source||!target||source.sampleCount<=1||target.sampleCount!=1||
    source.storageMode==MTLStorageModeMemoryless||
    source.width!=target.width||source.height!=target.height||
    source.pixelFormat!=MTLPixelFormatRGBA8Unorm||target.pixelFormat!=MTLPixelFormatRGBA8Unorm){
   e="Hardware MSAA color resolve contract invalid";return false;
 }
 auto command=BatchCommand(q,/*keep_render=*/false,/*keep_compute=*/false);
 auto pass=[MTLRenderPassDescriptor renderPassDescriptor];
 pass.colorAttachments[0].texture=source;
 pass.colorAttachments[0].loadAction=MTLLoadActionLoad;
 pass.colorAttachments[0].resolveTexture=target;
 pass.colorAttachments[0].storeAction=MTLStoreActionStoreAndMultisampleResolve;
 auto encoder=[command renderCommandEncoderWithDescriptor:pass];
 if(!encoder){e="Hardware MSAA resolve encoder failed";return false;}
 [encoder endEncoding];
 val_timing.Stop();
 return FinishBatchCommand(command,e,defer);
 }
}

bool BlitResolveColorPrivate(void* dp,void* qp,void* sp,void* tp,Rect host_rect,
                             uint32_t host_dx,uint32_t host_dy,std::string& e,bool defer){
 @autoreleasepool {
 (void)dp;
 auto q=(__bridge id<MTLCommandQueue>)qp;
 auto source=(__bridge id<MTLTexture>)sp;auto target=(__bridge id<MTLTexture>)tp;
 if(!source||!target||source.sampleCount!=1||target.sampleCount!=1||
    !Bounds(source,host_rect)||
    uint64_t(host_dx)+host_rect.width>target.width||uint64_t(host_dy)+host_rect.height>target.height||
    source.pixelFormat!=target.pixelFormat||
    (source.pixelFormat!=MTLPixelFormatRGBA8Unorm &&
     source.pixelFormat!=MTLPixelFormatDepth32Float_Stencil8 &&
     source.pixelFormat!=MTLPixelFormatDepth32Float)){
   e="Blit single-sample resolve contract invalid";return false;
 }
 auto command=BatchCommand(q,/*keep_render=*/false,/*keep_compute=*/false);
 auto blit=[command blitCommandEncoder];
 if(!blit){e="Blit resolve encoder failed";return false;}
 [blit copyFromTexture:source sourceSlice:0 sourceLevel:0
          sourceOrigin:MTLOriginMake(host_rect.x,host_rect.y,0)
            sourceSize:MTLSizeMake(host_rect.width,host_rect.height,1)
             toTexture:target destinationSlice:0 destinationLevel:0
      destinationOrigin:MTLOriginMake(host_dx,host_dy,0)];
 [blit endEncoding];
 return FinishBatchCommand(command,e,defer);
 }
}

static id<MTLRenderPipelineState> RenderResolvePipeline(id<MTLDevice> d, std::string& e) {
  static std::mutex mutex;
  std::lock_guard lock(mutex);
 static id<MTLRenderPipelineState> pipeline = nil;
 if (!pipeline || pipeline.device != d) {
   NSString* text=@R"(#include <metal_stdlib>
using namespace metal;
struct VertexOut {
  float4 position [[position]];
};
vertex VertexOut resolve_vs(uint vid [[vertex_id]]) {
  float2 pos = (vid == 0) ? float2(-1.0f, -1.0f) : (vid == 1 ? float2(3.0f, -1.0f) : float2(-1.0f, 3.0f));
  VertexOut out;
  out.position = float4(pos, 0.0f, 1.0f);
  return out;
}
fragment half4 resolve_fs(VertexOut in [[stage_in]],
                          texture2d<half, access::read> src [[texture(0)]],
                          constant int2& src_origin [[buffer(0)]],
                          constant int2& dst_origin [[buffer(1)]],
                          constant int& swap_rb [[buffer(2)]]) {
  int2 coord = int2(in.position.xy) - dst_origin + src_origin;
  half4 c = src.read(uint2(coord));
  if (swap_rb) c = c.bgra;
  return c;
}
)";
   auto library=Library(d,text,e);if(!library)return nil;
   auto desc=[MTLRenderPipelineDescriptor new];
   desc.vertexFunction=[library newFunctionWithName:@"resolve_vs"];
   desc.fragmentFunction=[library newFunctionWithName:@"resolve_fs"];
   desc.colorAttachments[0].pixelFormat=MTLPixelFormatRGBA8Unorm;
   NSError* err=nil;
   pipeline=[d newRenderPipelineStateWithDescriptor:desc error:&err];
   if(!pipeline){e=err.localizedDescription.UTF8String?:"Render resolve PSO failed";return nil;}
 }
  return pipeline;
}

bool RenderResolveColorPrivate(void* dp,void* qp,void* sp,void* tp,Rect host_rect,
                              uint32_t host_dx,uint32_t host_dy,bool swap_rb,
                              std::string& e,bool defer){
 @autoreleasepool {
 timing::Scope val_timing(timing::ResolveCpuValidationEncoding);
 auto d=(__bridge id<MTLDevice>)dp;
 auto q=(__bridge id<MTLCommandQueue>)qp;
 auto source=(__bridge id<MTLTexture>)sp;auto target=(__bridge id<MTLTexture>)tp;
 if(!source||!target||source.sampleCount!=1||target.sampleCount!=1||
    !Bounds(source,host_rect)||
    uint64_t(host_dx)+host_rect.width>target.width||uint64_t(host_dy)+host_rect.height>target.height||
    source.pixelFormat!=MTLPixelFormatRGBA8Unorm||target.pixelFormat!=MTLPixelFormatRGBA8Unorm){
   e="Render single-sample color resolve contract invalid";return false;
 }
 auto pipeline = RenderResolvePipeline(d, e);
 if (!pipeline) return false;
 auto command=BatchCommand(q,/*keep_render=*/false,/*keep_compute=*/false);
 auto pass=[MTLRenderPassDescriptor renderPassDescriptor];
 const bool full_target = (host_dx == 0 && host_dy == 0 && host_rect.width == target.width && host_rect.height == target.height);
 pass.colorAttachments[0].texture = target;
 pass.colorAttachments[0].loadAction = full_target ? MTLLoadActionDontCare : MTLLoadActionLoad;
 pass.colorAttachments[0].storeAction = MTLStoreActionStore;
 auto encoder=[command renderCommandEncoderWithDescriptor:pass];
 if(!encoder){e="Render resolve encoder failed";return false;}
 if (auto c=MetalGpuCensus::GetGlobalInstance(); c->IsEnabled()) {
   AttachmentSignature sig{};sig.width=host_rect.width;sig.height=host_rect.height;sig.sample_count=1;
   sig.color_pixel_format=target.pixelFormat;
   c->LabelEncoder(encoder,EncoderRole::kColorResolve,sig);
   c->RecordEncoderStart(MetalGpuCensus::encoding_frame_id,EncoderKind::kRender,EncoderRole::kColorResolve,
       EncoderBreakReason::kOther,ClearEligibility::kNone,sig);
 }
 [encoder setRenderPipelineState:pipeline];
 MTLViewport vp = { double(host_dx), double(host_dy), double(host_rect.width), double(host_rect.height), 0.0, 1.0 };
 [encoder setViewport:vp];
 MTLScissorRect sc = { host_dx, host_dy, host_rect.width, host_rect.height };
 [encoder setScissorRect:sc];
 [encoder setFragmentTexture:source atIndex:0];
 struct Coord { int32_t x, y; };
 Coord src_orig = { int32_t(host_rect.x), int32_t(host_rect.y) };
 Coord dst_orig = { int32_t(host_dx), int32_t(host_dy) };
 int32_t swap_flag = swap_rb ? 1 : 0;
 [encoder setFragmentBytes:&src_orig length:sizeof(src_orig) atIndex:0];
 [encoder setFragmentBytes:&dst_orig length:sizeof(dst_orig) atIndex:1];
 [encoder setFragmentBytes:&swap_flag length:sizeof(swap_flag) atIndex:2];
 [encoder drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
 [encoder endEncoding];
 val_timing.Stop();
 return FinishBatchCommand(command,e,defer);
 }
}

static id<MTLRenderPipelineState> SeedPipeline(id<MTLDevice> d, std::string& e) {
  static std::mutex mutex;
  std::lock_guard lock(mutex);
  static id<MTLRenderPipelineState> pipeline = nil;
  if (!pipeline || pipeline.device != d) {
    NSString* text=@R"(#include <metal_stdlib>
using namespace metal;
struct SeedOut {
  float4 position [[position]];
  float2 uv;
};
vertex SeedOut seed_vs(uint vid [[vertex_id]]) {
  float2 p = (vid == 0) ? float2(-1.0f, -1.0f) : (vid == 1 ? float2(3.0f, -1.0f) : float2(-1.0f, 3.0f));
  SeedOut out;
  out.position = float4(p, 0.0f, 1.0f);
  out.uv = float2((p.x + 1.0f) * 0.5f, (1.0f - p.y) * 0.5f);
  return out;
}
fragment half4 seed_fs(SeedOut in [[stage_in]],
                       texture2d<half> src [[texture(0)]],
                       constant uint& swap_rb [[buffer(0)]]) {
  constexpr sampler s(coord::normalized, filter::nearest, address::clamp_to_edge);
  half4 c = src.sample(s, in.uv);
  return swap_rb ? half4(c.b, c.g, c.r, c.a) : c;
}
)";
    NSError* err=nil;
    timing::Scope compile(timing::ShaderTranslateCompile);
    auto lib=[d newLibraryWithSource:text options:nil error:&err];
    compile.Stop();
    if(!lib){e=err?err.localizedDescription.UTF8String:"seed shader compile failed";return nil;}
    auto desc=[MTLRenderPipelineDescriptor new];
    desc.vertexFunction=[lib newFunctionWithName:@"seed_vs"];
    desc.fragmentFunction=[lib newFunctionWithName:@"seed_fs"];
    desc.colorAttachments[0].pixelFormat=MTLPixelFormatRGBA8Unorm;
    pipeline=[d newRenderPipelineStateWithDescriptor:desc error:&err];
    if(!pipeline){e=err?err.localizedDescription.UTF8String:"seed pso failed";return nil;}
  }
  return pipeline;
}

bool SeedResolvedColorFromGuest(void* dp,void* qp,void* sp,void* tp,
                                uint32_t dst_w,uint32_t dst_h,bool swap_rb,
                                std::string& e,bool defer){
 @autoreleasepool {
  auto d=(__bridge id<MTLDevice>)dp;
  auto q=(__bridge id<MTLCommandQueue>)qp;
  auto source=(__bridge id<MTLTexture>)sp;
  auto target=(__bridge id<MTLTexture>)tp;
  if(!d||!q||!source||!target||!dst_w||!dst_h||dst_w>target.width||dst_h>target.height||
     source.pixelFormat!=MTLPixelFormatRGBA8Unorm||target.pixelFormat!=MTLPixelFormatRGBA8Unorm){
    return false;
  }
  auto pipeline = SeedPipeline(d, e);
  if (!pipeline) return false;
  auto command=BatchCommand(q);
  if(!command){e="seed command buffer unavailable";return false;}
  auto rp=[MTLRenderPassDescriptor renderPassDescriptor];
  rp.colorAttachments[0].texture=target;
  rp.colorAttachments[0].loadAction=(dst_w==target.width&&dst_h==target.height)?MTLLoadActionDontCare:MTLLoadActionLoad;
  rp.colorAttachments[0].storeAction=MTLStoreActionStore;
  auto enc=[command renderCommandEncoderWithDescriptor:rp];
  if(!enc){e="seed render encoder unavailable";return false;}
  [enc setViewport:MTLViewport{0.0,0.0,double(dst_w),double(dst_h),0.0,1.0}];
  [enc setScissorRect:MTLScissorRect{0,0,dst_w,dst_h}];
  [enc setRenderPipelineState:pipeline];
  [enc setFragmentTexture:source atIndex:0];
  uint32_t swap_flag=swap_rb?1u:0u;
  [enc setFragmentBytes:&swap_flag length:sizeof(swap_flag) atIndex:0];
  [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
  [enc endEncoding];
  return FinishBatchCommand(command,e,defer);
 }
}

static id<MTLComputePipelineState> ScatterPipeline(id<MTLDevice> d, std::string& e) {
  static std::mutex mutex;
  std::lock_guard lock(mutex);
 static id<MTLComputePipelineState> pipeline = nil;
 if (!pipeline || pipeline.device != d) {
   NSString* text=@R"(#include <metal_stdlib>
using namespace metal;
kernel void scatter_guest_1x(texture2d<float,access::read> source [[texture(0)]],
                             device uint* guest [[buffer(0)]],
                             device const uint* offsets [[buffer(1)]],
                             constant uint4& r [[buffer(2)]],
                             constant uint4& dest [[buffer(3)]],
                             constant int4& options [[buffer(4)]],
                             uint2 gp [[thread_position_in_grid]]){
  if(gp.x>=r.z||gp.y>=r.w)return;
  uint scale_x2=uint(options.z);
  uint2 gpos=gp+r.xy;
  uint2 hp=((scale_x2&1u)==0u) ? (gpos*(scale_x2>>1u)+uint2(scale_x2>>2u)) : ((gpos*scale_x2+1u)>>1u);
  float4 c=source.read(hp);
  if(options.y)c=c.bgra;
  uint4 b=uint4(rint(clamp(c,0.0f,1.0f)*255.0f));
  uint word=b.x|(b.y<<8)|(b.z<<16)|(b.w<<24);
  if(dest.w==2)word=((word&255)<<24)|((word&65280)<<8)|((word>>8)&65280)|(word>>24);
  guest[(dest.z+offsets[gp.y*r.z+gp.x])/4]=word;
})";
   auto library=Library(d,text,e);if(!library)return nil;NSError* error=nil;
   pipeline=[d newComputePipelineStateWithFunction:[library newFunctionWithName:@"scatter_guest_1x"] error:&error];
   if(!pipeline){e=error.localizedDescription.UTF8String?:"1x scatter pipeline failed";return nil;}
 }
  return pipeline;
}

bool ScatterResolvedColorToGuestGpu(void* dp,void* qp,void* sp,void* bp,Rect r,uint32_t dx,uint32_t dy,
                                    bool swap,uint32_t base,uint32_t endian,
                                    const std::vector<uint32_t>& offsets,std::string& e,
                                    void* cached_offsets,bool defer,uint32_t render_scale){
 @autoreleasepool {
 timing::Scope val_timing(timing::ResolveCpuValidationEncoding);
 auto d=(__bridge id<MTLDevice>)dp;auto q=(__bridge id<MTLCommandQueue>)qp;
 auto source=(__bridge id<MTLTexture>)sp;auto guest=(__bridge id<MTLBuffer>)bp;
 Rect host{};
 if(!RenderScale{render_scale}.Rectangle(r,host)||!Bounds(source,host)||!guest||
    source.pixelFormat!=MTLPixelFormatRGBA8Unorm||source.sampleCount!=1||
    (endian!=0&&endian!=2)||offsets.size()!=size_t(r.width)*r.height){
   e="GPU 1x guest scatter contract invalid";return false;
 }
 auto pipeline = ScatterPipeline(d, e);
 if (!pipeline) return false;
 auto offset_buffer=(__bridge id<MTLBuffer>)cached_offsets;
 if(!offset_buffer)offset_buffer=[d newBufferWithBytes:offsets.data() length:offsets.size()*4 options:MTLResourceStorageModeShared];
 auto command=BatchCommand(q,/*keep_render=*/false,/*keep_compute=*/defer);
 id<MTLComputeCommandEncoder> encoder=(defer&&active_submission&&active_submission->compute_encoder)?active_submission->compute_encoder:nil;
 if(!encoder){
   if(active_submission)active_submission->EndCompute();
   encoder=[command computeCommandEncoder];
   if(defer&&active_submission)active_submission->compute_encoder=encoder;
 }
 uint32_t dest[4]={dx,dy,base,endian};int32_t options[4]={-1,swap,int32_t(RenderScale{render_scale}.Num()),0};
 [encoder setComputePipelineState:pipeline];[encoder setTexture:source atIndex:0];
 [encoder setBuffer:guest offset:0 atIndex:0];[encoder setBuffer:offset_buffer offset:0 atIndex:1];
 [encoder setBytes:&r length:sizeof(r) atIndex:2];[encoder setBytes:dest length:sizeof(dest) atIndex:3];
 [encoder setBytes:options length:sizeof(options) atIndex:4];
 [encoder dispatchThreads:MTLSizeMake(r.width,r.height,1) threadsPerThreadgroup:MTLSizeMake(16,16,1)];
 if(!defer||!active_submission)[encoder endEncoding];
 val_timing.Stop();
 return FinishBatchCommand(command,e,defer);
 }
}

bool WarmupColorResolvePipelines(void* device, std::string& error) {
  @autoreleasepool {
    if (!device) { error = "missing color resolve device"; return false; }
    auto d = (__bridge id<MTLDevice>)device;
    // A partial RGBA8 resolve can require all four in one frame. Try each
    // independently so a failed compile doesn't leave the others cold.
    bool ready = GuestColorDetilePipeline(d, error) != nil;
    ready &= RenderResolvePipeline(d, error) != nil;
    ready &= ScatterPipeline(d, error) != nil;
    ready &= SeedPipeline(d, error) != nil;
    return ready;
  }
}

bool DetileGuestColor(void* dp, void* qp, void* guest_buffer, uint32_t base,
                      void* offsets, void* destination, bool swap_endian, std::string& error) {
  auto device = (__bridge id<MTLDevice>)dp;
  auto queue = (__bridge id<MTLCommandQueue>)qp;
  auto guest = (__bridge id<MTLBuffer>)guest_buffer;
  auto offset_buffer = (__bridge id<MTLBuffer>)offsets;
  auto target = (__bridge id<MTLTexture>)destination;
  if (!active_submission || !guest || base % 4 || base >= guest.length ||
      target.pixelFormat != MTLPixelFormatRGBA8Unorm ||
      offset_buffer.length < target.width * target.height * sizeof(uint32_t)) {
    return false;
  }
  auto pipeline = GuestColorDetilePipeline(device, error);
  if (!pipeline) return false;
  auto command = BatchCommand(queue);
  auto encoder = [command computeCommandEncoder];
  if (!encoder) return false;
  encoder.label = @"GuestTexture.DetilePartialResolve";
  const uint32_t swap = swap_endian;
  [encoder setComputePipelineState:pipeline];
  [encoder setBuffer:guest offset:base atIndex:0];
  [encoder setBuffer:offset_buffer offset:0 atIndex:1];
  [encoder setBytes:&swap length:sizeof(swap) atIndex:2];
  [encoder setTexture:target atIndex:0];
  [encoder memoryBarrierWithScope:MTLBarrierScopeBuffers];
  const NSUInteger rows = std::min<NSUInteger>(8, pipeline.maxTotalThreadsPerThreadgroup / 8);
  [encoder dispatchThreads:MTLSizeMake(target.width, target.height, 1)
     threadsPerThreadgroup:MTLSizeMake(8, rows, 1)];
  [encoder endEncoding];
  return true;
}

static id<MTLRenderPipelineState> GetAttachmentsRectPipeline(id<MTLDevice> d,
                                                             MTLPixelFormat color_fmt,
                                                             MTLPixelFormat depth_fmt,
                                                             uint32_t sample_count,
                                                             bool write_color,
                                                             bool write_depth,
                                                             std::string& e) {
  using Key = std::tuple<void*, uint32_t, uint32_t, uint32_t, bool, bool>;
  static std::map<Key, id<MTLRenderPipelineState>> s_pipelines;
  static std::mutex s_mutex;
  Key key{(__bridge void*)d, uint32_t(color_fmt), uint32_t(depth_fmt), sample_count, write_color, write_depth};
  {
    std::lock_guard<std::mutex> lock(s_mutex);
    if (auto it = s_pipelines.find(key); it != s_pipelines.end()) {
      timing::CountClearStateHit();
      return it->second;
    }
  }
  NSString* source = @R"(#include <metal_stdlib>
using namespace metal;
vertex float4 clear_vs(uint i [[vertex_id]]) {
  float2 p[3] = {float2(-1, -1), float2(3, -1), float2(-1, 3)};
  return float4(p[i], 0, 1);
}
fragment float4 clear_color_ps(constant float4& c [[buffer(0)]]) {
  return c;
}
struct ClearDepthOut {
  float z [[depth(any)]];
};
fragment ClearDepthOut clear_depth_ps(constant float& z [[buffer(0)]]) {
  return ClearDepthOut{z};
}
struct ClearCombinedOut {
  float4 color [[color(0)]];
  float depth [[depth(any)]];
};
fragment ClearCombinedOut clear_combined_ps(constant float4& c [[buffer(0)]],
                                           constant float& z [[buffer(1)]]) {
  return ClearCombinedOut{c, z};
}
)";
  auto l = Library(d, source, e);
  if (!l) return nil;
  auto pd = [MTLRenderPipelineDescriptor new];
  pd.vertexFunction = [l newFunctionWithName:@"clear_vs"];
  pd.rasterSampleCount = sample_count;

  if (write_color && write_depth) {
    pd.fragmentFunction = [l newFunctionWithName:@"clear_combined_ps"];
    pd.colorAttachments[0].pixelFormat = color_fmt;
    pd.colorAttachments[0].writeMask = MTLColorWriteMaskAll;
    pd.depthAttachmentPixelFormat = depth_fmt;
    pd.stencilAttachmentPixelFormat = depth_fmt;
  } else if (write_color) {
    pd.fragmentFunction = [l newFunctionWithName:@"clear_color_ps"];
    pd.colorAttachments[0].pixelFormat = color_fmt;
    pd.colorAttachments[0].writeMask = MTLColorWriteMaskAll;
    if (depth_fmt != MTLPixelFormatInvalid) {
      pd.depthAttachmentPixelFormat = depth_fmt;
      pd.stencilAttachmentPixelFormat = depth_fmt;
    }
  } else {
    pd.fragmentFunction = [l newFunctionWithName:@"clear_depth_ps"];
    if (color_fmt != MTLPixelFormatInvalid) {
      pd.colorAttachments[0].pixelFormat = color_fmt;
      pd.colorAttachments[0].writeMask = 0;
    }
    pd.depthAttachmentPixelFormat = depth_fmt;
    pd.stencilAttachmentPixelFormat = depth_fmt;
  }

  NSError* n = nil;
  auto ps = [d newRenderPipelineStateWithDescriptor:pd error:&n];
  if (!ps) {
    e = std::string("Attachments rectangle pipeline failed: ") + (n.localizedDescription.UTF8String ?: "unknown");
    return nil;
  }
  timing::CountClearStateCreation();
  {
    std::lock_guard<std::mutex> lock(s_mutex);
    s_pipelines.emplace(key, ps);
  }
  return ps;
}

static id<MTLDepthStencilState> GetRectDepthStencilState(id<MTLDevice> d, bool depth, bool stencil) {
  using Key = std::tuple<void*, bool, bool>;
  static std::map<Key, id<MTLDepthStencilState>> s_states;
  static std::mutex s_mutex;
  Key key{(__bridge void*)d, depth, stencil};
  {
    std::lock_guard<std::mutex> lock(s_mutex);
    if (auto it = s_states.find(key); it != s_states.end()) {
      timing::CountClearStateHit();
      return it->second;
    }
  }
  auto desc=[MTLDepthStencilDescriptor new];
  desc.depthCompareFunction=MTLCompareFunctionAlways;
  desc.depthWriteEnabled=depth;
  if(stencil){
    auto st=[MTLStencilDescriptor new];
    st.stencilCompareFunction=MTLCompareFunctionAlways;
    st.stencilFailureOperation=st.depthFailureOperation=st.depthStencilPassOperation=MTLStencilOperationReplace;
    st.readMask=st.writeMask=255;
    desc.frontFaceStencil=desc.backFaceStencil=st;
  } else {
    auto st=[MTLStencilDescriptor new];
    st.stencilCompareFunction=MTLCompareFunctionAlways;
    st.readMask=st.writeMask=0;
    desc.frontFaceStencil=desc.backFaceStencil=st;
  }
  auto state=[d newDepthStencilStateWithDescriptor:desc];
  if(state){
    timing::CountClearStateCreation();
    std::lock_guard<std::mutex> lock(s_mutex);
    s_states.emplace(key, state);
  }
  return state;
}

bool FillRectAttachments(void* dp, void* qp,
                         void* cp, void* dp_tex,
                         Rect r,
                         const std::array<float,4>& color, bool has_color,
                         bool clear_depth, float z,
                         bool clear_stencil, uint8_t s,
                         std::string& e) {
  @autoreleasepool {
    timing::Scope clear_timing(timing::RectClear);
    id<MTLDevice> d = (__bridge id<MTLDevice>)dp;
    id<MTLCommandQueue> q = (__bridge id<MTLCommandQueue>)qp;
    id<MTLTexture> color_tex = (__bridge id<MTLTexture>)cp;
    id<MTLTexture> depth_tex = (__bridge id<MTLTexture>)dp_tex;

    if (!color_tex && !depth_tex) return true;

    uint32_t max_w = color_tex ? uint32_t(color_tex.width) : uint32_t(depth_tex.width);
    uint32_t max_h = color_tex ? uint32_t(color_tex.height) : uint32_t(depth_tex.height);
    if (r.width == 0 || r.height == 0 || r.x >= max_w || r.y >= max_h) return true;

    r.width = std::min(r.width, max_w - r.x);
    r.height = std::min(r.height, max_h - r.y);

    bool write_color = has_color && color_tex != nil;
    bool write_depth = (clear_depth || clear_stencil) && depth_tex != nil;
    if (!write_color && !write_depth) return true;

    z = std::clamp(z, 0.0f, 1.0f);
    for (float v : color) if (!std::isfinite(v)) { e = "nonfinite rectangle color"; return false; }

    MTLPixelFormat color_fmt = color_tex ? color_tex.pixelFormat : MTLPixelFormatInvalid;
    MTLPixelFormat depth_fmt = depth_tex ? depth_tex.pixelFormat : MTLPixelFormatInvalid;
    uint32_t sample_count = color_tex ? uint32_t(color_tex.sampleCount) : uint32_t(depth_tex.sampleCount);

    auto ps = GetAttachmentsRectPipeline(d, color_fmt, depth_fmt, sample_count, write_color, write_depth, e);
    if (!ps) return false;

    id<MTLDepthStencilState> dss = nil;
    if (depth_fmt != MTLPixelFormatInvalid) {
      dss = GetRectDepthStencilState(d, clear_depth, clear_stencil);
      if (!dss) { e = "clear depth/stencil state creation failed"; return false; }
    }

    id<MTLRenderCommandEncoder> enc = nil;
    id<MTLCommandBuffer> cmd = nil;
    bool is_new_encoder = false;
    if (active_submission && active_submission->render_encoder &&
        active_submission->current_render_target == color_tex &&
        active_submission->current_depth_target == depth_tex) {
      enc = active_submission->render_encoder;
    } else {
      if (active_submission) {
        active_submission->EndRender();
        active_submission->EndCompute();
      }
      auto pass = [MTLRenderPassDescriptor renderPassDescriptor];
      if (color_tex) {
        pass.colorAttachments[0].texture = color_tex;
        pass.colorAttachments[0].loadAction = MTLLoadActionLoad;
        pass.colorAttachments[0].storeAction = active_submission ? MTLStoreActionUnknown : MTLStoreActionStore;
      }
      if (depth_tex) {
        pass.depthAttachment.texture = depth_tex;
        pass.depthAttachment.loadAction = MTLLoadActionLoad;
        pass.depthAttachment.storeAction = active_submission
            ? MTLStoreActionUnknown
            : (clear_depth ? MTLStoreActionStore : MTLStoreActionDontCare);
        pass.stencilAttachment.texture = depth_tex;
        pass.stencilAttachment.loadAction = MTLLoadActionLoad;
        pass.stencilAttachment.storeAction = active_submission
            ? MTLStoreActionUnknown
            : (clear_stencil ? MTLStoreActionStore : MTLStoreActionDontCare);
      }
      cmd = BatchCommand(q, /*keep_render=*/true);
      enc = [cmd renderCommandEncoderWithDescriptor:pass];
      if (!enc) { e = "clear encoder creation failed"; return false; }
      is_new_encoder = true;
      if (active_submission) {
        active_submission->render_encoder = enc;
        active_submission->current_render_target = color_tex;
        active_submission->current_depth_target = depth_tex;
      }
    }

    if (is_new_encoder) {
      if (auto census = MetalGpuCensus::GetGlobalInstance(); census && census->IsEnabled()) {
        AttachmentSignature sig{};
        if (color_tex) { sig.width = uint32_t(color_tex.width); sig.height = uint32_t(color_tex.height); sig.sample_count = uint8_t(color_tex.sampleCount); sig.color_pixel_format = uint32_t(color_tex.pixelFormat); }
        if (depth_tex) { if (!color_tex) { sig.width = uint32_t(depth_tex.width); sig.height = uint32_t(depth_tex.height); sig.sample_count = uint8_t(depth_tex.sampleCount); } sig.depth_pixel_format = uint32_t(depth_tex.pixelFormat); }
        census->LabelEncoder(enc, EncoderRole::kClear, sig);
        census->RecordEncoderStart(MetalGpuCensus::encoding_frame_id, EncoderKind::kRender, EncoderRole::kClear,
                                   EncoderBreakReason::kPartialClear, ClearEligibility::kPartialRect, sig);
      }
    }

    [enc setRenderPipelineState:ps];
    [enc setCullMode:MTLCullModeNone];
    [enc setViewport:MTLViewport{0.0, 0.0, (double)max_w, (double)max_h, 0.0, 1.0}];
    [enc setScissorRect:MTLScissorRect{r.x, r.y, r.width, r.height}];

    if (dss) {
      [enc setDepthStencilState:dss];
      if (clear_stencil) [enc setStencilReferenceValue:s];
    }

    if (write_color && write_depth) {
      [enc setFragmentBytes:color.data() length:16 atIndex:0];
      [enc setFragmentBytes:&z length:4 atIndex:1];
    } else if (write_color) {
      [enc setFragmentBytes:color.data() length:16 atIndex:0];
    } else if (write_depth) {
      [enc setFragmentBytes:&z length:4 atIndex:0];
    }

    [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];

    if (active_submission) {
      active_submission->encoder_state.Reset();
    } else {
      [enc endEncoding];
      return FinishBatchCommand(cmd, e, false);
    }
    return true;
  }
}

bool FillRect(void* dp,void* qp,void* tp,Rect r,const std::array<float,4>& color,bool depth,float z,bool stencil,uint8_t s,std::string& e){
  id<MTLTexture> t = (__bridge id<MTLTexture>)tp;
  if (!t) return true;
  bool ds = t.pixelFormat == MTLPixelFormatDepth32Float_Stencil8;
  return FillRectAttachments(dp, qp, ds ? nullptr : tp, ds ? tp : nullptr, r, color, !ds, depth, z, stencil, s, e);
}
}
