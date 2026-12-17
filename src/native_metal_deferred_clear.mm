#include "native_metal_deferred_clear.h"

namespace cosmic::metal {

namespace {
thread_local MetalDeferredClearTracker* s_active_tracker = nullptr;
}

MetalDeferredClearTracker* MetalDeferredClearTracker::GetActiveTracker() {
  return s_active_tracker;
}

void MetalDeferredClearTracker::SetActiveTracker(MetalDeferredClearTracker* tracker) {
  s_active_tracker = tracker;
}

void MetalDeferredClearTracker::Reset() noexcept {
  uint64_t mask = active_mask_;
  while (mask) {
    const size_t i = static_cast<size_t>(std::countr_zero(mask));
    mask &= mask - 1;
    entries_[i] = PendingClearEntry{};
  }
  active_mask_ = 0;
}

bool MetalDeferredClearTracker::HasPendingClears() const noexcept {
  uint64_t mask = active_mask_;
  while (mask) {
    const size_t i = static_cast<size_t>(std::countr_zero(mask));
    mask &= mask - 1;
    const auto& entry = entries_[i];
    if (entry.color_pending || entry.depth_pending || entry.stencil_pending) {
      return true;
    }
  }
  return false;
}

size_t MetalDeferredClearTracker::PendingTargetCount() const noexcept {
  size_t count = 0;
  uint64_t mask = active_mask_;
  while (mask) {
    const size_t i = static_cast<size_t>(std::countr_zero(mask));
    mask &= mask - 1;
    const auto& entry = entries_[i];
    if (entry.color_pending || entry.depth_pending || entry.stencil_pending) {
      count++;
    }
  }
  return count;
}

PendingClearEntry* MetalDeferredClearTracker::RecordColorSlot(
    void* ptr,
    uint32_t width,
    uint32_t height,
    uint8_t sample_count,
    const std::array<float, 4>& rgba,
    uint32_t edram_base_tiles,
    uint32_t edram_tile_count,
    bool& was_coalesced) noexcept {
  was_coalesced = false;
  if (!enabled_ || !ptr) return nullptr;

  uint64_t mask = active_mask_;
  while (mask) {
    const size_t i = static_cast<size_t>(std::countr_zero(mask));
    mask &= mask - 1;
    auto& entry = entries_[i];
    if (entry.texture_ptr == ptr && !entry.is_depth_stencil) {
      was_coalesced = true;
      entry.color_pending = true;
      entry.color_rgba = rgba;
      entry.edram_base_tiles = edram_base_tiles;
      entry.edram_tile_count = edram_tile_count;
      return &entry;
    }
  }

  const uint64_t free_bits = ~active_mask_;
  if (!free_bits) {
    // Capacity pressure: caller must materialize
    return nullptr;
  }
  const size_t free_idx = static_cast<size_t>(std::countr_zero(free_bits));
  if (free_idx >= entries_.size()) {
    return nullptr;
  }
  PendingClearEntry* free_entry = &entries_[free_idx];
  active_mask_ |= (uint64_t{1} << free_idx);

  free_entry->active = true;
  free_entry->texture_ptr = ptr;
  free_entry->width = width;
  free_entry->height = height;
  free_entry->sample_count = sample_count;
  free_entry->is_depth_stencil = false;
  free_entry->color_pending = true;
  free_entry->color_rgba = rgba;
  free_entry->depth_pending = false;
  free_entry->stencil_pending = false;
  free_entry->edram_base_tiles = edram_base_tiles;
  free_entry->edram_tile_count = edram_tile_count;
  return free_entry;
}

PendingClearEntry* MetalDeferredClearTracker::RecordDepthStencilSlot(
    void* ptr,
    uint32_t width,
    uint32_t height,
    uint8_t sample_count,
    bool clear_depth, float depth_val,
    bool clear_stencil, uint8_t stencil_val,
    uint32_t edram_base_tiles,
    uint32_t edram_tile_count,
    bool& was_coalesced) noexcept {
  was_coalesced = false;
  if (!enabled_ || !ptr || (!clear_depth && !clear_stencil)) return nullptr;

  uint64_t mask = active_mask_;
  while (mask) {
    const size_t i = static_cast<size_t>(std::countr_zero(mask));
    mask &= mask - 1;
    auto& entry = entries_[i];
    if (entry.texture_ptr == ptr && entry.is_depth_stencil) {
      was_coalesced = true;
      if (clear_depth) {
        entry.depth_pending = true;
        entry.clear_depth = depth_val;
      }
      if (clear_stencil) {
        entry.stencil_pending = true;
        entry.clear_stencil = stencil_val;
      }
      entry.edram_base_tiles = edram_base_tiles;
      entry.edram_tile_count = edram_tile_count;
      return &entry;
    }
  }

  const uint64_t free_bits = ~active_mask_;
  if (!free_bits) {
    return nullptr;
  }
  const size_t free_idx = static_cast<size_t>(std::countr_zero(free_bits));
  if (free_idx >= entries_.size()) {
    return nullptr;
  }
  PendingClearEntry* free_entry = &entries_[free_idx];
  active_mask_ |= (uint64_t{1} << free_idx);

  free_entry->active = true;
  free_entry->texture_ptr = ptr;
  free_entry->width = width;
  free_entry->height = height;
  free_entry->sample_count = sample_count;
  free_entry->is_depth_stencil = true;
  free_entry->color_pending = false;
  free_entry->depth_pending = clear_depth;
  free_entry->clear_depth = depth_val;
  free_entry->stencil_pending = clear_stencil;
  free_entry->clear_stencil = stencil_val;
  free_entry->edram_base_tiles = edram_base_tiles;
  free_entry->edram_tile_count = edram_tile_count;
  return free_entry;
}

bool MetalDeferredClearTracker::RecordDeferredClearColorPtr(
    void* texture_ptr,
    uint32_t width,
    uint32_t height,
    uint8_t sample_count,
    const std::array<float, 4>& rgba,
    uint32_t edram_base_tiles,
    uint32_t edram_tile_count,
    bool& was_coalesced) {
  return RecordColorSlot(texture_ptr, width, height, sample_count, rgba,
                         edram_base_tiles, edram_tile_count, was_coalesced) != nullptr;
}

bool MetalDeferredClearTracker::RecordDeferredClearDepthStencilPtr(
    void* texture_ptr,
    uint32_t width,
    uint32_t height,
    uint8_t sample_count,
    bool clear_depth, float depth_val,
    bool clear_stencil, uint8_t stencil_val,
    uint32_t edram_base_tiles,
    uint32_t edram_tile_count,
    bool& was_coalesced) {
  return RecordDepthStencilSlot(texture_ptr, width, height, sample_count,
                                clear_depth, depth_val, clear_stencil, stencil_val,
                                edram_base_tiles, edram_tile_count, was_coalesced) != nullptr;
}

bool MetalDeferredClearTracker::ConsumeForDrawPassPtr(
    void* color_ptr,
    void* depth_ptr,
    ConsumedLoadClear& color_consumed,
    ConsumedLoadClear& depth_stencil_consumed) {
  if (!enabled_ || !active_mask_) return false;

  bool any_consumed = false;
  uint64_t mask = active_mask_;
  while (mask) {
    const size_t i = static_cast<size_t>(std::countr_zero(mask));
    mask &= mask - 1;
    auto& entry = entries_[i];

    if (color_ptr && entry.texture_ptr == color_ptr && entry.color_pending) {
      color_consumed.use_clear_color = true;
      color_consumed.color_rgba = entry.color_rgba;
      entry.color_pending = false;
      any_consumed = true;
    }

    if (depth_ptr && entry.texture_ptr == depth_ptr && entry.is_depth_stencil) {
      if (entry.depth_pending) {
        depth_stencil_consumed.use_clear_depth = true;
        depth_stencil_consumed.clear_depth = entry.clear_depth;
        entry.depth_pending = false;
        any_consumed = true;
      }
      if (entry.stencil_pending) {
        depth_stencil_consumed.use_clear_stencil = true;
        depth_stencil_consumed.clear_stencil = entry.clear_stencil;
        entry.stencil_pending = false;
        any_consumed = true;
      }
    }

    if (!entry.color_pending && !entry.depth_pending && !entry.stencil_pending) {
      entry = PendingClearEntry{};
      active_mask_ &= ~(uint64_t{1} << i);
    }
  }

  return any_consumed;
}

bool MetalDeferredClearTracker::MaterializeTargetPtr(void* ptr,
                                                     ClearMaterializeReason reason,
                                                     std::string& error) {
  if (!ptr || !active_mask_) return true;
  uint64_t mask = active_mask_;
  while (mask) {
    const size_t i = static_cast<size_t>(std::countr_zero(mask));
    mask &= mask - 1;
    auto& entry = entries_[i];
    if (entry.texture_ptr == ptr &&
        (entry.color_pending || entry.depth_pending || entry.stencil_pending)) {
      if (materialize_cb_) {
        if (!materialize_cb_(entry, reason, error)) {
          return false;
        }
      }
      entry = PendingClearEntry{};
      active_mask_ &= ~(uint64_t{1} << i);
    }
  }
  return true;
}

bool MetalDeferredClearTracker::MaterializeEdramRange(uint32_t base_tile,
                                                      uint32_t tile_count,
                                                      ClearMaterializeReason reason,
                                                      std::string& error) {
  if (!active_mask_) return true;
  uint32_t end_tile = base_tile + tile_count;
  uint64_t mask = active_mask_;
  while (mask) {
    const size_t i = static_cast<size_t>(std::countr_zero(mask));
    mask &= mask - 1;
    auto& entry = entries_[i];
    if (entry.color_pending || entry.depth_pending || entry.stencil_pending) {
      uint32_t entry_end = entry.edram_base_tiles + entry.edram_tile_count;
      if (base_tile < entry_end && end_tile > entry.edram_base_tiles) {
        if (materialize_cb_) {
          if (!materialize_cb_(entry, reason, error)) {
            return false;
          }
        }
        entry = PendingClearEntry{};
        active_mask_ &= ~(uint64_t{1} << i);
      }
    }
  }
  return true;
}

void MetalDeferredClearTracker::DiscardPendingClearPtr(void* ptr, ClearAspectMask aspects) noexcept {
  if (!enabled_ || !ptr || aspects == ClearAspectMask::kNone || !active_mask_) return;
  uint64_t mask = active_mask_;
  while (mask) {
    const size_t i = static_cast<size_t>(std::countr_zero(mask));
    mask &= mask - 1;
    auto& entry = entries_[i];
    if (entry.texture_ptr != ptr) continue;
    if (HasAspect(aspects, ClearAspectMask::kColor)) entry.color_pending = false;
    if (HasAspect(aspects, ClearAspectMask::kDepth)) entry.depth_pending = false;
    if (HasAspect(aspects, ClearAspectMask::kStencil)) entry.stencil_pending = false;
    if (!entry.color_pending && !entry.depth_pending && !entry.stencil_pending) {
      entry = PendingClearEntry{};
      active_mask_ &= ~(uint64_t{1} << i);
    }
  }
}

#ifdef __OBJC__
bool MetalDeferredClearTracker::RecordDeferredClearColor(
    id<MTLTexture> texture,
    const std::array<float, 4>& rgba,
    uint32_t edram_base_tiles,
    uint32_t edram_tile_count,
    bool& was_coalesced) {
  PendingClearEntry* entry = RecordColorSlot(
      (__bridge void*)texture,
      texture ? uint32_t(texture.width) : 0u,
      texture ? uint32_t(texture.height) : 0u,
      texture ? uint8_t(texture.sampleCount) : 1u,
      rgba, edram_base_tiles, edram_tile_count, was_coalesced);
  if (!entry) return false;
  entry->texture = texture;
  return true;
}

bool MetalDeferredClearTracker::RecordDeferredClearDepthStencil(
    id<MTLTexture> texture,
    bool clear_depth, float depth_val,
    bool clear_stencil, uint8_t stencil_val,
    uint32_t edram_base_tiles,
    uint32_t edram_tile_count,
    bool& was_coalesced) {
  PendingClearEntry* entry = RecordDepthStencilSlot(
      (__bridge void*)texture,
      texture ? uint32_t(texture.width) : 0u,
      texture ? uint32_t(texture.height) : 0u,
      texture ? uint8_t(texture.sampleCount) : 1u,
      clear_depth, depth_val, clear_stencil, stencil_val,
      edram_base_tiles, edram_tile_count, was_coalesced);
  if (!entry) return false;
  entry->texture = texture;
  return true;
}

bool MetalDeferredClearTracker::ConsumeForDrawPass(
    id<MTLTexture> color_target,
    id<MTLTexture> depth_target,
    ConsumedLoadClear& color_consumed,
    ConsumedLoadClear& depth_stencil_consumed) {
  return ConsumeForDrawPassPtr(
      color_target ? (__bridge void*)color_target : nullptr,
      depth_target ? (__bridge void*)depth_target : nullptr,
      color_consumed, depth_stencil_consumed);
}

bool MetalDeferredClearTracker::MaterializeTarget(id<MTLTexture> texture,
                                                  ClearMaterializeReason reason,
                                                  std::string& error) {
  return MaterializeTargetPtr(texture ? (__bridge void*)texture : nullptr, reason, error);
}
#endif

bool MetalDeferredClearTracker::MaterializeAll(ClearMaterializeReason reason, std::string& error) {
  uint64_t mask = active_mask_;
  while (mask) {
    const size_t i = static_cast<size_t>(std::countr_zero(mask));
    mask &= mask - 1;
    auto& entry = entries_[i];
    if (entry.color_pending || entry.depth_pending || entry.stencil_pending) {
      if (materialize_cb_) {
        if (!materialize_cb_(entry, reason, error)) {
          return false;
        }
      }
      entry = PendingClearEntry{};
      active_mask_ &= ~(uint64_t{1} << i);
    }
  }
  return true;
}

} // namespace cosmic::metal
