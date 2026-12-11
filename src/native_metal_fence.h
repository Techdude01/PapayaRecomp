#pragma once

#include <atomic>
#include <chrono>
#include <condition_variable>
#include <cstdint>
#include <mutex>
#include <thread>

namespace cosmic::metal {

// The interrupt dispatcher writes through the physical mapping. The guest
// polls through a virtual alias, so key the wakeup on the value, not the VA.
class FenceWriteback {
 public:
  void Store(uint32_t& word, uint32_t encoded) {
    {
      std::lock_guard lock(mutex_);
      std::atomic_ref(word).store(encoded, std::memory_order_release);
    }
    changed_.notify_all();
  }

  // Compare unsigned distances from the device's next sequence, just like
  // the XDK waiter. A sequence can wrap while a frame is outstanding.
  static constexpr bool Pending(uint32_t next, uint32_t target, uint32_t completed) {
    return next - target < next - completed;
  }

  void WaitForProgress(uint32_t& word, uint32_t next, uint32_t target) {
    std::unique_lock lock(mutex_);
    auto read = [&] { return std::atomic_ref(word).load(std::memory_order_acquire); };
    const uint32_t initial = read();
    if (!Pending(next, target, __builtin_bswap32(initial))) return;
    // Return to the guest regularly even on failure, shutdown, or a write
    // from another source. Its timeout and retry logic remain authoritative.
    const auto park_start = std::chrono::steady_clock::now();
    changed_.wait_for(lock, std::chrono::microseconds(250), [&] { return read() != initial; });
    parked_ms_.fetch_add(
        std::chrono::duration<double, std::milli>(std::chrono::steady_clock::now() - park_start).count(),
        std::memory_order_relaxed);
  }

  // Guest-thread time spent parked in WaitForProgress since the last call.
  // Sampled by the executor at frame boundaries; the guest thread is the
  // sole producer of new work, so this is the backpressure signal that the
  // executor-side gap tracker cannot attribute.
  double TakeParkedMs() { return parked_ms_.exchange(0.0, std::memory_order_relaxed); }

 private:
  std::mutex mutex_;
  std::condition_variable changed_;
  std::atomic<double> parked_ms_{0.0};
};

inline FenceWriteback guest_fence_writeback;

}  // namespace cosmic::metal
