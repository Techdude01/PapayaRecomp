#pragma once
#include <array>
#include <algorithm>
#include <chrono>
#include <cstdint>
#include <string_view>
#include <utility>
#include <vector>

namespace cosmic::metal::timing {
// Inclusive CPU wall times. Child scopes overlap parents: never sum all rows.
// GPU execution is a separate clock domain; gpu_wait includes queueing/waiting.
enum Metric : unsigned {
  Draw, Clear, Resolve, Present, OtherCommand, Evidence, Prune,
  ShaderTranslateCompile, PipelineCreate, GuestSnapshot, TextureUpload,
  ColorReadback, DepthReadback, RectClear, GpuWait, DrawEvidence,
  ResolveWriteback, PostResolveEvidence,
  ResolveCpuValidationEncoding, ResolveOffsetHandling, ResolveCompletionWait,
  ResolveBookkeeping, ClearBookkeeping, WriteWatchArming, OwnershipRegistration,
  EdramUpdates, ClearTargetValidation, ResolveGuestWrite,
  // P01 child scopes
  SignatureTracking,
  IndexDecodeConversion,
  TextureLookupVerification,
  TextureDecode,
  DescriptorSamplerPrep,
  VertexCopy,
  ConstantsRootPacking,
  MetalStateDrawEncoding,
  ShaderCacheLookup,
  TextureHash, DrawExecutorSetup, DrawSystemViewportSetup,
  DescriptorRootAssembly, ResourceResidencyBind, DrawPostCleanup, DrawAttachmentTracking,
  FlushSemaphoreWait, PrepareSlotWait,
  Count
};
inline constexpr std::array<std::string_view, Count> names = {
  "draw", "clear", "resolve", "present", "other_command", "command_evidence", "prune",
  "shader_translate_compile", "pipeline_create", "guest_snapshot", "texture_upload",
  "color_readback", "depth_readback", "rect_clear", "gpu_wait", "draw_evidence",
  "resolve_guest_writeback_and_evidence", "post_resolve_readback_and_evidence",
  "resolve_cpu_validation_encoding", "resolve_offset_handling", "resolve_completion_wait",
  "resolve_bookkeeping", "clear_bookkeeping", "write_watch_arming", "ownership_registration",
  "edram_updates", "clear_target_validation", "resolve_guest_write",
  "signature_tracking",
  "index_decode_conversion",
  "texture_lookup_verification",
  "texture_decode",
  "descriptor_sampler_prep",
  "vertex_copy",
  "constants_root_packing",
  "metal_state_draw_encoding",
  "shader_cache_lookup", "texture_hash", "draw_executor_setup",
  "draw_system_viewport_setup", "descriptor_root_assembly",
  "resource_residency_bind", "draw_post_cleanup", "draw_attachment_tracking",
  "flush_semaphore_wait", "prepare_slot_wait"
};
using Clock = std::chrono::steady_clock;
inline double Milliseconds(Clock::duration d) { return std::chrono::duration<double,std::milli>(d).count(); }

struct FrameCounters {
  uint64_t direct_single_color_resolves = 0;
  uint64_t resolve_crop_blits = 0;
  uint64_t resolve_crop_bytes = 0;
  uint64_t depth_stores_discarded = 0;
  uint64_t stencil_stores_discarded = 0;
  uint64_t pending_gpu_fallback_syncs=0, resource_table_dropped_entries=0,
           resource_table_dropped_bytes=0;
  uint64_t gpu_partial_resolve_detiles = 0;
  uint64_t guest_texture_hits = 0;
  uint64_t guest_texture_verification_hits = 0;
  uint64_t dxt_cache_lookups = 0;
  uint64_t dxt_cache_hits = 0;
  uint64_t dxt_cache_collision_hits = 0;
  uint64_t guest_texture_hash_calls = 0;
  uint64_t guest_texture_hashed_bytes = 0;
  uint64_t guest_texture_decode_bytes = 0;
  uint64_t guest_texture_upload_bytes = 0;
  uint64_t guest_texture_private_uploads = 0;
  uint64_t constant_ring_overflows = 0;
  uint64_t r8_decode_upload_calls = 0;
  uint64_t r8_decode_bytes = 0;
  uint64_t r8_upload_bytes = 0;

  uint64_t index_decoded_bytes = 0;
  uint64_t index_converted_bytes = 0;
  uint64_t new_metal_allocations = 0;
  uint64_t scratch_capacity_growth = 0;
  uint64_t ownership_intervals = 0;
  uint64_t ownership_intervals_highwater = 0;

  uint64_t shader_cache_hits = 0;
  uint64_t shader_cache_misses = 0;

  uint64_t total_draws = 0;
  uint64_t total_primitives = 0;
  uint64_t total_indices = 0;

  uint32_t unique_textures = 0;
  uint32_t unique_shaders = 0;

  uint64_t depth_offset_builds = 0;
  uint64_t depth_offset_hits = 0;
  uint64_t stencil_view_creations = 0;
  uint64_t stencil_view_hits = 0;
  uint64_t clear_state_creations = 0;
  uint64_t clear_state_hits = 0;

  uint64_t shader_cache_borrowed_hits = 0;
  uint64_t vertex_watch_armed = 0;
  uint64_t vertex_watch_clean = 0;
  uint64_t vertex_watch_skipped_compares = 0;
  uint64_t vertex_watch_invalidated = 0;
  uint64_t vertex_watch_false_clean = 0;
  uint64_t vertex_watch_clean_bytes = 0;
  uint64_t pso_skips = 0;
  uint64_t dss_skips = 0;
  uint64_t viewport_skips = 0;
  uint64_t scissor_skips = 0;
  uint64_t residency_skips = 0;
  uint64_t presenter_busy_drops = 0;
};

enum class ProducerRejection : uint8_t {
  None, NoProducer, Format, Layout, Endian, Coverage, CpuDirty
};
struct TextureResourceStat {
  uint32_t address=0,mip_address=0,format=0,width=0,height=0,pitch=0,endian=0;
  bool tiled=false,hash_changed=false;
  ProducerRejection rejection=ProducerRejection::None;
  uint64_t producer_sequence=0,calls=0,hashed_bytes=0,decoded_bytes=0,uploaded_bytes=0;
};
struct DepthProducerTrace {
  uint64_t sequence=0;
  uint32_t source_surface_info=0,source_info=0,source_width=0,source_height=0,source_samples=1;
  uint32_t captured_width=0,captured_height=0,tiling_width=0,tiling_height=0;
  bool tiled=false,has_source_rect=false,has_dest_point=false;
  std::array<int32_t,4> source_rect{};
  std::array<int32_t,2> dest_point{};
  uint32_t dest_base=0,dest_pitch=0,dest_height=0,selected_sample=0;
  std::array<uint32_t,4> coverage_before{},coverage_after{};
};
struct Frame {
  std::array<double,Count> wall_ms{};
  // Exclusive time: each scope's elapsed minus its direct children's.
  // Maintained by Scope via the stack below; parents are never summed
  // from inclusive rows by consumers.
  std::array<double,Count> self_ms{};
  std::array<Metric,64> scope_stack{};
  size_t scope_depth = 0;
  uint64_t max_async_in_flight = 0;
  std::array<uint64_t,Count> calls{};
  uint64_t snapshot_bytes=0, gpu_completed_buffers=0, gpu_timestamped_buffers=0;
  // Profiling counters: which submission paths were taken this frame.
  uint64_t flushes_sync=0, flushes_async=0, flushes_ring_wrap=0;
  uint64_t draws_deferred=0, draws_synchronous=0;
  double gpu_execution_ms=0;
  FrameCounters counters{};
  std::array<TextureResourceStat,16> resource_stats{};
  size_t resource_stat_count=0;
  std::array<DepthProducerTrace,16> depth_producer_traces{};
  size_t depth_producer_trace_count=0;
  uint64_t depth_producer_traces_dropped=0;
  std::array<uint64_t, 256> texture_keys{};
  // Index + 1 so a zero-valued texture key is representable. At most 50% full.
  std::array<uint16_t, 512> texture_slots{};
  size_t texture_key_count = 0;
  std::array<uint64_t, 256> shader_keys{};
  size_t shader_key_count = 0;

  void Add(Metric m,double ms) { wall_ms[m]+=ms; ++calls[m]; }
  void Gpu(double start_seconds,double end_seconds) {
    ++gpu_completed_buffers;
    if(start_seconds>0 && end_seconds>=start_seconds) {
      gpu_execution_ms+=(end_seconds-start_seconds)*1000; ++gpu_timestamped_buffers;
    }
  }
};
inline thread_local Frame* active=nullptr;
inline void RecordTextureResourceEvent(const TextureResourceStat& ev) {
  if(!active)return;
  for(size_t i=0;i<active->resource_stat_count;++i){auto& d=active->resource_stats[i];
    if(d.address==ev.address && d.mip_address==ev.mip_address && d.format==ev.format &&
       d.width==ev.width && d.height==ev.height && d.pitch==ev.pitch &&
       d.endian==ev.endian && d.tiled==ev.tiled && d.rejection==ev.rejection){
      d.calls+=ev.calls;d.hashed_bytes+=ev.hashed_bytes;d.decoded_bytes+=ev.decoded_bytes;
      d.uploaded_bytes+=ev.uploaded_bytes;d.hash_changed|=ev.hash_changed;
      d.producer_sequence=std::max(d.producer_sequence,ev.producer_sequence);return;
    }
  }
  if(active->resource_stat_count<active->resource_stats.size())
    active->resource_stats[active->resource_stat_count++]=ev;
  else {++active->counters.resource_table_dropped_entries;
    active->counters.resource_table_dropped_bytes+=ev.hashed_bytes+ev.decoded_bytes+ev.uploaded_bytes;}
}
inline void RecordDepthProducerTrace(const DepthProducerTrace& trace){
  if(!active)return;
  if(active->depth_producer_trace_count<active->depth_producer_traces.size())
    active->depth_producer_traces[active->depth_producer_trace_count++]=trace;
  else ++active->depth_producer_traces_dropped;
}
class Activate {
 public:
  explicit Activate(Frame& frame):previous_(active){active=&frame;}
  ~Activate(){active=previous_;}
 private: Frame* previous_;
};
class Scope {
 public:
  explicit Scope(Metric metric):frame_(active),metric_(metric),start_(frame_ ? Clock::now() : Clock::time_point{}){
    if(frame_ && frame_->scope_depth<frame_->scope_stack.size())
      frame_->scope_stack[frame_->scope_depth++]=metric_;
  }
  ~Scope(){Stop();}
  void Stop(){
    if(!frame_)return;
    const double elapsed=Milliseconds(Clock::now()-start_);
    frame_->Add(metric_,elapsed);
    frame_->self_ms[metric_]+=elapsed;
    // Pop this scope (normally the top). CHILD time is then removed from
    // the new top's self time. Out-of-order manual stops just unlink.
    for(size_t i=frame_->scope_depth;i>0;--i){
      if(frame_->scope_stack[i-1]!=metric_)continue;
      const bool was_top=(i==frame_->scope_depth);
      for(size_t j=i;j<frame_->scope_depth;++j)frame_->scope_stack[j-1]=frame_->scope_stack[j];
      --frame_->scope_depth;
      if(was_top&&frame_->scope_depth>0)
        frame_->self_ms[frame_->scope_stack[frame_->scope_depth-1]]-=elapsed;
      break;
    }
    frame_=nullptr;
  }
 private: Frame* frame_; Metric metric_; Clock::time_point start_;
};
inline void CountPresenterBusyDrop(){if(active)++active->counters.presenter_busy_drops;}
inline void RecordAsyncInFlight(uint64_t in_flight){
  if(active&&in_flight>active->max_async_in_flight)active->max_async_in_flight=in_flight;
}
inline void Snapshot(uint64_t bytes){if(active)active->snapshot_bytes+=bytes;}
inline void Gpu(double start,double end){if(active)active->Gpu(start,end);}

inline void CountTextureHit() { if (active) ++active->counters.guest_texture_hits; }
inline void CountTextureVerificationHit() { if (active) ++active->counters.guest_texture_verification_hits; }
inline void CountTextureHash(uint64_t bytes) {
  if (active) {
    ++active->counters.guest_texture_hash_calls;
    active->counters.guest_texture_hashed_bytes += bytes;
  }
}
inline void CountTextureDecode(uint64_t bytes) { if (active) active->counters.guest_texture_decode_bytes += bytes; }
inline void CountTextureUpload(uint64_t bytes) { if (active) active->counters.guest_texture_upload_bytes += bytes; }
inline void CountR8(uint64_t decode_bytes, uint64_t upload_bytes) {
  if (active) {
    ++active->counters.r8_decode_upload_calls;
    active->counters.r8_decode_bytes += decode_bytes;
    active->counters.r8_upload_bytes += upload_bytes;
  }
}
inline void CountIndexBytes(uint64_t decoded, uint64_t converted) {
  if (active) {
    active->counters.index_decoded_bytes += decoded;
    active->counters.index_converted_bytes += converted;
  }
}
inline void CountAllocation() { if (active) ++active->counters.new_metal_allocations; }
inline void CountScratchGrowth(uint64_t bytes) { if (active) active->counters.scratch_capacity_growth += bytes; }
inline void RecordOwnership(uint64_t intervals) {
  if (active) {
    active->counters.ownership_intervals = intervals;
    if (intervals > active->counters.ownership_intervals_highwater) {
      active->counters.ownership_intervals_highwater = intervals;
    }
  }
}
inline void CountShaderCache(bool hit) {
  if (active) {
    if (hit) ++active->counters.shader_cache_hits;
    else ++active->counters.shader_cache_misses;
  }
}
inline void CountDraw(uint64_t prims, uint64_t indices) {
  if (active) {
    ++active->counters.total_draws;
    active->counters.total_primitives += prims;
    active->counters.total_indices += indices;
  }
}
inline void RecordTextureIdentity(uint32_t address, uint32_t format, uint32_t width, uint32_t height) {
  if (active) {
    uint64_t key = (uint64_t(address) << 32) | (uint64_t(format) << 24) | (uint64_t(width & 0xfff) << 12) | (height & 0xfff);
    auto& frame = *active;
    if (frame.texture_key_count == frame.texture_keys.size()) return;
    const uint64_t mixed = (key ^ (key >> 32)) * 0x9e3779b97f4a7c15ull;
    size_t slot = mixed >> 55;
    while (const uint16_t index = frame.texture_slots[slot]) {
      if (frame.texture_keys[index - 1] == key) return;
      slot = (slot + 1) & (frame.texture_slots.size() - 1);
    }
    frame.texture_keys[frame.texture_key_count++] = key;
    frame.texture_slots[slot] = uint16_t(frame.texture_key_count);
    frame.counters.unique_textures = uint32_t(frame.texture_key_count);
  }
}
inline void RecordShaderIdentity(uint64_t vh, uint64_t ph) {
  if (active) {
    uint64_t key = vh ^ (ph * 1099511628211ull);
    for (size_t i = 0; i < active->shader_key_count; ++i) {
      if (active->shader_keys[i] == key) return;
    }
    if (active->shader_key_count < active->shader_keys.size()) {
      active->shader_keys[active->shader_key_count++] = key;
      active->counters.unique_shaders = uint32_t(active->shader_key_count);
    }
  }
}
inline void CountDepthOffsetBuild() { if (active) ++active->counters.depth_offset_builds; }
inline void CountDepthOffsetHit() { if (active) ++active->counters.depth_offset_hits; }
inline void CountStencilViewCreation() { if (active) ++active->counters.stencil_view_creations; }
inline void CountStencilViewHit() { if (active) ++active->counters.stencil_view_hits; }
inline void CountClearStateCreation() { if (active) ++active->counters.clear_state_creations; }
inline void CountClearStateHit() { if (active) ++active->counters.clear_state_hits; }

inline void CountShaderCacheBorrowed() { if (active) ++active->counters.shader_cache_borrowed_hits; }
inline void CountPsoSkip() { if (active) ++active->counters.pso_skips; }
inline void CountDssSkip() { if (active) ++active->counters.dss_skips; }
inline void CountViewportSkip() { if (active) ++active->counters.viewport_skips; }
inline void CountScissorSkip() { if (active) ++active->counters.scissor_skips; }
inline void CountResidencySkip() { if (active) ++active->counters.residency_skips; }

struct ExecutorGapTracker {
  double inter_command_gap_ms = 0.0;
  double post_present_gap_ms = 0.0;
  double timing_serialization_ms = 0.0;
  bool last_command_was_present = false;
  bool valid_exit = false;
  Clock::time_point last_exit{};

  void OnExecuteEnter(Clock::time_point now) {
    if (valid_exit) {
      double gap = Milliseconds(now - last_exit);
      if (gap > 0.0) {
        if (last_command_was_present) {
          post_present_gap_ms += gap;
          last_command_was_present = false;
        } else {
          inter_command_gap_ms += gap;
        }
      }
    }
  }

  void OnExecuteExit(Clock::time_point now, bool is_present) {
    last_exit = now;
    valid_exit = true;
    if (is_present) {
      last_command_was_present = true;
    }
  }

  void ResetFrame() {
    inter_command_gap_ms = 0.0;
    post_present_gap_ms = 0.0;
    timing_serialization_ms = 0.0;
  }
};

struct GpuEnvelopeWindowStats {
  size_t buffer_count = 0;
  double sum_spans_ms = 0.0;
  double union_span_ms = 0.0;
  double mean_completion_spacing_ms = 0.0;
  size_t overlapping_adjacent_pairs = 0;
  size_t adjacent_pairs = 0;
};

inline GpuEnvelopeWindowStats ComputeGpuEnvelopeStats(const std::vector<std::pair<double, double>>& spans_ms) {
  GpuEnvelopeWindowStats stats{};
  stats.buffer_count = spans_ms.size();
  if (spans_ms.empty()) return stats;

  for (const auto& span : spans_ms) {
    if (span.second >= span.first) {
      stats.sum_spans_ms += (span.second - span.first);
    }
  }

  // Calculate union of intervals
  auto intervals = spans_ms;
  std::sort(intervals.begin(), intervals.end(), [](const auto& a, const auto& b) {
    return a.first < b.first;
  });

  double union_total = 0.0;
  double cur_start = intervals[0].first;
  double cur_end = intervals[0].second;
  for (size_t i = 1; i < intervals.size(); ++i) {
    if (intervals[i].first <= cur_end) {
      cur_end = std::max(cur_end, intervals[i].second);
    } else {
      union_total += (cur_end - cur_start);
      cur_start = intervals[i].first;
      cur_end = intervals[i].second;
    }
  }
  union_total += (cur_end - cur_start);
  stats.union_span_ms = union_total;

  // Completion spacing and adjacent overlap in recorded order
  if (spans_ms.size() > 1) {
    stats.adjacent_pairs = spans_ms.size() - 1;
    double total_spacing = 0.0;
    for (size_t i = 0; i < spans_ms.size() - 1; ++i) {
      const auto& prev = spans_ms[i];
      const auto& next = spans_ms[i + 1];
      double spacing = next.second - prev.second;
      total_spacing += spacing;
      if (next.first < prev.second) {
        ++stats.overlapping_adjacent_pairs;
      }
    }
    stats.mean_completion_spacing_ms = total_spacing / static_cast<double>(stats.adjacent_pairs);
  }
  return stats;
}
}
