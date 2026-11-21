#pragma once

#include <atomic>
#include <cstddef>
#include <cstdint>
#include <memory>
#include <mutex>
#include <vector>
#include <string>

#ifdef __OBJC__
#import <Metal/Metal.h>
#endif

namespace cosmic::metal {

inline constexpr size_t kMaxTrackedCensusFrames = 256;
inline constexpr size_t kMaxEncodersPerFrame = 128;
inline constexpr size_t kMaxResolvesPerFrame = 128;
inline constexpr size_t kMaxCompletedSubmissions = 512;
inline constexpr size_t kMaxTrackedResourceGenerations = 256;

enum class EncoderKind : uint8_t {
  kRender = 0,
  kCompute = 1,
  kBlit = 2,
};

enum class EncoderRole : uint8_t {
  kDrawAttachmentGroup = 0,
  kClear = 1,
  kColorResolve = 2,
  kDepthResolve = 3,
  kLogicalCrop = 4,
  kPresentationDecodeCompose = 5,
};

enum class EncoderBreakReason : uint8_t {
  kInitialEncoder = 0,
  kChangedAttachments = 1,
  kComputeResolve = 2,
  kPartialClear = 3,
  kFullClear = 4,
  kCrop = 5,
  kSubmission = 6,
  kOther = 7,
};

enum class ClearEligibility : uint8_t {
  kNone = 0,
  kFullAttachment = 1,
  kPartialRect = 2,
  kAspectSubset = 3,
};

enum class ResourceNextUse : uint8_t {
  kUnknown = 0,
  kShaderSampled = 1,
  kRenderTargetAlias = 2,
  kCpuRead = 3,
  kOverwrittenBeforeRead = 4,
  kEndOfFrame = 5,
};

struct AttachmentSignature {
  uint32_t width = 0;
  uint32_t height = 0;
  uint32_t color_pixel_format = 0;
  uint32_t depth_pixel_format = 0;
  uint8_t sample_count = 1;
  uint8_t color_load_action = 0;
  uint8_t color_store_action = 0;
  uint8_t depth_load_action = 0;
  uint8_t depth_store_action = 0;
  uint8_t stencil_load_action = 0;
  uint8_t stencil_store_action = 0;
  uint8_t color_target_mask = 0;
};

struct EncoderRecord {
  uint32_t encoder_index = 0;
  EncoderKind kind = EncoderKind::kRender;
  EncoderRole role = EncoderRole::kDrawAttachmentGroup;
  EncoderBreakReason break_reason = EncoderBreakReason::kInitialEncoder;
  ClearEligibility clear_eligibility = ClearEligibility::kNone;
  AttachmentSignature target{};
  uint32_t draw_or_dispatch_count = 0;
};

struct ResolveSignatureKey {
  uint64_t source_resource_id = 0;
  uint64_t source_generation = 0;
  uint32_t src_x = 0;
  uint32_t src_y = 0;
  uint32_t src_width = 0;
  uint32_t src_height = 0;
  uint32_t sample_selection_mask = 0;
  uint32_t output_format = 0;
  uint32_t endian_swap = 0;
  uint32_t dest_guest_addr = 0;
  uint64_t dest_texture_id = 0;
  uint32_t dst_x = 0;
  uint32_t dst_y = 0;
  uint32_t dst_width = 0;
  uint32_t dst_height = 0;
  bool has_copy_clear = false;

  bool operator==(const ResolveSignatureKey& o) const noexcept {
    return source_resource_id == o.source_resource_id &&
           source_generation == o.source_generation &&
           src_x == o.src_x && src_y == o.src_y &&
           src_width == o.src_width && src_height == o.src_height &&
           sample_selection_mask == o.sample_selection_mask &&
           output_format == o.output_format &&
           endian_swap == o.endian_swap &&
           dest_guest_addr == o.dest_guest_addr &&
           dest_texture_id == o.dest_texture_id &&
           dst_x == o.dst_x && dst_y == o.dst_y &&
           dst_width == o.dst_width && dst_height == o.dst_height &&
           has_copy_clear == o.has_copy_clear;
  }
};

struct ResolveCensusRecord {
  ResolveSignatureKey key{};
  uint64_t dest_generation_before = 0;
  uint64_t dest_generation_after = 0;
  uint64_t pixel_count = 0;
  uint64_t logical_texture_bytes_written = 0;
  uint64_t logical_ram_bytes_written = 0;
  ResourceNextUse next_use = ResourceNextUse::kUnknown;
  bool redundant_candidate = false;
};

struct GpuSubmissionRecord {
  uint64_t submission_id = 0;
  uint64_t guest_frame_id = 0;
  uint64_t present_id = 0;
  uint64_t session_epoch = 0;
  bool is_presentation = false;
  uint64_t cpu_submit_ns = 0;
  uint64_t gpu_start_ns = 0;
  uint64_t gpu_end_ns = 0;
  uint64_t gpu_duration_ns = 0;
  uint32_t command_buffer_status = 0;
  bool completed = false;
};

struct PresentEvent {
  enum class Stage : uint8_t { kGuestAttempt, kDrawableSubmitted, kDrawableCallback };
  Stage stage = Stage::kGuestAttempt;
  uint64_t guest_frame_id = 0;
  uint64_t present_id = 0;
  uint64_t cpu_time_ns = 0;
  uint64_t displayed_time_ns = 0;
};

struct FrameCensusSummary {
  uint64_t guest_frame_id = 0;
  uint32_t total_encoders = 0;
  uint32_t render_encoders = 0;
  uint32_t compute_encoders = 0;
  uint32_t blit_encoders = 0;
  uint32_t encoder_record_overflow = 0;

  uint32_t break_counts[8] = {0};
  uint32_t clear_eligibility_counts[4] = {0};

  uint32_t total_resolves = 0;
  uint32_t resolve_record_overflow = 0;
  uint32_t redundant_resolve_candidates = 0;
  uint64_t total_resolve_pixels = 0;
  uint64_t total_logical_texture_bytes = 0;
  uint64_t total_logical_ram_bytes = 0;

  uint32_t deferred_clears_recorded = 0;
  uint32_t deferred_clears_coalesced = 0;
  uint32_t deferred_clears_merged_into_draw = 0;
  uint32_t deferred_clears_materialized_standalone = 0;

  std::vector<EncoderRecord> encoders;
  std::vector<ResolveCensusRecord> resolves;
};

class MetalGpuCensus : public std::enable_shared_from_this<MetalGpuCensus> {
 public:
  MetalGpuCensus();
  ~MetalGpuCensus();

  MetalGpuCensus(const MetalGpuCensus&) = delete;
  MetalGpuCensus& operator=(const MetalGpuCensus&) = delete;

  void SetEnabled(bool enabled) noexcept {
    enabled_.store(enabled, std::memory_order_release);
  }
  bool IsEnabled() const noexcept {
    return enabled_.load(std::memory_order_acquire);
  }

  void Reset();

  void BeginFrame(uint64_t guest_frame_id);
  void EndFrame(uint64_t guest_frame_id);

  void RecordEncoderStart(uint64_t guest_frame_id,
                          EncoderKind kind,
                          EncoderRole role,
                          EncoderBreakReason break_reason,
                          ClearEligibility clear_eligibility,
                          const AttachmentSignature& target);
  void IncrementCurrentEncoderWork(uint64_t guest_frame_id) noexcept;

  void RecordResolve(uint64_t guest_frame_id,
                     const ResolveSignatureKey& key,
                     uint64_t pixel_count,
                     uint64_t logical_texture_bytes,
                     uint64_t logical_ram_bytes);
  void NoteResourceUse(uint64_t resource_id, ResourceNextUse use) noexcept;

  void NoteDeferredClearRecorded(uint64_t guest_frame_id) noexcept;
  void NoteDeferredClearCoalesced(uint64_t guest_frame_id) noexcept;
  void NoteDeferredClearMergedIntoDraw(uint64_t guest_frame_id) noexcept;
  void NoteDeferredClearMaterialized(uint64_t guest_frame_id) noexcept;

  std::shared_ptr<GpuSubmissionRecord> AllocateSubmissionRecord(
      uint64_t guest_frame_id,
      uint64_t present_id,
      bool is_presentation,
      uint64_t cpu_submit_ns);

  void RecordPresentAttempt(uint64_t guest_frame_id);
  void RecordDrawableOutcome(const std::shared_ptr<GpuSubmissionRecord>& record,
                             double presented_time_seconds);
  std::vector<PresentEvent> DrainPresentEvents();

  void OnSubmissionCompleted(const std::shared_ptr<GpuSubmissionRecord>& record,
                             uint64_t gpu_start_ns,
                             uint64_t gpu_end_ns,
                             uint32_t mtl_status);

#ifdef __OBJC__
  void AttachCommandBufferCompletion(
      id<MTLCommandBuffer> cmd_buf,
      const std::shared_ptr<GpuSubmissionRecord>& record,
      const char* debug_label);
  void LabelEncoder(id<MTLCommandEncoder> encoder,
                    EncoderRole role,
                    const AttachmentSignature& sig);
#endif

  std::vector<GpuSubmissionRecord> DrainCompletedSubmissions();
  std::vector<FrameCensusSummary> SnapshotFrames() const;
  size_t DroppedSubmissionCount() const noexcept {
    return dropped_submissions_.load(std::memory_order_acquire);
  }

  static std::shared_ptr<MetalGpuCensus> GetGlobalInstance();
  // Encoding-thread identity, independent of asynchronous completion callbacks.
  static inline thread_local uint64_t encoding_frame_id = 0;

 private:
  struct ResourceHistorySlot {
    uint64_t resource_id = 0;
    uint64_t generation = 0;
    uint64_t last_frame_id = 0;
    int32_t last_resolve_index = -1;
    ResolveSignatureKey last_resolve_key{};
    bool has_last_resolve = false;
  };

  FrameCensusSummary* FindActiveFrameLocked(uint64_t guest_frame_id);
  void AppendPresentEventLocked(PresentEvent event);
  ResourceHistorySlot* LookupOrEvictResourceSlotLocked(uint64_t resource_id);

  std::atomic<bool> enabled_{false};
  std::atomic<uint64_t> next_submission_id_{1};
  std::atomic<size_t> dropped_submissions_{0};
  uint64_t session_epoch_{1};

  mutable std::mutex mutex_;
  std::vector<FrameCensusSummary> frame_ring_;
  size_t frame_ring_head_ = 0;
  std::vector<GpuSubmissionRecord> completed_submissions_;
  std::vector<PresentEvent> present_events_;
  ResourceHistorySlot resource_slots_[kMaxTrackedResourceGenerations]{};
};

} // namespace cosmic::metal
