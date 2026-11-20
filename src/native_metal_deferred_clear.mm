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
  for (auto& entry : entries_) {
    entry = PendingClearEntry{};
  }
}

bool MetalDeferredClearTracker::HasPendingClears() const noexcept {
  for (const auto& entry : entries_) {
    if (entry.active && (entry.color_pending || entry.depth_pending || entry.stencil_pending)) {
      return true;
    }
  }
  return false;
}

size_t MetalDeferredClearTracker::PendingTargetCount() const noexcept {
  size_t count = 0;
  for (const auto& entry : entries_) {
    if (entry.active && (entry.color_pending || entry.depth_pending || entry.stencil_pending)) {
      count++;
    }
  }
  return count;
}

#ifdef __OBJC__
bool MetalDeferredClearTracker::RecordDeferredClearColor(
    id<MTLTexture> texture,
    const std::array<float, 4>& rgba,
    uint32_t edram_base_tiles,
    uint32_t edram_tile_count,
    bool& was_coalesced) {
  was_coalesced = false;
  if (!enabled_ || !texture) return false;

  void* ptr = (__bridge void*)texture;
  PendingClearEntry* free_entry = nullptr;
  for (auto& entry : entries_) {
    if (entry.active && entry.texture_ptr == ptr && !entry.is_depth_stencil) {
      was_coalesced = true;
      entry.color_pending = true;
      entry.color_rgba = rgba;
      entry.edram_base_tiles = edram_base_tiles;
      entry.edram_tile_count = edram_tile_count;
      return true;
    }
    if (!entry.active && !free_entry) {
      free_entry = &entry;
    }
  }

  if (!free_entry) {
    // Capacity pressure: caller must materialize
    return false;
  }

  free_entry->active = true;
  free_entry->texture_ptr = ptr;
  free_entry->texture = texture;
  free_entry->width = uint32_t(texture.width);
  free_entry->height = uint32_t(texture.height);
  free_entry->sample_count = uint8_t(texture.sampleCount);
  free_entry->is_depth_stencil = false;
  free_entry->color_pending = true;
  free_entry->color_rgba = rgba;
  free_entry->depth_pending = false;
  free_entry->stencil_pending = false;
  free_entry->edram_base_tiles = edram_base_tiles;
  free_entry->edram_tile_count = edram_tile_count;
  return true;
}

bool MetalDeferredClearTracker::RecordDeferredClearDepthStencil(
    id<MTLTexture> texture,
    bool clear_depth, float depth_val,
    bool clear_stencil, uint8_t stencil_val,
    uint32_t edram_base_tiles,
    uint32_t edram_tile_count,
    bool& was_coalesced) {
  was_coalesced = false;
  if (!enabled_ || !texture || (!clear_depth && !clear_stencil)) return false;

  void* ptr = (__bridge void*)texture;
  PendingClearEntry* free_entry = nullptr;
  for (auto& entry : entries_) {
    if (entry.active && entry.texture_ptr == ptr && entry.is_depth_stencil) {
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
      return true;
    }
    if (!entry.active && !free_entry) {
      free_entry = &entry;
    }
  }

  if (!free_entry) {
    return false;
  }

  free_entry->active = true;
  free_entry->texture_ptr = ptr;
  free_entry->texture = texture;
  free_entry->width = uint32_t(texture.width);
  free_entry->height = uint32_t(texture.height);
  free_entry->sample_count = uint8_t(texture.sampleCount);
  free_entry->is_depth_stencil = true;
  free_entry->color_pending = false;
  free_entry->depth_pending = clear_depth;
  free_entry->clear_depth = depth_val;
  free_entry->stencil_pending = clear_stencil;
  free_entry->clear_stencil = stencil_val;
  free_entry->edram_base_tiles = edram_base_tiles;
  free_entry->edram_tile_count = edram_tile_count;
  return true;
}

bool MetalDeferredClearTracker::ConsumeForDrawPass(
    id<MTLTexture> color_target,
    id<MTLTexture> depth_target,
    ConsumedLoadClear& color_consumed,
    ConsumedLoadClear& depth_stencil_consumed) {
  if (!enabled_) return false;

  bool any_consumed = false;
  void* color_ptr = color_target ? (__bridge void*)color_target : nullptr;
  void* depth_ptr = depth_target ? (__bridge void*)depth_target : nullptr;

  for (auto& entry : entries_) {
    if (!entry.active) continue;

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
    }
  }

  return any_consumed;
}

bool MetalDeferredClearTracker::MaterializeTarget(id<MTLTexture> texture,
                                                  ClearMaterializeReason reason,
                                                  std::string& error) {
  if (!texture) return true;
  void* ptr = (__bridge void*)texture;
  for (auto& entry : entries_) {
    if (entry.active && entry.texture_ptr == ptr &&
        (entry.color_pending || entry.depth_pending || entry.stencil_pending)) {
      if (materialize_cb_) {
        if (!materialize_cb_(entry, reason, error)) {
          return false;
        }
      }
      entry = PendingClearEntry{};
    }
  }
  return true;
}

bool MetalDeferredClearTracker::MaterializeEdramRange(uint32_t base_tile,
                                                      uint32_t tile_count,
                                                      ClearMaterializeReason reason,
                                                      std::string& error) {
  uint32_t end_tile = base_tile + tile_count;
  for (auto& entry : entries_) {
    if (entry.active && (entry.color_pending || entry.depth_pending || entry.stencil_pending)) {
      uint32_t entry_end = entry.edram_base_tiles + entry.edram_tile_count;
      if (base_tile < entry_end && end_tile > entry.edram_base_tiles) {
        if (materialize_cb_) {
          if (!materialize_cb_(entry, reason, error)) {
            return false;
          }
        }
        entry = PendingClearEntry{};
      }
    }
  }
  return true;
}
#endif

bool MetalDeferredClearTracker::MaterializeAll(ClearMaterializeReason reason, std::string& error) {
  for (auto& entry : entries_) {
    if (entry.active && (entry.color_pending || entry.depth_pending || entry.stencil_pending)) {
      if (materialize_cb_) {
        if (!materialize_cb_(entry, reason, error)) {
          return false;
        }
      }
      entry = PendingClearEntry{};
    }
  }
  return true;
}

} // namespace cosmic::metal
