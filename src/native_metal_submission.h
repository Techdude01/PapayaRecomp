#pragma once
#import <Metal/Metal.h>
#include "native_metal_timing.h"
#include "native_metal_vertex_watch.h"
#include "native_metal_census.h"
#include "native_metal_settings.h"
#include <string>
#include <array>
#include <atomic>
#include <functional>
#include <unordered_map>
#include <vector>

namespace cosmic::metal {
// Owned by the guest executor. Resource-retaining command buffers keep encoded
// attachments alive until the dependency boundary completes.
struct SubmissionBatch {
  // Persists across asynchronous commits. CPU fallback must also wait for
  // submitted writers, not merely flush the currently open command buffer.
  struct GuestWriteRange {
    uint64_t start = 0;
    uint64_t end = 0;
    uint64_t batch = 0;
  };
  std::vector<GuestWriteRange> guest_writes;
  void MarkGuestWrite(uint64_t base,uint64_t size){
    for(auto& r:guest_writes){
      if(r.start==base){r.end=std::max(r.end,base+size);r.batch=batch_id;return;}
    }
    guest_writes.push_back({base,base+size,batch_id});
  }
  bool HasPendingGuestWrite(uint64_t base, uint64_t size) const {
    for (const auto& range : guest_writes) {
      if (base < range.end && base + size > range.start) return true;
    }
    return false;
  }
  bool EnsureGuestMemoryReady(uint64_t base,uint64_t size,std::string& error){
    if (!HasPendingGuestWrite(base, size)) return true;
    if(timing::active)++timing::active->counters.pending_gpu_fallback_syncs;
    return Drain(error);
  }
  id<MTLCommandBuffer> command=nil;
  id<MTLCommandQueue> queue=nil;
  id<MTLCommandBuffer> upload_command=nil;
  id<MTLBlitCommandEncoder> upload_blit=nil;
  uint64_t batch_id=1;

  id<MTLBlitCommandEncoder> EnsurePrePassUploadBlit(id<MTLCommandQueue> q) {
    if (!q) return nil;
    if (queue && queue != q) return nil;
    if (!upload_command) {
      upload_command = [q commandBuffer];
      if (!upload_command) return nil;
      if ([upload_command respondsToSelector:@selector(setLabel:)]) {
        upload_command.label = @"GuestTexture.PrePassUpload";
      }
      upload_blit = [upload_command blitCommandEncoder];
      if (!upload_blit) {
        upload_command = nil;
        return nil;
      }
      upload_blit.label = @"GuestTexture.UploadPrivate";
    }
    return upload_blit;
  }

  void CommitPrePassUploads(bool wait_for_completion = false) {
    if (upload_blit) {
      [upload_blit endEncoding];
      upload_blit = nil;
    }
    if (upload_command) {
      id<MTLCommandBuffer> uc = upload_command;
      upload_command = nil;
      [uc commit];
      if (wait_for_completion) [uc waitUntilCompleted];
    }
  }
  id<MTLRenderCommandEncoder> render_encoder=nil;
  id<MTLComputeCommandEncoder> compute_encoder=nil;
  id<MTLTexture> current_render_target=nil;
  id<MTLTexture> current_depth_target=nil;
  bool dedup_residency=true;
  bool allow_invalid_texture_fetches = false;
  static inline std::atomic<uint64_t> next_texture_cache_session{1};
  // Cross-batch reuse is limited to verified DXT fetches. Keep the table on
  // the executor so another executor cannot replace its retained resources.
  struct DxtSlot {
    uint64_t epoch = 0;
    uint64_t session = 0;
    void* dev = nullptr;
    std::array<uint32_t, 6> raw{};
    id<MTLTexture> base = nil;
    id<MTLTexture> view = nil;
    bool hd_replaced = false;
  };
  std::array<DxtSlot, 1024> dxt_slots{};

  DxtSlot& FindDxtSlot(uint64_t hash, const std::array<uint32_t, 6>& raw,
                       uint64_t epoch, void* device, bool& hit) {
    const size_t mask = dxt_slots.size() - 1;
    hit = false;
    for (size_t probe = 0; probe < 8; ++probe) {
      auto& slot = dxt_slots[(hash + probe) & mask];
      if (slot.epoch != epoch || slot.session != texture_cache_session ||
          slot.dev != device) return slot;
      if (slot.raw == raw) {
        hit = true;
        return slot;
      }
    }
    // A crowded cluster falls back to replacing its home slot.
    return dxt_slots[hash & mask];
  }

  struct TextureFetchCacheEntry {
    std::array<uint32_t, 6> raw{};
    uint64_t generation = 0;
    uint64_t epoch = 0;
    uint32_t fetch_gen = 0;
    id<MTLTexture> base = nil;
    id<MTLTexture> view = nil;
    bool hd_replaced = false;
    bool scaled_texture = false;
    bool bilinear_upsample = false;
    bool samples_resolved_rt = false;
    bool is_msl = false;
    bool downsample_gbuffer_linear = false;
  };
  std::array<TextureFetchCacheEntry, 32> texture_fetch_cache{};
  struct RegisterDirtyState {
    bool active = false;
    std::array<uint32_t, 32> fetch_slot_gen{};
    uint32_t fetch_all_gen = 1;
    uint32_t bool_loop_gen = 1;
    uint32_t vp_scissor_gen = 1;
    uint32_t pso_gen = 1;
    uint32_t dss_gen = 1;
    uint32_t raster_gen = 1;
    uint32_t sys_gen = 1;
    uint64_t tiled_state_key = 0;
    RegisterDirtyState() { fetch_slot_gen.fill(1u); }
  };
  RegisterDirtyState reg_dirty;
  struct SamplerFetchCacheEntry {
    uint32_t fetch_gen = 0;
    uint32_t sb_key = 0;
    uint32_t forced_aniso = 0;
    void* device = nullptr;
    __unsafe_unretained id<MTLSamplerState> sampler = nil;
    float lod_bias = 0.0f;
  };
  std::array<SamplerFetchCacheEntry, 32> sampler_fetch_cache{};
  uint64_t texture_fetch_generation = 1;
  uint64_t texture_cache_session = next_texture_cache_session.fetch_add(1, std::memory_order_relaxed);
  const std::function<void(uint32_t, uint32_t)>* texture_write_watch = nullptr;
  std::function<bool(uint32_t, uint32_t)> texture_write_coverage;
  id<MTLBuffer> shared_guest_memory = nil;
  uint8_t* shared_guest_memory_contents = nullptr;
  struct GuestRangeBufferEntry {
    void* device = nullptr;
    const uint8_t* memory = nullptr;
    uint32_t aligned_base = 0;
    uint32_t aligned_length = 0;
    id<MTLBuffer> buffer = nil;
  };
  std::array<GuestRangeBufferEntry, 8> guest_range_buffers{};
  size_t next_guest_range_slot = 0;

  ~SubmissionBatch() {
    guest_range_buffers = {};
    shared_guest_memory = nil;
    shared_guest_memory_contents = nullptr;
    static_vb_slab = nil;
    static_vb_contents = nullptr;
    static_index_slab = nil;
    static_index_contents = nullptr;
  }

  id<MTLBuffer> GuestMemoryBuffer(id<MTLDevice> device, const uint8_t* memory) {
    if (!memory) return nil;
    if (!shared_guest_memory || shared_guest_memory.device != device || shared_guest_memory_contents != memory) {
      shared_guest_memory = [device newBufferWithBytesNoCopy:const_cast<uint8_t*>(memory)
                           length:512u<<20 options:MTLResourceStorageModeShared deallocator:nil];
      shared_guest_memory_contents = shared_guest_memory ? static_cast<uint8_t*>(shared_guest_memory.contents) : nullptr;
    }
    return shared_guest_memory;
  }

  // Wrap only the page-aligned guest range needed for a compute scatter/detile
  // so Metal does not pin/track the entire 512 MiB guest RAM buffer on a switch.
  id<MTLBuffer> GuestMemoryRangeBuffer(id<MTLDevice> device, const uint8_t* memory,
                                       uint32_t base, uint32_t size, uint32_t& out_offset) {
    if (!device || !memory) return nil;
    constexpr uint64_t kMemBytes = 512ull << 20;
    constexpr uint64_t kPageMask = 0x3FFFull;
    if (size == 0 || uint64_t(base) + size > kMemBytes) {
      out_offset = base;
      return GuestMemoryBuffer(device, memory);
    }
    const uint32_t aligned_base = base & ~uint32_t(kPageMask);
    const uint64_t raw_end = (uint64_t(base) + size + kPageMask) & ~kPageMask;
    const uint32_t aligned_end = static_cast<uint32_t>(std::min<uint64_t>(raw_end, kMemBytes));
    const uint32_t aligned_length = aligned_end - aligned_base;
    void* dev_ptr = (__bridge void*)device;
    for (const auto& entry : guest_range_buffers) {
      if (entry.buffer && entry.device == dev_ptr && entry.memory == memory &&
          aligned_base >= entry.aligned_base &&
          uint64_t(aligned_end) <= uint64_t(entry.aligned_base) + entry.aligned_length) {
        out_offset = base - entry.aligned_base;
        return entry.buffer;
      }
    }
    id<MTLBuffer> buf = [device newBufferWithBytesNoCopy:const_cast<uint8_t*>(memory + aligned_base)
                                                  length:aligned_length
                                                 options:MTLResourceStorageModeShared
                                             deallocator:nil];
    if (!buf) {
      out_offset = base;
      return GuestMemoryBuffer(device, memory);
    }
    guest_range_buffers[next_guest_range_slot] = {
        dev_ptr, memory, aligned_base, aligned_length, buf};
    next_guest_range_slot = (next_guest_range_slot + 1) & (guest_range_buffers.size() - 1);
    out_offset = base - aligned_base;
    return buf;
  }

  struct DeclaredResidency {
    static constexpr size_t kCapacity = 1024;
    static constexpr size_t kMaxTracked = 512;
    static_assert((kCapacity & (kCapacity - 1)) == 0, "Capacity must be power of two");

    struct Entry {
      void* resource_ptr = nullptr;
      MTLResourceUsage usage = 0;
      MTLRenderStages stages = 0;
    };

    struct TestResult {
      bool already_covered = false;
      bool saturated = false;
      MTLResourceUsage declare_usage = 0;
      MTLRenderStages declare_stages = 0;
    };

    std::array<Entry, kCapacity> table{};
    size_t count = 0;
    size_t saturation_count = 0;

    void Reset() {
      table.fill(Entry{});
      count = 0;
      saturation_count = 0;
    }

    static inline size_t HashPtr(void* ptr) noexcept {
      uintptr_t u = reinterpret_cast<uintptr_t>(ptr);
      return static_cast<size_t>((static_cast<uint32_t>(u >> 4) * 0x9e3779b9u) & (kCapacity - 1));
    }

    TestResult TestAndRecord(id<MTLResource> res, MTLResourceUsage usage, MTLRenderStages stages) {
      if (!res) return {true, false, 0, 0};
      void* ptr = (__bridge void*)res;
      size_t idx = HashPtr(ptr);

      for (size_t probe = 0; probe < kCapacity; ++probe) {
        Entry& e = table[idx];
        if (!e.resource_ptr) {
          if (count >= kMaxTracked) {
            ++saturation_count;
            return {false, true, usage, stages};
          }
          e.resource_ptr = ptr;
          e.usage = usage;
          e.stages = stages;
          ++count;
          return {false, false, usage, stages};
        }
        if (e.resource_ptr == ptr) {
          if ((e.usage & usage) == usage && (e.stages & stages) == stages) {
            return {true, false, 0, 0};
          }
          e.usage |= usage;
          e.stages |= stages;
          return {false, false, e.usage, e.stages};
        }
        idx = (idx + 1) & (kCapacity - 1);
      }
      ++saturation_count;
      return {false, true, usage, stages};
    }

    bool IsCovered(id<MTLResource> res, MTLResourceUsage usage, MTLRenderStages stages) const {
      if (!res) return true;
      void* ptr = (__bridge void*)res;
      size_t idx = HashPtr(ptr);
      for (size_t probe = 0; probe < kCapacity; ++probe) {
        const Entry& e = table[idx];
        if (!e.resource_ptr) return false;
        if (e.resource_ptr == ptr) {
          return (e.usage & usage) == usage && (e.stages & stages) == stages;
        }
        idx = (idx + 1) & (kCapacity - 1);
      }
      return false;
    }

    void Record(id<MTLResource> res, MTLResourceUsage usage, MTLRenderStages stages) {
      TestAndRecord(res, usage, stages);
    }
  };

  struct FrameSettings {
    bool upscale_audit_enabled = false;
    bool texture_dump_dir_empty = true;
    bool hd_pack_sync = false;
    bool private_guest_textures = true;
    bool trust_dxt_write_watch = true;
    bool vertex_write_watch_shadow = false;
    bool vertex_write_watch_fast_path = false;
    bool direct_state_cache = false;

    bool VertexWriteWatchEnabled() const {
      return vertex_write_watch_shadow || vertex_write_watch_fast_path;
    }
    bool r8_upscale = true;
    bool memory_optimizations = false;
    bool half_pixel_offset = true;
    bool capture_gameplay_frame = false;
    uint32_t anisotropy = 16;
  };
  FrameSettings frame_settings;

  struct EncoderState {
    // State caches own these objects for the life of the process.
    __unsafe_unretained id<MTLRenderPipelineState> pipeline = nil;
    __unsafe_unretained id<MTLDepthStencilState> dss = nil;
    bool has_dss = false;
    uint32_t stencil_ref_front = UINT32_MAX;
    uint32_t stencil_ref_back = UINT32_MAX;
    MTLViewport viewport{};
    bool has_viewport = false;
    MTLScissorRect scissor{};
    bool has_scissor = false;
    MTLWinding winding = MTLWindingClockwise;
    bool has_winding = false;
    MTLCullMode cull_mode = MTLCullModeNone;
    bool has_cull_mode = false;
    struct BlendColor { float r, g, b, a; } blend_color{};
    bool has_blend_color = false;
    struct DepthBias { float bias, slope, clamp; } depth_bias{};
    bool has_depth_bias = false;
    MTLTriangleFillMode fill_mode = MTLTriangleFillModeFill;
    bool has_fill_mode = false;
    id<MTLBuffer> bound_root = nil;
    size_t bound_root_offset = SIZE_MAX;
    // The active submission owns the vertex buffer.
    __unsafe_unretained id<MTLBuffer> bound_views = nil;
    id<MTLBuffer> bound_samplers = nil;
    bool has_base_resources = false;
    id<MTLBuffer> bound_base_shared = nil;
    id<MTLBuffer> bound_base_constants = nil;
    size_t bound_views_offset = SIZE_MAX;
    size_t bound_samplers_offset = SIZE_MAX;

    std::array<const void*, 32> bound_ps_textures{}, bound_vs_textures{};
    std::array<const void*, 16> bound_ps_samplers{}, bound_vs_samplers{};
    alignas(16) std::array<uint8_t, 336> bound_vs_sys{}, bound_ps_sys{};
    bool has_vs_sys = false, has_ps_sys = false;
    std::array<uint8_t, 4096> bound_vfb{}, bound_pfb{};
    size_t bound_vfb_size = 0, bound_pfb_size = 0;
    std::array<uint8_t, 768> bound_vs_fetches{}, bound_ps_fetches{};
    size_t bound_vs_fetches_size = 0;
    bool has_ps_fetches = false;
    std::array<uint8_t, 160> bound_vs_bl{}, bound_ps_bl{};
    bool has_vs_bl = false, has_ps_bl = false;
    uint64_t vs_dirty_blocks = ~0ULL, ps_dirty_blocks = ~0ULL;
    uint64_t bound_vfb_vh = 0, bound_vfb_vmod = 0, bound_pfb_ph = 0, bound_pfb_pmod = 0;
    uint32_t bound_vs_bl_gen = 0, bound_ps_bl_gen = 0, bound_ps_fetches_gen = 0;
    uint32_t vs_fetches_gen = 0, vs_fetches_slot_count = 0;
    std::array<uint8_t, 4> vs_fetches_slots{};
    std::array<size_t, 4> vs_fetches_offsets{};
    uint64_t pso_vh = 0, pso_ph = 0, pso_vmod = 0, pso_pmod = 0;
    uint32_t pso_state_gen = 0, pso_color_fmt = 0, pso_depth_fmt = 0, pso_sample_count = 0,
             pso_render_scale = 0, pso_flags = 0;
    uint32_t dss_state_gen = 0;
    bool has_raster_state = false;
    uint32_t raster_state_gen = 0, raster_render_scale = 0;
    alignas(16) std::array<uint8_t, 336> cached_base_sys{};
    bool has_base_sys = false;
    uint32_t base_sys_gen = 0, base_sys_vp_gen = 0, base_sys_prim = 0, base_sys_scaled_mask = 0,
             base_sys_render_scale = 0, base_sys_bound_w = 0, base_sys_bound_h = 0;
    uint64_t base_sys_tiled_key = 0;
    bool base_sys_pixel_writes_depth = false, base_sys_half_pixel_offset = false;
    bool vs_sys_from_base = false;
    uint32_t ps_sys_fetch_all_gen = 0, ps_sys_bilinear_mask = 0, ps_sys_forced_aniso = 0;
    uint64_t ps_sys_ph = 0, ps_sys_pmod = 0;
    bool ps_sys_base_matched = false;

    void Reset() {
      pipeline = nil;
      dss = nil;
      has_dss = false;
      stencil_ref_front = UINT32_MAX;
      stencil_ref_back = UINT32_MAX;
      has_viewport = false;
      has_scissor = false;
      has_winding = false;
      has_cull_mode = false;
      has_blend_color = false;
      bound_ps_textures.fill(nullptr);
      bound_vs_textures.fill(nullptr);
      bound_ps_samplers.fill(nullptr);
      bound_vs_samplers.fill(nullptr);
      has_vs_sys = has_ps_sys = false;
      has_base_sys = false;
      base_sys_gen = base_sys_vp_gen = base_sys_prim = base_sys_scaled_mask = 0;
      base_sys_render_scale = base_sys_bound_w = base_sys_bound_h = 0;
      base_sys_tiled_key = 0;
      base_sys_pixel_writes_depth = base_sys_half_pixel_offset = false;
      vs_sys_from_base = false;
      ps_sys_fetch_all_gen = ps_sys_bilinear_mask = ps_sys_forced_aniso = 0;
      ps_sys_ph = ps_sys_pmod = 0;
      ps_sys_base_matched = false;
      bound_vfb_size = 0;
      bound_pfb_size = 0;
      bound_vs_fetches_size = 0;
      has_ps_fetches = false;
      has_vs_bl = has_ps_bl = false;
      vs_dirty_blocks = ~0ULL;
      ps_dirty_blocks = ~0ULL;
      bound_vfb_vh = bound_vfb_vmod = bound_pfb_ph = bound_pfb_pmod = 0;
      bound_vs_bl_gen = bound_ps_bl_gen = bound_ps_fetches_gen = 0;
      vs_fetches_gen = vs_fetches_slot_count = 0;
      pso_vh = pso_ph = pso_vmod = pso_pmod = 0;
      pso_state_gen = pso_color_fmt = pso_depth_fmt = pso_sample_count = pso_render_scale = pso_flags = 0;
      dss_state_gen = 0;
      has_raster_state = false;
      raster_state_gen = raster_render_scale = 0;
      has_depth_bias = false;
      has_fill_mode = false;
      bound_root = nil;
      bound_root_offset = SIZE_MAX;
      bound_views = nil;
      bound_samplers = nil;
      has_base_resources = false;
      bound_base_shared = nil;
      bound_base_constants = nil;
      bound_views_offset = SIZE_MAX;
      bound_samplers_offset = SIZE_MAX;
    }
  };

  EncoderState encoder_state;

  bool temporal_enabled = false;
  bool temporal_prev_had_depth = false;
  uint32_t temporal_target_w = 0;
  uint32_t temporal_target_h = 0;
  float temporal_jitter_x = 0.0f;
  float temporal_jitter_y = 0.0f;
  id<MTLTexture> temporal_depth = nil;
  bool temporal_depth_reversed = false;
  struct TemporalMatrixCandidate {
    float m[16] = {};
    uint32_t count = 0;
  };
  std::array<TemporalMatrixCandidate, 16> temporal_vp_candidates{};
  size_t temporal_vp_count = 0;
  bool had_planar_video_draw = false;

  void ResetTemporalFrame(bool enabled, bool prev_had_depth, uint32_t w, uint32_t h, float jx, float jy) {
    temporal_enabled = enabled;
    temporal_prev_had_depth = prev_had_depth;
    temporal_target_w = w;
    temporal_target_h = h;
    temporal_jitter_x = jx;
    temporal_jitter_y = jy;
    temporal_depth = nil;
    temporal_depth_reversed = false;
    temporal_vp_count = 0;
    had_planar_video_draw = false;
  }

  void RecordTemporalVpCandidate(const float m[16]) {
    for (size_t i = 0; i < temporal_vp_count; ++i) {
      if (std::memcmp(temporal_vp_candidates[i].m, m, 64) == 0) {
        ++temporal_vp_candidates[i].count;
        return;
      }
    }
    if (temporal_vp_count < temporal_vp_candidates.size()) {
      std::memcpy(temporal_vp_candidates[temporal_vp_count].m, m, 64);
      temporal_vp_candidates[temporal_vp_count].count = 1;
      ++temporal_vp_count;
    }
  }

  bool BestTemporalVp(float out[16]) const {
    size_t best = SIZE_MAX;
    uint32_t best_count = 0;
    for (size_t i = 0; i < temporal_vp_count; ++i) {
      if (temporal_vp_candidates[i].count > best_count) {
        best_count = temporal_vp_candidates[i].count;
        best = i;
      }
    }
    if (best == SIZE_MAX || best_count < 2) return false;
    std::memcpy(out, temporal_vp_candidates[best].m, 64);
    return true;
  }

  static constexpr size_t kFrames=4;
  static constexpr size_t kMaxAsyncInFlight=2;
  static constexpr size_t kIndexRingBytes = 16u << 20;
  static constexpr size_t kConstantRingBytes = 32u << 20;
  static constexpr size_t kStaticVbSlabBytes = 64u << 20;
  static constexpr size_t kStaticIndexSlabBytes = 16u << 20;
  size_t constant_ring_bytes = kConstantRingBytes;
  std::array<id<MTLCommandBuffer>,kFrames> pending{};
  std::array<uint64_t,kFrames> pending_batch_ids{};
  std::array<id<MTLBuffer>,kFrames> vertices{};
  std::array<uint8_t*,kFrames> vertices_contents{};
  size_t vertex_offset=0;
  id<MTLBuffer> static_vb_slab = nil;
  uint8_t* static_vb_contents = nullptr;
  size_t static_vb_offset = 0;
  uint64_t static_vb_gen = 1;
  bool static_vb_needs_reset = false;
  struct StaticVbEntry {
    uint64_t key = 0;
    size_t offset = 0;
    uint64_t watch_epoch = 0;
    uint64_t gen = 0;
  };
  std::array<StaticVbEntry, 4096> static_vb_entries{};
  StaticVbEntry* FindStaticVb(uint64_t key) {
    const size_t mask = static_vb_entries.size() - 1;
    const uint64_t mixed = (key ^ (key >> 33)) * 0xff51afd7ed558ccdull;
    size_t slot = (mixed ^ (mixed >> 33)) & mask;
    for (size_t probe = 0; probe < 8; ++probe, slot = (slot + 1) & mask) {
      auto& entry = static_vb_entries[slot];
      if (entry.gen != static_vb_gen || entry.key == key) return &entry;
    }
    return nullptr;
  }
  id<MTLBuffer> static_index_slab = nil;
  uint8_t* static_index_contents = nullptr;
  size_t static_index_offset = 0;
  uint64_t static_index_gen = 1;
  bool static_index_needs_reset = false;
  struct StaticIndexEntry {
    uint64_t key = 0;
    size_t offset = 0;
    uint64_t watch_epoch = 0;
    uint64_t gen = 0;
  };
  std::array<StaticIndexEntry, 4096> static_index_entries{};
  StaticIndexEntry* FindStaticIndex(uint64_t key) {
    const size_t mask = static_index_entries.size() - 1;
    const uint64_t mixed = (key ^ (key >> 33)) * 0xff51afd7ed558ccdull;
    size_t slot = (mixed ^ (mixed >> 33)) & mask;
    for (size_t probe = 0; probe < 8; ++probe, slot = (slot + 1) & mask) {
      auto& entry = static_index_entries[slot];
      if (entry.gen != static_index_gen || entry.key == key) return &entry;
    }
    return nullptr;
  }
  void ResetStaticSlabs() {
    static_vb_offset = 0;
    ++static_vb_gen;
    static_vb_needs_reset = false;
    static_index_offset = 0;
    ++static_index_gen;
    static_index_needs_reset = false;
    vertex_watch.ResetDynamicCounts();
  }
  struct VertexUploadEntry {
    uint64_t key = 0;
    size_t offset = 0;
    uint64_t watch_epoch = 0;
    uint64_t generation = 0;
  };
  std::array<VertexUploadEntry, 1024> vertex_upload_offsets{};
  uint64_t vertex_upload_gen = 1;
  VertexWriteWatch vertex_watch;

  void InvalidateVertexWatch(uint32_t address, uint32_t size) {
    vertex_watch.Invalidate(address, size);
  }

  VertexUploadEntry* FindVertexUpload(uint64_t key) {
    const size_t mask = vertex_upload_offsets.size() - 1;
    const uint64_t mixed = (key ^ (key >> 33)) * 0xff51afd7ed558ccdull;
    size_t slot = (mixed ^ (mixed >> 33)) & mask;
    // Bound probing when a busy batch overfills the table. A miss only costs a copy.
    for (size_t probe = 0; probe < 8; ++probe, slot = (slot + 1) & mask) {
      auto& entry = vertex_upload_offsets[slot];
      if (entry.generation != vertex_upload_gen || entry.key == key) return &entry;
    }
    return nullptr;
  }
  std::array<id<MTLBuffer>,kFrames> indices{};
  std::array<uint8_t*,kFrames> indices_contents{};
  std::array<size_t,kFrames> indices_lengths{};
  size_t index_offset=0;
  std::array<id<MTLBuffer>,kFrames> constants{};
  size_t constant_offset=0;
  dispatch_semaphore_t in_flight=dispatch_semaphore_create(kFrames);

  struct ConstantSlice {
    id<MTLBuffer> buffer = nil;
    size_t offset = 0;
    uint8_t* cpu = nullptr;
    uint64_t gpu = 0;
  };
  ConstantSlice AllocConstants(id<MTLDevice> d, size_t bytes, size_t align = 256) {
    auto& ring = constants[batch_id % kFrames];
    if (!ring) ring = [d newBufferWithLength:constant_ring_bytes options:MTLResourceStorageModeShared];
    const size_t start = (constant_offset + (align - 1)) & ~(align - 1);
    if (ring && start + bytes <= ring.length) {
      constant_offset = start + bytes;
      return {ring, start, static_cast<uint8_t*>(ring.contents) + start, ring.gpuAddress + start};
    }
    if (timing::active) ++timing::active->counters.constant_ring_overflows;
    auto overflow = [d newBufferWithLength:bytes options:MTLResourceStorageModeShared];
    if (!overflow) return {};
    return {overflow, 0, static_cast<uint8_t*>(overflow.contents), overflow.gpuAddress};
  }
  void EndCompute() {
    if(compute_encoder)[compute_encoder endEncoding];
    compute_encoder=nil;
  }
  void EndRender(bool discard_depth = false, bool discard_stencil = false, bool discard_color = false) {
    if(render_encoder){
      if(current_render_target){
        [render_encoder setColorStoreAction:discard_color ? MTLStoreActionDontCare : MTLStoreActionStore atIndex:0];
      }
      if(current_depth_target){
        // Preserve both aspects unless the caller is about to clear the entire aspect.
        [render_encoder setDepthStoreAction:discard_depth ? MTLStoreActionDontCare : MTLStoreActionStore];
        [render_encoder setStencilStoreAction:discard_stencil ? MTLStoreActionDontCare : MTLStoreActionStore];
        if (timing::active) {
          timing::active->counters.depth_stores_discarded += discard_depth;
          timing::active->counters.stencil_stores_discarded += discard_stencil;
        }
      }
      [render_encoder endEncoding];
    }
    render_encoder=nil;current_render_target=nil;current_depth_target=nil;
    encoder_state.Reset();
  }
  bool RetirePendingSlot(size_t slot_index, std::string& error) {
    auto& old = pending[slot_index];
    if (!old) return true;
    timing::Scope wait(timing::PrepareSlotWait);
    [old waitUntilCompleted];
    wait.Stop();
    if (old.status != MTLCommandBufferStatusCompleted) {
      error = "Metal asynchronous batch failed: " +
              std::string(old.error.localizedDescription.UTF8String ?: "unknown");
      return false;
    }
    timing::Gpu(old.GPUStartTime, old.GPUEndTime);
    old = nil;
    const uint64_t completed_batch = pending_batch_ids[slot_index];
    pending_batch_ids[slot_index] = 0;
    if (completed_batch != 0 && !guest_writes.empty()) {
      std::erase_if(guest_writes, [completed_batch](const GuestWriteRange& r) {
        return r.batch <= completed_batch;
      });
    }
    return true;
  }
  bool Prepare(std::string& error) {
    // Bound in-flight executor batches to kMaxAsyncInFlight (2) while keeping
    // kFrames (4) staging banks so presentation buffers never queue behind 4 frames.
    const size_t throttled_slot = (batch_id + kFrames - kMaxAsyncInFlight) % kFrames;
    if (!RetirePendingSlot(throttled_slot, error)) return false;
    const size_t reuse_slot = batch_id % kFrames;
    if (reuse_slot != throttled_slot && !RetirePendingSlot(reuse_slot, error)) return false;
    return true;
  }
  std::vector<std::function<void(bool, uint32_t)>> pending_completions;
  uint32_t pending_max_retirement_seq = 0;
  std::atomic<uint32_t> async_in_flight{0};
  void AttachCompletion(std::function<void(bool, uint32_t)> fn, uint32_t retirement_seq = 0) {
    if (fn) pending_completions.push_back(std::move(fn));
    if (retirement_seq != 0) pending_max_retirement_seq = retirement_seq;
  }
  bool HasPendingCompletions() const { return !pending_completions.empty(); }

  bool Flush(std::string& error,bool async=false,
             std::function<void(bool ok, uint32_t status)> on_complete={},
             uint32_t retirement_seq = 0) {
    EndRender();
    EndCompute();
    const uint32_t flushed_seq = retirement_seq ? retirement_seq : pending_max_retirement_seq;
    pending_max_retirement_seq = 0;
    if(!command){
      CommitPrePassUploads(!async);
      auto pending_list = std::move(pending_completions);
      pending_completions.clear();
      if (flushed_seq != 0) RecordCommittedRetirementSeq(flushed_seq);
      for (auto& fn : pending_list) {
        if (fn) fn(true, static_cast<uint32_t>(MTLCommandBufferStatusCompleted));
      }
      if(on_complete) on_complete(true, static_cast<uint32_t>(MTLCommandBufferStatusCompleted));
      return true;
    }
    auto submitted=command;command=nil;queue=nil;
    auto completions = std::make_shared<std::vector<std::function<void(bool, uint32_t)>>>(
        std::move(pending_completions));
    pending_completions.clear();
    if (on_complete) completions->push_back(std::move(on_complete));
    auto census = MetalGpuCensus::GetGlobalInstance();
    std::shared_ptr<GpuSubmissionRecord> record = nullptr;
    if (census && census->IsEnabled()) {
      record = census->AllocateSubmissionRecord(MetalGpuCensus::encoding_frame_id, 0, false, 0);
      if ([submitted respondsToSelector:@selector(setLabel:)]) {
        submitted.label = @"GuestExecutor";
      }
    }
    if(async){
      if(timing::active)++timing::active->flushes_async;
      {
        timing::Scope sem_wait(timing::FlushSemaphoreWait);
        dispatch_semaphore_wait(in_flight,DISPATCH_TIME_FOREVER);
      }
      auto semaphore=in_flight;
      timing::RecordAsyncInFlight(async_in_flight.fetch_add(1, std::memory_order_relaxed)+1);
      auto* in_flight_counter = &async_in_flight;
      [submitted addCompletedHandler:^(id<MTLCommandBuffer> completed_cb){
        const bool ok = (completed_cb.status == MTLCommandBufferStatusCompleted);
        if (record) {
          uint64_t start_ns = 0, end_ns = 0;
          if (ok) {
            const CFTimeInterval start_s = completed_cb.GPUStartTime;
            const CFTimeInterval end_s = completed_cb.GPUEndTime;
            if (start_s > 0.0) start_ns = static_cast<uint64_t>(start_s * 1e9);
            if (end_s > 0.0) end_ns = static_cast<uint64_t>(end_s * 1e9);
          }
          auto global_census = MetalGpuCensus::GetGlobalInstance();
          if (global_census && global_census->IsEnabled()) {
            global_census->OnSubmissionCompleted(record, start_ns, end_ns, static_cast<uint32_t>(completed_cb.status));
          }
        }
        for (auto& fn : *completions) {
          if (fn) fn(ok, static_cast<uint32_t>(completed_cb.status));
        }
        // The idle retirement path must not overtake a callback still
        // publishing the preceding submission's ordered guest writes.
        in_flight_counter->fetch_sub(1, std::memory_order_release);
        dispatch_semaphore_signal(semaphore);
      }];
      CommitPrePassUploads(false);
      pending_batch_ids[batch_id % kFrames] = batch_id;
      pending[batch_id%kFrames]=submitted;[submitted commit];
      if (flushed_seq != 0) RecordCommittedRetirementSeq(flushed_seq);
      ++batch_id;vertex_offset=0;++vertex_upload_gen;++texture_fetch_generation;index_offset=0;constant_offset=0;return true;
    }
    if(timing::active)++timing::active->flushes_sync;
    timing::Scope wait(timing::GpuWait);
    CommitPrePassUploads(false);
    [submitted commit];
    if (flushed_seq != 0) RecordCommittedRetirementSeq(flushed_seq);
    [submitted waitUntilCompleted];wait.Stop();
    if(submitted.status!=MTLCommandBufferStatusCompleted){
      error="Metal batched execution failed: "+std::string(submitted.error.localizedDescription.UTF8String?:"unknown");
      for (auto& fn : *completions) {
        if (fn) fn(false, static_cast<uint32_t>(submitted.status));
      }
      return false;
    }
    timing::Gpu(submitted.GPUStartTime,submitted.GPUEndTime);
    if (record) {
      uint64_t start_ns = 0, end_ns = 0;
      const CFTimeInterval start_s = submitted.GPUStartTime;
      const CFTimeInterval end_s = submitted.GPUEndTime;
      if (start_s > 0.0) start_ns = static_cast<uint64_t>(start_s * 1e9);
      if (end_s > 0.0) end_ns = static_cast<uint64_t>(end_s * 1e9);
      census->OnSubmissionCompleted(record, start_ns, end_ns, static_cast<uint32_t>(submitted.status));
    }
    guest_writes.clear(); // This queue's older submissions are also complete.
    pending_batch_ids.fill(0);
    ++batch_id;vertex_offset=0;++vertex_upload_gen;++texture_fetch_generation;index_offset=0;constant_offset=0;
    for (auto& fn : *completions) {
      if (fn) fn(true, static_cast<uint32_t>(submitted.status));
    }
    return true;
  }
  bool Drain(std::string& error) {
    bool ok=Flush(error);
    for (size_t i = 0; i < kFrames; ++i) {
      auto& old = pending[(batch_id + i) % kFrames];
      if (old) {
        timing::Scope wait(timing::GpuWait);
        [old waitUntilCompleted];
        wait.Stop();
        if (old.status != MTLCommandBufferStatusCompleted) {
          ok = false;
          if (error.empty()) error = "Metal asynchronous batch failed";
        } else {
          timing::Gpu(old.GPUStartTime, old.GPUEndTime);
        }
        old = nil;
      }
    }
    if(ok){guest_writes.clear();pending_batch_ids.fill(0);}
    return ok;
  }
};
inline thread_local SubmissionBatch* active_submission=nullptr;
struct SubmissionScope {
  SubmissionBatch* previous;
  explicit SubmissionScope(SubmissionBatch* batch):previous(active_submission){active_submission=batch;}
  ~SubmissionScope(){active_submission=previous;}
};
inline id<MTLCommandBuffer> BatchCommand(id<MTLCommandQueue> queue,bool keep_render=false,bool keep_compute=false){
  if(!active_submission)return [queue commandBuffer];
  if(!keep_render)active_submission->EndRender();
  if(!keep_compute)active_submission->EndCompute();
  if(active_submission->command && active_submission->queue!=queue)return nil;
  if(!active_submission->command){active_submission->queue=queue;active_submission->command=[queue commandBuffer];}
  return active_submission->command;
}
inline bool FinishBatchCommand(id<MTLCommandBuffer> command,std::string& error,bool defer=false){
  if(!command){error="Metal command allocation or batch queue mismatch";return false;}
  if(active_submission && command==active_submission->command){
    return defer || active_submission->Flush(error);
  }
  timing::Scope wait(timing::GpuWait);
  if(timing::active)++timing::active->flushes_sync;
  if(active_submission)active_submission->CommitPrePassUploads(false);
  [command commit];[command waitUntilCompleted];wait.Stop();
  if(command.status!=MTLCommandBufferStatusCompleted){error="Metal command failed";return false;}
  timing::Gpu(command.GPUStartTime,command.GPUEndTime);return true;
}
}
