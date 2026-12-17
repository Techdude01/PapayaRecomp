#pragma once

#include <algorithm>
#include <cstdint>
#include <vector>

namespace cosmic::metal {

// The executor coalesces CPU notifications in 4 KiB pages. A snapshot
// predating a write to any overlapping page must be checked again.
class VertexWriteWatch {
 public:
  uint64_t Epoch() const { return epoch_; }

  void Invalidate(uint32_t address, uint32_t bytes) {
    if (!bytes || address >= kLimit) return;
    if (pages_.empty()) pages_.resize(kLimit / kPage);
    if (invalidations_.empty()) invalidations_.resize(kLimit / kPage);
    const auto end = std::min(uint64_t(address) + bytes, uint64_t{kLimit});
    const uint64_t next_epoch = ++epoch_;
    const uint32_t first_page = address / kPage;
    const uint32_t end_page = static_cast<uint32_t>((end + kPage - 1) / kPage);
    for (uint32_t page = first_page; page < end_page; ++page) {
      pages_[page] = next_epoch;
      if (invalidations_[page] < 255) ++invalidations_[page];
    }
  }

  bool Clean(uint32_t address, uint32_t bytes, uint64_t since) const {
    const uint64_t end = uint64_t(address) + bytes;
    if (!since || !bytes || end > kLimit || since > epoch_) return false;
    if (since == epoch_) return true;
    for (uint32_t page = address / kPage; page <= (end - 1) / kPage; ++page) {
      if (pages_[page] > since) return false;
    }
    return true;
  }

  bool IsDynamic(uint32_t address, uint32_t bytes) const {
    if (invalidations_.empty() || !bytes) return false;
    const uint64_t end = uint64_t(address) + bytes;
    if (end > kLimit) return true;
    for (uint32_t page = address / kPage; page <= (end - 1) / kPage; ++page) {
      if (invalidations_[page] >= 2) return true;
    }
    return false;
  }

  void ResetDynamicCounts() { invalidations_.clear(); }

 private:
  static constexpr uint32_t kLimit = 512u << 20;
  static constexpr uint32_t kPage = 4096;
  uint64_t epoch_ = 1;
  std::vector<uint64_t> pages_;
  std::vector<uint8_t> invalidations_;
};

}  // namespace cosmic::metal
