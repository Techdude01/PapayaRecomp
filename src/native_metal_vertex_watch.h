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
    const auto end = std::min(uint64_t(address) + bytes, uint64_t{kLimit});
    std::fill(pages_.begin() + address / kPage,
              pages_.begin() + (end + kPage - 1) / kPage, ++epoch_);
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

 private:
  static constexpr uint32_t kLimit = 512u << 20;
  static constexpr uint32_t kPage = 4096;
  uint64_t epoch_ = 1;
  std::vector<uint64_t> pages_;
};

}  // namespace cosmic::metal
