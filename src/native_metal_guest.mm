#include "native_metal_guest.h"
#include "native_metal_backend.h"
#include "native_metal_scale.h"
#include "native_metal_submission.h"
#include "commands.h"
#include "native_metal_depth_resolve.h"
#include "native_metal_color_ops.h"
#include "native_metal_draw.h"
#include "native_metal_present.h"
#include "native_metal_edram.h"
#include "native_metal_timing.h"
#include "native_metal_classifier.h"
#include "native_metal_tiling.h"
#include "native_metal_census.h"
#include "native_metal_deferred_clear.h"
#include "native_metal_settings.h"
#include <rex/xenos/register.h>
#include "state.h"
#include <rex/xenos/texture.h>
#include <rex/xenos/format.h>
#include <rex/xenos/state.h>
#include "gpu/xenos/draw_state.h"
#import <Metal/Metal.h>
#include <algorithm>
#include <fstream>
#include <map>
#include <unordered_set>
#include <tuple>
#include <atomic>
#include <chrono>
#include <cmath>
#include <thread>
#include <rex/logging/log_category.h>
#include <nlohmann/json.hpp>

namespace cosmic::metal {
namespace rg = rex::gpu;
namespace reg = rex::xenos::reg;
namespace xenos = rex::xenos;
using native_x_renderer::Command;
using native_x_renderer::GuestSurface;
struct GuestExecutor::Impl {
  CpuWriteWatch cpu_write_watch;
  std::atomic<bool> cpu_dirty_pending{false};
  std::array<std::atomic<uint64_t>, 32> cpu_dirty_summary{};
  std::array<std::atomic<uint64_t>, 2048> cpu_dirty_pages{};
  void ApplyCpuWrites(){
    if(!cpu_dirty_pending.exchange(false,std::memory_order_acquire))return;
    ++submission.texture_fetch_generation;
    uint32_t range_start = 0, range_len = 0;
    auto flush_range = [this, &range_start, &range_len]() {
      if (range_len > 0) {
        InvalidateResolvedCpuWrite(range_start, range_len);
        InvalidateTextureCacheRange(range_start, range_len);
        range_start = 0;
        range_len = 0;
      }
    };
    for(size_t s = 0; s < cpu_dirty_summary.size(); ++s){
      auto sbits = cpu_dirty_summary[s].exchange(0, std::memory_order_acq_rel);
      while(sbits){
        auto sbit = __builtin_ctzll(sbits);
        sbits &= sbits - 1;
        const size_t i = (s << 6) + size_t(sbit);
        auto bits = cpu_dirty_pages[i].exchange(0, std::memory_order_acq_rel);
        while(bits){
          auto bit = __builtin_ctzll(bits);
          bits &= bits - 1;
          uint32_t page_addr = uint32_t((i * 64 + bit) * 4096);
          if(range_len > 0 && range_start + range_len == page_addr) {
            range_len += 4096;
          } else {
            flush_range();
            range_start = page_addr;
            range_len = 4096;
          }
        }
      }
    }
    flush_range();
  }
  SubmissionBatch submission;
  std::shared_ptr<MetalGpuCensus> census = MetalGpuCensus::GetGlobalInstance();
  bool defer_full_clears = false;
  uint32_t render_scale=1;
  bool direct_single_color_resolve=false;
  timing::ExecutorGapTracker gap_tracker;
  std::atomic<uint64_t> cpu_notification_calls{0};
  uint32_t capture_steady_presents = 0;
  bool capture_open = false;
  bool capture_attempted = false;
  void AdvanceGpuCapture(bool present_ok, uint32_t draws_in_frame) {
    auto manager = [MTLCaptureManager sharedCaptureManager];
    const auto path = directory/"gameplay.gputrace";
    const uint32_t target_frame = GetNativeMetalSettings().capture_gpu_frame_index.Get();
    auto receipt = [&](std::string error) {
      const auto pending = directory/"gpu-frame-capture.json.tmp";
      std::ofstream out(pending);
      out << nlohmann::json{{"success",error.empty()},{"error",error},
                            {"frame",presents},{"draws",draws_in_frame},
                            {"capture",path.filename().string()},
                            {"scope",GetNativeMetalSettings().capture_device.Get() ? "device" : "queue"}}.dump(2) << '\n';
      out.close();
      std::error_code ec;
      if (out) std::filesystem::rename(pending,directory/"gpu-frame-capture.json",ec);
      if (!out || ec) std::fprintf(stderr,"could not publish Metal capture receipt: %s\n",ec.message().c_str());
    };
    if (capture_open) {
      [manager stopCapture];
      capture_open = false;
      if (!present_ok || (target_frame == 0 && draws_in_frame < 200))
        receipt("GPU capture ended outside the steady gameplay workload");
      else
        receipt(std::filesystem::exists(path) ? "" : "Metal did not write the GPU trace document");
      return;
    }
    if (capture_attempted || !present_ok) return;
    if (target_frame > 0) {
      if (presents + 1 < target_frame) return;
    } else {
      if (draws_in_frame < 200) {
        capture_steady_presents = 0;
        return;
      }
      if (++capture_steady_presents < 25) return;
    }
    capture_attempted = true;
    if (![manager supportsDestination:MTLCaptureDestinationGPUTraceDocument]) {
      receipt("Metal GPU trace documents are unavailable");
      return;
    }
    std::error_code rm_ec;
    std::filesystem::remove_all(path, rm_ec);
    auto descriptor = [MTLCaptureDescriptor new];
    descriptor.captureObject = GetNativeMetalSettings().capture_device.Get() ? (id)device : (id)queue;
    descriptor.destination = MTLCaptureDestinationGPUTraceDocument;
    descriptor.outputURL = [NSURL fileURLWithPath:[NSString stringWithUTF8String:path.c_str()]];
    NSError* failure = nil;
    capture_open = [manager startCaptureWithDescriptor:descriptor error:&failure];
    if (!capture_open) receipt(failure.localizedDescription.UTF8String ?: "Metal capture startup failed");
  }
  std::atomic<uint64_t> cpu_notification_bytes{0};
  double last_timing_serialization_ms = 0.0;
  uint32_t ShadowMapScale() const {
    const uint32_t override_scale = GetNativeMetalSettings().shadow_scale.Get();
    if (override_scale == 0) {
      return render_scale == 1 ? 1u : (render_scale == RenderScale::k1_5x ? RenderScale::k1_5x : 2u);
    }
    return RenderScale{override_scale}.Supported() ? override_scale : 1u;
  }
  uint32_t SurfaceScale(const GuestSurface& s) const {
    if (s.depth && s.width == 1024 && s.height == 1024) return ShadowMapScale();
    if (fast_path && !retain_all && GetNativeMetalSettings().native_small_targets.Get() &&
        s.width == 320 && s.height == 180) return 1;
    return render_scale;
  }
  Rect HostRect(Rect guest, uint32_t scale) const {
    Rect host{};
    RenderScale{scale}.Rectangle(guest,host);
    return host; // Invalid/overflowing rectangles stay empty and fail Bounds.
  }
  MetalDeferredClearTracker deferred_clears;
  id<MTLTexture> half_res_light_color = nil;
  id<MTLTexture> half_res_light_depth = nil;
  id<MTLRenderPipelineState> half_res_depth_copy_pso = nil;
  id<MTLDepthStencilState> half_res_depth_copy_dss = nil;
  id<MTLTexture> half_res_light_source_color = nil;
  id<MTLTexture> light_scene_depth = nil;
  id<MTLRenderPipelineState> light_upsample_pso = nil;
  MTLPixelFormat light_upsample_format = MTLPixelFormatInvalid;
  struct LightAudit {
    unsigned draws = 0, stencil_tests = 0, depth_writes = 0, groups = 0;
    unsigned interrupted = 0, resolves = 0, reconstructed = 0;
  } light_audit;

  bool UpsampleLighting(id<MTLTexture> destination, std::string& error) {
    if (!light_upsample_pso || light_upsample_format != destination.pixelFormat) {
      static const char* shader = R"metal(
#include <metal_stdlib>
using namespace metal;
vertex float4 light_vertex(uint id [[vertex_id]]) {
  return float4(float2((id << 1) & 2, id & 2) * 2.0 - 1.0, 0, 1);
}
fragment half4 light_fragment(float4 position [[position]],
                              texture2d<half, access::read> light [[texture(0)]],
                              depth2d<float, access::sample> coarse [[texture(1)]],
                              depth2d<float, access::read> scene [[texture(2)]]) {
  constexpr sampler s_gather(coord::normalized, filter::nearest, address::clamp_to_edge);
  int2 size(light.get_width(), light.get_height());
  uint2 sp = uint2(position.xy);
  uint2 smax = uint2(scene.get_width() - 1, scene.get_height() - 1);
  float z = scene.read(sp);
  float zL = scene.read(uint2(sp.x > 0 ? sp.x - 1 : 0, sp.y));
  float zR = scene.read(uint2(sp.x < smax.x ? sp.x + 1 : smax.x, sp.y));
  float zU = scene.read(uint2(sp.x, sp.y > 0 ? sp.y - 1 : 0));
  float zD = scene.read(uint2(sp.x, sp.y < smax.y ? sp.y + 1 : smax.y));
  half slope = half(min(abs(z - zL), abs(z - zR)) + min(abs(z - zU), abs(z - zD)));
  half inv_sigma = half(1.0h) / max(slope * half(3.5h), half(1.5e-4h));
  float2 p = position.xy * float2(size) / float2(scene.get_width(), scene.get_height()) - 0.5f;
  int2 origin = int2(floor(p));
  half2 f = half2(fract(p));
  float2 gather_uv = (float2(origin) + 1.0f) / float2(size);
  float4 cz = coarse.gather(s_gather, gather_uv);
  // Metal gather component mapping: w=(0,0), z=(1,0), x=(0,1), y=(1,1)
  half4 delta = half4(abs(float4(cz.w, cz.z, cz.x, cz.y) - z));
  uint2 xy0 = uint2(clamp(origin, int2(0), size - 1));
  uint2 xy1 = uint2(clamp(origin + int2(1, 0), int2(0), size - 1));
  uint2 xy2 = uint2(clamp(origin + int2(0, 1), int2(0), size - 1));
  uint2 xy3 = uint2(clamp(origin + int2(1, 1), int2(0), size - 1));
  half4 spatial = half4((half(1.0h) - f.x) * (half(1.0h) - f.y),
                        f.x * (half(1.0h) - f.y),
                        (half(1.0h) - f.x) * f.y,
                        f.x * f.y);
  half4 r = delta * inv_sigma;
  half4 r2 = r * r;
  half4 w = spatial / (half(1.0h) + r2 * r2);
  half4 c0 = light.read(xy0);
  half4 c1 = light.read(xy1);
  half4 c2 = light.read(xy2);
  half4 c3 = light.read(xy3);
  half4 color = c0 * w.x + c1 * w.y + c2 * w.z + c3 * w.w;
  half sum = w.x + w.y + w.z + w.w;
  if (sum > half(1e-4h)) return color / sum;
  half min01 = min(delta.x, delta.y);
  half min23 = min(delta.z, delta.w);
  if (min01 <= min23) return (delta.x <= delta.y) ? c0 : c1;
  return (delta.z <= delta.w) ? c2 : c3;
}
)metal";
      NSError* ns_error = nil;
      auto opt = [MTLCompileOptions new];
      if (@available(macOS 15.0, *)) {
        opt.mathMode = MTLMathModeFast;
      } else {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
        opt.fastMathEnabled = YES;
#pragma clang diagnostic pop
      }
      auto lib = [device newLibraryWithSource:[NSString stringWithUTF8String:shader]
                                     options:opt error:&ns_error];
      if (!lib) { error = ns_error.localizedDescription.UTF8String; return false; }
      auto desc = [MTLRenderPipelineDescriptor new];
      desc.vertexFunction = [lib newFunctionWithName:@"light_vertex"];
      desc.fragmentFunction = [lib newFunctionWithName:@"light_fragment"];
      desc.colorAttachments[0].pixelFormat = destination.pixelFormat;
      light_upsample_pso = [device newRenderPipelineStateWithDescriptor:desc error:&ns_error];
      if (!light_upsample_pso) { error = ns_error.localizedDescription.UTF8String; return false; }
      light_upsample_format = destination.pixelFormat;
    }
    auto cmd = BatchCommand(queue);  // End the light pass and store its depth for sampling.
    auto pass = [MTLRenderPassDescriptor renderPassDescriptor];
    pass.colorAttachments[0].texture = destination;
    pass.colorAttachments[0].loadAction = MTLLoadActionDontCare;
    pass.colorAttachments[0].storeAction = MTLStoreActionStore;
    auto enc = [cmd renderCommandEncoderWithDescriptor:pass];
    if (!enc) { error = "depth-aware light encoder unavailable"; return false; }
    [enc setRenderPipelineState:light_upsample_pso];
    [enc setFragmentTexture:half_res_light_color atIndex:0];
    [enc setFragmentTexture:half_res_light_depth atIndex:1];
    [enc setFragmentTexture:light_scene_depth atIndex:2];
    [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    [enc endEncoding];
    return FinishBatchCommand(cmd, error, true);
  }
  bool PrepareHalfResLightPass(id<MTLTexture> src_color, id<MTLTexture> src_depth,
                               uint32_t guest_w, uint32_t guest_h, std::string& error) {
    if (!half_res_light_color || half_res_light_color.width != guest_w || half_res_light_color.height != guest_h) {
      auto cd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                                                   width:guest_w height:guest_h mipmapped:NO];
      cd.storageMode = MTLStorageModePrivate;
      cd.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
      half_res_light_color = [device newTextureWithDescriptor:cd];
      RecordRenderTargetAudit("half_res_light_color", 0, guest_w, guest_h, guest_w, guest_h,
                              1, 1, "RGBA8Unorm", "intentional_half_res_lights");
      auto dd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:src_depth.pixelFormat
                                                                   width:guest_w height:guest_h mipmapped:NO];
      dd.storageMode = MTLStorageModePrivate;
      dd.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
      half_res_light_depth = [device newTextureWithDescriptor:dd];
      RecordRenderTargetAudit("half_res_light_depth", 0, guest_w, guest_h, guest_w, guest_h,
                              1, 1, "D32F_S8", "intentional_half_res_lights");
      if (!half_res_light_color || !half_res_light_depth) {
        error = "half-res light target allocation failed";
        return false;
      }
    }
    if (!half_res_depth_copy_pso) {
      static NSString* const kSrc =
          @"#include <metal_stdlib>\n"
           "using namespace metal;\n"
           "struct VOut { float4 pos [[position]]; float2 uv; };\n"
           "vertex VOut vs_copy(uint vid [[vertex_id]]) {\n"
           "  VOut o;\n"
           "  float2 p = float2((vid << 1) & 2, vid & 2);\n"
           "  o.pos = float4(p * 2.0 - 1.0, 0.0, 1.0);\n"
           "  o.uv = float2(p.x, 1.0 - p.y);\n"
           "  return o;\n"
           "}\n"
           "struct FOut { float depth [[depth(any)]]; };\n"
           "fragment FOut fs_copy(VOut in [[stage_in]], depth2d<float> src [[texture(0)]]) {\n"
           "  constexpr sampler s(coord::normalized, filter::nearest, address::clamp_to_edge);\n"
           "  FOut o; o.depth = src.sample(s, in.uv); return o;\n"
           "}\n";
      NSError* err = nil;
      id<MTLLibrary> lib = [device newLibraryWithSource:kSrc options:nil error:&err];
      if (!lib) { error = "half-res depth copy shader compile failed"; return false; }
      auto pd = [MTLRenderPipelineDescriptor new];
      pd.vertexFunction = [lib newFunctionWithName:@"vs_copy"];
      pd.fragmentFunction = [lib newFunctionWithName:@"fs_copy"];
      pd.depthAttachmentPixelFormat = src_depth.pixelFormat;
      pd.stencilAttachmentPixelFormat = src_depth.pixelFormat;
      half_res_depth_copy_pso = [device newRenderPipelineStateWithDescriptor:pd error:&err];
      if (!half_res_depth_copy_pso) { error = "half-res depth copy PSO failed"; return false; }
      auto dsd = [MTLDepthStencilDescriptor new];
      dsd.depthCompareFunction = MTLCompareFunctionAlways;
      dsd.depthWriteEnabled = YES;
      half_res_depth_copy_dss = [device newDepthStencilStateWithDescriptor:dsd];
    }
    auto cmd = BatchCommand(queue);
    if (!cmd) { error = "half-res depth copy command buffer failed"; return false; }
    auto pass = [MTLRenderPassDescriptor renderPassDescriptor];
    pass.depthAttachment.texture = half_res_light_depth;
    pass.depthAttachment.loadAction = MTLLoadActionDontCare;
    pass.depthAttachment.storeAction = MTLStoreActionStore;
    pass.stencilAttachment.texture = half_res_light_depth;
    pass.stencilAttachment.loadAction = MTLLoadActionClear;
    pass.stencilAttachment.clearStencil = 0;
    pass.stencilAttachment.storeAction = MTLStoreActionStore;
    auto enc = [cmd renderCommandEncoderWithDescriptor:pass];
    if (!enc) { error = "half-res depth copy encoder failed"; return false; }
    [enc setRenderPipelineState:half_res_depth_copy_pso];
    [enc setDepthStencilState:half_res_depth_copy_dss];
    [enc setFragmentTexture:src_depth atIndex:0];
    [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    [enc endEncoding];
    // Transfer any pending deferred color clear from src_color to half_res_light_color.
    ConsumedLoadClear cc{}, dsc{};
    std::array<float, 4> clear_rgba{0.0f, 0.0f, 0.0f, 0.0f};
    if (deferred_clears.ConsumeForDrawPass(src_color, nil, cc, dsc) && cc.use_clear_color) {
      clear_rgba = cc.color_rgba;
    }
    bool coalesced = false;
    if (!deferred_clears.RecordDeferredClearColor(half_res_light_color, clear_rgba, 0, 0, coalesced)) {
      if (!FillRect((__bridge void*)device, (__bridge void*)queue, (__bridge void*)half_res_light_color,
                    {0, 0, guest_w, guest_h}, clear_rgba, false, 0, false, 0, error)) return false;
    }
    light_scene_depth = src_depth;
    half_res_light_source_color = src_color;
    return true;
  }
  uint64_t census_started_frame = UINT64_MAX;
  uint64_t census_exported_frame = UINT64_MAX;
  void ExportCensus() {
    if (!census || !census->IsEnabled() || directory.empty()) return;
    auto frames = census->SnapshotFrames();
    std::sort(frames.begin(), frames.end(), [](const auto& a, const auto& b) {
      return a.guest_frame_id < b.guest_frame_id;
    });
    std::ofstream output(directory/"gpu-census.jsonl", std::ios::app);
    for (const auto& f : frames) {
      if (census_exported_frame != UINT64_MAX && f.guest_frame_id <= census_exported_frame) continue;
      nlohmann::json encoders=nlohmann::json::array();
      for (const auto& e : f.encoders) encoders.push_back({
        {"kind",unsigned(e.kind)},{"role",unsigned(e.role)},{"break_reason",unsigned(e.break_reason)},
        {"size",{e.target.width,e.target.height}},{"samples",e.target.sample_count},
        {"color_format",e.target.color_pixel_format},{"depth_format",e.target.depth_pixel_format},
        {"load",{e.target.color_load_action,e.target.depth_load_action,e.target.stencil_load_action}},
        {"store",{e.target.color_store_action,e.target.depth_store_action,e.target.stencil_store_action}}});
      output << nlohmann::json({{"type","frame"},{"frame",f.guest_frame_id},
        {"encoders",encoders},{"encoder_count",f.total_encoders},{"encoder_overflow",f.encoder_record_overflow},
        {"resolves",f.total_resolves},{"logical_texture_bytes",f.total_logical_texture_bytes},
        {"logical_ram_bytes",f.total_logical_ram_bytes},{"deferred_clears",f.deferred_clears_recorded},
        {"merged_clears",f.deferred_clears_merged_into_draw},
        {"materialized_clears",f.deferred_clears_materialized_standalone}}).dump() << '\n';
      census_exported_frame=f.guest_frame_id;
    }
    for (const auto& r : census->DrainCompletedSubmissions()) {
      output << nlohmann::json({{"type","submission"},{"submission",r.submission_id},
        {"frame",r.guest_frame_id},{"present",r.present_id},{"session",r.session_epoch},
        {"presentation",r.is_presentation},{"gpu_start_ns",r.gpu_start_ns},{"gpu_end_ns",r.gpu_end_ns},
        {"gpu_duration_ns",r.gpu_duration_ns},{"status",r.command_buffer_status},
        {"cpu_submit_ns",r.cpu_submit_ns}}).dump() << '\n';
    }
    for (const auto& event : census->DrainPresentEvents()) {
      constexpr const char* stages[] = {"guest_present", "drawable_submit", "drawable_callback"};
      output << nlohmann::json({{"type",stages[unsigned(event.stage)]},
        {"frame",event.guest_frame_id},{"present",event.present_id},
        {"cpu_time_ns",event.cpu_time_ns},{"displayed_time_ns",event.displayed_time_ns}}).dump() << '\n';
    }
    output << nlohmann::json({{"type","checkpoint"},
      {"dropped_records",census->DroppedSubmissionCount()}}).dump() << '\n';
  }
  std::atomic<uint64_t> retirements_seen{0};
  std::atomic<uint64_t> retirements_published{0};
  std::atomic<uint64_t> retirements_failed{0};
  std::atomic<uint64_t> standalone_irqs_raised{0};
  std::atomic<uint64_t> standalone_counters_written{0};
  std::atomic<uint64_t> standalone_extents_written{0};
  std::atomic<uint64_t> last_published_submit_id{0};
  std::atomic<uint32_t> last_published_seq{0};
  std::atomic<uint32_t> pending_marker_cbs{0};
  std::atomic<bool> retirement_aborted{false};
  GpuInterruptDispatcher gpu_interrupt_dispatcher;
  const std::atomic<uint32_t>* vblank_counter = nullptr;
  ~Impl(){
    std::string error=last_error;
    deferred_clears.MaterializeAll(ClearMaterializeReason::kShutdownOrReset, error);
    submission.Drain(error);
    while (pending_marker_cbs.load(std::memory_order_acquire) != 0) {
      std::this_thread::yield();
    }
    if (retirements_seen.load(std::memory_order_relaxed) > 0) {
      REXLOG_INFO("[METAL_RETIREMENT] Summary: seen={} published={} failed={} irqs={} counters={} extents={} last_submit_id={} last_seq={:08X}",
                  retirements_seen.load(std::memory_order_relaxed),
                  retirements_published.load(std::memory_order_relaxed),
                  retirements_failed.load(std::memory_order_relaxed),
                  standalone_irqs_raised.load(std::memory_order_relaxed),
                  standalone_counters_written.load(std::memory_order_relaxed),
                  standalone_extents_written.load(std::memory_order_relaxed),
                  last_published_submit_id.load(std::memory_order_relaxed),
                  last_published_seq.load(std::memory_order_relaxed));
    }
    WriteResult(!failed&&error.empty(),error);
    FlushTiming();
  }
  id<MTLDevice> device;
  id<MTLCommandQueue> queue;
  std::filesystem::path directory;
  std::ofstream events;
  std::ofstream timing_events;
  std::string timing_buffer;
  void FlushTiming(){
    if(!timing_buffer.empty()){timing_events.write(timing_buffer.data(),timing_buffer.size());timing_buffer.clear();}
    timing_events.flush();
    ExportCensus();
  }
  timing::Frame frame_timing;
  timing::Clock::time_point frame_start=timing::Clock::now();
  uint64_t timing_frame=0;
  uint64_t last_edram_skipped=0,last_edram_touched=0;
  std::array<uint64_t,6> last_edram_work{};
  std::map<std::pair<uint64_t,uint64_t>,bool> probe_captured;
  uint32_t active_probe_frame=UINT32_MAX;
  bool probe_quad_captured=false;
  bool ProbeFrame() const { return present_commands == active_probe_frame; }
  GuestFrameStats live_stats;
  uint64_t stats_swap_count=0;
  std::mutex stats_mutex;
  // Sliding window of guest present-to-present intervals (ms). Fixed size so
  // the write path never allocates; a 1-second tumbling bucket quantized FPS
  // and amplified 1/x noise at high frame rates.
  static constexpr size_t kSubmitIntervalRing = 120;
  std::array<double, kSubmitIntervalRing> submit_intervals{};
  size_t submit_interval_next = 0;
  size_t submit_interval_count = 0;
  std::string last_error;
  SignatureTracker tracker;
  void WriteResult(bool ok,const std::string& error,const std::vector<std::string>& unmet={}) {
    if(directory.empty())return;
    std::ofstream result(directory/"metal-guest.json");
    nlohmann::json unmet_json = nlohmann::json::array();
    for (const auto& u : unmet) unmet_json.push_back(u);
    result<<nlohmann::json({
       {"success",ok&&presents>0},
       {"render_scale",render_scale},
      {"milestone_complete",false},
      {"synthetic",false},
      {"guest_commands",sequence},
      {"first_unsupported",error},
      {"unmet_requirements",unmet_json},
      {"draws",draws},
      {"present_commands_completed",present_commands},
      {"presented",presents},
      {"signature_summary",tracker.SummaryJson()},
      {"evidence_retention",retain_all?"all":"first-4-per-kind+window-captured-presents+failure"},
      {"pruned_files",pruned_files},
      {"pruned_bytes",pruned_bytes}
    }).dump(2)<<'\n';
  }
  void WriteTiming(bool complete,const std::string& error) {
    auto ser_start=timing::Clock::now();
    auto now=timing::Clock::now();double interval=timing::Milliseconds(now-frame_start);
    const bool trace_enabled = GetNativeMetalSettings().timing_trace.Get() || retain_all || !fast_path;
    if (trace_enabled) {
    nlohmann::json wall=nlohmann::json::object(),calls=nlohmann::json::object();
    for(unsigned i=0;i<timing::Count;++i){wall[std::string(timing::names[i])]=frame_timing.wall_ms[i];calls[std::string(timing::names[i])]=frame_timing.calls[i];}
    double accounted=0;for(unsigned i=timing::Draw;i<=timing::Prune;++i)accounted+=frame_timing.wall_ms[i];
    nlohmann::json resources=nlohmann::json::array();
    for(size_t i=0;i<frame_timing.resource_stat_count;++i){const auto& r=frame_timing.resource_stats[i];
      resources.push_back({{"address",r.address},{"mip_address",r.mip_address},{"format",r.format},
        {"width",r.width},{"height",r.height},{"pitch",r.pitch},{"endian",r.endian},{"tiled",r.tiled},
        {"rejection",unsigned(r.rejection)},{"producer_sequence",r.producer_sequence},{"calls",r.calls},
        {"hash_changed",r.hash_changed},{"hashed_bytes",r.hashed_bytes},{"decoded_bytes",r.decoded_bytes},{"uploaded_bytes",r.uploaded_bytes}});
    }
    nlohmann::json depth_traces=nlohmann::json::array();
    for(size_t i=0;i<frame_timing.depth_producer_trace_count;++i){const auto& d=frame_timing.depth_producer_traces[i];
      depth_traces.push_back({{"sequence",d.sequence},{"source_surface_info",d.source_surface_info},{"source_info",d.source_info},
        {"source_size",{d.source_width,d.source_height}},{"source_samples",d.source_samples},
        {"captured_surface_size",{d.captured_width,d.captured_height}},{"tiled",d.tiled},
        {"tiling_size",{d.tiling_width,d.tiling_height}},{"has_source_rect",d.has_source_rect},{"source_rect_xywh",d.source_rect},
        {"has_dest_point",d.has_dest_point},{"dest_point",d.dest_point},{"dest_base",d.dest_base},
        {"dest_pitch",d.dest_pitch},{"dest_height",d.dest_height},{"selected_sample",d.selected_sample},
        {"coverage_before_ltrb",d.coverage_before},{"coverage_after_ltrb",d.coverage_after}});
    }
    auto skipped=cleared_edram.skipped_unknown_updates(),touched=cleared_edram.span_words_touched();
    const auto skipped_delta=skipped>=last_edram_skipped?skipped-last_edram_skipped:skipped;
    const auto touched_delta=touched>=last_edram_touched?touched-last_edram_touched:touched;
    last_edram_skipped=skipped;last_edram_touched=touched;
    const std::array<uint64_t,6> edram_work={
      cleared_edram.backing_flag_bytes_written(),cleared_edram.backing_value_bytes_written(),
      cleared_edram.backing_initialization_bytes(),cleared_edram.flag_words_scanned(),
      cleared_edram.uniform_tiles_updated(),cleared_edram.tile_materializations()};
    constexpr std::array<const char*,6> edram_work_names={
      "flag_store_bytes","value_store_bytes","initialization_bytes","flag_words_scanned",
      "uniform_tile_updates","tile_materializations"};
    nlohmann::json edram_deltas=nlohmann::json::object(),edram_totals=nlohmann::json::object();
    for(size_t i=0;i<edram_work.size();++i){
      edram_deltas[edram_work_names[i]]=edram_work[i]>=last_edram_work[i]?edram_work[i]-last_edram_work[i]:edram_work[i];
      edram_totals[edram_work_names[i]]=edram_work[i];
    }
    last_edram_work=edram_work;
    double total_gaps = gap_tracker.inter_command_gap_ms + gap_tracker.post_present_gap_ms;
    double outside_total = std::max(0.0, interval - accounted);
    double outside_balance = outside_total - total_gaps;
    double residual = std::max(0.0, outside_balance);
    uint64_t notif_calls = cpu_notification_calls.exchange(0, std::memory_order_relaxed);
    uint64_t notif_bytes = cpu_notification_bytes.exchange(0, std::memory_order_relaxed);
    GuestFrameStats live_snapshot;
    { std::lock_guard<std::mutex> lock(stats_mutex); live_snapshot=live_stats; }
    timing_buffer+=nlohmann::json({{"metric_schema",3},{"render_scale",render_scale},{"resource_events",resources},
      {"edram_work_schema",2},{"edram_work",edram_deltas},{"edram_work_totals",edram_totals},
      {"balanced_lights",{{"draws",light_audit.draws},{"stencil_tests",light_audit.stencil_tests},
        {"depth_writes",light_audit.depth_writes},{"groups",light_audit.groups},{"interrupted",light_audit.interrupted},
        {"resolves",light_audit.resolves},{"reconstructed",light_audit.reconstructed}}},
      {"depth_producer_traces",depth_traces},{"depth_producer_traces_dropped",frame_timing.depth_producer_traces_dropped},
      {"edram_skipped_unknown_updates",skipped_delta},{"edram_span_words_touched",touched_delta},
      {"edram_skipped_unknown_updates_total",skipped},{"edram_span_words_touched_total",touched},
      {"frame",timing_frame++},{"last_sequence",sequence-1},{"complete_present",complete},{"error",error},
      {"interval_ms",interval},{"guest_present_fps",complete&&interval>0?1000/interval:0},{"first_interval",timing_frame==1},
      {"cpu_wall_ms_inclusive",wall},{"calls",calls},{"snapshot_bytes",frame_timing.snapshot_bytes},
      {"outside_executor_ms",outside_total},
      {"outside_executor_balance_ms",outside_balance},
      {"outside_executor_residual_ms",residual},
      {"inter_command_gap_ms",gap_tracker.inter_command_gap_ms},
      {"post_present_gap_ms",gap_tracker.post_present_gap_ms},
      {"timing_serialization_ms",last_timing_serialization_ms},
      {"previous_frame_timing_serialization_ms",last_timing_serialization_ms},
      {"cpu_invalidation_calls",notif_calls},
      {"cpu_invalidation_bytes",notif_bytes},
      {"gpu_execution_ms",frame_timing.gpu_execution_ms},
      {"gpu_envelope_ms",frame_timing.gpu_execution_ms},
      {"gpu_envelope_semantics","Overlapping in-flight executor envelope (sum of GPUStartTime..GPUEndTime attributed when waited); not exclusive per-frame GPU time. See gpu_submission_streams for union/busy."},
      {"executor_command_buffer_envelope_ms",frame_timing.gpu_execution_ms},
      {"displayed_fps",live_snapshot.fps},
      {"displayed_frame_time_ms",live_snapshot.frame_time_ms},
      {"displayed_frame_count",live_snapshot.frame_count},
      {"displayed_coalesced_count",live_snapshot.coalesced_count},
      {"displayed_interval_ms",live_snapshot.displayed_interval_ms},
      {"guest_submit_fps",live_snapshot.submit_fps},
      {"guest_submit_frame_time_ms",live_snapshot.submit_frame_time_ms},
      {"guest_submit_frame_count",live_snapshot.submit_count},
      {"gpu_completed_buffers",frame_timing.gpu_completed_buffers},
      {"gpu_timestamped_buffers",frame_timing.gpu_timestamped_buffers},
      {"gpu_scope","executor buffers only; excludes drawable submission on UI thread"},
      {"flushes_sync",frame_timing.flushes_sync},{"flushes_async",frame_timing.flushes_async},{"flushes_ring_wrap",frame_timing.flushes_ring_wrap},{"draws_deferred",frame_timing.draws_deferred},{"draws_synchronous",frame_timing.draws_synchronous},
      {"counters", {
        {"pending_gpu_fallback_syncs",frame_timing.counters.pending_gpu_fallback_syncs},
        {"gpu_partial_resolve_detiles",frame_timing.counters.gpu_partial_resolve_detiles},
        {"direct_single_color_resolves",frame_timing.counters.direct_single_color_resolves},
        {"resolve_crop_blits",frame_timing.counters.resolve_crop_blits},
        {"resolve_crop_bytes",frame_timing.counters.resolve_crop_bytes},
        {"depth_stores_discarded",frame_timing.counters.depth_stores_discarded},
        {"stencil_stores_discarded",frame_timing.counters.stencil_stores_discarded},
        {"resource_table_dropped_entries",frame_timing.counters.resource_table_dropped_entries},
        {"resource_table_dropped_bytes",frame_timing.counters.resource_table_dropped_bytes},
        {"guest_texture_hits", frame_timing.counters.guest_texture_hits},
        {"guest_texture_verification_hits", frame_timing.counters.guest_texture_verification_hits},
        {"guest_texture_hash_calls", frame_timing.counters.guest_texture_hash_calls},
        {"guest_texture_hashed_bytes", frame_timing.counters.guest_texture_hashed_bytes},
        {"guest_texture_decode_bytes", frame_timing.counters.guest_texture_decode_bytes},
        {"guest_texture_upload_bytes", frame_timing.counters.guest_texture_upload_bytes},
        {"guest_texture_private_uploads", frame_timing.counters.guest_texture_private_uploads},
        {"constant_ring_overflows", frame_timing.counters.constant_ring_overflows},
        {"r8_decode_upload_calls", frame_timing.counters.r8_decode_upload_calls},
        {"r8_decode_bytes", frame_timing.counters.r8_decode_bytes},
        {"r8_upload_bytes", frame_timing.counters.r8_upload_bytes},
        {"index_decoded_bytes", frame_timing.counters.index_decoded_bytes},
        {"index_converted_bytes", frame_timing.counters.index_converted_bytes},
        {"new_metal_allocations", frame_timing.counters.new_metal_allocations},
        {"scratch_capacity_growth", frame_timing.counters.scratch_capacity_growth},
        {"ownership_intervals", frame_timing.counters.ownership_intervals},
        {"ownership_intervals_highwater", frame_timing.counters.ownership_intervals_highwater},
        {"shader_cache_hits", frame_timing.counters.shader_cache_hits},
        {"shader_cache_misses", frame_timing.counters.shader_cache_misses},
        {"shader_cache_borrowed_hits", frame_timing.counters.shader_cache_borrowed_hits},
        {"pso_skips", frame_timing.counters.pso_skips},
        {"dss_skips", frame_timing.counters.dss_skips},
        {"viewport_skips", frame_timing.counters.viewport_skips},
        {"scissor_skips", frame_timing.counters.scissor_skips},
        {"residency_skips", frame_timing.counters.residency_skips},
        {"total_draws", frame_timing.counters.total_draws},
        {"total_primitives", frame_timing.counters.total_primitives},
        {"total_indices", frame_timing.counters.total_indices},
        {"unique_textures", frame_timing.counters.unique_textures},
        {"unique_shaders", frame_timing.counters.unique_shaders},
        {"depth_offset_builds", frame_timing.counters.depth_offset_builds},
        {"depth_offset_hits", frame_timing.counters.depth_offset_hits},
        {"stencil_view_creations", frame_timing.counters.stencil_view_creations},
        {"stencil_view_hits", frame_timing.counters.stencil_view_hits},
        {"clear_state_creations", frame_timing.counters.clear_state_creations},
        {"clear_state_hits", frame_timing.counters.clear_state_hits}
      }},
      {"note","CPU scopes are inclusive; child scopes overlap. GPU time overlaps CPU waits. Diagnostic, not benchmark."}}).dump();
    timing_buffer+='\n';
    // Managed hidden runs end with SIGTERM. Publish a bounded checkpoint so
    // they can observe completion without depending on C++ destruction.
    if(!fast_path||retain_all||!complete||timing_frame%120==0){
      FlushTiming();
      if(fast_path && complete && timing_frame%120==0)WriteResult(true,{});
    }
    }
    if(complete){
      ++stats_swap_count;
      if(interval>0.0){
        submit_intervals[submit_interval_next]=interval;
        submit_interval_next=(submit_interval_next+1)%kSubmitIntervalRing;
        if(submit_interval_count<kSubmitIntervalRing)++submit_interval_count;
        double sum=0.0;
        for(size_t i=0;i<submit_interval_count;++i)sum+=submit_intervals[i];
        const double mean_interval=submit_interval_count?sum/double(submit_interval_count):interval;
        std::lock_guard<std::mutex> lock(stats_mutex);
        live_stats.submit_frame_time_ms=mean_interval;
        live_stats.submit_fps=mean_interval>0.0?1000.0/mean_interval:0.0;
        live_stats.submit_count=stats_swap_count;
      }
    }
    last_timing_serialization_ms = timing::Milliseconds(timing::Clock::now() - ser_start);
    gap_tracker.ResetFrame();
    light_audit={};
    frame_timing={};frame_start=timing::Clock::now();
  }
  uint64_t sequence = 0;
  bool failed = false, tiled = false;
  uint32_t width = 0, height = 0;
  using Key = std::tuple<uint32_t,uint32_t,uint32_t,uint32_t,bool,uint32_t>;
  struct TargetKeyHash {
    size_t operator()(const Key& key) const noexcept {
      return std::apply([](auto... fields) {
        size_t hash = 0;
        ((hash = (hash ^ size_t(fields)) * 1099511628211ull), ...);
        return hash;
      }, key);
    }
  };
  struct TargetEntry {
    id<MTLTexture> texture = nil;
    id<MTLTexture> stencil_view = nil;
  };
  std::unordered_map<Key, TargetEntry, TargetKeyHash> targets;
  GuestWriter writer;
  DirectWriter direct_writer;
  const uint8_t* guest_memory=nullptr;
  using OffsetKey = std::tuple<uint32_t,uint32_t,uint32_t,uint32_t,uint32_t>;
  struct ColorOffsets {
    std::vector<uint32_t> words;
    uint32_t maximum = 0;
    id<MTLBuffer> gpu = nil;
    uint64_t last_use = 0;
  };
  std::map<OffsetKey, ColorOffsets> color_offsets;
  std::map<OffsetKey, ColorOffsets> unbounded_color_offsets;
  size_t cached_offset_bytes = 0;
  uint64_t offset_use = 0;

  ColorOffsets& ResolveOffsetEntry(const OffsetKey& key, size_t words, ColorOffsets& temporary) {
    if (!GetNativeMetalSettings().memory_optimizations.Get()) return unbounded_color_offsets[key];
    // Budget both the CPU table and its optional shared Metal buffer.
    constexpr size_t budget = 32 * 1024 * 1024;
    const size_t bytes = words * 2 * sizeof(uint32_t);
    if (bytes > budget) return temporary;
    auto hit = color_offsets.find(key);
    if (hit != color_offsets.end()) {
      hit->second.last_use = ++offset_use;
      return hit->second;
    }
    while (cached_offset_bytes + bytes > budget) {
      auto oldest = std::min_element(color_offsets.begin(), color_offsets.end(),
          [](const auto& a, const auto& b) { return a.second.last_use < b.second.last_use; });
      cached_offset_bytes -= oldest->second.words.size() * 2 * sizeof(uint32_t);
      color_offsets.erase(oldest);
    }
    auto& entry = color_offsets[key];
    entry.last_use = ++offset_use;
    cached_offset_bytes += bytes;
    return entry;
  }
  std::map<std::tuple<uint32_t,uint32_t,uint32_t,uint32_t,uint32_t,uint32_t>,bool> resolved_write_coverage;
  rex::xenos::RegisterFile registers{};
  std::vector<ResolvedTexture> resolved;
  std::vector<id<MTLTexture>> resolved_owners;
  uint32_t draws=0;
  bool mid_frame_kicked = false;
  bool mid_frame_kickoff_enabled = false;
  uint32_t msaa_override = 0;
  uint32_t temporal_frame_idx = 0;
  bool has_prev_vp = false;
  float prev_vp[16] = {};
  TemporalInputs latest_temporal{};
  bool latest_temporal_valid = false;
  bool latest_frame_was_fmv = false;

  static float Halton(uint32_t index, uint32_t base) {
    float f = 1.0f, r = 0.0f;
    while (index > 0) {
      f /= float(base);
      r += f * float(index % base);
      index /= base;
    }
    return r;
  }

  static bool Invert4x4(const float m[16], float invOut[16]) {
    double inv[16];
    inv[0] = m[5]*m[10]*m[15] - m[5]*m[11]*m[14] - m[9]*m[6]*m[15] + m[9]*m[7]*m[14] + m[13]*m[6]*m[11] - m[13]*m[7]*m[10];
    inv[4] = -m[4]*m[10]*m[15] + m[4]*m[11]*m[14] + m[8]*m[6]*m[15] - m[8]*m[7]*m[14] - m[12]*m[6]*m[11] + m[12]*m[7]*m[10];
    inv[8] = m[4]*m[9]*m[15] - m[4]*m[11]*m[13] - m[8]*m[5]*m[15] + m[8]*m[7]*m[13] + m[12]*m[5]*m[11] - m[12]*m[7]*m[9];
    inv[12] = -m[4]*m[9]*m[14] + m[4]*m[10]*m[13] + m[8]*m[5]*m[14] - m[8]*m[6]*m[13] - m[12]*m[5]*m[10] + m[12]*m[6]*m[9];
    inv[1] = -m[1]*m[10]*m[15] + m[1]*m[11]*m[14] + m[9]*m[2]*m[15] - m[9]*m[3]*m[14] - m[13]*m[2]*m[11] + m[13]*m[3]*m[10];
    inv[5] = m[0]*m[10]*m[15] - m[0]*m[11]*m[14] - m[8]*m[2]*m[15] + m[8]*m[3]*m[14] + m[12]*m[2]*m[11] - m[12]*m[3]*m[10];
    inv[9] = -m[0]*m[9]*m[15] + m[0]*m[11]*m[13] + m[8]*m[1]*m[15] - m[8]*m[3]*m[13] - m[12]*m[1]*m[11] + m[12]*m[3]*m[9];
    inv[13] = m[0]*m[9]*m[14] - m[0]*m[10]*m[13] - m[8]*m[1]*m[14] + m[8]*m[2]*m[13] + m[12]*m[1]*m[10] - m[12]*m[2]*m[9];
    inv[2] = m[1]*m[6]*m[15] - m[1]*m[7]*m[14] - m[5]*m[2]*m[15] + m[5]*m[3]*m[14] + m[13]*m[2]*m[7] - m[13]*m[3]*m[6];
    inv[6] = -m[0]*m[6]*m[15] + m[0]*m[7]*m[14] + m[4]*m[2]*m[15] - m[4]*m[3]*m[14] - m[12]*m[2]*m[7] + m[12]*m[3]*m[6];
    inv[10] = m[0]*m[5]*m[15] - m[0]*m[7]*m[13] - m[4]*m[1]*m[15] + m[4]*m[3]*m[13] + m[12]*m[1]*m[7] - m[12]*m[3]*m[5];
    inv[14] = -m[0]*m[5]*m[14] + m[0]*m[6]*m[13] + m[4]*m[1]*m[14] - m[4]*m[2]*m[13] - m[12]*m[1]*m[6] + m[12]*m[2]*m[5];
    inv[3] = -m[1]*m[6]*m[11] + m[1]*m[7]*m[10] + m[5]*m[2]*m[11] - m[5]*m[3]*m[10] - m[9]*m[2]*m[7] + m[9]*m[3]*m[6];
    inv[7] = m[0]*m[6]*m[11] - m[0]*m[7]*m[10] - m[4]*m[2]*m[11] + m[4]*m[3]*m[10] + m[8]*m[2]*m[7] - m[8]*m[3]*m[6];
    inv[11] = -m[0]*m[5]*m[11] + m[0]*m[7]*m[9] + m[4]*m[1]*m[11] - m[4]*m[3]*m[9] - m[8]*m[1]*m[7] + m[8]*m[3]*m[5];
    inv[15] = m[0]*m[5]*m[10] - m[0]*m[6]*m[9] - m[4]*m[1]*m[10] + m[4]*m[2]*m[9] + m[8]*m[1]*m[6] - m[8]*m[2]*m[5];
    double det = m[0]*inv[0] + m[1]*inv[4] + m[2]*inv[8] + m[3]*inv[12];
    if (!std::isfinite(det) || std::fabs(det) < 1e-12) return false;
    det = 1.0 / det;
    for (int i = 0; i < 16; ++i) invOut[i] = float(inv[i] * det);
    return true;
  }

  static void Mul4x4ColMajor(const float a[16], const float b[16], float out[16]) {
    for (int col = 0; col < 4; ++col) {
      for (int row = 0; row < 4; ++row) {
        double sum = 0.0;
        for (int k = 0; k < 4; ++k) sum += double(a[k * 4 + row]) * double(b[col * 4 + k]);
        out[col * 4 + row] = float(sum);
      }
    }
  }

  void RefreshFrameSettings() {
    const uint32_t next_msaa = GetNativeMetalSettings().msaa.Get();
    if (fast_path && !retain_all && next_msaa != msaa_override) cleared_edram.Reset();
    msaa_override = next_msaa;
    track_msaa_clear_aliases = EffectiveMaxMsaaEnum() > 0u;
    mid_frame_kickoff_enabled = GetNativeMetalSettings().mid_frame_kickoff.Get();
    submission.allow_invalid_texture_fetches =
        GetXenosBoolSetting("gpu.xenos.allow_invalid_fetch_constants", true);
    const bool use_temporal = GetNativeMetalSettings().metalfx.Get() &&
                              GetNativeMetalSettings().metalfx_temporal.Get();
    const uint32_t tw = RenderScale{render_scale}.HostCoord(1280);
    const uint32_t th = RenderScale{render_scale}.HostCoord(720);
    const uint32_t phase = (temporal_frame_idx % 16u) + 1u;
    const float jx = use_temporal ? (Halton(phase, 2) - 0.5f) : 0.0f;
    const float jy = use_temporal ? (Halton(phase, 3) - 0.5f) : 0.0f;
    submission.ResetTemporalFrame(use_temporal, latest_temporal_valid, tw, th, jx, jy);
  }
  uint32_t presents=0;
  uint32_t present_commands=0;
  AddressTranslator translator;
  Presenter presenter;
  std::vector<bool> color_written;
  ClearedEdram cleared_edram;
  bool track_msaa_clear_aliases = false;
  static ClearedEdram::Layout EdramLayout(const GuestSurface& s) {
    return {s.edram_base(),s.pitch(),s.msaa(),s.depth};
  }
  ClearedEdram::Layout GuestEdramLayout(const GuestSurface& raw_s) const {
    return EdramLayout(msaa_override == 4u ? raw_s : EffectiveSurface(raw_s));
  }
  bool RecordColorClear(const GuestSurface& s,id<MTLTexture> t,Rect r,const std::array<float,4>& color,std::string& error) {
    // UNORM endpoints have an exact representation, independent of rounding.
    if(fast_path && !retain_all) {
      if (track_msaa_clear_aliases) {
        uint32_t value = 0;
        bool exact = true;
        for (unsigned channel = 0; channel < color.size(); ++channel) {
          if (!std::isfinite(color[channel])) {
            exact = false;
            break;
          }
          const float scaled = std::clamp(color[channel], 0.0f, 1.0f) * 255.0f;
          const uint32_t byte = uint32_t(scaled);
          exact &= float(byte) == scaled;
          value |= byte << (channel * 8);
        }
        cleared_edram.Update(GuestEdramLayout(s), r.x, r.y, r.width, r.height,
                             exact, value);
      }
      return true;
    }
    // Record actual GPU results, not the requested clear value or a black
    // allocation default. Every native sample must agree for this narrow seam.
    std::vector<uint32_t> words;
    uint32_t value=0;
    for(uint32_t sample=0;sample<t.sampleCount;++sample){
      if(!ReadColor((__bridge void*)device,(__bridge void*)queue,(__bridge void*)t,r,t.sampleCount>1?int32_t(sample):-1,false,words,error))return false;
      if(!sample)value=words.front();
      if(!std::all_of(words.begin(),words.end(),[&](uint32_t w){return w==value;})){
        error="guest clear readback is not uniform across pixels/samples";return false;
      }
    }
    cleared_edram.Update(EdramLayout(s),r.x,r.y,r.width,r.height,true,value);
    return true;
  }
  // Bounded diagnostic retention (see header). Pruning runs only after a
  // command succeeded, so the failing command's evidence is never removed.
  static constexpr uint32_t kRetainedPerKind=4;
  bool retain_all=false;
  std::map<unsigned,uint32_t> kind_counts;
  uint64_t pruned_bytes=0,pruned_files=0;
  void Remove(const std::filesystem::path& p){
    std::error_code ec;if(!std::filesystem::is_regular_file(p,ec))return;
    auto n=std::filesystem::file_size(p,ec);if(std::filesystem::remove(p,ec)){pruned_bytes+=n;++pruned_files;}
  }
  bool fast_path = false;
  bool defer_color_resolve = false;
  bool query_active = false;
  uint64_t query_samples = 0;
  mutable std::mutex query_mutex;
  std::unordered_map<uint32_t, uint64_t> query_results;
  bool in_view = false;
  bool aspect_box = false;

  uint32_t EffectiveMaxMsaaEnum() const {
    if (!fast_path || retain_all) return 2u;
    if (msaa_override == 1u) return 0u;  // xenos::MsaaSamples::k1X
    if (msaa_override == 2u) return 1u;  // xenos::MsaaSamples::k2X
    if (msaa_override == 4u) return 2u;  // xenos::MsaaSamples::k4X
    return GetNativeMetalSettings().metalfx.Get() ? 0u : 1u;
  }

  GuestSurface EffectiveSurface(GuestSurface s) const {
    if (!s) return s;
    const uint32_t cur_msaa = (s.surface_info >> 16) & 3u;
    if (fast_path && !retain_all && msaa_override == 4u && cur_msaa == 1u) {
      s.surface_info = (s.surface_info & ~(3u << 16)) | (2u << 16);
      return s;
    }
    const uint32_t max_msaa = EffectiveMaxMsaaEnum();
    if (cur_msaa > max_msaa) {
      s.surface_info = (s.surface_info & ~(3u << 16)) | (max_msaa << 16);
    }
    return s;
  }

  void InvalidateResolvedCpuWrite(uint32_t address, uint32_t size) {
    for(auto& r : resolved) {
      const uint64_t extent = std::max(uint64_t(r.width) * r.height * 4, uint64_t(r.watched_ram_bytes));
      if(uint64_t(address) < uint64_t(r.address) + extent && uint64_t(address) + size > r.address) {
        r.dirty_by_cpu = true;
        r.coverage_rects.clear();
        r.watched_ram_bytes = 0;
      }
    }
  }
  void ArmResolvedWriteWatch(ResolvedTexture& target, uint32_t bytes) {
    if (cpu_write_watch && target.watched_ram_bytes < bytes) {
      timing::Scope watch_scope(timing::WriteWatchArming);
      cpu_write_watch(target.address, bytes);
      target.watched_ram_bytes = bytes;
    }
  }
  uint32_t InitialResolveBackingHeight(uint32_t pitch, uint32_t dest_height, Rect written) const {
    if (GetNativeMetalSettings().compact_resolves.Get() && written.x == 0 && written.y == 0 &&
        written.width == pitch && written.height < dest_height && dest_height - written.height < 32)
      return written.height;
    return dest_height;
  }

  bool GrowResolveBacking(ResolvedTexture& target, uint32_t required_height, std::string& error) {
    if (!target.backing_height || required_height <= target.backing_height) return true;
    auto old = (__bridge id<MTLTexture>)target.texture;
    auto owner = std::find(resolved_owners.begin(), resolved_owners.end(), old);
    if (owner == resolved_owners.end()) { error = "resolved backing owner missing"; return false; }
    uint32_t scaled_width = 0, scaled_height = 0;
    if (!RenderScale{target.render_scale}.Extent(target.width, target.height, scaled_width, scaled_height)) {
      error = "expanded resolve extent unsupported";
      return false;
    }
    auto descriptor = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:old.pixelFormat
                                                                          width:scaled_width height:scaled_height mipmapped:NO];
    descriptor.storageMode = MTLStorageModePrivate;
    descriptor.usage = old.usage;
    auto backing = [device newTextureWithDescriptor:descriptor];
    if (!backing) { error = "expanded resolve backing allocation failed"; return false; }
    auto command = BatchCommand(queue);
    auto blit = [command blitCommandEncoder];
    if (!blit) { error = "expanded resolve copy command unavailable"; return false; }
    [blit copyFromTexture:old sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0,0,0)
               sourceSize:MTLSizeMake(old.width,old.height,1) toTexture:backing destinationSlice:0
         destinationLevel:0 destinationOrigin:MTLOriginMake(0,0,0)];
    [blit endEncoding];
    if (!FinishBatchCommand(command, error, active_submission != nullptr)) return false;
    timing::CountAllocation();
    *owner = backing;
    target.texture = (__bridge void*)backing;
    target.backing_height = 0;
    target.logical_texture.reset();
    target.logical_sequence = UINT64_MAX;
    target.logical_source = nullptr;
    return true;
  }
  void Prune(const Command& c,uint64_t seq){
    if(fast_path&&!retain_all)return;
    if(retain_all||++kind_counts[unsigned(c.type)]<=kRetainedPerKind)return;
    const auto s=std::to_string(seq);
    switch(c.type){
      case Command::Type::kClear:for(int i=0;i<4;++i)Remove(directory/("clear-"+s+"-rt"+std::to_string(i)+".rgba"));break;
      case Command::Type::kResolve:
        for(const char* k:{"color-resolve-","depth-resolve-"}){Remove(directory/(k+s+".packed"));Remove(directory/(k+s+".writes"));}
        for(int i=0;i<2;++i)for(const char* k:{"-color-sample","-depth-sample"})Remove(directory/("post-resolve-"+s+k+std::to_string(i)+".packed"));
        break;
      case Command::Type::kDraw:
        for(const char* f:{"target-before.rgba","target-after.rgba","target-before.packed","target-after.packed"})Remove(directory/("draw-"+s)/f);
        break;
      case Command::Type::kPresent:{
        auto d=directory/("present-"+s);std::error_code ec;
        if(std::filesystem::exists(d/"window.png",ec)||std::filesystem::exists(d/"window-positive.png",ec)||std::filesystem::exists(d/"window-content.png",ec)||std::filesystem::exists(d/"window-video.png",ec)||std::filesystem::exists(d/"window-title.png",ec))break;
        for(const char* f:{"drawable.bgra","drawable.ppm","front-buffer.rgba"})Remove(d/f);
        break;}
      default:break;
    }
  }
  bool RetainResolved(const Command& c,const std::vector<uint32_t>& words,uint32_t dx,uint32_t dy,uint32_t region_width,uint32_t region_height,std::string& error){
    uint32_t address=c.dest_base&0x1fffffff,pitch=c.dest_pitch&0x3fff,dh=(c.dest_pitch>>16)&0x3fff;
    ResolvedTexture* existing=nullptr;
    for(auto& r:resolved)if(r.address==address&&r.format==6)existing=&r;
    if(!existing){
      auto td=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:pitch height:dh mipmapped:NO];
      td.storageMode=MTLStorageModeShared;td.usage=MTLTextureUsageShaderRead|MTLTextureUsagePixelFormatView;
      auto texture=[device newTextureWithDescriptor:td];if(!texture){error="resolved texture allocation failed";return false;}
      resolved_owners.push_back(texture);resolved.push_back({address,6,pitch,dh,(__bridge void*)texture,c.dest_info&7});existing=&resolved.back();
    }
    if(existing->width!=pitch||existing->height!=dh||existing->endian!=(c.dest_info&7)){error="resolved texture size changed";return false;}
    // Host view preserves the guest-memory byte order: words are pre-endian
    // linear RGBA, matching RGBA8 sampling after the guest's 8-in-32 fetch.
    [(__bridge id<MTLTexture>)existing->texture replaceRegion:MTLRegionMake2D(dx,dy,region_width,region_height) mipmapLevel:0 withBytes:words.data() bytesPerRow:region_width*4];
    existing->IncludeCoverage(dx,dy,dx+region_width,dy+region_height);
    existing->last_resolve_sequence=sequence;
    existing->dirty_by_cpu=false;
    RegisterGuestMemoryRange(address, pitch * dh * 4);
    return true;
  }
  bool RetainResolvedDepth(const Command& c,const std::vector<uint32_t>& words,uint32_t dx,uint32_t dy,uint32_t region_width,uint32_t region_height,std::string& error){
    uint32_t address=c.dest_base&0x1fffffff,pitch=c.dest_pitch&0x3fff,dh=(c.dest_pitch>>16)&0x3fff;
    ResolvedTexture* existing=nullptr;
    for(auto& r:resolved)if(r.address==address&&r.format==22)existing=&r;
    if(!existing){
      auto td=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR32Float width:pitch height:dh mipmapped:NO];
      td.storageMode=MTLStorageModeShared;td.usage=MTLTextureUsageShaderRead|MTLTextureUsagePixelFormatView;
      auto texture=[device newTextureWithDescriptor:td];if(!texture){error="resolved depth texture allocation failed";return false;}
      resolved_owners.push_back(texture);resolved.push_back({address,22,pitch,dh,(__bridge void*)texture,c.dest_info&7});existing=&resolved.back();
    }
    if(existing->width!=pitch||existing->height!=dh){error="resolved depth texture size changed";return false;}
    std::vector<float> floats(size_t(region_width)*region_height);
    for(size_t i=0;i<words.size();++i){
      uint32_t z24=words[i]>>8;
      floats[i]=DepthUnorm24ToFloat(z24);
    }
    [(__bridge id<MTLTexture>)existing->texture replaceRegion:MTLRegionMake2D(dx,dy,region_width,region_height) mipmapLevel:0 withBytes:floats.data() bytesPerRow:region_width*sizeof(float)];
    existing->IncludeCoverage(dx,dy,dx+region_width,dy+region_height);
    existing->last_resolve_sequence=sequence;
    existing->dirty_by_cpu=false;
    RegisterGuestMemoryRange(address, pitch * dh * 4);
    return true;
  }
  bool Draw(const Command& c,std::string& error){
    timing::Scope setup(timing::DrawExecutorSetup);
    if(!c.programs[0]||!c.programs[1]||!guest_memory){error="draw lacks guest programs or guest memory";return false;}
    const uint32_t probe_start=GetNativeMetalSettings().scene_probe_frame.Get();
    if(active_probe_frame==UINT32_MAX && probe_start!=UINT32_MAX && present_commands>=probe_start &&
       c.surfaces[0] && (!GetNativeMetalSettings().scene_probe_require_depth.Get()||c.surfaces[4]) && c.surfaces[0].width>=1280)active_probe_frame=present_commands;
    const bool probe=ProbeFrame();
    const bool geometry_capture=probe && c.surfaces[0].msaa()!=0;
    auto probe_key=std::make_pair(c.programs[0]->hash,c.programs[1]->hash);
    const auto probe_init=registers.Get<reg::VGT_DRAW_INITIATOR>();
    const bool probe_quad=probe && c.surfaces[0].msaa() && probe_init.num_indices==4 && probe_init.source_select==xenos::SourceSelect::kAutoIndex && !probe_quad_captured;
    const bool capture=probe && c.surfaces[0] && ((probe_captured.size()<4 && !probe_captured.contains(probe_key)) || probe_quad);
    if(probe_quad)probe_quad_captured=true;
    if(capture)probe_captured[probe_key]=true;
    // Preserve authentic inputs before any unsupported-state guard. Otherwise a
    // blocked draw loses the inline vertices needed to reproduce its contract.
    if(!fast_path || retain_all || capture || geometry_capture) {
    const auto inputs=directory/("draw-input-"+std::to_string(sequence));
    std::filesystem::create_directories(inputs);
    auto save=[&](const std::filesystem::path& name,const void* bytes,size_t size){
      std::ofstream f(inputs/name,std::ios::binary);f.write(static_cast<const char*>(bytes),size);f.close();return bool(f);
    };
    if(!save("registers.bin",registers.values,sizeof(registers.values)) ||
       !save("vertex.ucode.be",c.programs[0]->ucode.data(),c.programs[0]->ucode.size()*4) ||
       !save("pixel.ucode.be",c.programs[1]->ucode.data(),c.programs[1]->ucode.size()*4)) {
      error="draw input evidence write failed";return false;
    }
    nlohmann::json inline_inputs=nlohmann::json::array();
    for(uint32_t i=0;i<c.copy_count;++i){
      if(i>=c.copies.size()||uint64_t(c.copies[i].offset)+c.copies[i].size>c.data.size()){error="draw input copy bounds invalid";return false;}
      auto name="inline-"+std::to_string(i)+".bin";
      if(!save(name,c.data.data()+c.copies[i].offset,c.copies[i].size)){error="draw inline evidence write failed";return false;}
      inline_inputs.push_back({{"address",c.copies[i].address},{"size",c.copies[i].size},{"file",name}});
    }
    std::ofstream metadata(inputs/"inputs.json");
    metadata<<nlohmann::json({{"synthetic",false},{"sequence",sequence},{"vertex_hash",c.programs[0]->hash},{"pixel_hash",c.programs[1]->hash},{"copies",inline_inputs}}).dump(2);
    metadata.close();if(!metadata){error="draw input metadata write failed";return false;}
    }
    ScopedTiledDrawWindow tiled_window(registers,tiled,width,height);
    for(uint32_t i=0;i<c.copy_count;++i)
      if(i>=c.copies.size()||uint64_t(c.copies[i].offset)+c.copies[i].size>c.data.size()){error="draw input copy bounds invalid";return false;}
    if(geometry_capture){
      const auto geometry_dir=directory/("draw-"+std::to_string(sequence));std::filesystem::create_directories(geometry_dir);
      auto snapshot=[&](uint32_t address,size_t bytes,const std::string& file){
        if(uint64_t(address)+bytes>(512ull<<20)||bytes>(4u<<20))return false;
        std::vector<uint8_t> data(guest_memory+address,guest_memory+address+bytes);
        for(uint32_t i=0;i<c.copy_count;++i){const auto& copy=c.copies[i];const uint64_t start=copy.address&0x1fffffffu;const uint64_t lo=std::max<uint64_t>(start,address),hi=std::min<uint64_t>(start+copy.size,uint64_t(address)+bytes);if(lo<hi)std::memcpy(data.data()+lo-address,c.data.data()+copy.offset+lo-start,hi-lo);}
        std::ofstream out(geometry_dir/file,std::ios::binary);out.write(reinterpret_cast<const char*>(data.data()),data.size());out.close();return bool(out);
      };
      nlohmann::json ranges=nlohmann::json::array();
      const TranslatedPair* layout=FindOrTranslateGuestPair(registers,c.programs[0]->hash,c.programs[0]->ucode,c.programs[1]->hash,c.programs[1]->ucode,{},error,false,render_scale);if(!layout)return false;
      for(uint32_t slot=0;slot<96;++slot){if(!(layout->vertex_constants.vertex_fetch_bitmap[slot/32]&(1u<<(slot%32))))continue;auto f=registers.GetVertexFetch(slot);if(f.type!=xenos::FetchConstantType::kVertex||!f.size)continue;uint32_t address=f.address<<2,bytes=f.size<<2;auto file="vertex-fetch-"+std::to_string(slot)+".bin";if(snapshot(address,bytes,file))ranges.push_back({{"slot",slot},{"address",address},{"size",bytes},{"file",file}});}
      std::ofstream range_file(geometry_dir/"vertex-fetches.json");range_file<<ranges.dump(2);range_file.close();if(!range_file){error="probe geometry ranges write failed";return false;}
      if(probe_init.source_select==xenos::SourceSelect::kDMA && !snapshot(registers[xenos::Register::VGT_DMA_BASE]&0x1fffffffu,size_t(probe_init.num_indices)*(probe_init.index_size==xenos::IndexFormat::kInt16?2:4),"indices-guest.bin")){error="probe geometry index capture failed";return false;}
    }
    if(!c.surfaces[0] && c.surfaces[4]){
      for(uint32_t i=1;i<4;++i)if(c.surfaces[i]){error="stencil-only draw has unsupported color attachments";return false;}
      const auto s=EffectiveSurface(c.surfaces[4]);auto target=Existing(s);
      if(!target){target=Target(s,error);if(!target)return false;}
      const uint32_t eff_scale = SurfaceScale(TiledSurface(s));
      std::vector<InlineCopy> copies;
      for(uint32_t i=0;i<c.copy_count;++i)copies.push_back({c.copies[i].address,c.data.data()+c.copies[i].offset,c.copies[i].size});
      DrawResult result;auto dir=fast_path&&!retain_all?std::filesystem::path{}:directory/("draw-"+std::to_string(sequence));
      if(!fast_path||retain_all)std::filesystem::create_directories(dir);
      auto depth_ctrl=rg::draw_state::GetNormalizedDepthControl(registers);
      const bool is_stencil_pure = (registers.Get<reg::RB_MODECONTROL>().edram_mode == xenos::EDRAMMode::kDepthOnly) &&
                                   !registers[xenos::Register::RB_COLOR_MASK] && !depth_ctrl.z_write_enable && !depth_ctrl.z_enable;
      setup.Stop();
      if(is_stencil_pure && target.sampleCount == 1 && registers.Get<reg::RB_DEPTH_INFO>().depth_format == xenos::DepthRenderTargetFormat::kD24S8) {
        if(!ExecuteStencilDraw((__bridge void*)device,(__bridge void*)queue,(__bridge void*)target,guest_memory,registers,
            c.programs[0]->hash,c.programs[0]->ucode,c.programs[1]->hash,c.programs[1]->ucode,copies,dir,result,error,!fast_path||retain_all,eff_scale))return false;
      } else {
        const bool need_measure = !fast_path || retain_all || query_active;
        if(!ExecuteDraw((__bridge void*)device,(__bridge void*)queue,nil,guest_memory,registers,
            c.programs[0]->hash,c.programs[0]->ucode,c.programs[1]->hash,c.programs[1]->ucode,resolved,copies,dir,result,error,
            !fast_path||retain_all,need_measure,(__bridge void*)target,0,eff_scale))return false;
      }
      const RenderScale eff_rs{eff_scale};
      if(result.pending||result.passing_samples){
        if(!fast_path || retain_all || track_msaa_clear_aliases) {
          timing::Scope edram_scope(timing::EdramUpdates);
          cleared_edram.Update(GuestEdramLayout(c.surfaces[4]),0,0,eff_rs.GuestCoord(uint32_t(target.width)),eff_rs.GuestCoord(uint32_t(target.height)),false);
        }
      }
      if(query_active) {
        const uint64_t n = eff_rs.Num();
        query_samples += (result.passing_samples * 4u) / (n * n);
      }
      ++draws;return true;
    }
    const GuestSurface s0 = EffectiveSurface(c.surfaces[0]);
    const uint32_t draw_scale = SurfaceScale(TiledSurface(s0));
    const RenderScale draw_rs{draw_scale};
    auto target=Existing(s0);
    bool undefined = !target;
    if(!target){
      target=Target(s0,error);if(!target)return false;
      uint32_t known_color;
      if (track_msaa_clear_aliases &&
          cleared_edram.ReadUniformColor(GuestEdramLayout(c.surfaces[0]), draw_rs.GuestCoord(uint32_t(target.width)),
                                        draw_rs.GuestCoord(uint32_t(target.height)), known_color)) {
        std::array<float,4> color;
        for (unsigned i = 0; i < color.size(); ++i)
          color[i] = float((known_color >> (i * 8)) & 255) / 255.0f;
        if (!FillRect((__bridge void*)device, (__bridge void*)queue, (__bridge void*)target,
                      {0,0,uint32_t(target.width),uint32_t(target.height)}, color,
                      false, 0, false, 0, error)) return false;
        undefined = false;
      }
      std::vector<uint32_t> inherited;
      if((!fast_path || retain_all) && cleared_edram.Read(EdramLayout(s0),draw_rs.GuestCoord(uint32_t(target.width)),draw_rs.GuestCoord(uint32_t(target.height)),inherited)){
        if(draw_rs.IsScaled()){
          std::vector<uint32_t> host_words(target.width*target.height);
          const size_t guest_width=draw_rs.GuestCoord(uint32_t(target.width));
          for(size_t y=0;y<target.height;++y)for(size_t x=0;x<target.width;++x)
            host_words[y*target.width+x]=inherited[draw_rs.GuestCoord(uint32_t(y))*guest_width+draw_rs.GuestCoord(uint32_t(x))];
          inherited=std::move(host_words);
        }
        auto upload=[device newBufferWithBytes:inherited.data() length:inherited.size()*4 options:MTLResourceStorageModeShared];
        auto command=BatchCommand(queue);auto blit=[command blitCommandEncoder];
        if(!upload||!command||!blit){error="EDRAM clear transfer allocation failed";return false;}
        [blit copyFromBuffer:upload sourceOffset:0 sourceBytesPerRow:target.width*4 sourceBytesPerImage:inherited.size()*4 sourceSize:MTLSizeMake(target.width,target.height,1) toTexture:target destinationSlice:0 destinationLevel:0 destinationOrigin:MTLOriginMake(0,0,0)];
        [blit endEncoding];if(!Complete(command,error))return false;
        std::vector<uint32_t> verified;
        if(!ReadColor((__bridge void*)device,(__bridge void*)queue,(__bridge void*)target,{0,0,uint32_t(target.width),uint32_t(target.height)},-1,false,verified,error))return false;
        if(verified!=inherited){error="EDRAM inherited clear readback mismatch";return false;}
        std::ofstream evidence(directory/("draw-"+std::to_string(sequence)+"-edram-inheritance.json"));
        evidence<<nlohmann::json({{"source","completed guest clear GPU readback at physical EDRAM words"},{"texels",inherited.size()},{"all_words_known",true},{"readback_matches",true},{"destination_msaa",c.surfaces[0].msaa()}}).dump(2);
        evidence.close();if(!evidence){error="EDRAM transfer evidence write failed";return false;}
        undefined=false;
      }
    }
    // Depth surfaces are created on first use; they ride along with the draw
    // as an extra attachment. Only slot 4 (depth) is permitted alongside slot 0.
    id<MTLTexture> depth_tex=nil;
    if(c.surfaces[4]){
      const GuestSurface s4 = EffectiveSurface(c.surfaces[4]);
      depth_tex=Existing(s4);
      if(!depth_tex){depth_tex=Target(s4,error);if(!depth_tex)return false;}
    }
    if(undefined){
      // Guest-undefined new allocation: make lack of coverage observable.
      if(!FillRect((__bridge void*)device,(__bridge void*)queue,(__bridge void*)target,{0,0,uint32_t(target.width),uint32_t(target.height)},{1,0,1,1},false,0,false,0,error))return false;
      std::ofstream(directory/("draw-"+std::to_string(sequence)+"-undefined-target-sentinel.txt"))<<"rgba8=ff00ffff\nreason=never-written guest target; diagnostic only\n";
    }
    for(uint32_t i=1;i<4;++i)if(c.surfaces[i]){error="multiple render targets unsupported";return false;}
    if(c.surfaces[4] && (c.surfaces[4].format()!=0 || c.surfaces[4].msaa()>2)){error="depth attachment format/MSAA unsupported";return false;}
    std::vector<InlineCopy> copies;
    for(uint32_t i=0;i<c.copy_count;++i){
      if(uint64_t(c.copies[i].offset)+c.copies[i].size>c.data.size()){error="captured inline copy bounds invalid";return false;}
      copies.push_back({c.copies[i].address,c.data.data()+c.copies[i].offset,c.copies[i].size});
    }
    DrawResult result;
    auto dir=fast_path&&!retain_all&&!capture?std::filesystem::path{}:directory/("draw-"+std::to_string(sequence));
    if(!fast_path||retain_all||capture)std::filesystem::create_directories(dir);
    const bool need_measure = undefined || !fast_path || retain_all || query_active;
    id<MTLTexture> exec_target = target;
    id<MTLTexture> exec_depth = depth_tex;
    uint32_t exec_scale = draw_scale;
    const uint64_t ps_hash = c.programs[1]->hash;
    bool is_deferred_point_light = false;
    if (fast_path && !retain_all && draw_scale > 1 && depth_tex &&
        GetNativeMetalSettings().half_res_lights.Get() &&
        s0.width >= 640 && s0.height >= 360 && target.sampleCount == 1) {
      if (ps_hash == 0xcb6752c391db721fULL || ps_hash == 0x3cc2a52f0a5cb063ULL) {
        is_deferred_point_light = true;
      } else if (half_res_light_source_color == target ||
                 deferred_clears.HasPendingColorClear(target)) {
        // Generic Papaya Engine V8 deferred point-light pass: additive blend,
        // depth-write off, sampling a resolved D24S8 depth texture into a
        // freshly cleared single-sample light-accumulation target.
        const auto dc = rg::draw_state::GetNormalizedDepthControl(registers);
        const auto bc = registers.Get<xenos::reg::RB_BLENDCONTROL>(0);
        const bool additive =
            bc.color_comb_fcn == xenos::BlendOp::kAdd &&
            bc.color_destblend == xenos::BlendFactor::kOne;
        if (additive && !dc.z_write_enable) {
          bool samples_depth = false;
          for (uint32_t slot = 0; slot < 16 && !samples_depth; ++slot) {
            const auto fetch = registers.GetTextureFetch(slot);
            if (fetch.type == xenos::FetchConstantType::kTexture &&
                (fetch.format == xenos::TextureFormat::k_24_8 ||
                 fetch.format == xenos::TextureFormat::k_24_8_FLOAT)) {
              samples_depth = true;
            }
          }
          is_deferred_point_light = samples_depth;
        }
      }
    }
    if (is_deferred_point_light) {
      if (timing::active) {
        const auto control = rg::draw_state::GetNormalizedDepthControl(registers);
        ++light_audit.draws;
        light_audit.stencil_tests += bool(control.stencil_enable);
        light_audit.depth_writes += bool(control.z_write_enable && control.z_enable);
        light_audit.groups += half_res_light_source_color != target;
      }
      if (half_res_light_source_color != target) {
        if (!PrepareHalfResLightPass(target, depth_tex, s0.width, s0.height, error)) return false;
      }
      exec_target = half_res_light_color;
      exec_depth = half_res_light_depth;
      exec_scale = 1;
    } else if (half_res_light_source_color != nil) {
      if (timing::active) ++light_audit.interrupted;
      half_res_light_source_color = nil;
    }
    setup.Stop();
    if(!ExecuteDraw((__bridge void*)device,(__bridge void*)queue,(__bridge void*)exec_target,guest_memory,registers,
        c.programs[0]->hash,c.programs[0]->ucode,c.programs[1]->hash,c.programs[1]->ucode,resolved,copies,dir,result,error,!fast_path||retain_all||capture,need_measure,(__bridge void*)exec_depth,probe,exec_scale,is_deferred_point_light))return false;
    timing::Scope attachment_tracking(timing::DrawAttachmentTracking);
    if(probe){
      std::vector<uint32_t> pixels;
      if(!ReadColor((__bridge void*)device,(__bridge void*)queue,(__bridge void*)target,{0,0,uint32_t(target.width),uint32_t(target.height)},-1,false,pixels,error))return false;
      uint64_t nonblack=0;for(auto v:pixels)nonblack+=(v&0xffffffu)!=0;
      auto dc=rg::draw_state::GetNormalizedDepthControl(registers);
      nlohmann::json row={{"sequence",sequence},{"vs",c.programs[0]->hash},{"ps",c.programs[1]->hash},{"samples",result.passing_samples},{"nonblack",nonblack},{"size",{target.width,target.height}},{"msaa",target.sampleCount},{"surface",c.surfaces[0].info},{"has_depth",bool(depth_tex)},{"depth_control",dc.value},{"raster",registers[xenos::Register::PA_SU_SC_MODE_CNTL]},{"color_mask",registers[xenos::Register::RB_COLOR_MASK]},{"captured",capture}};
      if(capture){
        std::ofstream raw(dir/"probe-color.rgba",std::ios::binary);raw.write(reinterpret_cast<const char*>(pixels.data()),pixels.size()*4);raw.close();if(!raw){error="scene probe color write failed";return false;}
        if(depth_tex){std::vector<uint32_t> z;if(!ReadDepthSample((__bridge void*)device,(__bridge void*)queue,(__bridge void*)depth_tex,0,depth_tex.width,depth_tex.height,z,error))return false;
        auto mm=std::minmax_element(z.begin(),z.end());row["depth_min"]=*mm.first;row["depth_max"]=*mm.second;}
        if(target.sampleCount>1){
          // Diagnostic controls render into private scratch color only. Never
          // replace guest pixels, and disable depth writes on the borrowed depth.
          row["controls"]=nlohmann::json::array();
          for(unsigned variant=0;variant<6;++variant){
            auto test_regs=registers;
            test_regs[xenos::Register::RB_DEPTHCONTROL]&=~4u;
            if(variant==0||variant>=2)test_regs[xenos::Register::RB_COLORCONTROL]&=~8u;
            if(variant>=1)test_regs[xenos::Register::RB_DEPTHCONTROL]&=~7u;
            if(variant>=3)test_regs[xenos::Register::PA_SU_SC_MODE_CNTL]&=~3u;
            if(variant==4)test_regs[xenos::Register::RB_SURFACE_INFO]&=~(3u<<16);
            if(variant==5){
              test_regs[xenos::Register::PA_SC_WINDOW_SCISSOR_TL]=0x80000000u;
              test_regs[xenos::Register::PA_SC_WINDOW_SCISSOR_BR]=uint32_t(target.width)|(uint32_t(target.height)<<16);
              test_regs[xenos::Register::PA_SC_SCREEN_SCISSOR_TL]=0;
              test_regs[xenos::Register::PA_SC_SCREEN_SCISSOR_BR]=uint32_t(target.width)|(uint32_t(target.height)<<16);
            }
            auto td=[MTLTextureDescriptor new];td.width=target.width;td.height=target.height;td.pixelFormat=target.pixelFormat;td.sampleCount=target.sampleCount;td.textureType=target.textureType;td.storageMode=MTLStorageModePrivate;td.usage=MTLTextureUsageRenderTarget|MTLTextureUsageShaderRead;
            auto scratch=[device newTextureWithDescriptor:td];if(!scratch){error="scene probe scratch allocation failed";return false;}
            if(!FillRect((__bridge void*)device,(__bridge void*)queue,(__bridge void*)scratch,{0,0,uint32_t(target.width),uint32_t(target.height)},{0,0,0,0},false,0,false,0,error))return false;
            DrawResult measured;std::string test_error;
            bool ok=ExecuteDraw((__bridge void*)device,(__bridge void*)queue,(__bridge void*)scratch,guest_memory,test_regs,c.programs[0]->hash,c.programs[0]->ucode,c.programs[1]->hash,c.programs[1]->ucode,resolved,copies,{},measured,test_error,false,false,variant==0?(__bridge void*)depth_tex:nullptr,true,render_scale);
            row["controls"].push_back({{"variant",variant},{"success",ok},{"error",test_error},{"samples",measured.passing_samples}});
          }
        }
      }
      std::ofstream log(directory/"scene-probe.jsonl",std::ios::app);log<<row.dump()<<'\n';log.close();if(!log){error="scene probe write failed";return false;}
    }
    const bool accepted=!undefined || result.changed_pixels==target.width*target.height || target.sampleCount>1;
    if(!fast_path||retain_all){std::ofstream validation(dir/"draw-validation.json");
    validation<<nlohmann::json({{"target_initialized_before",!undefined},{"gpu_completed",true},
      {"changed_pixels",result.changed_pixels},{"passing_samples",result.passing_samples},
      {"accepted",accepted},{"rule","initialized attachments may retain identical values; undefined attachments must replace every sentinel texel"}}).dump(2);
    validation.close();if(!validation){error="draw validation evidence write failed";return false;}}
    // Completion is not a color difference: identical writes and guest culling
    // are valid on initialized attachments. Keep undefined data fail-closed.
    if(undefined && target.sampleCount==1 && result.changed_pixels!=target.width*target.height){error="draw left diagnostic sentinel/undefined destination texels; resolve/present prohibited";return false;}
    if((!fast_path || retain_all) && (result.pending||result.passing_samples)){
      timing::Scope edram_scope(timing::EdramUpdates);
      const RenderScale rs{render_scale};
      cleared_edram.Update(EdramLayout(c.surfaces[0]),0,0,rs.GuestCoord(uint32_t(target.width)),rs.GuestCoord(uint32_t(target.height)),false);
    }
    if (track_msaa_clear_aliases) {
      const RenderScale drs{draw_scale};
      cleared_edram.Update(GuestEdramLayout(c.surfaces[0]), 0, 0, drs.GuestCoord(uint32_t(target.width)),
                           drs.GuestCoord(uint32_t(target.height)), false);
      if (depth_tex) {
        const auto ds = EffectiveSurface(c.surfaces[4]);
        const RenderScale ds_rs{SurfaceScale(TiledSurface(ds))};
        cleared_edram.Update(GuestEdramLayout(c.surfaces[4]), 0, 0, ds_rs.GuestCoord(uint32_t(depth_tex.width)),
                             ds_rs.GuestCoord(uint32_t(depth_tex.height)), false);
      }
    }
    if(query_active){
      const uint64_t n = RenderScale{render_scale}.Num();
      query_samples += (result.passing_samples * 4u) / (n * n);
    }
    ++draws;return true;
  }
  GuestSurface TiledSurface(GuestSurface s) const {
    s = EffectiveSurface(s);
    if(tiled){s.width=std::max(s.width,width);s.height=std::max(s.height,height);}
    return s;
  }
  id<MTLTexture> Existing(GuestSurface s) {
    s=TiledSurface(s);
    auto it=targets.find(Key{s.surface_info,s.info,s.width,s.height,s.depth,SurfaceScale(s)});
    return it==targets.end()?nil:it->second.texture;
  }
  bool ResolveColor(const Command& c,std::string& error) {
    ++submission.texture_fetch_generation;
    timing::Scope val_timing(timing::ResolveCpuValidationEncoding);
    const uint32_t flags=c.r[1],endian=c.dest_info&7;
    GuestSurface full=TiledSurface(c.surfaces[0]);
    const uint32_t orig_color_scale = SurfaceScale(full);
    uint32_t color_scale = orig_color_scale;
    const uint32_t depth_scale = SurfaceScale(TiledSurface(c.surfaces[4]));
    auto orig_source = Existing(c.surfaces[0]);
    auto source = orig_source;
    const bool from_half_res_light =
        half_res_light_source_color && orig_source == half_res_light_source_color && half_res_light_color;
    const bool reconstruct_lights = from_half_res_light && GetNativeMetalSettings().depth_aware_lights.Get() &&
        light_scene_depth.sampleCount == 1 && light_scene_depth.width == orig_source.width &&
        light_scene_depth.height == orig_source.height;
    if (from_half_res_light && timing::active) ++light_audit.resolves;
    if (reconstruct_lights) {
      half_res_light_source_color = nil;
    } else if (from_half_res_light) {
      source = half_res_light_color;
      color_scale = 1;
      half_res_light_source_color = nil;
    }
    id<MTLTexture> depth=(flags&0x200)?Existing(c.surfaces[4]):nil;
    uint32_t pitch=c.dest_pitch&0x3fff, dh=(c.dest_pitch>>16)&0x3fff;
    uint32_t host_w=0,host_h=0;
    if(!RenderScale{color_scale}.Extent(pitch,dh,host_w,host_h)){error="scaled color resolve extent unsupported";return false;}
    reg::RB_COPY_CONTROL cc; cc.value = flags;
    auto sample_sel = rg::draw_state::SanitizeCopySampleSelect(
        cc.copy_sample_select, xenos::MSAASamples(full.msaa()), false);
    // RB_COPY_DEST_INFO: endian 0..2, non-array, k_8_8_8_8, zero bias.
    if(!source||((flags&0x200)&&!depth)||c.surfaces[0].depth||c.surfaces[0].format()!=0||
       source.sampleCount>4||(flags&~0x3F0u)||(flags&7)||
       !c.has_dest_packet||(endian!=0&&endian!=2)||(c.dest_info&0x78)||((c.dest_info>>7)&0x3f)!=6||
       ((c.dest_info>>16)&0x3f)||(c.dest_info&~0x013F3F7Fu)||(c.fetch[1]&63)!=6||
       ((flags&0x100)&&!c.has_color)||c.r[5]||c.r[6]||!pitch||!dh||(!writer&&!direct_writer)||
       ((flags&0x200)&&(!std::isfinite(c.f1)||c.f1<0.0||c.f1>1.0))) {
      error="unsupported color resolve packet (flags="+std::to_string(flags)+", dest_info="+std::to_string(c.dest_info)+", samples="+std::to_string(source?source.sampleCount:0)+")";return false;
    }
    int32_t x=0,y=0,w=int32_t(full.width),h=int32_t(full.height);
    if(c.has_source_rect){x=c.source_rect[0];y=c.source_rect[1];w=c.source_rect[2]-x;h=c.source_rect[3]-y;}
    int32_t dx=c.has_dest_point?c.dest_point[0]:0,dy=c.has_dest_point?c.dest_point[1]:0;
    const RenderScale color_rs{color_scale};
    const RenderScale depth_rs{depth_scale};
    if(x<0||y<0||w<=0||h<=0||dx<0||dy<0||uint64_t(x)+w>color_rs.GuestCoord(uint32_t(source.width))||uint64_t(y)+h>color_rs.GuestCoord(uint32_t(source.height))||
       (depth&&(uint64_t(x)+w>depth_rs.GuestCoord(uint32_t(depth.width))||uint64_t(y)+h>depth_rs.GuestCoord(uint32_t(depth.height))))||uint64_t(dx)+w>pitch||uint64_t(dy)+h>dh) {
      error="color resolve rectangle outside source/destination";return false;
    }
    Rect rect{uint32_t(x),uint32_t(y),uint32_t(w),uint32_t(h)};
    if (from_half_res_light && submission.current_depth_target == half_res_light_depth) {
      submission.EndRender(!reconstruct_lights, true);
    }
    if (depth && fast_path && !retain_all && GetNativeMetalSettings().discard_before_full_clear.Get() &&
        submission.current_depth_target == depth && x == 0 && y == 0 &&
        depth_rs.HostCoord(uint32_t(w)) == depth.width && depth_rs.HostCoord(uint32_t(h)) == depth.height) {
      submission.EndRender(true, true);
    }
    uint32_t base=c.dest_base&0x1fffffff;
    InvalidateTextureCacheRange(base, pitch * dh * 4);
    val_timing.Stop();

    timing::Scope offset_timing(timing::ResolveOffsetHandling);
    const OffsetKey offset_key{uint32_t(dx), uint32_t(dy), pitch, uint32_t(w), uint32_t(h)};
    ColorOffsets temporary;
    auto& entry = ResolveOffsetEntry(offset_key, size_t(w) * h, temporary);
    auto& offsets = entry.words;
    auto& max_offset = entry.maximum;
    if (offsets.empty()) {
      offsets.resize(size_t(w)*h);
      uint32_t m = 0;
      for(int32_t j=0;j<h;++j)for(int32_t i=0;i<w;++i){
        uint32_t offset=xenos::GetTiledOffset2D(dx+i,dy+j,pitch,2);
        offsets[size_t(j)*w+i]=offset;
        if(offset > m) m = offset;
      }
      max_offset = m;
    }
    const uint32_t* offset_ptr = offsets.data();
    const size_t num_words = offsets.size();
    if(uint64_t(base) + max_offset + 4 > 0x20000000ull) { error="color destination exceeds guest memory"; return false; }
    offset_timing.Stop();

    timing::Scope encode_timing(timing::ResolveCpuValidationEncoding);
    std::vector<uint32_t> words;
    int32_t sample = -1;
    if (sample_sel == xenos::CopySampleSelect::k0) sample = 0;
    else if (sample_sel == xenos::CopySampleSelect::k1) sample = 1;
    else if (sample_sel == xenos::CopySampleSelect::k2) sample = 2;
    else if (sample_sel == xenos::CopySampleSelect::k3) sample = 3;
    else sample = -1;  // average multiple samples for k01, k23, k0123
    const bool swap_rb = ((c.dest_info >> 24) & 1) != 0;
    if(fast_path&&!retain_all){
      ResolvedTexture* target=nullptr;
      for(auto& r:resolved)if(r.address==base&&r.format==6)target=&r;
      if(target&&(target->width!=pitch||target->height!=dh||target->endian!=endian)){error="resolved texture size/endian changed";return false;}
      if(target && target->render_scale!=color_scale){
        const uint32_t backing_height = InitialResolveBackingHeight(pitch, dh, {uint32_t(dx),uint32_t(dy),uint32_t(w),uint32_t(h)});
        auto td=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:host_w height:color_rs.HostCoord(backing_height) mipmapped:NO];
        td.storageMode=MTLStorageModePrivate;
        td.usage=MTLTextureUsageRenderTarget|MTLTextureUsageShaderRead|MTLTextureUsagePixelFormatView;
        if (!GetNativeMetalSettings().compressed_resolves.Get() || source.sampleCount > 1 || sample > 0) {
          td.usage |= MTLTextureUsageShaderWrite;
        }
        auto texture=[device newTextureWithDescriptor:td];if(!texture){error="GPU resolved texture reallocation failed";return false;}
        resolved_owners.push_back(texture);
        target->texture = (__bridge void*)texture;
        target->render_scale = color_scale;
        target->backing_height = backing_height == dh ? 0 : backing_height;
        target->ResetCoverage(uint32_t(dx), uint32_t(dy), uint32_t(dx + w), uint32_t(dy + h));
        target->last_resolve_sequence = sequence;
        RecordRenderTargetAudit("resolve_color", base, pitch, dh, host_w, color_rs.HostCoord(backing_height),
                                color_scale, 1, "RGBA8Unorm",
                                from_half_res_light ? "realloc_from_half_res_light" : "realloc");
      } else if(!target){
        const uint32_t backing_height = InitialResolveBackingHeight(pitch, dh, {uint32_t(dx),uint32_t(dy),uint32_t(w),uint32_t(h)});
        auto td=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:host_w height:color_rs.HostCoord(backing_height) mipmapped:NO];
        td.storageMode=MTLStorageModePrivate;
        td.usage=MTLTextureUsageRenderTarget|MTLTextureUsageShaderRead|MTLTextureUsagePixelFormatView;
        if (!GetNativeMetalSettings().compressed_resolves.Get() || source.sampleCount > 1 || sample > 0) {
          td.usage |= MTLTextureUsageShaderWrite;
        }
        auto texture=[device newTextureWithDescriptor:td];if(!texture){error="GPU resolved texture allocation failed";return false;}
        resolved_owners.push_back(texture);
        resolved.push_back({base,6,pitch,dh,(__bridge void*)texture,endian,
                            uint32_t(dx),uint32_t(dy),uint32_t(dx+w),uint32_t(dy+h),sequence,false});
        target=&resolved.back();target->render_scale=color_scale;
        target->backing_height = backing_height == dh ? 0 : backing_height;
        RecordRenderTargetAudit("resolve_color", base, pitch, dh, host_w, color_rs.HostCoord(backing_height),
                                color_scale, 1, "RGBA8Unorm",
                                from_half_res_light ? "from_half_res_light" : "");
      } else {
        if (!GrowResolveBacking(*target, uint32_t(dy+h), error)) return false;
        target->IncludeCoverage(dx,dy,dx+w,dy+h);
        target->last_resolve_sequence = sequence;
        target->dirty_by_cpu = false;
      }
      target->half_res_light = from_half_res_light && !reconstruct_lights;
      auto resolve_guest_buffer = submission.GuestMemoryBuffer(device, guest_memory);
      if(!resolve_guest_buffer){error="GPU resolve guest-memory mapping failed";return false;}
      auto& gpu_offsets = entry.gpu;
      if(!gpu_offsets)gpu_offsets=[device newBufferWithBytes:offsets.data() length:offsets.size()*4 options:MTLResourceStorageModeShared];
      if(!gpu_offsets){error="GPU resolve offset allocation failed";return false;}
      const bool defer_resolve = defer_color_resolve;
      id<MTLTexture> target_tex = (__bridge id<MTLTexture>)target->texture;
      // Hardware resolve requires identical texture extents and full coverage.
      const bool can_hw_resolve = (source.sampleCount > 1) && (sample == -1) && !swap_rb &&
          (x == 0) && (y == 0) && (dx == 0) && (dy == 0) &&
          (uint32_t(w) == pitch) && (uint32_t(h) == dh) &&
          target_tex && (source.width == target_tex.width) && (source.height == target_tex.height);
      encode_timing.Stop();
      const bool is_full_width_tile = (dx == 0) && (uint32_t(w) == pitch) && (uint32_t(dy + h) <= dh);
      const bool can_defer_scatter = is_full_width_tile || target->HasCompleteCoverage(pitch, dh);
      const bool needs_immediate_ram = !fast_path || retain_all ||
          (GetNativeMetalSettings().defer_tiled_ram_scatter.Get()
               ? !can_defer_scatter
               : (dx != 0 || dy != 0 || uint32_t(w) != pitch || uint32_t(h) > dh));
      Rect host_rect{};
      color_rs.Rectangle({uint32_t(x), uint32_t(y), uint32_t(w), uint32_t(h)}, host_rect);
      const uint32_t host_dx = color_rs.HostCoord(uint32_t(dx));
      const uint32_t host_dy = color_rs.HostCoord(uint32_t(dy));
      const bool can_single_resolve = (source.sampleCount == 1) && (sample <= 0) &&
          target_tex && (source.pixelFormat == target_tex.pixelFormat) &&
          (host_rect.x + host_rect.width <= source.width) && (host_rect.y + host_rect.height <= source.height) &&
          (host_dx + host_rect.width <= target_tex.width) && (host_dy + host_rect.height <= target_tex.height);
      const bool direct_reconstruct_to_target =
          reconstruct_lights && can_single_resolve && !swap_rb && !needs_immediate_ram &&
          ((flags & 0x100) != 0) &&
          host_rect.x == 0 && host_rect.y == 0 && host_dx == 0 && host_dy == 0 &&
          host_rect.width == target_tex.width && host_rect.height == target_tex.height;
      if (direct_reconstruct_to_target) {
        if (!UpsampleLighting(target_tex, error)) return false;
        if (timing::active) ++light_audit.reconstructed;
        target->swap_rb = false;
        target->ram_scatter_pending = true;
        target->ram_scatter_bytes = max_offset + 4;
      } else {
        if (reconstruct_lights) {
          if (!UpsampleLighting(orig_source, error)) return false;
          if (timing::active) ++light_audit.reconstructed;
        }
        if (can_hw_resolve) {
          if (!HardwareResolveColorPrivate((__bridge void*)device, (__bridge void*)queue,
                                           (__bridge void*)source, (__bridge void*)target_tex,
                                           error, defer_resolve)) return false;
          target->swap_rb = false;
          target->ram_scatter_pending = true;
          target->ram_scatter_bytes = max_offset + 4;
        } else if (can_single_resolve) {
          const bool use_swizzle_blit =
              swap_rb && GetNativeMetalSettings().swizzle_rb_resolves.Get() && !needs_immediate_ram;
          if (!swap_rb || use_swizzle_blit) {
            if(!BlitResolveColorPrivate((__bridge void*)device,(__bridge void*)queue,(__bridge void*)source,target->texture,
                                       host_rect,host_dx,host_dy,error,defer_resolve))return false;
            target->swap_rb = use_swizzle_blit;
          } else {
            if(!RenderResolveColorPrivate((__bridge void*)device,(__bridge void*)queue,(__bridge void*)source,target->texture,
                                         host_rect,host_dx,host_dy,swap_rb,error,defer_resolve))return false;
            target->swap_rb = false;
          }
          if (needs_immediate_ram) {
            {
              timing::Scope write_scope(timing::ResolveGuestWrite);
              if(active_submission)active_submission->MarkGuestWrite(base,uint64_t(max_offset)+4);
            }
            if(!ScatterResolvedColorToGuestGpu((__bridge void*)device,(__bridge void*)queue,target->texture,(__bridge void*)resolve_guest_buffer,
                rect,dx,dy,target->swap_rb,base,endian,offsets,error,(__bridge void*)gpu_offsets,defer_resolve,color_scale))return false;
            target->ram_scatter_pending = false;
          } else {
            target->ram_scatter_pending = true;
            target->ram_scatter_bytes = max_offset + 4;
          }
        } else {
          target->swap_rb = false;
          if (needs_immediate_ram) {
            {
              timing::Scope write_scope(timing::ResolveGuestWrite);
              if(active_submission)active_submission->MarkGuestWrite(base,uint64_t(max_offset)+4);
            }
            if(!ResolveColorGpu((__bridge void*)device,(__bridge void*)queue,(__bridge void*)source,target->texture,(__bridge void*)resolve_guest_buffer,
                rect,dx,dy,sample,swap_rb,base,endian,offsets,error,(__bridge void*)gpu_offsets,defer_resolve,color_scale,direct_single_color_resolve,true))return false;
            target->ram_scatter_pending = false;
          } else {
            if(!ResolveColorGpu((__bridge void*)device,(__bridge void*)queue,(__bridge void*)source,target->texture,(__bridge void*)resolve_guest_buffer,
                rect,dx,dy,sample,swap_rb,base,endian,offsets,error,(__bridge void*)gpu_offsets,defer_resolve,color_scale,direct_single_color_resolve,false))return false;
            target->ram_scatter_pending = true;
            target->ram_scatter_bytes = max_offset + 4;
          }
        }
      }
      if (!GetNativeMetalSettings().compact_resolves.Get() &&
          (uint32_t(w) != target->width || uint32_t(h) != target->height) &&
          target->HasCompleteCoverage(uint32_t(w),uint32_t(h)) &&
          !PrepareResolvedSampling((__bridge void*)device,(__bridge void*)queue,*target,w,h,error))
        return false;
      ArmResolvedWriteWatch(*target, max_offset + 4);
    }else{
    encode_timing.Stop();
    if (reconstruct_lights) {
      if (!UpsampleLighting(orig_source, error)) return false;
      if (timing::active) ++light_audit.reconstructed;
    }
    if(!ReadColor((__bridge void*)device,(__bridge void*)queue,(__bridge void*)source,rect,sample,(c.dest_info>>24)&1,words,error))return false;
    if(!RetainResolved(c,words,dx,dy,w,h,error))return false;
    timing::Scope writeback_timing(timing::ResolveWriteback);
    if(retain_all || (!fast_path && kind_counts[unsigned(c.type)] < kRetainedPerKind)) {
      std::ofstream packed(directory/("color-resolve-"+std::to_string(sequence)+".packed"),std::ios::binary);
      packed.write(reinterpret_cast<const char*>(words.data()),words.size()*4);
      std::ofstream writes(directory/("color-resolve-"+std::to_string(sequence)+".writes"),std::ios::binary);
      for(size_t i=0;i<num_words;++i){
        uint32_t addr = base + offset_ptr[i];
        auto word=xenos::GPUSwap(words[i],xenos::Endian(endian));
        writes.write(reinterpret_cast<const char*>(&addr),4);writes.write(reinterpret_cast<const char*>(&word),4);
      }
    }
    if(color_written.empty())color_written.resize(0x20000000u/4,false);
    for(size_t i=0;i<num_words;++i){
      const uint32_t addr=base+offset_ptr[i];
      const uint32_t word=xenos::GPUSwap(words[i],xenos::Endian(endian));
      if(writer){
        if(!writer(addr,{reinterpret_cast<const uint8_t*>(&word),4},error))return false;
      }else if(guest_memory){
        std::memcpy(const_cast<uint8_t*>(guest_memory)+addr,&word,4);
      }else{error="color resolve requires guest memory or a writer";return false;}
      color_written[addr/4]=true;
    }
    writeback_timing.Stop();
    }
    // ResolveClears: copied SOURCE rectangle only, after the copy.
    const bool do_color_clear = (flags & 0x100) != 0;
    const bool do_depth_clear = (flags & 0x200) != 0;
    if (do_color_clear || do_depth_clear) {
      float qz = 0.0f;
      if (do_depth_clear) {
        if(!depth){error="depth clear flag set without depth attachment";return false;}
        qz = float(std::min(16777215u,uint32_t(std::clamp(float(c.f1),0.0f,1.0f)*16777215.0f+0.5f)))/16777215.0f;
      }
      Rect host_r = HostRect(rect, orig_color_scale);
      const Rect depth_rect = HostRect(rect, depth_scale);
      const bool is_full_color = !do_color_clear || (!orig_source || (host_r.x == 0 && host_r.y == 0 && host_r.width == orig_source.width && host_r.height == orig_source.height));
      const bool is_full_depth = !do_depth_clear || (!depth || (depth_rect.x == 0 && depth_rect.y == 0 && depth_rect.width == depth.width && depth_rect.height == depth.height));
      bool deferred = false;
      if (defer_full_clears && fast_path && !retain_all && is_full_color && is_full_depth) {
        bool ok = true;
        if (do_color_clear && orig_source) {
          bool coalesced = false;
          const uint32_t s_scale = orig_color_scale;
          const uint32_t pitch_tiles = ((uint32_t(c.surfaces[0].pitch()) << (c.surfaces[0].msaa() >= 2)) + 79) / 80;
          const uint32_t height_tiles = ((RenderScale{s_scale}.GuestCoord(uint32_t(orig_source.height)) << (c.surfaces[0].msaa() >= 1)) + 15) / 16;
          const uint32_t tile_count = pitch_tiles * height_tiles;
          if (!deferred_clears.RecordDeferredClearColor(orig_source, c.color, c.surfaces[0].edram_base(), tile_count, coalesced)) {
            ok = false;
          } else if (census && census->IsEnabled()) {
            census->NoteDeferredClearRecorded(timing_frame);
            if (coalesced) census->NoteDeferredClearCoalesced(timing_frame);
          }
        }
        if (ok && do_depth_clear && depth) {
          bool coalesced = false;
          const uint32_t s_scale = depth_scale;
          const uint32_t pitch_tiles = ((uint32_t(c.surfaces[4].pitch()) << (c.surfaces[4].msaa() >= 2)) + 79) / 80;
          const uint32_t height_tiles = ((RenderScale{s_scale}.GuestCoord(uint32_t(depth.height)) << (c.surfaces[4].msaa() >= 1)) + 15) / 16;
          const uint32_t tile_count = pitch_tiles * height_tiles;
          if (!deferred_clears.RecordDeferredClearDepthStencil(depth, true, qz, true, c.clear_stencil, c.surfaces[4].edram_base(), tile_count, coalesced)) {
            ok = false;
          } else if (census && census->IsEnabled()) {
            census->NoteDeferredClearRecorded(timing_frame);
            if (coalesced) census->NoteDeferredClearCoalesced(timing_frame);
          }
        }
        if (ok) deferred = true;
      }
      if (!deferred && do_depth_clear && depth_scale != orig_color_scale) {
        if (!FillRect((__bridge void*)device, (__bridge void*)queue, (__bridge void*)depth,
                      depth_rect, {}, true, qz, true, c.clear_stencil, error)) return false;
        if (do_color_clear && !FillRect((__bridge void*)device, (__bridge void*)queue, (__bridge void*)orig_source,
                                        host_r, c.color, false, 0, false, 0, error)) return false;
      } else if (!deferred) {
        if(!FillRectAttachments((__bridge void*)device,(__bridge void*)queue,
                                do_color_clear ? (__bridge void*)orig_source : nullptr,
                                do_depth_clear ? (__bridge void*)depth : nullptr,
                                host_r,c.color,do_color_clear,
                                do_depth_clear,qz,do_depth_clear,c.clear_stencil,error))return false;
      }
    }
    if((flags&0x100)&&!RecordColorClear(c.surfaces[0],orig_source,rect,c.color,error))return false;
    if((flags&0x200) && (!fast_path || retain_all || track_msaa_clear_aliases)){
      timing::Scope edram_scope(timing::EdramUpdates);
      cleared_edram.Update(EdramLayout(EffectiveSurface(c.surfaces[4])),
                           rect.x,rect.y,rect.width,rect.height,false);
    }
    if(retain_all || (!fast_path && kind_counts[unsigned(c.type)] < kRetainedPerKind)) {
      timing::Scope post_timing(timing::PostResolveEvidence);
      for(uint32_t s=0;s<source.sampleCount;++s){
        std::vector<uint32_t> colors;
        if(!ReadColor((__bridge void*)device,(__bridge void*)queue,(__bridge void*)source,{0,0,uint32_t(source.width),uint32_t(source.height)},source.sampleCount>1?int32_t(s):-1,false,colors,error))return false;
        std::ofstream out(directory/("post-resolve-"+std::to_string(sequence)+"-color-sample"+std::to_string(s)+".packed"),std::ios::binary);
        out.write(reinterpret_cast<const char*>(colors.data()),colors.size()*4);
        if(depth){std::vector<uint32_t> z;if(!ReadDepthSample((__bridge void*)device,(__bridge void*)queue,(__bridge void*)depth,s,depth.width,depth.height,z,error))return false;
          std::ofstream zo(directory/("post-resolve-"+std::to_string(sequence)+"-depth-sample"+std::to_string(s)+".packed"),std::ios::binary);zo.write(reinterpret_cast<const char*>(z.data()),z.size()*4);}
      }
    }
    return true;
  }
  bool ResolveDepth(const Command& c, std::string& error) {
    ++submission.texture_fetch_generation;
    timing::Scope val_timing(timing::ResolveCpuValidationEncoding);
    const GuestSurface s=EffectiveSurface(c.surfaces[0]);
    reg::RB_COPY_CONTROL cc; cc.value = c.r[1];
    if (cc.copy_sample_select >= xenos::CopySampleSelect::k01 || uint32_t(cc.copy_sample_select) >= s.samples()) {
      if (fast_path && !retain_all && s.samples() == 1 && cc.copy_sample_select < xenos::CopySampleSelect::k01) {
        cc.copy_sample_select = xenos::CopySampleSelect::k0;
      } else {
        error = "unsupported depth resolve sample select: " + std::to_string(uint32_t(cc.copy_sample_select)) + " for " + std::to_string(s.samples()) + "x MSAA";
        return false;
      }
    }
    uint32_t depth_sample = uint32_t(cc.copy_sample_select);

    const uint32_t pitch=c.dest_pitch&0x3fff, dest_height=(c.dest_pitch>>16)&0x3fff;
    uint32_t host_w=0,host_h=0;
    const uint32_t eff_scale = SurfaceScale(TiledSurface(s));
    if(!RenderScale{eff_scale}.Extent(pitch,dest_height,host_w,host_h)){error="scaled depth resolve extent unsupported";return false;}
    if(!s.depth || s.format()!=0 ||
       !c.has_dest_packet || !pitch || !dest_height || c.r[5] || c.r[6] ||
       (c.dest_info&7)!=2 || (c.dest_info&8) || (c.fetch[1]&63)!=22 || (!writer && !direct_writer)) {
      error="depth resolve outside observed D24S8 tiled 8-in-32 contract";return false;
    }
    uint32_t base=c.dest_base&0x1fffffff;
    InvalidateTextureCacheRange(base, pitch * dest_height * 4);
    GuestSurface full=TiledSurface(s);
    auto existing=targets.find(Key{full.surface_info,full.info,full.width,full.height,full.depth,eff_scale});
    if(existing==targets.end()){error="depth resolve source was never initialized";return false;}
    auto source=existing->second.texture;

    int32_t x=0,y=0,w=int32_t(full.width),h=int32_t(full.height);
    if(c.has_source_rect){x=c.source_rect[0];y=c.source_rect[1];w=c.source_rect[2]-x;h=c.source_rect[3]-y;}
    int32_t dx=c.has_dest_point?c.dest_point[0]:0,dy=c.has_dest_point?c.dest_point[1]:0;
    const RenderScale eff_rs{eff_scale};
    if(x<0||y<0||w<=0||h<=0||dx<0||dy<0||uint64_t(x)+w>eff_rs.GuestCoord(uint32_t(source.width))||uint64_t(y)+h>eff_rs.GuestCoord(uint32_t(source.height))||
       uint64_t(dx)+w>pitch||uint64_t(dy)+h>dest_height) {
      error="depth resolve rectangle outside source/destination";return false;
    }
    val_timing.Stop();

    timing::Scope offset_timing(timing::ResolveOffsetHandling);
    struct DepthOffsetEntry {
      std::vector<uint32_t> offsets;
      uint32_t max_offset = 0;
    };
    static std::map<std::tuple<uint32_t,uint32_t,uint32_t,uint32_t,uint32_t>, DepthOffsetEntry> s_depth_offsets;
    auto& entry = s_depth_offsets[{uint32_t(dx), uint32_t(dy), pitch, uint32_t(w), uint32_t(h)}];
    if (entry.offsets.empty()) {
      timing::CountDepthOffsetBuild();
      entry.offsets.resize(size_t(w) * h);
      uint32_t m = 0;
      for(int32_t j=0;j<h;++j)for(int32_t i=0;i<w;++i) {
        uint32_t offset=xenos::GetTiledOffset2D(dx+i,dy+j,pitch,2);
        entry.offsets[size_t(j)*w+i]=offset;
        if(offset > m) m = offset;
      }
      entry.max_offset = m;
    } else {
      timing::CountDepthOffsetHit();
    }
    const auto& offsets = entry.offsets;
    const uint32_t max_offset = entry.max_offset;
    if (uint64_t(base) + max_offset + 4 > 0x20000000ull) {
      error = "depth destination exceeds guest memory";
      return false;
    }
    offset_timing.Stop();

    if(fast_path && !retain_all){
      timing::Scope encode_timing(timing::ResolveCpuValidationEncoding);
      auto resolve_guest_buffer = submission.GuestMemoryBuffer(device, guest_memory);
      if(!resolve_guest_buffer){error="GPU depth resolve guest-memory mapping failed";return false;}
      static std::map<std::tuple<uint32_t,uint32_t,uint32_t,uint32_t,uint32_t>, id<MTLBuffer>> s_gpu_depth_offsets;
      auto& gpu_offsets = s_gpu_depth_offsets[{uint32_t(dx), uint32_t(dy), pitch, uint32_t(w), uint32_t(h)}];
      if(!gpu_offsets) gpu_offsets = [device newBufferWithBytes:offsets.data() length:offsets.size()*4 options:MTLResourceStorageModeShared];
      const bool defer_depth = defer_color_resolve;
      ResolvedTexture* target=nullptr;
      timing::DepthProducerTrace depth_trace{};
      for(auto& r:resolved)if(r.address==base&&r.format==22)target=&r;
      if(target)depth_trace.coverage_before={target->covered_min_x,target->covered_min_y,target->covered_max_x,target->covered_max_y};
      const bool needs_immediate_depth_ram = !fast_path || retain_all || (dx != 0 || dy != 0 || uint32_t(w) != pitch || uint32_t(h) > dest_height);
      const bool use_blit_depth = GetNativeMetalSettings().blit_depth_resolves.Get() &&
          fast_path && !retain_all && !needs_immediate_depth_ram &&
          source.sampleCount == 1 && uint32_t(h) <= dest_height;
      if(!target){
        const uint32_t backing_height = InitialResolveBackingHeight(pitch, dest_height, {uint32_t(dx),uint32_t(dy),uint32_t(w),uint32_t(h)});
        const MTLPixelFormat depth_fmt = use_blit_depth ? source.pixelFormat : MTLPixelFormatR32Float;
        auto td=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:depth_fmt width:host_w height:eff_rs.HostCoord(backing_height) mipmapped:NO];
        td.storageMode=MTLStorageModePrivate;
        td.usage=use_blit_depth
            ? (MTLTextureUsageShaderRead|MTLTextureUsagePixelFormatView)
            : (MTLTextureUsageShaderRead|MTLTextureUsageRenderTarget|MTLTextureUsagePixelFormatView);
        if (!use_blit_depth && (!GetNativeMetalSettings().compressed_resolves.Get() || source.sampleCount > 1 || needs_immediate_depth_ram)) {
          td.usage |= MTLTextureUsageShaderWrite;
        }
        auto texture=[device newTextureWithDescriptor:td];if(!texture){error="resolved depth sampling allocation failed";return false;}
        resolved_owners.push_back(texture);resolved.push_back({base,22,pitch,dest_height,(__bridge void*)texture,2,
          uint32_t(dx),uint32_t(dy),uint32_t(dx+w),uint32_t(dy+h),sequence,false});
        target=&resolved.back();target->render_scale=eff_scale;timing::CountAllocation();
        target->backing_height = backing_height == dest_height ? 0 : backing_height;
        RecordRenderTargetAudit("resolve_depth", base, pitch, dest_height, host_w, eff_rs.HostCoord(backing_height),
                                eff_scale, 1, use_blit_depth ? "D32F_S8" : "R32Float", "");
      } else if (target->render_scale != eff_scale) {
        if(target->width!=pitch || target->height!=dest_height){error="resolved depth extent changed";return false;}
        const uint32_t backing_height = InitialResolveBackingHeight(pitch, dest_height, {uint32_t(dx),uint32_t(dy),uint32_t(w),uint32_t(h)});
        const MTLPixelFormat depth_fmt = use_blit_depth ? source.pixelFormat : MTLPixelFormatR32Float;
        auto td=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:depth_fmt width:host_w height:eff_rs.HostCoord(backing_height) mipmapped:NO];
        td.storageMode=MTLStorageModePrivate;
        td.usage=use_blit_depth
            ? (MTLTextureUsageShaderRead|MTLTextureUsagePixelFormatView)
            : (MTLTextureUsageShaderRead|MTLTextureUsageRenderTarget|MTLTextureUsagePixelFormatView);
        if (!use_blit_depth && (!GetNativeMetalSettings().compressed_resolves.Get() || source.sampleCount > 1 || needs_immediate_depth_ram)) {
          td.usage |= MTLTextureUsageShaderWrite;
        }
        auto texture=[device newTextureWithDescriptor:td];if(!texture){error="resolved depth sampling reallocation failed";return false;}
        resolved_owners.push_back(texture);
        target->texture = (__bridge void*)texture;
        target->render_scale = eff_scale;
        target->backing_height = backing_height == dest_height ? 0 : backing_height;
        target->ResetCoverage(uint32_t(dx), uint32_t(dy), uint32_t(dx + w), uint32_t(dy + h));
        target->last_resolve_sequence = sequence;
        timing::CountAllocation();
        RecordRenderTargetAudit("resolve_depth", base, pitch, dest_height, host_w, eff_rs.HostCoord(backing_height),
                                eff_scale, 1, use_blit_depth ? "D32F_S8" : "R32Float", "realloc");
      }else{
        if(target->width!=pitch || target->height!=dest_height){error="resolved depth extent changed";return false;}
        if (!GrowResolveBacking(*target, uint32_t(dy+h), error)) return false;
        target->IncludeCoverage(dx,dy,dx+w,dy+h);target->last_resolve_sequence=sequence;target->dirty_by_cpu=false;
      }
      if (!use_blit_depth) {
        if (!existing->second.stencil_view) {
          existing->second.stencil_view = [source newTextureViewWithPixelFormat:MTLPixelFormatX32_Stencil8];
          if (!existing->second.stencil_view) { error="native depth/stencil aspect view unavailable"; return false; }
          timing::CountStencilViewCreation();
        } else {
          timing::CountStencilViewHit();
        }
      }
      encode_timing.Stop();
      if (needs_immediate_depth_ram) {
        timing::Scope write_scope(timing::ResolveGuestWrite);
        if(active_submission)active_submission->MarkGuestWrite(base,uint64_t(max_offset)+4);
      }
      if (use_blit_depth && target && target->texture &&
          ((__bridge id<MTLTexture>)target->texture).pixelFormat == source.pixelFormat) {
        Rect host_rect{};
        eff_rs.Rectangle({uint32_t(x), uint32_t(y), uint32_t(w), uint32_t(h)}, host_rect);
        if (!BlitResolveColorPrivate((__bridge void*)device, (__bridge void*)queue, (__bridge void*)source,
                                     target->texture, host_rect, eff_rs.HostCoord(uint32_t(dx)), eff_rs.HostCoord(uint32_t(dy)),
                                     error, defer_depth)) return false;
      } else if (fast_path && !retain_all && !needs_immediate_depth_ram && source.sampleCount == 1 && target && target->texture) {
        if (!RenderResolveDepthPrivate((__bridge void*)device, (__bridge void*)queue, (__bridge void*)source,
                                       target->texture, x, y, w, h, dx, dy, eff_scale, error, defer_depth)) return false;
      } else {
        if (target && target->texture) {
          id<MTLTexture> old_tex = (__bridge id<MTLTexture>)target->texture;
          if (old_tex.pixelFormat != MTLPixelFormatR32Float || !(old_tex.usage & MTLTextureUsageShaderWrite)) {
            auto owner = std::find(resolved_owners.begin(), resolved_owners.end(), old_tex);
            if (owner == resolved_owners.end()) { error = "resolved depth backing owner missing"; return false; }
            auto td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR32Float width:old_tex.width height:old_tex.height mipmapped:NO];
            td.storageMode = MTLStorageModePrivate;
            td.usage = MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget | MTLTextureUsagePixelFormatView | MTLTextureUsageShaderWrite;
            auto upgraded = [device newTextureWithDescriptor:td];
            if (!upgraded) { error = "upgraded resolved depth allocation failed"; return false; }
            if (old_tex.pixelFormat == MTLPixelFormatR32Float) {
              auto cmd = BatchCommand(queue);
              auto blit = [cmd blitCommandEncoder];
              [blit copyFromTexture:old_tex sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0,0,0)
                         sourceSize:MTLSizeMake(old_tex.width,old_tex.height,1) toTexture:upgraded
                   destinationSlice:0 destinationLevel:0 destinationOrigin:MTLOriginMake(0,0,0)];
              [blit endEncoding];
              if (!FinishBatchCommand(cmd, error, active_submission != nullptr)) return false;
            } else {
              if (!RenderResolveDepthPrivate((__bridge void*)device, (__bridge void*)queue, (__bridge void*)old_tex,
                                             (__bridge void*)upgraded, 0, 0, uint32_t(old_tex.width), uint32_t(old_tex.height),
                                             0, 0, 1, error, active_submission != nullptr)) return false;
            }
            *owner = upgraded;
            target->texture = (__bridge void*)upgraded;
          }
        }
        if(!ResolveDepthGpu((__bridge void*)device,(__bridge void*)queue,(__bridge void*)source,(__bridge void*)resolve_guest_buffer,depth_sample,w,h,base,offsets,(__bridge void*)gpu_offsets,error,defer_depth,x,y,target->texture,dx,dy,(__bridge void*)existing->second.stencil_view,eff_scale,needs_immediate_depth_ram))return false;
      }
      if (!GetNativeMetalSettings().compact_resolves.Get() &&
          (uint32_t(w) != target->width || uint32_t(h) != target->height) &&
          target->HasCompleteCoverage(uint32_t(w),uint32_t(h)) &&
          !PrepareResolvedSampling((__bridge void*)device,(__bridge void*)queue,*target,w,h,error))
        return false;
      if(base==0x0e8e8000u || !target->HasCompleteCoverage(pitch,dest_height)){
        depth_trace.sequence=sequence;depth_trace.source_surface_info=s.surface_info;depth_trace.source_info=s.info;
        depth_trace.source_width=source.width;depth_trace.source_height=source.height;depth_trace.source_samples=source.sampleCount;
        depth_trace.captured_width=s.width;depth_trace.captured_height=s.height;depth_trace.tiled=tiled;
        depth_trace.tiling_width=width;depth_trace.tiling_height=height;
        depth_trace.has_source_rect=c.has_source_rect;depth_trace.source_rect={x,y,w,h};
        depth_trace.has_dest_point=c.has_dest_point;depth_trace.dest_point={dx,dy};
        depth_trace.dest_base=base;depth_trace.dest_pitch=pitch;depth_trace.dest_height=dest_height;depth_trace.selected_sample=depth_sample;
        depth_trace.coverage_after={target->covered_min_x,target->covered_min_y,target->covered_max_x,target->covered_max_y};
        timing::RecordDepthProducerTrace(depth_trace);
      }
      if (needs_immediate_depth_ram) {
        target->ram_scatter_pending = false;
      } else {
        target->ram_scatter_pending = true;
        target->ram_scatter_bytes = max_offset + 4;
      }
      ArmResolvedWriteWatch(*target, max_offset + 4);
      {
        timing::Scope owner_scope(timing::OwnershipRegistration);
        RegisterGuestMemoryRange(base, pitch * dest_height * 4);
      }
      return true;
    }
    std::vector<uint32_t> words;
    if(!ReadDepthSample((__bridge void*)device,(__bridge void*)queue,
        (__bridge void*)source,depth_sample,w,h,words,error,x,y))return false;
    timing::Scope writeback_timing(timing::ResolveWriteback);
    if(retain_all || (!fast_path && kind_counts[unsigned(c.type)] < kRetainedPerKind)) {
      std::ofstream linear(directory/("depth-resolve-"+std::to_string(sequence)+".packed"),std::ios::binary);
      linear.write(reinterpret_cast<const char*>(words.data()),words.size()*4);
      std::ofstream writes(directory/("depth-resolve-"+std::to_string(sequence)+".writes"),std::ios::binary);
      for(size_t i=0;i<words.size();++i) {
        uint32_t physical=base+offsets[i];
        uint32_t swapped=xenos::GPUSwap(words[i],xenos::Endian::k8in32);
        writes.write(reinterpret_cast<const char*>(&physical),4);writes.write(reinterpret_cast<const char*>(&swapped),4);
      }
    }
    uint8_t* mem_base = (uint8_t*)guest_memory;
    for(size_t i=0;i<words.size();++i) {
      uint32_t physical=base+offsets[i];
      uint32_t swapped=xenos::GPUSwap(words[i],xenos::Endian::k8in32);
      if(writer && (!fast_path||retain_all)) {
        if(!writer(physical,{reinterpret_cast<const uint8_t*>(&swapped),4},error))return false;
      } else *reinterpret_cast<uint32_t*>(mem_base + physical) = swapped;
    }
    writeback_timing.Stop();
    {
      timing::Scope owner_scope(timing::OwnershipRegistration);
      RegisterGuestMemoryRange(base, pitch * dest_height * 4);
    }
    if(!RetainResolvedDepth(c, words, dx, dy, w, h, error)) return false;
    return true;
  }

  id<MTLTexture> Target(GuestSurface s, std::string& error) {
    s=TiledSurface(s);
    if (!s || !s.width || !s.height || s.width > 8192 || s.height > 8192 ||
        s.msaa() > 2 || s.format() != 0) {
      error = "surface format/dimensions unsupported (RGBA8 or D24S8 required)"; return nil;
    }
    if (![device supportsTextureSampleCount:s.samples()]) {
      error = "device lacks guest MSAA sample count"; return nil;
    }
    const uint32_t eff_scale = SurfaceScale(s);
    Key key{s.surface_info,s.info,s.width,s.height,s.depth,eff_scale};
    if (auto it=targets.find(key); it!=targets.end()) return it->second.texture;
    MTLTextureDescriptor* d = [MTLTextureDescriptor new];
    uint32_t host_w=0,host_h=0;
    if(!RenderScale{eff_scale}.Extent(s.width,s.height,host_w,host_h)){error="scaled attachment extent unsupported";return nil;}
    d.width=host_w; d.height=host_h; d.sampleCount=s.samples();
    d.textureType=s.samples()>1 ? MTLTextureType2DMultisample : MTLTextureType2D;
    // Apple has no D24S8. D32FloatS8 is valid for clears; depth draws must
    // implement guest quantization before this mapping can be generalized.
    d.pixelFormat=s.depth ? MTLPixelFormatDepth32Float_Stencil8 : MTLPixelFormatRGBA8Unorm;
    // Guest attachments may be loaded again after an encoder break or resolve.
    d.storageMode = MTLStorageModePrivate;
    d.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
    if (s.depth) d.usage |= MTLTextureUsagePixelFormatView;
    id<MTLTexture> texture=[device newTextureWithDescriptor:d];
    if (!texture) { error="Metal surface allocation failed"; return nil; }
    const char* target_note = "";
    if (s.depth && s.width == 1024 && s.height == 1024) target_note = "shadow_map";
    else if (s.width == 320 && s.height == 180 && eff_scale == 1) target_note = "small_target_1x";
    RecordRenderTargetAudit(s.depth ? "edram_depth" : "edram_color", s.edram_base(), s.width, s.height,
                            host_w, host_h, eff_scale, s.samples(),
                            s.depth ? "D32F_S8" : "RGBA8Unorm", target_note);
    TargetEntry entry{};
    entry.texture = texture;
    targets.emplace(key, std::move(entry)); return texture;
  }
  bool Complete(id<MTLCommandBuffer> command,std::string& error) {
    return FinishBatchCommand(command,error);
  }
  bool WriteQueryCounts(uint32_t address, uint64_t measured, std::string& error) {
    using Counts = rex::xenos::DepthSampleCounts;
    if (address % alignof(Counts) || uint64_t(address) + sizeof(Counts) > 0x20000000ull) {
      error = "unaligned or out-of-bounds guest sample-count address";
      return false;
    }
    const uint32_t samples = static_cast<uint32_t>(std::min<uint64_t>(measured, UINT32_MAX));
    // Match the XDK counter block and the order used by ReXGlue's WriteSampleCounts.
    // The guest polls the Z counters for completion. Publish ZPass_A last.
    const std::pair<uint32_t, uint32_t> words[] = {
        {offsetof(Counts, Total_A), samples}, {offsetof(Counts, Total_B), 0},
        {offsetof(Counts, StencilFail_A), 0}, {offsetof(Counts, StencilFail_B), 0},
        {offsetof(Counts, ZFail_B), 0}, {offsetof(Counts, ZFail_A), 0},
        {offsetof(Counts, ZPass_B), 0}, {offsetof(Counts, ZPass_A), samples},
    };
    for (const auto& [offset, word] : words) {
      if (direct_writer) {
        if (!direct_writer(address + offset, word)) {
          error = "guest sample-count write failed";
          return false;
        }
      } else if (writer) {
        if (!writer(address + offset, {reinterpret_cast<const uint8_t*>(&word), sizeof(word)}, error))
          return false;
      } else if (guest_memory) {
        auto* dest = reinterpret_cast<uint32_t*>(const_cast<uint8_t*>(guest_memory) + address + offset);
        std::atomic_ref(*dest).store(word, std::memory_order_release);
      } else {
        error = "guest sample-count memory unavailable";
        return false;
      }
    }
    return true;
  }

  bool Run(const Command& c,std::string& error) {
    ApplyCpuWrites();
    if(!submission.Prepare(error))return false;
    if(((!fast_path||retain_all) && (c.type==Command::Type::kEndTiling || c.type==Command::Type::kFrameEnd)) ||
       (c.type==Command::Type::kResolve && c.surfaces[0].depth && (!fast_path || retain_all)) ||
       (c.type==Command::Type::kDraw && !c.surfaces[0])) {
      // Stencil-only draws ride the same async batch since the batched stencil
      // path landed, so ordering is free on the shared FIFO queue. An explicit
      // flush here would starve the in-flight batch semaphore; keep diagnostic
      // and retain-all modes synchronous for determinism.
      const bool async_boundary = fast_path && !retain_all;
      if(!async_boundary && !submission.Flush(error))return false;
    }
    native_x_renderer::ApplyRecord(c.registers.data(),c.registers.size(),registers.values);
    if (fast_path && !retain_all) {
      const uint32_t max_msaa = EffectiveMaxMsaaEnum();
      uint32_t surf_info = registers[xenos::Register::RB_SURFACE_INFO];
      if (((surf_info >> 16) & 3u) > max_msaa) {
        registers[xenos::Register::RB_SURFACE_INFO] = (surf_info & ~(3u << 16)) | (max_msaa << 16);
      }
    }
    switch(c.type) {
      case Command::Type::kBeginTiling:
        if(tiled || !c.count || c.count>32 || !c.width || !c.height) {error="invalid/nested tiling";return false;}
        tiled=true;width=c.width;height=c.height;return true;
      case Command::Type::kClear: {
        timing::Scope clear_val(timing::ClearTargetValidation);
        if(c.r[1]&~0x3Fu) {error="unknown clear flags";return false;}
        // Validate ALL attachments before encoding any operation.
        std::array<id<MTLTexture>,5> textures{};
        std::array<uint32_t,5> scales{};
        for(uint32_t i=0;i<5;++i) {
          if(!(c.r[1]&(i==4?0x30u:1u<<i)) || !c.surfaces[i]) continue;
          textures[i]=Target(c.surfaces[i],error);if(!textures[i])return false;
          scales[i] = SurfaceScale(TiledSurface(c.surfaces[i]));
          if(i<4 && !c.has_color) {error="clear color absent";return false;}
        }
        for(float v:c.color)if(!std::isfinite(v)){error="nonfinite clear color";return false;}
        bool is_partial = false;
        for (uint32_t i=0; c.has_rect && i<5; ++i) {
          if (textures[i] && (c.rect[0]!=0 || c.rect[1]!=0 ||
                             c.rect[2]!=int32_t(RenderScale{scales[i]}.GuestCoord(uint32_t(textures[i].width))) ||
                             c.rect[3]!=int32_t(RenderScale{scales[i]}.GuestCoord(uint32_t(textures[i].height))))) is_partial = true;
        }
        if(is_partial) {
          int32_t rx = std::max(0, c.rect[0]);
          int32_t ry = std::max(0, c.rect[1]);
          int32_t rw = std::max(0, c.rect[2] - rx);
          int32_t rh = std::max(0, c.rect[3] - ry);
          Rect r{uint32_t(rx), uint32_t(ry), uint32_t(rw), uint32_t(rh)};
          clear_val.Stop();
          bool clear_d = textures[4] && ((c.r[1] & 0x10) != 0);
          bool clear_s = textures[4] && ((c.r[1] & 0x20) != 0);
          float qz = float(std::min(16777215u, uint32_t(std::clamp(float(c.f1), 0.0f, 1.0f) * 16777215.0f + 0.5f))) / 16777215.0f;
          const bool split_depth = textures[0] && textures[4] && scales[0] != scales[4];
          const Rect host_r = HostRect(r, textures[0] ? scales[0] : (textures[4] ? scales[4] : render_scale));
          if (!FillRectAttachments((__bridge void*)device, (__bridge void*)queue,
                                   (__bridge void*)textures[0], split_depth ? nullptr : (__bridge void*)textures[4],
                                   host_r, c.color, textures[0] != nil,
                                   !split_depth && clear_d, qz, !split_depth && clear_s,
                                   uint8_t(c.r[5] & 255), error)) return false;
          if (split_depth && !FillRect((__bridge void*)device, (__bridge void*)queue,
                                      (__bridge void*)textures[4], HostRect(r, scales[4]), {},
                                      clear_d,qz,clear_s,uint8_t(c.r[5] & 255),error)) return false;
          for(uint32_t i=1;i<4;++i) if(textures[i]) {
            Rect extra_r{};
            RenderScale{scales[i]}.Rectangle(r, extra_r);
            if(!FillRectAttachments((__bridge void*)device, (__bridge void*)queue,
                                    (__bridge void*)textures[i], nullptr,
                                    extra_r, c.color, true, false, 0.0f, false, 0, error)) return false;
          }
          if(!fast_path || retain_all || track_msaa_clear_aliases) {
            timing::Scope edram_scope(timing::EdramUpdates);
            for(uint32_t i=0;i<4;++i) if(textures[i]) {
              cleared_edram.Update(EdramLayout(EffectiveSurface(c.surfaces[i])),
                                   r.x,r.y,r.width,r.height,false);
            }
            if(textures[4]) {
              cleared_edram.Update(EdramLayout(EffectiveSurface(c.surfaces[4])),
                                   r.x,r.y,r.width,r.height,false);
            }
          }
          return true;
        }
        float clear_depth_val = float(c.f1);
        if(textures[4] && (c.r[1]&0x10)) {
          clear_depth_val = float(std::min(16777215u, uint32_t(std::clamp(clear_depth_val, 0.0f, 1.0f) * 16777215.0f + 0.5f))) / 16777215.0f;
        }
        clear_val.Stop();
        if (fast_path && !retain_all && GetNativeMetalSettings().discard_before_full_clear.Get()) {
          const bool disc_d = textures[4] && submission.current_depth_target == textures[4] && ((c.r[1] & 0x10) != 0);
          const bool disc_s = textures[4] && submission.current_depth_target == textures[4] && ((c.r[1] & 0x20) != 0);
          const bool disc_c = textures[0] && submission.current_render_target == textures[0] && ((c.r[1] & 0x1) != 0);
          if (disc_d || disc_s || disc_c) {
            submission.EndRender(disc_d, disc_s, disc_c);
          }
        }
        std::array<id<MTLBuffer>,4> captures{};
        std::array<size_t,4> rows{};
        bool deferred = false;
        if (defer_full_clears && fast_path && !retain_all) {
          submission.EndRender();
          bool can_defer_all = true;
          for (uint32_t i = 0; i < 5; ++i) {
            if (textures[i]) {
              bool coalesced = false;
              const uint32_t s_scale = scales[i];
              const uint32_t pitch_tiles = ((uint32_t(c.surfaces[i].pitch()) << (c.surfaces[i].msaa() >= 2)) + 79) / 80;
              const uint32_t height_tiles = ((RenderScale{s_scale}.GuestCoord(uint32_t(textures[i].height)) << (c.surfaces[i].msaa() >= 1)) + 15) / 16;
              const uint32_t tile_count = pitch_tiles * height_tiles;
              if (i < 4) {
                if (!deferred_clears.RecordDeferredClearColor(textures[i], c.color, c.surfaces[i].edram_base(), tile_count, coalesced)) {
                  can_defer_all = false;
                  break;
                }
              } else {
                bool clear_d = (c.r[1] & 0x10) != 0;
                bool clear_s = (c.r[1] & 0x20) != 0;
                if (!deferred_clears.RecordDeferredClearDepthStencil(textures[4], clear_d, clear_depth_val, clear_s, uint8_t(c.r[5]&255), c.surfaces[4].edram_base(), tile_count, coalesced)) {
                  can_defer_all = false;
                  break;
                }
              }
              if (census && census->IsEnabled()) {
                census->NoteDeferredClearRecorded(timing_frame);
                if (coalesced) census->NoteDeferredClearCoalesced(timing_frame);
              }
            }
          }
          if (can_defer_all) {
            deferred = true;
          } else {
            if (!deferred_clears.MaterializeAll(ClearMaterializeReason::kResourceReplacement, error)) return false;
          }
        }
        if (!deferred) {
          auto command=BatchCommand(queue);
          if(fast_path && !retain_all) {
            auto pass=[MTLRenderPassDescriptor renderPassDescriptor];
            bool any=false;
            for(uint32_t i=0;i<4;++i) if(textures[i]) {
              any=true;
              auto a=pass.colorAttachments[i];a.texture=textures[i];a.loadAction=MTLLoadActionClear;a.storeAction=MTLStoreActionStore;
              a.clearColor=MTLClearColorMake(c.color[0],c.color[1],c.color[2],c.color[3]);
            }
            if(textures[4]) {
              any=true;
              auto d=pass.depthAttachment;d.texture=textures[4];d.loadAction=c.r[1]&0x10?MTLLoadActionClear:MTLLoadActionLoad;d.storeAction=MTLStoreActionStore;d.clearDepth=clear_depth_val;
              auto s=pass.stencilAttachment;s.texture=textures[4];s.loadAction=c.r[1]&0x20?MTLLoadActionClear:MTLLoadActionLoad;s.storeAction=MTLStoreActionStore;s.clearStencil=c.r[5]&255;
            }
            if(any){
              auto encoder=[command renderCommandEncoderWithDescriptor:pass];
              if(!encoder){error="Metal clear encoder allocation failed";return false;}
              if(census && census->IsEnabled()) {
                AttachmentSignature sig{};
                if(textures[0]){sig.width=uint32_t(textures[0].width);sig.height=uint32_t(textures[0].height);sig.sample_count=uint8_t(textures[0].sampleCount);}
                else if(textures[4]){sig.width=uint32_t(textures[4].width);sig.height=uint32_t(textures[4].height);sig.sample_count=uint8_t(textures[4].sampleCount);}
                census->LabelEncoder(encoder, EncoderRole::kClear, sig);
                census->RecordEncoderStart(timing_frame, EncoderKind::kRender, EncoderRole::kClear,
                                          EncoderBreakReason::kFullClear, ClearEligibility::kFullAttachment, sig);
              }
              [encoder endEncoding];
            }
          } else {
            for(uint32_t i=0;i<5;++i) if(textures[i]) {
              id<MTLTexture> readable=textures[i];
              auto pass=[MTLRenderPassDescriptor renderPassDescriptor];
              if(i<4) {
                auto a=pass.colorAttachments[0];a.texture=textures[i];a.loadAction=MTLLoadActionClear;a.storeAction=MTLStoreActionStore;
                a.clearColor=MTLClearColorMake(c.color[0],c.color[1],c.color[2],c.color[3]);
                if(textures[i].sampleCount>1) {
                  auto rd=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:textures[i].width height:textures[i].height mipmapped:NO];
                  rd.storageMode=MTLStorageModePrivate;rd.usage=MTLTextureUsageRenderTarget;
                  readable=[device newTextureWithDescriptor:rd];
                  a.resolveTexture=readable;a.storeAction=MTLStoreActionStoreAndMultisampleResolve;
                  if(!readable){error="clear diagnostic resolve allocation failed";return false;}
                }
              } else {
                auto d=pass.depthAttachment;d.texture=textures[i];d.loadAction=c.r[1]&0x10?MTLLoadActionClear:MTLLoadActionLoad;d.storeAction=MTLStoreActionStore;d.clearDepth=clear_depth_val;
                auto s=pass.stencilAttachment;s.texture=textures[i];s.loadAction=c.r[1]&0x20?MTLLoadActionClear:MTLLoadActionLoad;s.storeAction=MTLStoreActionStore;s.clearStencil=c.r[5]&255;
              }
              auto encoder=[command renderCommandEncoderWithDescriptor:pass];
              if(!encoder){error="Metal clear encoder allocation failed";return false;}
              [encoder endEncoding];
              if(i<4) {
                rows[i]=(textures[i].width*4+255)&~size_t(255);
                captures[i]=[device newBufferWithLength:rows[i]*textures[i].height options:MTLResourceStorageModeShared];
                auto blit=[command blitCommandEncoder];
                if(!captures[i]||!blit){error="clear readback allocation failed";return false;}
                [blit copyFromTexture:readable sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0,0,0) sourceSize:MTLSizeMake(readable.width,readable.height,1) toBuffer:captures[i] destinationOffset:0 destinationBytesPerRow:rows[i] destinationBytesPerImage:rows[i]*readable.height];
                [blit endEncoding];
              }
            }
          }
          if(!FinishBatchCommand(command,error,fast_path&&!retain_all))return false;
        }
        for(uint32_t i=0;i<5;++i)if(textures[i]){
          const RenderScale s_rs{scales[i]};
          if(i<4){
            timing::Scope book_scope(timing::ClearBookkeeping);
            if(!RecordColorClear(c.surfaces[i],textures[i],{0,0,s_rs.GuestCoord(uint32_t(textures[i].width)),s_rs.GuestCoord(uint32_t(textures[i].height))},c.color,error))return false;
          } else if(!fast_path || retain_all || track_msaa_clear_aliases) {
            timing::Scope edram_scope(timing::EdramUpdates);
            cleared_edram.Update(EdramLayout(EffectiveSurface(c.surfaces[i])),0,0,
                                 s_rs.GuestCoord(uint32_t(textures[i].width)),s_rs.GuestCoord(uint32_t(textures[i].height)),false);
          }
        }
        for(uint32_t i=0;i<4;++i) if(captures[i]) {
          std::ofstream out(directory/("clear-"+std::to_string(sequence)+"-rt"+std::to_string(i)+".rgba"),std::ios::binary);
          for(size_t y=0;y<textures[i].height;++y)out.write(static_cast<const char*>(captures[i].contents)+y*rows[i],textures[i].width*4);
          out.close();if(!out){error="clear readback write failed";return false;}
        }
        return true;
      }
      case Command::Type::kResolve: {
        auto resolve_tex = Existing(c.surfaces[0]);
        if (resolve_tex && !deferred_clears.MaterializeTarget(resolve_tex, ClearMaterializeReason::kResolve, error)) return false;
        const uint32_t pitch_tiles = ((uint32_t(c.surfaces[0].pitch()) << (c.surfaces[0].msaa() >= 2)) + 79) / 80;
        const uint32_t height_tiles = ((uint32_t(c.surfaces[0].height) << (c.surfaces[0].msaa() >= 1)) + 15) / 16;
        if (!deferred_clears.MaterializeEdramRange(c.surfaces[0].edram_base(), pitch_tiles * height_tiles, ClearMaterializeReason::kResolve, error)) return false;
        if (!c.surfaces[0].depth && (c.r[1] & 0x200)) {
          if (auto depth_tex = Existing(c.surfaces[4])) {
            if (!deferred_clears.MaterializeTarget(depth_tex, ClearMaterializeReason::kResolve, error)) return false;
          }
        }
        if (census && census->IsEnabled()) {
          ResolveSignatureKey key{};
          key.source_resource_id = c.surfaces[0].info;
          key.source_generation = sequence;
          key.src_x = c.has_source_rect ? c.source_rect[0] : 0;
          key.src_y = c.has_source_rect ? c.source_rect[1] : 0;
          key.src_width = c.has_source_rect ? (c.source_rect[2] - c.source_rect[0]) : c.surfaces[0].width;
          key.src_height = c.has_source_rect ? (c.source_rect[3] - c.source_rect[1]) : c.surfaces[0].height;
          key.dest_guest_addr = c.dest_base;
          key.dest_texture_id = c.dest_base;
          key.dst_width = c.width ? c.width : key.src_width;
          key.dst_height = c.height ? c.height : key.src_height;
          key.output_format = (c.dest_info >> 7) & 0x3f;
          key.endian_swap = c.dest_info & 7;
          key.has_copy_clear = (c.r[1] & 0x100) != 0;
          const RenderScale crs{SurfaceScale(TiledSurface(c.surfaces[0]))};
          uint64_t pixels = uint64_t(crs.HostCoord(key.dst_width)) * crs.HostCoord(key.dst_height);
          uint64_t tex_bytes = pixels * 4;
          uint64_t ram_bytes = uint64_t(c.dest_pitch & 0x3fff) * key.dst_height;
          census->RecordResolve(timing_frame, key, pixels, tex_bytes, ram_bytes);
        }
        if(c.surfaces[0].depth)return ResolveDepth(c,error);
        return ResolveColor(c,error);
      }
      case Command::Type::kEndTiling:
        if(!tiled||c.on){error="EndTiling destination or unmatched boundary";return false;}
        tiled=false;width=height=0;return true;
      case Command::Type::kDraw: {
        // Mid-frame GPU kickoff: when transitioning from offscreen shadow/prepass
        // draws into the first full-resolution (>=1280) scene draw, commit queued
        // work asynchronously so the GPU starts immediately while the CPU encodes
        // the main scene pass.
        if (fast_path && !retain_all && !mid_frame_kicked && mid_frame_kickoff_enabled &&
            c.surfaces[0] && c.surfaces[0].width >= 1280 && draws > 0) {
          mid_frame_kicked = true;
          if (!submission.Flush(error, /*async=*/true)) return false;
        }
        const bool ok=Draw(c,error);
        if(!ok||!fast_path||retain_all)
        for(uint32_t i=0;i<2;++i)if(c.programs[i]) {
          std::ofstream shader(directory/(i?"blocked-pixel.ucode.be":"blocked-vertex.ucode.be"),std::ios::binary);
          shader.write(reinterpret_cast<const char*>(c.programs[i]->ucode.data()),c.programs[i]->ucode.size()*4);
          if(!shader){error="draw shader evidence write failed";return false;}
        }
        return ok;
      }
      case Command::Type::kPresent: {
        half_res_light_source_color = nil;
        if (!fast_path || retain_all) {
          if (!deferred_clears.MaterializeAll(ClearMaterializeReason::kPresentation, error)) return false;
        }
        if(!c.has_texture||!guest_memory||!translator||!presenter){error="Present lacks fetch/memory/translator/drawable owner";return false;}
        FrontBuffer f;
        if(!DecodeFrontBuffer(c.fetch,translator(c.fetch[1]&0xfffff000u),f,error))return false;
        void* front_tex = nullptr;
        for(auto& r : resolved) {
          if(r.address == f.physical_address &&
             r.format == 6 &&
             r.endian == f.endian &&
             !r.dirty_by_cpu &&
             r.width >= f.width &&
             r.height >= f.height &&
             r.covered_min_x == 0 && r.covered_min_y == 0 &&
             r.covered_max_x >= f.width && r.covered_max_y >= f.height) {
             front_tex = PrepareResolvedSampling((__bridge void*)device,(__bridge void*)queue,r,f.width,f.height,error);
             if(!front_tex)return false;
             if (r.swap_rb) {
               uint32_t swapped = 0;
               for (uint32_t i = 0; i < 4; ++i) {
                 uint32_t ch = (f.swizzle >> (3 * i)) & 7u;
                 if (ch == 0) ch = 2;
                 else if (ch == 2) ch = 0;
                 swapped |= (ch << (3 * i));
               }
               f.swizzle = swapped;
             }
            break;
          }
        }
        std::vector<uint8_t> rgba;
        // Startup oracle captures read guest memory on CPU. Later frames are
        // GPU-only and may be queued ahead on the shared presentation queue.
        if(!submission.Flush(error,front_tex && fast_path && !retain_all && present_commands>2))return false;
        if(!front_tex) {
          if(!ValidateFrontBufferWrites(f,0x20000000u,color_written,error))return false;
        }
        if(!fast_path||retain_all)
          if(!ReadFrontBufferPixels(f,{guest_memory,0x20000000u},rgba,error))return false;
        auto dir=directory/("present-"+std::to_string(sequence));
        if(!fast_path||retain_all)std::filesystem::create_directories(dir);
        if(!fast_path || retain_all) {
          std::ofstream raw(dir/"front-buffer.rgba",std::ios::binary);raw.write(reinterpret_cast<const char*>(rgba.data()),rgba.size());raw.close();
          std::ofstream contract(dir/"contract.json");contract<<nlohmann::json({{"virtual_address",f.virtual_address},{"physical_address",f.physical_address},{"width",f.width},{"height",f.height},{"pitch",f.pitch},{"tiled",f.tiled},{"endian",f.endian},{"swizzle",f.swizzle},{"all_texels_written",true},{"source",front_tex?"gpu resolved texture":"guest physical memory"}}).dump(2);contract.close();
          if(!raw||!contract){error="front buffer evidence write failed";return false;}
        }
        latest_temporal = TemporalInputs{};
        latest_temporal_valid = false;
        if (submission.temporal_enabled && submission.temporal_depth) {
          latest_temporal.depth_texture = (__bridge void*)submission.temporal_depth;
          latest_temporal.jitter_x = submission.temporal_jitter_x;
          latest_temporal.jitter_y = submission.temporal_jitter_y;
          latest_temporal.depth_reversed = submission.temporal_depth_reversed;
          float cur_vp[16];
          if (submission.BestTemporalVp(cur_vp)) {
            float inv_cur[16];
            if (has_prev_vp && Invert4x4(cur_vp, inv_cur)) {
              Mul4x4ColMajor(prev_vp, inv_cur, latest_temporal.cur_to_prev_clip);
              latest_temporal.has_motion_matrix = true;
              latest_temporal.reset = false;
            } else {
              latest_temporal.reset = true;
            }
            std::memcpy(prev_vp, cur_vp, 64);
            has_prev_vp = true;
          } else {
            has_prev_vp = false;
            latest_temporal.reset = true;
          }
          latest_temporal_valid = true;
          ++temporal_frame_idx;
        } else {
          has_prev_vp = false;
        }
        latest_frame_was_fmv = submission.had_planar_video_draw;
        submission.had_planar_video_draw = false;
        bool displayed=false;
        if(!presenter(f,rgba,front_tex,dir,displayed,error))return false;
        ++present_commands;if(displayed)++presents;
        mid_frame_kicked = false;
        RefreshFrameSettings();
        return true;
      }
      case Command::Type::kFrameEnd:
        mid_frame_kicked = false;
        return true;
      case Command::Type::kSubmitRetirement: {
        const auto r = c.retirement;
        if (r.sync_gpu) {
          return submission.Drain(error);
        }
        retirements_seen.fetch_add(1, std::memory_order_relaxed);
        if (failed || retirement_aborted.load(std::memory_order_acquire)) {
          retirements_failed.fetch_add(1, std::memory_order_relaxed);
          error = "Metal retirement aborted after prior GPU/executor failure";
          return false;
        }
        const bool observe = GetNativeMetalSettings().observe_submissions.Get();
        const uint32_t delay_us = GetNativeMetalSettings().retirement_delay_us.Get();
        auto swap_for_endian = [](uint32_t value, uint32_t endian_bits) -> uint32_t {
          switch (endian_bits & 3u) {
            case 2u: return __builtin_bswap32(value);  // k8in32
            case 1u: return ((value & 0x00FF00FFu) << 8) | ((value & 0xFF00FF00u) >> 8);  // k8in16
            default: return value;
          }
        };
        auto on_gpu_complete = [this, r, observe, delay_us, swap_for_endian](bool gpu_ok, uint32_t status) {
          if (!gpu_ok || failed || retirement_aborted.load(std::memory_order_acquire)) {
            retirement_aborted.store(true, std::memory_order_release);
            retirements_failed.fetch_add(1, std::memory_order_relaxed);
            REXLOG_ERROR("[METAL_RETIREMENT] GPU completion failed (status={}) submit_id={} seq={:08X}; NOT advancing sequence",
                         status, r.submit_id, r.seq_val);
            return;
          }
          if (r.native_publish) {
            if (delay_us > 0 && r.has_retirement) {
              std::this_thread::sleep_for(std::chrono::microseconds(delay_us));
            }
            auto write_u32 = [this](uint32_t phys_addr, uint32_t word) -> bool {
              if (direct_writer) return direct_writer(phys_addr, word);
              if (guest_memory && phys_addr <= 0x20000000u - 4 && (phys_addr & 3u) == 0) {
                std::atomic_ref(*reinterpret_cast<uint32_t*>(const_cast<uint8_t*>(guest_memory) + phys_addr))
                    .store(word, std::memory_order_release);
                return true;
              }
              return false;
            };
            // 1. Render-extent writes (EVENT_WRITE_EXT: 6 u16s in k8in16 big-endian).
            if (!r.extent_dests.empty() && guest_memory) {
              static constexpr uint16_t kExtents[6] = {
                  0, static_cast<uint16_t>(rex::xenos::kTexture2DCubeMaxWidthHeight >> 3),
                  0, static_cast<uint16_t>(rex::xenos::kTexture2DCubeMaxWidthHeight >> 3),
                  0, 1};
              uint16_t be_extents[6];
              for (int k = 0; k < 6; ++k) be_extents[k] = __builtin_bswap16(kExtents[k]);
              for (uint32_t ext_raw : r.extent_dests) {
                const uint32_t ext_addr = ext_raw & ~3u;
                if (ext_addr <= 0x20000000u - sizeof(be_extents)) {
                  std::memcpy(const_cast<uint8_t*>(guest_memory) + ext_addr, be_extents, sizeof(be_extents));
                  standalone_extents_written.fetch_add(1, std::memory_order_relaxed);
                }
              }
            }
            if (gpu_interrupt_dispatcher) {
              // Standalone mode: serialize counters, SCRATCH_REG, PM4_INTERRUPT, and retirement
              // pair in strict FIFO order on the single guest-interrupt host thread so no trailing
              // retirement or scratch write can overtake an interrupt callback.
              std::vector<GuestExecutor::SyncAction> actions;
              actions.reserve(r.counter_dests.size() + r.sync_actions.size() +
                              (r.has_retirement ? 2u : 0u));
              for (uint32_t ctr_raw : r.counter_dests) {
                const uint32_t ctr_addr = ctr_raw & ~3u;
                const uint32_t ctr_val =
                    vblank_counter ? vblank_counter->load(std::memory_order_acquire) : 0u;
                actions.push_back({GuestExecutor::SyncAction::Kind::kWrite32, ctr_addr,
                                   swap_for_endian(ctr_val, ctr_raw & 3u), 0u, 0u});
                standalone_counters_written.fetch_add(1, std::memory_order_relaxed);
              }
              for (const auto& act : r.sync_actions) {
                using SrcKind = Command::RetirementSubmission::SyncAction::Kind;
                using DstKind = GuestExecutor::SyncAction::Kind;
                DstKind dst_kind = DstKind::kWrite32;
                if (act.kind == SrcKind::kInterrupt) {
                  dst_kind = DstKind::kInterrupt;
                  standalone_irqs_raised.fetch_add(1, std::memory_order_relaxed);
                } else if (act.kind == SrcKind::kWaitMem) {
                  dst_kind = DstKind::kWaitMem;
                }
                actions.push_back({dst_kind, act.a, act.b, act.c, act.d});
              }
              if (r.has_retirement) {
                // Note: in standalone mode the PM4 scanner already placed every EVENT_WRITE_SHD
                // (including the retirement pair) in r.sync_actions in exact packet order.
                retirements_published.fetch_add(1, std::memory_order_relaxed);
                last_published_submit_id.store(r.submit_id, std::memory_order_release);
                last_published_seq.store(r.seq_val, std::memory_order_release);
              }
              if (!actions.empty()) {
                if (auto disp = gpu_interrupt_dispatcher) {
                  disp(std::move(actions));
                }
              }
            } else if (r.has_retirement) {
              // Hybrid mode (Step 2): write retirement pair directly from Metal completion.
              const uint32_t prog_addr = r.progress_dest_raw & ~3u;
              const uint32_t seq_addr = r.seq_dest_raw & ~3u;
              const uint32_t prog_word = swap_for_endian(r.progress_val, r.progress_dest_raw & 3u);
              const uint32_t seq_word = swap_for_endian(r.seq_val, r.seq_dest_raw & 3u);
              if (!write_u32(prog_addr, prog_word) || !write_u32(seq_addr, seq_word)) {
                retirement_aborted.store(true, std::memory_order_release);
                retirements_failed.fetch_add(1, std::memory_order_relaxed);
                REXLOG_ERROR("[METAL_RETIREMENT] Guest writeback failed submit_id={} prog_addr={:08X} seq_addr={:08X}",
                             r.submit_id, prog_addr, seq_addr);
                return;
              }
              retirements_published.fetch_add(1, std::memory_order_relaxed);
              last_published_submit_id.store(r.submit_id, std::memory_order_release);
              last_published_seq.store(r.seq_val, std::memory_order_release);
            }
          }
          if (observe && (r.submit_id <= 25 || (r.submit_id % 500 == 0))) {
            uint32_t guest_wb_seq = 0;
            const uint32_t seq_addr = r.seq_dest_raw & ~3u;
            if (guest_memory && seq_addr <= 0x20000000u - 4) {
              guest_wb_seq = __builtin_bswap32(
                  std::atomic_ref(*reinterpret_cast<uint32_t*>(const_cast<uint8_t*>(guest_memory) + seq_addr))
                      .load(std::memory_order_acquire));
            }
            REXLOG_INFO("[METAL_RETIREMENT] completed submit_id={} seq={:08X} prog={:08X} native_publish={} guest_wb_seq={:08X}",
                        r.submit_id, r.seq_val, r.progress_val, r.native_publish, guest_wb_seq);
          }
        };
        if (gpu_interrupt_dispatcher && delay_us == 0) {
          // Standalone mode: all preceding draws/clears/resolves in the FIFO CommandQueue
          // have already been encoded (and dynamic guest buffers copied into Metal staging).
          // Publishing sync + retirement here avoids splitting the active MTLCommandBuffer
          // (preserving 1.00 CB/frame and full CPU/GPU overlap, matching Xenos-backed
          // production while backpressure is enforced by SubmissionBatch + AcquirePacing).
          if (r.seq_val != 0) RecordCommittedRetirementSeq(r.seq_val);
          on_gpu_complete(true, static_cast<uint32_t>(MTLCommandBufferStatusCompleted));
          return true;
        }
        if (submission.command) {
          if (present_commands >= 16) {
            // Coalesce all draws + retirements into the frame's single MTLCommandBuffer.
            // kPresent commits it at frame end, and WakeExecutor() -> FlushPendingRetirementsIfIdle()
            // commits immediately if the guest enters a mid-frame fence wait (sub_82481B50).
            submission.AttachCompletion(std::move(on_gpu_complete), r.seq_val);
          } else if (!submission.Flush(error, /*async=*/true, std::move(on_gpu_complete), r.seq_val)) {
            return false;
          }
        } else if (submission.async_in_flight.load(std::memory_order_acquire) == 0 &&
                   pending_marker_cbs.load(std::memory_order_acquire) == 0) {
          // No Metal work is in flight on `queue`; complete immediately without allocating a marker CB.
          if (r.seq_val != 0) RecordCommittedRetirementSeq(r.seq_val);
          on_gpu_complete(true, static_cast<uint32_t>(MTLCommandBufferStatusCompleted));
        } else {
          // No open command buffer, but earlier async Metal buffers are still in flight on `queue`.
          // A lightweight marker command buffer on the same FIFO MTLCommandQueue guarantees strict ordering.
          id<MTLCommandBuffer> marker = [queue commandBuffer];
          if (!marker) {
            error = "Failed to allocate Metal retirement marker command buffer";
            return false;
          }
          pending_marker_cbs.fetch_add(1, std::memory_order_relaxed);
          auto cb_fn = std::move(on_gpu_complete);
          [marker addCompletedHandler:^(id<MTLCommandBuffer> completed_cb) {
            const bool ok = (completed_cb.status == MTLCommandBufferStatusCompleted);
            cb_fn(ok, static_cast<uint32_t>(completed_cb.status));
            pending_marker_cbs.fetch_sub(1, std::memory_order_release);
          }];
          [marker commit];
          if (r.seq_val != 0) RecordCommittedRetirementSeq(r.seq_val);
        }
        return true;
      }
      case Command::Type::kQuery: {
        const uint32_t flags = c.r[1];
        if (!(flags & 3)) {
          error = "query flags unsupported (neither BEGIN nor END set): flags=" + std::to_string(flags);
          return false;
        }
        if (flags & 2) {
          query_active = true;
          query_samples = 0;
          if (submission.command) {
            submission.EndRender();
          }
        }
        if (flags & 1) {
          query_active = false;
          if (submission.command) {
            if (!submission.Flush(error)) return false;
          }
          if (c.address) {
            if (!WriteQueryCounts(c.address, query_samples, error)) return false;
            {
              std::lock_guard<std::mutex> qlock(query_mutex);
              query_results[c.address] = query_samples;
            }
          }
        }
        return true;
      }
      case Command::Type::kBeginView: {
        in_view = c.has_matrix;
        return true;
      }
      case Command::Type::kEndViewGeometry: {
        in_view = false;
        return true;
      }
      case Command::Type::kAspectBox: {
        aspect_box = c.on;
        return true;
      }
      case Command::Type::kNone:
        return true;
      default: error="guest command type "+std::to_string(unsigned(c.type))+" not implemented";return false;
    }
  }
};
GuestExecutor::GuestExecutor():impl_(std::make_unique<Impl>()){}
GuestExecutor::~GuestExecutor() {
  FlushUpscaleAuditIfConfigured();
  if (impl_) {
    std::string error = impl_->last_error;
    impl_->deferred_clears.MaterializeAll(ClearMaterializeReason::kShutdownOrReset, error);
    impl_->deferred_clears.SetMaterializeCallback({});
    impl_->submission.Drain(error);
  }
  impl_.reset();
}
bool GuestExecutor::Initialize(void* device,void* queue,const std::filesystem::path& dir,std::string& error) {
  impl_->RefreshFrameSettings();
  impl_->submission.constant_ring_bytes = GetNativeMetalSettings().small_constant_ring.Get()
      ? 4u << 20 : SubmissionBatch::kConstantRingBytes;
  if(!device||!queue||dir.empty()){error="guest executor requires lifecycle device/queue and run directory";return false;}
  impl_->device=(__bridge id<MTLDevice>)device;impl_->queue=(__bridge id<MTLCommandQueue>)queue;
  if(impl_->queue.device!=impl_->device){error="guest queue/device mismatch";return false;}
  Impl* impl = impl_.get();
  impl_->deferred_clears.SetMaterializeCallback([impl](const PendingClearEntry& entry, ClearMaterializeReason reason, std::string& err) -> bool {
    (void)reason;
    if (!impl || !impl->queue) {
      err = "Metal queue unavailable during clear materialization";
      return false;
    }
    auto command = BatchCommand(impl->queue);
    if (!command) { err = "BatchCommand failed during clear materialization"; return false; }
    auto pass = [MTLRenderPassDescriptor renderPassDescriptor];
    if (entry.is_depth_stencil) {
      if (entry.depth_pending) {
        auto dAtt = pass.depthAttachment;
        dAtt.texture = entry.texture;
        dAtt.loadAction = MTLLoadActionClear;
        dAtt.storeAction = MTLStoreActionStore;
        dAtt.clearDepth = entry.clear_depth;
      }
      if (entry.stencil_pending) {
        auto sAtt = pass.stencilAttachment;
        sAtt.texture = entry.texture;
        sAtt.loadAction = MTLLoadActionClear;
        sAtt.storeAction = MTLStoreActionStore;
        sAtt.clearStencil = entry.clear_stencil;
      }
    } else {
      auto a = pass.colorAttachments[0];
      a.texture = entry.texture;
      a.loadAction = MTLLoadActionClear;
      a.storeAction = MTLStoreActionStore;
      a.clearColor = MTLClearColorMake(entry.color_rgba[0], entry.color_rgba[1], entry.color_rgba[2], entry.color_rgba[3]);
    }
    auto encoder = [command renderCommandEncoderWithDescriptor:pass];
    if (!encoder) { err = "Standalone clear materialization encoder failed"; return false; }
    if (impl->census && impl->census->IsEnabled()) {
      AttachmentSignature sig{};
      sig.width = entry.width; sig.height = entry.height; sig.sample_count = entry.sample_count;
      impl->census->LabelEncoder(encoder, EncoderRole::kClear, sig);
      impl->census->RecordEncoderStart(impl->timing_frame, EncoderKind::kRender, EncoderRole::kClear,
                                        EncoderBreakReason::kFullClear, ClearEligibility::kFullAttachment, sig);
      impl->census->NoteDeferredClearMaterialized(impl->timing_frame);
    }
    [encoder endEncoding];
    return true;
  });
  std::filesystem::create_directories(dir);impl_->directory=dir;impl_->events.open(dir/"guest-commands.jsonl");
  impl_->timing_events.open(dir/"frame-timing.jsonl");impl_->frame_start=timing::Clock::now();
  if(!impl_->events||!impl_->timing_events){error="cannot open guest evidence/timing";return false;}return true;
}
void GuestExecutor::SetGuestMemory(const uint8_t* base) { impl_->guest_memory=base; }
void GuestExecutor::SetCpuWriteWatch(CpuWriteWatch arm, CpuWriteCoverage covers_all_writes) {
  impl_->cpu_write_watch = std::move(arm);
  impl_->submission.texture_write_watch = &impl_->cpu_write_watch;
  impl_->submission.texture_write_coverage = std::move(covers_all_writes);
  impl_->submission.texture_cache_session =
      SubmissionBatch::next_texture_cache_session.fetch_add(1, std::memory_order_relaxed);
  for (auto& target : impl_->resolved) target.watched_ram_bytes = 0;
}
void GuestExecutor::NotifyCpuWrite(uint32_t address,uint32_t size){
  if(!size)return;
  impl_->cpu_notification_calls.fetch_add(1, std::memory_order_relaxed);
  impl_->cpu_notification_bytes.fetch_add(size, std::memory_order_relaxed);
  uint64_t begin=address&0x1fffffffu,end=std::min(begin+size,512ull<<20);
  if(begin >= end) return;
  uint64_t first_page = begin >> 12;
  uint64_t last_page = (end + 4095) >> 12;
  uint64_t first_word = first_page / 64;
  uint64_t last_word = (last_page - 1) / 64;
  auto mark_summary = [this](uint64_t word) {
    impl_->cpu_dirty_summary[word >> 6].fetch_or(1ull << (word & 63), std::memory_order_release);
  };
  if (first_word == last_word) {
    uint64_t mask = (~0ull << (first_page % 64)) & (~0ull >> (63 - ((last_page - 1) % 64)));
    impl_->cpu_dirty_pages[first_word].fetch_or(mask, std::memory_order_release);
    mark_summary(first_word);
  } else {
    uint64_t first_mask = ~0ull << (first_page % 64);
    impl_->cpu_dirty_pages[first_word].fetch_or(first_mask, std::memory_order_release);
    mark_summary(first_word);
    for (uint64_t w = first_word + 1; w < last_word; ++w) {
      impl_->cpu_dirty_pages[w].store(~0ull, std::memory_order_release);
      mark_summary(w);
    }
    uint64_t last_mask = ~0ull >> (63 - ((last_page - 1) % 64));
    impl_->cpu_dirty_pages[last_word].fetch_or(last_mask, std::memory_order_release);
    mark_summary(last_word);
  }
  impl_->cpu_dirty_pending.store(true,std::memory_order_release);
}
void GuestExecutor::SetGuestWriter(GuestWriter writer) { impl_->writer=std::move(writer); }
void GuestExecutor::SetGuestDirectWriter(DirectWriter writer) { impl_->direct_writer=std::move(writer); }
void GuestExecutor::SetGpuInterruptDispatcher(GpuInterruptDispatcher dispatcher) { impl_->gpu_interrupt_dispatcher=std::move(dispatcher); }
void GuestExecutor::SetVblankCounterSource(const std::atomic<uint32_t>* counter) { impl_->vblank_counter=counter; }
void GuestExecutor::SetRetainAllEvidence(bool all){impl_->retain_all=all;}
void GuestExecutor::SetPresenter(AddressTranslator translator,Presenter presenter){impl_->translator=std::move(translator);impl_->presenter=std::move(presenter);}
void GuestExecutor::SetFastPath(bool fp){impl_->fast_path=fp;impl_->RefreshFrameSettings();}
bool GuestExecutor::SetRenderScale(uint32_t scale,std::string& error){
  if(!RenderScale{scale}.Supported()||impl_->sequence){error="render scale must be 1, 1.5, 2, or 3 and fixed before commands";return false;}
  impl_->render_scale=scale;impl_->RefreshFrameSettings();return true;
}
uint32_t GuestExecutor::GetRenderScale() const{return impl_->render_scale;}
std::vector<uint32_t> GuestExecutor::GetShaderReplayScales() const {
  std::vector<uint32_t> scales{impl_->render_scale};
  const uint32_t shadow = impl_->ShadowMapScale();
  if (shadow != impl_->render_scale) scales.push_back(shadow);
  const auto& settings = GetNativeMetalSettings();
  if (impl_->render_scale != 1 && shadow != 1 && impl_->fast_path && !impl_->retain_all &&
      (settings.native_small_targets.Get() || settings.half_res_lights.Get())) {
    scales.push_back(1);
  }
  return scales;
}

void GuestExecutor::SetDeferColorResolve(bool defer){impl_->defer_color_resolve=defer;}
void GuestExecutor::SetGpuCensusEnabled(bool enabled){impl_->census->SetEnabled(enabled);}
bool GuestExecutor::IsGpuCensusEnabled() const {return impl_->census->IsEnabled();}
void GuestExecutor::SetDeferFullClears(bool defer){impl_->defer_full_clears=defer;impl_->deferred_clears.SetEnabled(defer);}
bool GuestExecutor::IsDeferFullClearsEnabled() const {return impl_->defer_full_clears;}
void GuestExecutor::SetResidencyDedupEnabled(bool enabled){impl_->submission.dedup_residency=enabled;}
bool GuestExecutor::IsResidencyDedupEnabled() const {return impl_->submission.dedup_residency;}
void GuestExecutor::SetDirectSingleColorResolve(bool enabled){impl_->direct_single_color_resolve=enabled;}
std::shared_ptr<MetalGpuCensus> GuestExecutor::GetCensus() const {return impl_->census;}
void GuestExecutor::InvalidateRange(uint32_t address, uint32_t size) {
  NotifyCpuWrite(address, size);
}
uint64_t GuestExecutor::GetQueryResult(uint32_t address) const {
  std::lock_guard<std::mutex> qlock(impl_->query_mutex);
  auto it = impl_->query_results.find(address);
  return it != impl_->query_results.end() ? it->second : 0;
}
void GuestExecutor::FlushPendingRetirementsIfIdle() {
  if (!impl_ || impl_->failed) return;
  if (impl_->submission.command && impl_->submission.HasPendingCompletions()) {
    @autoreleasepool {
      std::string err;
      if (!impl_->submission.Flush(err, /*async=*/true)) {
        impl_->failed = true;
        impl_->last_error = err;
      }
    }
  }
}

bool GuestExecutor::Execute(const Command& c,std::string& error) {
  struct ScopeGuard {
    timing::ExecutorGapTracker& tracker;
    bool is_present;
    explicit ScopeGuard(timing::ExecutorGapTracker& t, bool p) : tracker(t), is_present(p) {
      tracker.OnExecuteEnter(timing::Clock::now());
    }
    ~ScopeGuard() {
      tracker.OnExecuteExit(timing::Clock::now(), is_present);
    }
  } gap_guard(impl_->gap_tracker, c.type == Command::Type::kPresent);
  @autoreleasepool {
    error.clear();
    MetalDeferredClearTracker::SetActiveTracker(&impl_->deferred_clears);
    MetalGpuCensus::encoding_frame_id = impl_->timing_frame;
    if (impl_->census && impl_->census->IsEnabled()) {
      if (impl_->census_started_frame != impl_->timing_frame) {
        impl_->census->BeginFrame(impl_->timing_frame);
        impl_->census_started_frame = impl_->timing_frame;
      }
      if (c.type == Command::Type::kPresent)
        impl_->census->RecordPresentAttempt(impl_->timing_frame);
    }
    timing::Activate active(impl_->frame_timing);
    SubmissionScope submission(impl_->fast_path&&!impl_->retain_all?&impl_->submission:nullptr);
    timing::Metric kind=c.type==Command::Type::kDraw?timing::Draw:c.type==Command::Type::kClear?timing::Clear:c.type==Command::Type::kResolve?timing::Resolve:c.type==Command::Type::kPresent?timing::Present:timing::OtherCommand;
    timing::Scope operation(kind);
    bool ok=false;
    if (impl_->fast_path && !impl_->retain_all &&
        GetNativeMetalSettings().scene_probe_frame.Get() == UINT32_MAX && !impl_->failed) {
      if(!impl_->device)error="guest executor uninitialized";
      else if(impl_->render_scale>1&&(!impl_->fast_path||impl_->retain_all))error="scaled rendering requires GPU fast path";
      else ok=impl_->Run(c,error);
      if(!ok){
        std::string batch_error;
        if(!impl_->submission.Flush(batch_error)&&error.empty())error=batch_error;
        impl_->failed=true;impl_->last_error=error;
        auto unmet=ClassifyCommand(c,impl_->registers,impl_->guest_memory,impl_->resolved);
        if(unmet.empty()&&!error.empty())unmet.push_back(error);
        std::string write_err;
        auto fail_dir=impl_->directory/("draw-"+std::to_string(impl_->sequence));
        WriteFailureReceipt(fail_dir,impl_->sequence,c,impl_->registers,impl_->guest_memory,unmet,write_err);
        impl_->WriteResult(false,error,unmet);
      }
      operation.Stop();
      ++impl_->sequence;
      if(!ok||c.type==Command::Type::kPresent){
        if (GetNativeMetalSettings().capture_gameplay_frame.Get())
          impl_->AdvanceGpuCapture(ok && c.type==Command::Type::kPresent,impl_->frame_timing.calls[timing::Draw]);
        if (impl_->census && impl_->census->IsEnabled()) {
          impl_->census->EndFrame(impl_->timing_frame);
        }
        impl_->WriteTiming(ok&&c.type==Command::Type::kPresent,error);
        if (impl_->presents > 0 && (impl_->presents % 50) == 0) {
          FlushUpscaleAuditIfConfigured();
        }
        if(!impl_->timing_events){impl_->failed=true;ok=false;error="frame timing evidence write failed";}
      }
      return ok;
    }
    timing::Scope sig_scope(timing::SignatureTracking);
    impl_->tracker.Record(ExtractSignature(impl_->sequence, c, impl_->registers));
    if(impl_->failed)error="executor already failed; no subsequent GPU progress permitted";
    else if(!impl_->device)error="guest executor uninitialized";
    else if(impl_->render_scale>1&&(!impl_->fast_path||impl_->retain_all))error="scaled rendering requires GPU fast path";
    else ok=impl_->Run(c,error);
    if(!ok){std::string batch_error;if(!impl_->submission.Flush(batch_error)&&error.empty())error=batch_error;}
    operation.Stop();
    {timing::Scope prune(timing::Prune);if(ok)impl_->Prune(c,impl_->sequence);}
    timing::Scope evidence(timing::Evidence);
    if(impl_->fast_path) {
      const uint32_t probe_start=GetNativeMetalSettings().scene_probe_frame.Get();
      if(probe_start!=UINT32_MAX && impl_->present_commands>=probe_start && impl_->present_commands<=uint64_t(probe_start)+1){
        nlohmann::json surfaces=nlohmann::json::array();for(const auto& s:c.surfaces)surfaces.push_back({s.surface_info,s.info,s.width,s.height,s.depth});
        std::ofstream(impl_->directory/"probe-commands.jsonl",std::ios::app)<<nlohmann::json({{"sequence",impl_->sequence},{"type",unsigned(c.type)},{"surfaces",surfaces},{"arguments",c.r},{"dest_base",c.dest_base},{"source_rect",c.source_rect},{"dest_point",c.dest_point},{"color",c.color},{"tiling",impl_->tiled},{"tile_size",{impl_->width,impl_->height}},{"vs",c.programs[0]?c.programs[0]->hash:0},{"ps",c.programs[1]?c.programs[1]->hash:0}}).dump()<<'\n';
      }
      if(!ok) {
        impl_->failed=true;impl_->last_error=error;
        auto unmet=ClassifyCommand(c,impl_->registers,impl_->guest_memory,impl_->resolved);
        if(unmet.empty()&&!error.empty())unmet.push_back(error);
        std::string write_err;
        auto fail_dir=impl_->directory/("draw-"+std::to_string(impl_->sequence));
        WriteFailureReceipt(fail_dir,impl_->sequence,c,impl_->registers,impl_->guest_memory,unmet,write_err);
        impl_->WriteResult(false,error,unmet);
        if(impl_->events.is_open()){
          nlohmann::json event={{"sequence",impl_->sequence},{"synthetic",false},{"type",unsigned(c.type)},{"completed",false},{"error",error},{"unmet_requirements",unmet},{"registers",c.registers}};
          impl_->events<<event.dump()<<'\n';impl_->events.flush();
        }
      }
      ++impl_->sequence;
      evidence.Stop();
      if(!ok||c.type==Command::Type::kPresent){
        if (impl_->census && impl_->census->IsEnabled()) {
          impl_->census->EndFrame(impl_->timing_frame);
        }
        impl_->WriteTiming(ok&&c.type==Command::Type::kPresent,error);
        if (impl_->presents > 0 && (impl_->presents % 50) == 0) {
          FlushUpscaleAuditIfConfigured();
        }
        if(!impl_->timing_events){impl_->failed=true;ok=false;error="frame timing evidence write failed";}
      }
      return ok;
    }
    nlohmann::json surfaces=nlohmann::json::array();
    for(const auto& s:c.surfaces)surfaces.push_back({{"object",s.object},{"surface_info",s.surface_info},{"info",s.info},{"width",s.width},{"height",s.height},{"depth",s.depth}});
    nlohmann::json event={{"sequence",impl_->sequence++},{"synthetic",false},{"type",unsigned(c.type)},{"completed",ok},{"error",error},{"registers",c.registers},{"surfaces",surfaces},{"arguments",c.r},{"fetch",c.fetch},{"rect",c.rect},{"source_rect",c.source_rect},{"dest_info",c.dest_info},{"dest_base",c.dest_base},{"dest_pitch",c.dest_pitch},{"has_dest_packet",c.has_dest_packet},{"has_source_rect",c.has_source_rect},{"has_dest_point",c.has_dest_point},{"dest_point",c.dest_point},{"clear_stencil",c.clear_stencil},{"color",c.color},{"depth",c.f1},{"tile_count",c.count},{"tiling_width",c.width},{"tiling_height",c.height}};
    impl_->events<<event.dump()<<'\n';impl_->events.flush();
    if(!impl_->events){ok=false;error="guest evidence write failed";}
    if(!ok || c.type==Command::Type::kPresent){
      if(!ok){
        impl_->failed=true;
        auto unmet=ClassifyCommand(c,impl_->registers,impl_->guest_memory,impl_->resolved);
        if(unmet.empty()&&!error.empty())unmet.push_back(error);
        std::string write_err;
        auto fail_dir=impl_->directory/("draw-"+std::to_string(impl_->sequence-1));
        WriteFailureReceipt(fail_dir,impl_->sequence-1,c,impl_->registers,impl_->guest_memory,unmet,write_err);
        impl_->WriteResult(false,error,unmet);
      } else {
        impl_->WriteResult(true,{},{});
      }
    }
    evidence.Stop();
    if(!ok||c.type==Command::Type::kPresent){
      impl_->WriteTiming(ok&&c.type==Command::Type::kPresent,error);
      if(!impl_->timing_events){impl_->failed=true;ok=false;error="frame timing evidence write failed";}
    }
    return ok;
  }
}
const ResolvedTexture* GuestExecutor::GetResolvedTexture(uint32_t address,uint32_t format) const {
  for(const auto& r:impl_->resolved)if(r.address==address&&r.format==format)return &r;
  return nullptr;
}
bool GuestExecutor::Synchronize(std::string& error){
  if(!impl_->deferred_clears.MaterializeAll(ClearMaterializeReason::kCommandBufferFlush, error)) return false;
  return impl_->submission.Drain(error);
}
void* GuestExecutor::GetExistingTexture(const native_x_renderer::GuestSurface& s) const {
  return (__bridge void*)impl_->Existing(s);
}
bool GuestExecutor::GetTemporalInputs(TemporalInputs& out) const {
  if (!impl_ || !impl_->latest_temporal_valid) return false;
  out = impl_->latest_temporal;
  return true;
}
bool GuestExecutor::LastFrameWasFmv() const {
  return impl_ && impl_->latest_frame_was_fmv;
}
GuestFrameStats GuestExecutor::GetFrameStats() const {
  if(!impl_) return {};
  std::lock_guard<std::mutex> lock(impl_->stats_mutex);
  return impl_->live_stats;
}
void GuestExecutor::SetDisplayStats(double fps, double frame_time_ms,
                                    uint64_t frame_count, uint64_t coalesced_count,
                                    double last_interval_ms) {
  if(!impl_) return;
  std::lock_guard<std::mutex> lock(impl_->stats_mutex);
  impl_->live_stats.fps = fps;
  impl_->live_stats.frame_time_ms = frame_time_ms;
  impl_->live_stats.frame_count = frame_count;
  impl_->live_stats.coalesced_count = coalesced_count;
  impl_->live_stats.displayed_interval_ms = last_interval_ms;
}
}
