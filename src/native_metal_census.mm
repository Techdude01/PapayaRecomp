#include "native_metal_census.h"

#include <algorithm>
#include <chrono>

namespace cosmic::metal {

namespace {

const char* RolePrefix(EncoderRole role) noexcept {
  switch (role) {
    case EncoderRole::kDrawAttachmentGroup:
      return "Draw";
    case EncoderRole::kClear:
      return "Clear";
    case EncoderRole::kColorResolve:
      return "Resolve.Color";
    case EncoderRole::kDepthResolve:
      return "Resolve.Depth";
    case EncoderRole::kLogicalCrop:
      return "Crop.Blit";
    case EncoderRole::kPresentationDecodeCompose:
      return "Present.DecodeCompose";
  }
  return "Encoder";
}

}  // namespace

MetalGpuCensus::MetalGpuCensus() {
  frame_ring_.reserve(kMaxTrackedCensusFrames);
  completed_submissions_.reserve(kMaxCompletedSubmissions);
  present_events_.reserve(kMaxCompletedSubmissions);
}

MetalGpuCensus::~MetalGpuCensus() = default;

std::shared_ptr<MetalGpuCensus> MetalGpuCensus::GetGlobalInstance() {
  static std::shared_ptr<MetalGpuCensus> s_instance = std::make_shared<MetalGpuCensus>();
  return s_instance;
}

void MetalGpuCensus::Reset() {
  std::lock_guard<std::mutex> lock(mutex_);
  ++session_epoch_;
  frame_ring_.clear();
  frame_ring_.reserve(kMaxTrackedCensusFrames);
  frame_ring_head_ = 0;
  completed_submissions_.clear();
  completed_submissions_.reserve(kMaxCompletedSubmissions);
  present_events_.clear();
  for (auto& slot : resource_slots_) {
    slot = ResourceHistorySlot{};
  }
  dropped_submissions_.store(0, std::memory_order_release);
}

FrameCensusSummary* MetalGpuCensus::FindActiveFrameLocked(uint64_t guest_frame_id) {
  if (guest_frame_id == 0 && !frame_ring_.empty()) {
    return &frame_ring_.back();
  }
  for (size_t i = frame_ring_.size(); i > 0; --i) {
    auto& entry = frame_ring_[i - 1];
    if (entry.guest_frame_id == guest_frame_id) {
      return &entry;
    }
  }
  return nullptr;
}

MetalGpuCensus::ResourceHistorySlot*
MetalGpuCensus::LookupOrEvictResourceSlotLocked(uint64_t resource_id) {
  if (resource_id == 0) {
    return nullptr;
  }
  const size_t primary =
      static_cast<size_t>(resource_id % kMaxTrackedResourceGenerations);
  auto& slot = resource_slots_[primary];
  if (slot.resource_id != resource_id) {
    slot = ResourceHistorySlot{};
    slot.resource_id = resource_id;
  }
  return &slot;
}

void MetalGpuCensus::BeginFrame(uint64_t guest_frame_id) {
  if (!IsEnabled()) {
    return;
  }
  std::lock_guard<std::mutex> lock(mutex_);
  FrameCensusSummary summary{};
  summary.guest_frame_id = guest_frame_id;
  summary.encoders.reserve(32);
  summary.resolves.reserve(16);

  if (frame_ring_.size() < kMaxTrackedCensusFrames) {
    frame_ring_.push_back(std::move(summary));
  } else {
    frame_ring_[frame_ring_head_] = std::move(summary);
    frame_ring_head_ = (frame_ring_head_ + 1) % kMaxTrackedCensusFrames;
  }
}

void MetalGpuCensus::EndFrame(uint64_t guest_frame_id) {
  if (!IsEnabled()) {
    return;
  }
  std::lock_guard<std::mutex> lock(mutex_);
  auto* frame = FindActiveFrameLocked(guest_frame_id);
  if (!frame) {
    return;
  }
  for (auto& res : frame->resolves) {
    if (res.next_use == ResourceNextUse::kUnknown) {
      res.next_use = ResourceNextUse::kEndOfFrame;
    }
  }
}

void MetalGpuCensus::RecordEncoderStart(uint64_t guest_frame_id,
                                        EncoderKind kind,
                                        EncoderRole role,
                                        EncoderBreakReason break_reason,
                                        ClearEligibility clear_eligibility,
                                        const AttachmentSignature& target) {
  if (!IsEnabled()) {
    return;
  }
  std::lock_guard<std::mutex> lock(mutex_);
  auto* frame = FindActiveFrameLocked(guest_frame_id);
  if (!frame) {
    return;
  }
  const uint32_t idx = frame->total_encoders++;
  if (kind == EncoderKind::kRender) {
    frame->render_encoders++;
  } else if (kind == EncoderKind::kCompute) {
    frame->compute_encoders++;
  } else {
    frame->blit_encoders++;
  }
  frame->break_counts[static_cast<size_t>(break_reason)]++;
  frame->clear_eligibility_counts[static_cast<size_t>(clear_eligibility)]++;

  if (frame->encoders.size() < kMaxEncodersPerFrame) {
    EncoderRecord rec{};
    rec.encoder_index = idx;
    rec.kind = kind;
    rec.role = role;
    rec.break_reason = break_reason;
    rec.clear_eligibility = clear_eligibility;
    rec.target = target;
    rec.draw_or_dispatch_count = 0;
    frame->encoders.push_back(rec);
  } else {
    frame->encoder_record_overflow++;
  }
}

void MetalGpuCensus::IncrementCurrentEncoderWork(uint64_t guest_frame_id) noexcept {
  if (!IsEnabled()) {
    return;
  }
  std::lock_guard<std::mutex> lock(mutex_);
  auto* frame = FindActiveFrameLocked(guest_frame_id);
  if (frame && !frame->encoders.empty()) {
    frame->encoders.back().draw_or_dispatch_count++;
  }
}

void MetalGpuCensus::RecordResolve(uint64_t guest_frame_id,
                                   const ResolveSignatureKey& key,
                                   uint64_t pixel_count,
                                   uint64_t logical_texture_bytes,
                                   uint64_t logical_ram_bytes) {
  if (!IsEnabled()) {
    return;
  }
  std::lock_guard<std::mutex> lock(mutex_);
  auto* frame = FindActiveFrameLocked(guest_frame_id);
  if (!frame) {
    return;
  }
  frame->total_resolves++;
  frame->total_resolve_pixels += pixel_count;
  frame->total_logical_texture_bytes += logical_texture_bytes;
  frame->total_logical_ram_bytes += logical_ram_bytes;

  auto* slot = LookupOrEvictResourceSlotLocked(key.source_resource_id);
  bool is_redundant = false;
  if (slot && slot->has_last_resolve && slot->last_resolve_key == key) {
    is_redundant = true;
    frame->redundant_resolve_candidates++;
  }

  if (frame->resolves.size() < kMaxResolvesPerFrame) {
    ResolveCensusRecord rec{};
    rec.key = key;
    rec.pixel_count = pixel_count;
    rec.logical_texture_bytes_written = logical_texture_bytes;
    rec.logical_ram_bytes_written = logical_ram_bytes;
    rec.next_use = ResourceNextUse::kUnknown;
    rec.redundant_candidate = is_redundant;
    frame->resolves.push_back(rec);

    if (slot) {
      slot->has_last_resolve = true;
      slot->last_resolve_key = key;
      slot->last_resolve_index = static_cast<int32_t>(frame->resolves.size() - 1);
      slot->last_frame_id = guest_frame_id;
    }
  } else {
    frame->resolve_record_overflow++;
  }
}

void MetalGpuCensus::NoteResourceUse(uint64_t resource_id,
                                     ResourceNextUse use) noexcept {
  if (!IsEnabled() || resource_id == 0) {
    return;
  }
  std::lock_guard<std::mutex> lock(mutex_);
  auto* slot = LookupOrEvictResourceSlotLocked(resource_id);
  if (slot && slot->has_last_resolve) {
    auto* frame = FindActiveFrameLocked(slot->last_frame_id);
    if (frame && slot->last_resolve_index >= 0 &&
        static_cast<size_t>(slot->last_resolve_index) < frame->resolves.size()) {
      auto& rec = frame->resolves[static_cast<size_t>(slot->last_resolve_index)];
      if (rec.next_use == ResourceNextUse::kUnknown) {
        rec.next_use = use;
      }
    }
  }
}

void MetalGpuCensus::NoteDeferredClearRecorded(uint64_t guest_frame_id) noexcept {
  if (!IsEnabled()) return;
  std::lock_guard<std::mutex> lock(mutex_);
  if (auto* frame = FindActiveFrameLocked(guest_frame_id)) {
    frame->deferred_clears_recorded++;
  }
}

void MetalGpuCensus::NoteDeferredClearCoalesced(uint64_t guest_frame_id) noexcept {
  if (!IsEnabled()) return;
  std::lock_guard<std::mutex> lock(mutex_);
  if (auto* frame = FindActiveFrameLocked(guest_frame_id)) {
    frame->deferred_clears_coalesced++;
  }
}

void MetalGpuCensus::NoteDeferredClearMergedIntoDraw(uint64_t guest_frame_id) noexcept {
  if (!IsEnabled()) return;
  std::lock_guard<std::mutex> lock(mutex_);
  if (auto* frame = FindActiveFrameLocked(guest_frame_id)) {
    frame->deferred_clears_merged_into_draw++;
  }
}

void MetalGpuCensus::NoteDeferredClearMaterialized(uint64_t guest_frame_id) noexcept {
  if (!IsEnabled()) return;
  std::lock_guard<std::mutex> lock(mutex_);
  if (auto* frame = FindActiveFrameLocked(guest_frame_id)) {
    frame->deferred_clears_materialized_standalone++;
  }
}

std::shared_ptr<GpuSubmissionRecord> MetalGpuCensus::AllocateSubmissionRecord(
    uint64_t guest_frame_id,
    uint64_t present_id,
    bool is_presentation,
    uint64_t cpu_submit_ns) {
  auto record = std::make_shared<GpuSubmissionRecord>();
  record->submission_id = next_submission_id_.fetch_add(1, std::memory_order_relaxed);
  record->guest_frame_id = guest_frame_id;
  record->present_id = present_id;
  record->is_presentation = is_presentation;
  if (!cpu_submit_ns)
    cpu_submit_ns = uint64_t(std::chrono::duration_cast<std::chrono::nanoseconds>(
        std::chrono::steady_clock::now().time_since_epoch()).count());
  record->cpu_submit_ns = cpu_submit_ns;
  {
    std::lock_guard<std::mutex> lock(mutex_);
    record->session_epoch = session_epoch_;
    if (is_presentation && guest_frame_id != UINT64_MAX)
      AppendPresentEventLocked({PresentEvent::Stage::kDrawableSubmitted,
                                guest_frame_id, present_id, cpu_submit_ns, 0});
  }
  return record;
}

void MetalGpuCensus::RecordPresentAttempt(uint64_t guest_frame_id) {
  std::lock_guard<std::mutex> lock(mutex_);
  const auto ns = std::chrono::duration_cast<std::chrono::nanoseconds>(
      std::chrono::steady_clock::now().time_since_epoch()).count();
  AppendPresentEventLocked({PresentEvent::Stage::kGuestAttempt, guest_frame_id, 0, uint64_t(ns), 0});
}

void MetalGpuCensus::RecordDrawableOutcome(const std::shared_ptr<GpuSubmissionRecord>& record,
                                          double presented_time_seconds) {
  std::lock_guard<std::mutex> lock(mutex_);
  if (record->session_epoch != session_epoch_ || record->guest_frame_id == UINT64_MAX) return;
  const uint64_t displayed_ns = presented_time_seconds > 0.0
      ? uint64_t(presented_time_seconds * 1e9) : 0;
  AppendPresentEventLocked({PresentEvent::Stage::kDrawableCallback, record->guest_frame_id,
                            record->present_id, 0, displayed_ns});
}

void MetalGpuCensus::AppendPresentEventLocked(PresentEvent event) {
  if (present_events_.size() < kMaxCompletedSubmissions)
    present_events_.push_back(event);
  else
    dropped_submissions_.fetch_add(1, std::memory_order_relaxed);
}

std::vector<PresentEvent> MetalGpuCensus::DrainPresentEvents() {
  std::lock_guard<std::mutex> lock(mutex_);
  std::vector<PresentEvent> events;
  events.swap(present_events_);
  present_events_.reserve(kMaxCompletedSubmissions);
  return events;
}

void MetalGpuCensus::OnSubmissionCompleted(
    const std::shared_ptr<GpuSubmissionRecord>& record,
    uint64_t gpu_start_ns,
    uint64_t gpu_end_ns,
    uint32_t mtl_status) {
  if (!record) {
    return;
  }
  std::lock_guard<std::mutex> lock(mutex_);
  if (record->session_epoch != session_epoch_) {
    return;  // Drop stale callback from prior session epoch after Reset.
  }
  record->gpu_start_ns = gpu_start_ns;
  record->gpu_end_ns = gpu_end_ns;
  if (gpu_end_ns >= gpu_start_ns && gpu_start_ns > 0) {
    record->gpu_duration_ns = gpu_end_ns - gpu_start_ns;
  }
  record->command_buffer_status = mtl_status;
  record->completed = true;

  if (completed_submissions_.size() < kMaxCompletedSubmissions) {
    completed_submissions_.push_back(*record);
  } else {
    dropped_submissions_.fetch_add(1, std::memory_order_relaxed);
  }
}

#ifdef __OBJC__
void MetalGpuCensus::AttachCommandBufferCompletion(
    id<MTLCommandBuffer> cmd_buf,
    const std::shared_ptr<GpuSubmissionRecord>& record,
    const char* debug_label) {
  if (!cmd_buf || !record) {
    return;
  }
  if (debug_label && [cmd_buf respondsToSelector:@selector(setLabel:)]) {
    cmd_buf.label = [NSString stringWithUTF8String:debug_label];
  }
  std::weak_ptr<MetalGpuCensus> weak_self = weak_from_this();
  [cmd_buf addCompletedHandler:^(id<MTLCommandBuffer> completed_cb) {
    uint64_t start_ns = 0;
    uint64_t end_ns = 0;
    if (completed_cb.status == MTLCommandBufferStatusCompleted) {
      const CFTimeInterval start_s = completed_cb.GPUStartTime;
      const CFTimeInterval end_s = completed_cb.GPUEndTime;
      if (start_s > 0.0) start_ns = static_cast<uint64_t>(start_s * 1e9);
      if (end_s > 0.0) end_ns = static_cast<uint64_t>(end_s * 1e9);
    }
    if (auto self = weak_self.lock()) {
      self->OnSubmissionCompleted(
          record, start_ns, end_ns,
          static_cast<uint32_t>(completed_cb.status));
    }
  }];
}

void MetalGpuCensus::LabelEncoder(id<MTLCommandEncoder> encoder,
                                  EncoderRole role,
                                  const AttachmentSignature& sig) {
  if (!IsEnabled() || !encoder) {
    return;
  }
  NSString* label = [NSString stringWithFormat:@"%s %ux%u s%u",
                                               RolePrefix(role),
                                               sig.width, sig.height,
                                               sig.sample_count];
  [encoder setLabel:label];
}
#endif

std::vector<GpuSubmissionRecord> MetalGpuCensus::DrainCompletedSubmissions() {
  std::lock_guard<std::mutex> lock(mutex_);
  std::vector<GpuSubmissionRecord> result;
  result.swap(completed_submissions_);
  completed_submissions_.reserve(kMaxCompletedSubmissions);
  return result;
}

std::vector<FrameCensusSummary> MetalGpuCensus::SnapshotFrames() const {
  std::lock_guard<std::mutex> lock(mutex_);
  return frame_ring_;
}

}  // namespace cosmic::metal
