#pragma once

#include <array>
#include <bit>
#include <cstdint>
#include <functional>
#include <vector>
#include <string>

#ifdef __OBJC__
#import <Metal/Metal.h>
#endif

namespace cosmic::metal {

inline constexpr size_t kMaxPendingClearTargets = 64;

enum class ClearAspectMask : uint8_t {
  kNone = 0,
  kColor = 1 << 0,
  kDepth = 1 << 1,
  kStencil = 1 << 2,
  kDepthStencil = kDepth | kStencil,
  kAll = kColor | kDepth | kStencil,
};

inline constexpr ClearAspectMask operator|(ClearAspectMask a, ClearAspectMask b) noexcept {
  return static_cast<ClearAspectMask>(static_cast<uint8_t>(a) | static_cast<uint8_t>(b));
}

inline constexpr ClearAspectMask operator&(ClearAspectMask a, ClearAspectMask b) noexcept {
  return static_cast<ClearAspectMask>(static_cast<uint8_t>(a) & static_cast<uint8_t>(b));
}

inline constexpr bool HasAspect(ClearAspectMask mask, ClearAspectMask bit) noexcept {
  return (static_cast<uint8_t>(mask) & static_cast<uint8_t>(bit)) != 0;
}

enum class ClearMaterializeReason : uint8_t {
  kResolve = 0,
  kShaderSample = 1,
  kAliasOrInheritance = 2,
  kLogicalCrop = 3,
  kPresentation = 4,
  kCpuDiagnosticReadback = 5,
  kClearOnlyFrameEnd = 6,
  kCommandBufferFlush = 7,
  kResourceReplacement = 8,
  kShutdownOrReset = 9,
};

struct PendingClearEntry {
  bool active = false;
  void* texture_ptr = nullptr;
#ifdef __OBJC__
  id<MTLTexture> texture = nil;
#endif
  uint32_t width = 0;
  uint32_t height = 0;
  uint8_t sample_count = 1;
  uint32_t edram_base_tiles = 0;
  uint32_t edram_tile_count = 0;
  bool is_depth_stencil = false;

  bool color_pending = false;
  std::array<float, 4> color_rgba{{0.0f, 0.0f, 0.0f, 0.0f}};

  bool depth_pending = false;
  float clear_depth = 1.0f;

  bool stencil_pending = false;
  uint8_t clear_stencil = 0;
};

struct ConsumedLoadClear {
  bool use_clear_color = false;
  std::array<float, 4> color_rgba{{0.0f, 0.0f, 0.0f, 0.0f}};

  bool use_clear_depth = false;
  float clear_depth = 1.0f;

  bool use_clear_stencil = false;
  uint8_t clear_stencil = 0;
};

class MetalDeferredClearTracker {
 public:
  using MaterializeFn = std::function<bool(const PendingClearEntry&, ClearMaterializeReason, std::string&)>;

  MetalDeferredClearTracker() = default;

  void SetEnabled(bool enabled) noexcept { enabled_ = enabled; }
  bool IsEnabled() const noexcept { return enabled_; }

  void SetMaterializeCallback(MaterializeFn cb) {
    materialize_cb_ = std::move(cb);
  }

  void Reset() noexcept;

  // Authentic full coverage check
  static bool IsFullAttachmentCoverage(bool has_rect, const int32_t rect[4],
                                       uint32_t att_width, uint32_t att_height) noexcept {
    if (!has_rect) return true;
    return (rect[0] <= 0 && rect[1] <= 0 &&
            rect[2] >= int32_t(att_width) && rect[3] >= int32_t(att_height));
  }

  // Pure-C++ core entrypoints (shared by ObjC wrappers and offline tests).
  bool RecordDeferredClearColorPtr(void* texture_ptr,
                                   uint32_t width,
                                   uint32_t height,
                                   uint8_t sample_count,
                                   const std::array<float, 4>& rgba,
                                   uint32_t edram_base_tiles,
                                   uint32_t edram_tile_count,
                                   bool& was_coalesced);

  bool RecordDeferredClearDepthStencilPtr(void* texture_ptr,
                                          uint32_t width,
                                          uint32_t height,
                                          uint8_t sample_count,
                                          bool clear_depth, float depth_val,
                                          bool clear_stencil, uint8_t stencil_val,
                                          uint32_t edram_base_tiles,
                                          uint32_t edram_tile_count,
                                          bool& was_coalesced);

  bool ConsumeForDrawPassPtr(void* color_ptr,
                             void* depth_ptr,
                             ConsumedLoadClear& color_consumed,
                             ConsumedLoadClear& depth_stencil_consumed);

  bool MaterializeTargetPtr(void* texture_ptr, ClearMaterializeReason reason, std::string& error);

  bool MaterializeEdramRange(uint32_t base_tile, uint32_t tile_count, ClearMaterializeReason reason, std::string& error);

  void DiscardPendingClearPtr(void* texture_ptr, ClearAspectMask aspects) noexcept;

  static_assert(kMaxPendingClearTargets <= 64, "active_mask_ assumes <= 64 entries");

  bool HasPendingColorClearPtr(void* texture_ptr) const noexcept {
    if (!enabled_ || !texture_ptr || !active_mask_) return false;
    uint64_t mask = active_mask_;
    while (mask) {
      const size_t i = static_cast<size_t>(std::countr_zero(mask));
      mask &= mask - 1;
      const auto& entry = entries_[i];
      if (entry.texture_ptr == texture_ptr && entry.color_pending) return true;
    }
    return false;
  }

#ifdef __OBJC__
  bool RecordDeferredClearColor(id<MTLTexture> texture,
                                const std::array<float, 4>& rgba,
                                uint32_t edram_base_tiles,
                                uint32_t edram_tile_count,
                                bool& was_coalesced);

  bool RecordDeferredClearDepthStencil(id<MTLTexture> texture,
                                       bool clear_depth, float depth_val,
                                       bool clear_stencil, uint8_t stencil_val,
                                       uint32_t edram_base_tiles,
                                       uint32_t edram_tile_count,
                                       bool& was_coalesced);

  bool ConsumeForDrawPass(id<MTLTexture> color_target,
                          id<MTLTexture> depth_target,
                          ConsumedLoadClear& color_consumed,
                          ConsumedLoadClear& depth_stencil_consumed);

  bool MaterializeTarget(id<MTLTexture> texture, ClearMaterializeReason reason, std::string& error);

  bool HasPendingColorClear(id<MTLTexture> texture) const noexcept {
    return texture ? HasPendingColorClearPtr((__bridge void*)texture) : false;
  }
#endif

  bool MaterializeAll(ClearMaterializeReason reason, std::string& error);

  bool HasPendingClears() const noexcept;
  size_t PendingTargetCount() const noexcept;

  static MetalDeferredClearTracker* GetActiveTracker();
  static void SetActiveTracker(MetalDeferredClearTracker* tracker);

 private:
  PendingClearEntry* RecordColorSlot(void* ptr, uint32_t width, uint32_t height,
                                     uint8_t sample_count, const std::array<float, 4>& rgba,
                                     uint32_t edram_base_tiles, uint32_t edram_tile_count,
                                     bool& was_coalesced) noexcept;
  PendingClearEntry* RecordDepthStencilSlot(void* ptr, uint32_t width, uint32_t height,
                                            uint8_t sample_count,
                                            bool clear_depth, float depth_val,
                                            bool clear_stencil, uint8_t stencil_val,
                                            uint32_t edram_base_tiles, uint32_t edram_tile_count,
                                            bool& was_coalesced) noexcept;

  bool enabled_ = false;
  uint64_t active_mask_ = 0;
  std::array<PendingClearEntry, kMaxPendingClearTargets> entries_{};
  MaterializeFn materialize_cb_;
};

} // namespace cosmic::metal
