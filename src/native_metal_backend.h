#pragma once

#include <cstdint>
#include <filesystem>
#include <memory>
#include <string>
#include <vector>
#include <span>
#include <array>
#include "native_metal_present.h"

namespace cosmic::metal {

struct TemporalInputs {
  void* depth_texture = nullptr;
  float jitter_x = 0.0f;
  float jitter_y = 0.0f;
  float cur_to_prev_clip[16] = {};
  bool has_motion_matrix = false;
  bool depth_reversed = false;
  bool reset = false;
};

struct Completion {
  uint64_t frame;
  uint32_t width, height;
  bool pixels_match;
  std::string error;
};

struct Stats {
  uint64_t submitted = 0, completed = 0, presented = 0;
  uint32_t in_flight = 0;
  uint64_t presentation_callbacks = 0;
  // Last non-zero presentedTime (seconds, CoreAnimation media time). A
  // coalesced present reports 0 and must not clobber the real timestamp.
  double last_presented_time = 0;
  // Present requests the backend could not submit. These are not failures and
  // are intentionally not errors: the guest keeps running, the frame was just
  // never handed to the compositor.
  uint64_t dropped_busy_slots = 0;
  uint64_t dropped_no_drawable = 0;
  // Total includes queued replacements, pacing skips and zero-time callbacks.
  uint64_t coalesced_presents = 0;
  uint64_t queued_replacements = 0;
  uint64_t pacing_skips = 0;
  uint64_t separate_queue_submits = 0;
  // CPU pacing: reservations that had to proceed after the pacing wait timed
  // out (should stay 0; non-zero means a completion callback was very late).
  uint64_t pacing_timeouts = 0;
};

// Display truth measured from drawable presentedTime, not from guest Present
// calls. Deltas are between consecutive displayed frames inside the window.
struct DisplayMetrics {
  uint64_t presented = 0;   // cumulative displayed frames (presentedTime > 0)
  uint64_t coalesced = 0;   // cumulative coalesced_presents
  uint64_t samples = 0;     // displayed intervals inside the requested window
  double fps = 0.0;         // 1000 / mean displayed interval
  double frame_time_ms = 0.0;  // mean displayed interval
  double median_ms = 0.0;
  double p99_ms = 0.0;
  // Interval between the two most recent displayed frames, for per-frame
  // pacing logs (reveals long/short alternation that a window average hides).
  double last_interval_ms = 0.0;
  double last_presented_time = 0.0;
};

enum class SubmitResult { submitted, busy, suspended, error };

// Main-thread lifecycle probe; the borrowed NSView must outlive initialization.
class Backend {
 public:
  Backend();
  ~Backend();
  Backend(const Backend&) = delete;
  Backend& operator=(const Backend&) = delete;

  bool Initialize(void* borrowed_nsview, uint32_t width, uint32_t height,
                  std::string& error, bool inject_device_failure = false);
  bool Resize(uint32_t width, uint32_t height, std::string& error);
  // rgba is 0xRRGGBBAA. An empty capture path disables PPM output, not validation.
  SubmitResult ClearPresent(uint32_t rgba, const std::filesystem::path& capture,
                            std::string& error);
  // Exact drawable-sized BGRA8 guest composition. Same ownership and retirement
  // as the lifecycle probe; no clear is encoded on this path.
  SubmitResult PresentPixels(std::span<const uint8_t> bgra,
                             const std::filesystem::path& capture, std::string& error);
  // Snapshot the guest texture on the render queue. Only the worker acquires
  // the drawable. Mailbox replaces pending gameplay frames immediately,
  // vsync only at capacity. Duration-paced frames always use FIFO.
  SubmitResult PresentQuadAsync(uint32_t source_width, uint32_t source_height,
                                uint32_t swizzle, const std::array<uint32_t, 256>& gamma,
                                std::span<const float> letterbox_rect,
                                void* front_texture, uint64_t guest_frame_id,
                                double min_present_duration_s, std::string& error);
  SubmitResult PresentQuad(std::span<const uint8_t> rgba, uint32_t source_width,
                           uint32_t source_height, uint32_t swizzle,
                           const std::array<uint32_t,256>& gamma,
                           std::span<const float> letterbox_rect,
                           std::span<const uint8_t> expected_bgra,
                           const std::filesystem::path& capture, std::string& error,
                           const FrontBuffer* raw_front=nullptr,
                           void* front_texture=nullptr,
                           uint64_t guest_frame_id=UINT64_MAX,
                           const TemporalInputs* temporal=nullptr,
                           double min_present_duration_s=0.0);
  bool WaitForPresentation(uint64_t before_callbacks, std::chrono::milliseconds timeout);
  std::vector<Completion> Poll();
  Stats statistics() const;
  // Sliding-window displayed cadence over the last `window_seconds` of
  // presentedTime samples. Falls back to cumulative values when fewer than two
  // displayed frames exist.
  DisplayMetrics displayMetrics(double window_seconds, bool compute_percentiles = true) const;
  uint32_t width() const;
  uint32_t height() const;
  std::string device_name() const;
  // Borrowed Objective-C handles, valid until Shutdown; no ownership transfer.
  void* borrowed_device() const;
  void* borrowed_queue() const;
  uint32_t window_number() const;
  std::string surface_description() const;
  bool Shutdown(std::string& error);

 private:
  SubmitResult PresentQuadImpl(std::span<const uint8_t> rgba, uint32_t source_width,
                               uint32_t source_height, uint32_t swizzle,
                               const std::array<uint32_t,256>& gamma,
                               std::span<const float> letterbox_rect,
                               std::span<const uint8_t> expected_bgra,
                               const std::filesystem::path& capture, std::string& error,
                               const FrontBuffer* raw_front, void* front_texture,
                               uint64_t guest_frame_id, const TemporalInputs* temporal,
                               double min_present_duration_s, uint64_t copy_ready_value = 0);
  SubmitResult Submit(uint32_t rgba, std::span<const uint8_t> bgra,
                      const std::filesystem::path& capture, std::string& error);
  struct Impl;
  std::unique_ptr<Impl> impl_;
};

}  // namespace cosmic::metal
