#include "native_metal_backend.h"
#include "native_metal_census.h"
#include "native_metal_draw.h"
#include "native_metal_settings.h"

#import <AppKit/AppKit.h>
#import <Metal/Metal.h>
#import <MetalFX/MetalFX.h>
#import <QuartzCore/CAMetalLayer.h>
#import <QuartzCore/CATransaction.h>

#include <array>
#include <condition_variable>
#include <exception>
#include <fstream>
#include <limits>
#include <mutex>
#include <sstream>
#include <thread>
#include <utility>
#include <cstring>
#include <algorithm>

#if !__has_feature(objc_arc)
#error "native_metal_backend.mm requires target-local ARC"
#endif

@interface CosmicMetalChildView : NSView
@end

@implementation CosmicMetalChildView
- (NSView*)hitTest:(NSPoint)point {
  (void)point;
  return nil;
}
@end

namespace cosmic::metal {
namespace {

constexpr size_t kSlotCount = 3;
constexpr uint32_t kHardDimensionLimit = 16384;
constexpr size_t kRowAlignment = 256;

bool OnMainThread(std::string& error) {
  error.clear();
  if ([NSThread isMainThread]) return true;
  error = "Native Metal backend must be called on the AppKit main thread";
  return false;
}

std::string Text(NSString* text) {
  const char* utf8 = text.UTF8String;
  return utf8 ? utf8 : "";
}

// Callbacks retain bookkeeping, never backend resources.
struct Bookkeeping {
  struct Record {
    uint64_t frame = 0;
    bool done = false;
  };
  std::mutex mutex;
  std::condition_variable cv;
  uint64_t generation = 0;
  bool active = false;
  uint32_t pending_callbacks = 0;
  Stats stats;
  std::array<Record, kSlotCount> records{};
  // Ring of displayed presentedTime samples (seconds). Fixed size so callbacks
  // never allocate; the consumer copies under the lock and sorts off-lock.
  static constexpr size_t kPresentedRing = 256;
  std::array<double, kPresentedRing> presented_times{};
  size_t presented_next = 0;
  size_t presented_count = 0;
  // Guest-path CPU pacing: at most kPacingDepth presentation command buffers
  // may be outstanding before nextDrawable is acquired.
  uint32_t pacing_in_flight = 0;
  // Number of CAMetalDrawables committed via presentDrawable and awaiting
  // their addPresentedHandler callback from WindowServer.
  uint32_t drawables_in_flight = 0;
  std::chrono::steady_clock::time_point last_drawable_submit{};
};

bool Layout(id<MTLDevice> device, uint32_t width, uint32_t height,
            size_t& row_bytes, size_t& byte_count, std::string& error) {
  // Metal exposes family limits rather than a maximum 2D texture dimension.
  const uint32_t device_limit =
      [device supportsFamily:MTLGPUFamilyApple3] ? kHardDimensionLimit : 8192;
  if (width > kHardDimensionLimit || height > kHardDimensionLimit ||
      width > device_limit || height > device_limit) {
    error = "Native Metal dimensions exceed the device/backend 2D texture limit (" +
            std::to_string(device_limit) + ")";
    return false;
  }
  row_bytes = byte_count = 0;
  // Validate both dimensions before treating a zero dimension as suspension.
  if (width == 0 || height == 0) return true;
  constexpr size_t max_size = std::numeric_limits<size_t>::max();
  if (static_cast<uint64_t>(width) > (max_size - (kRowAlignment - 1)) / 4) {
    error = "Native Metal readback row size overflows";
    return false;
  }
  row_bytes = (static_cast<size_t>(width) * 4 + kRowAlignment - 1) &
              ~(kRowAlignment - 1);
  if (height > max_size / row_bytes) {
    error = "Native Metal readback allocation size overflows";
    return false;
  }
  byte_count = row_bytes * height;
  if (byte_count > std::numeric_limits<NSUInteger>::max() ||
      byte_count > device.maxBufferLength) {
    error = "Native Metal readback exceeds the device buffer allocation limit";
    return false;
  }
  return true;
}

std::array<uint8_t, 4> BGRA(uint32_t rgba) {
  return {static_cast<uint8_t>(rgba >> 8), static_cast<uint8_t>(rgba >> 16),
          static_cast<uint8_t>(rgba >> 24), static_cast<uint8_t>(rgba)};
}

bool WritePPM(const std::filesystem::path& path, const uint8_t* pixels,
              uint32_t width, uint32_t height, size_t row_bytes,
              std::string& error) {
  if (path.empty()) return true;
  std::ofstream out(path, std::ios::binary | std::ios::trunc);
  if (!out) {
    error = "Native Metal capture could not open: " + path.string();
    return false;
  }
  out << "P6\n" << width << ' ' << height << "\n255\n";
  std::vector<uint8_t> rgb(static_cast<size_t>(width) * 3);
  for (uint32_t y = 0; y < height && out; ++y) {
    const uint8_t* row = pixels + static_cast<size_t>(y) * row_bytes;
    for (uint32_t x = 0; x < width; ++x) {
      const size_t source = static_cast<size_t>(x) * 4;
      const size_t target = static_cast<size_t>(x) * 3;
      rgb[target] = row[source + 2];
      rgb[target + 1] = row[source + 1];
      rgb[target + 2] = row[source];
    }
    out.write(reinterpret_cast<const char*>(rgb.data()),
              static_cast<std::streamsize>(rgb.size()));
  }
  out.close();
  if (!out) {
    error = "Native Metal capture write failed: " + path.string();
    return false;
  }
  return true;
}

}  // namespace

struct Backend::Impl {
  struct Slot {
    // ARC references retire after completion accounting; callbacks never own slots.
    id<CAMetalDrawable> drawable = nil;
    id<MTLCommandBuffer> command = nil;
    id<MTLBuffer> readback = nil;
    uint64_t frame = 0;
    uint32_t width = 0, height = 0, rgba = 0;
    size_t row_bytes = 0;
    uint8_t comparison_tolerance = 0;
    std::filesystem::path capture;
    std::vector<uint8_t> expected;
    bool verify_pixels = true;
  };

  id<MTLDevice> device = nil;
  id<MTLCommandQueue> queue = nil;
  // Each event has exactly one signaling queue. A newer copy must never
  // satisfy a wait for an older presentation that is still reading a slot.
  id<MTLCommandQueue> present_queue = nil;
  id<MTLEvent> copy_ready = nil;
  id<MTLEvent> read_done = nil;
  uint64_t next_copy_value = 0;   // async_mutex
  uint64_t last_read_value = 0;   // slot_mutex
  NSView* child = nil;
  CAMetalLayer* layer = nil;
  bool initialized = false;
  bool uncapped_present = false;
  uint32_t width = 0, height = 0;
  size_t row_bytes = 0, byte_count = 0;
  uint64_t next_frame = 1;
  std::mutex slot_mutex;  // Serializes PresentQuad (consumer thread) with Poll/Resize/Shutdown (main thread).
  std::shared_ptr<Bookkeeping> book = std::make_shared<Bookkeeping>();
  std::array<Slot, kSlotCount> slots{};
  std::array<bool, kSlotCount> slot_reserved{};
  struct AsyncCopySlot {
    id<MTLTexture> texture = nil;
    uint64_t last_read = 0;
    uint32_t width = 0;
    uint32_t height = 0;
    MTLPixelFormat format = MTLPixelFormatInvalid;
    bool in_use = false;
  };
  struct AsyncPresentJob {
    size_t copy_slot = 0;
    uint64_t copy_value = 0;
    uint32_t source_width = 0;
    uint32_t source_height = 0;
    uint32_t swizzle = 0;
    std::array<uint32_t, 256> gamma{};
    std::array<float, 4> letterbox{};
    uint64_t guest_frame_id = UINT64_MAX;
    double min_present_duration_s = 0.0;
  };
  std::array<AsyncCopySlot, kSlotCount> async_copies{};
  std::array<AsyncPresentJob, kSlotCount> async_queue{};
  size_t async_head = 0;
  size_t async_tail = 0;
  size_t async_count = 0;
  size_t async_active_slot = kSlotCount;
  bool async_worker_running = false;
  bool async_worker_stop = false;
  bool async_job_active = false;
  std::string async_last_error;
  std::mutex async_mutex;
  std::condition_variable async_cv;
  std::thread async_worker;
  std::array<id<MTLTexture>, kSlotCount> present_sources{};
  std::array<id<MTLBuffer>, kSlotCount> present_raw{};
  std::array<id<MTLBuffer>, kSlotCount> readbacks{};
  std::array<std::array<uint32_t, 256>, kSlotCount> slot_last_gamma{};
  std::array<id<MTLTexture>, kSlotCount> gamma_textures{};
  std::array<bool, kSlotCount> slot_gamma_valid{};
  std::array<bool, kSlotCount> slot_gamma_identity{};
  id<MTLFXSpatialScaler> metalfx_scaler = nil;
  id<MTLTexture> metalfx_output = nil;
  uint32_t metalfx_in_w = 0, metalfx_in_h = 0;
  uint32_t metalfx_out_w = 0, metalfx_out_h = 0;
  id<MTLFXTemporalScaler> temporal_scaler = nil;
  id<MTLTexture> temporal_depth = nil;
  id<MTLTexture> temporal_motion = nil;
  id<MTLTexture> temporal_output = nil;
  id<MTLComputePipelineState> temporal_mv_pso = nil;
  id<MTLComputePipelineState> temporal_mv_ms_pso = nil;
  uint32_t temporal_in_w = 0, temporal_in_h = 0;
  uint32_t temporal_out_w = 0, temporal_out_h = 0;
  std::vector<Completion> ready;

  // Retire in submission order even when callbacks arrive out of order.
  std::string Retire() {
    std::string first_error;
    for (;;) {
      size_t index = kSlotCount;
      for (size_t i = 0; i < kSlotCount; ++i) {
        if (slots[i].frame &&
            (index == kSlotCount || slots[i].frame < slots[index].frame))
          index = i;
      }
      if (index == kSlotCount) break;
      Slot& slot = slots[index];
      {
        std::lock_guard<std::mutex> lock(book->mutex);
        if (book->records[index].frame != slot.frame ||
            !book->records[index].done)
          break;
      }
      Completion result{slot.frame, slot.width, slot.height, false, {}};
      if (slot.command.status != MTLCommandBufferStatusCompleted) {
        result.error = "Native Metal command buffer failed: " +
                       Text(slot.command.error.localizedDescription);
        if (!slot.command.error)
          result.error += "unexpected status " +
                          std::to_string(static_cast<unsigned>(slot.command.status));
      } else if (!slot.capture.empty()) {
        const auto* pixels = static_cast<const uint8_t*>(slot.readback.contents);
        if (!pixels) {
          result.error = "Native Metal completed readback has no shared contents";
        } else {
          result.pixels_match = true;
          if (slot.verify_pixels) {
            const auto expected = BGRA(slot.rgba);
            for (uint32_t y = 0; y < slot.height && result.pixels_match; ++y) {
              const uint8_t* row = pixels + static_cast<size_t>(y) * slot.row_bytes;
              if (slot.expected.empty()) {
                for (uint32_t x = 0; x < slot.width; ++x) {
                  if (std::memcmp(row + size_t(x)*4, expected.data(), 4) != 0) {
                    result.pixels_match = false;
                    result.error = "Native Metal exact BGRA mismatch at row " + std::to_string(y);
                    break;
                  }
                }
              } else {
                const uint8_t* wanted_row = slot.expected.data() + size_t(y) * slot.width * 4;
                bool mismatch=false;
                for(size_t i=0;i<size_t(slot.width)*4;++i)
                  if(std::abs(int(row[i])-int(wanted_row[i]))>slot.comparison_tolerance){mismatch=true;break;}
                if (mismatch) {
                  result.pixels_match = false;
                  result.error = "Native Metal BGRA reference mismatch at row " + std::to_string(y) + " (tolerance " + std::to_string(slot.comparison_tolerance) + ")";
                  break;
                }
              }
            }
          }
          // A GPU-successful mismatch may still be captured for diagnosis.
          std::string capture_error;
          if (!WritePPM(slot.capture, pixels, slot.width, slot.height,
                        slot.row_bytes, capture_error)) {
            if (!result.error.empty()) result.error += "; ";
            result.error += capture_error;
          }
          if(!slot.expected.empty() && !slot.capture.empty()) {
            auto path=slot.capture;path.replace_extension("bgra");
            std::ofstream raw(path,std::ios::binary);
            for(uint32_t y=0;y<slot.height;++y)
              raw.write(reinterpret_cast<const char*>(pixels)+size_t(y)*slot.row_bytes,slot.width*4);
            raw.close();if(!raw)result.error+="Native Metal guest BGRA evidence write failed";
            if(!result.pixels_match){path=slot.capture;path.replace_extension(".expected.bgra");std::ofstream reference(path,std::ios::binary);reference.write(reinterpret_cast<const char*>(slot.expected.data()),slot.expected.size());}
          }
        }
      } else {
        result.pixels_match = true;
      }
      if (first_error.empty()) first_error = result.error;
      ready.push_back(std::move(result));
      {
        std::lock_guard<std::mutex> lock(book->mutex);
        book->records[index] = {};
        --book->stats.in_flight;
      }
      // Release command first, then drawable/readback; all GPU work is finished.
      slot.command = nil;
      slot.drawable = nil;
      slot.readback = nil;
      slot = Slot{};
    }
    return first_error;
  }

  enum class PacingStatus { acquired, busy, error };

  // Reserve one presentation slot in the queue. In uncapped mode, return busy
  // immediately when all drawables or presentation command slots are already in
  // flight instead of blocking the executor thread on scanout or GPU completion.
  PacingStatus AcquirePresentPacing(bool nonblocking, bool& reserved, std::string& error) {
    reserved = false;
    std::unique_lock<std::mutex> lock(book->mutex);
    if (nonblocking) {
      if (!book->active) {
        error = "Native Metal backend is shutting down";
        return PacingStatus::error;
      }
      const auto now = std::chrono::steady_clock::now();
      const bool drawables_full =
          book->drawables_in_flight >= kSlotCount &&
          (now - book->last_drawable_submit) < std::chrono::milliseconds(20);
      if (drawables_full || book->pacing_in_flight >= kSlotCount) {
        ++book->stats.pacing_skips;
        ++book->stats.coalesced_presents;
        return PacingStatus::busy;
      }
      ++book->pacing_in_flight;
      reserved = true;
      return PacingStatus::acquired;
    }
    const uint32_t pacing_depth =
        std::clamp<uint32_t>(GetNativeMetalSettings().pacing_depth.Get(), 1u,
                             static_cast<uint32_t>(kSlotCount));
    const bool slot_ready = book->cv.wait_for(lock, std::chrono::milliseconds(500), [&] {
      return !book->active || book->pacing_in_flight < pacing_depth;
    });
    if (!book->active) {
      error = "Native Metal backend is shutting down";
      return PacingStatus::error;
    }
    if (!slot_ready) {
      ++book->stats.pacing_timeouts;
      return PacingStatus::acquired;
    }
    ++book->pacing_in_flight;
    reserved = true;
    return PacingStatus::acquired;
  }
  void ReleasePacing() {
    std::lock_guard<std::mutex> lock(book->mutex);
    if (book->pacing_in_flight) --book->pacing_in_flight;
    book->cv.notify_all();
  }
  bool DrainAsyncWorker(std::string& error) {
    std::unique_lock<std::mutex> lock(async_mutex);
    if (!async_worker_running) return true;
    async_cv.wait(lock, [&] {
      return async_count == 0 && !async_job_active;
    });
    if (async_last_error.empty()) return true;
    error = async_last_error;
    return false;
  }
  std::string StopAsyncWorker() {
    std::thread worker;
    {
      std::lock_guard<std::mutex> lock(async_mutex);
      if (!async_worker_running) return {};
      async_worker_stop = true;
      async_cv.notify_all();
      worker = std::move(async_worker);
      async_worker_running = false;
    }
    if (worker.joinable()) worker.join();
    std::lock_guard<std::mutex> lock(async_mutex);
    async_head = async_tail = async_count = 0;
    async_active_slot = kSlotCount;
    async_worker_stop = false;
    async_job_active = false;
    for (auto& c : async_copies) {
      c = {};
    }
    return std::move(async_last_error);
  }
};

Backend::Backend() : impl_(std::make_unique<Impl>()) {}

Backend::~Backend() {
  std::string error;
  Shutdown(error);
}

bool Backend::Initialize(void* borrowed_nsview, uint32_t width, uint32_t height,
                         std::string& error, bool inject_device_failure) {
  if (!OnMainThread(error)) return false;
  @autoreleasepool {
    if (impl_->initialized) {
      error = "Native Metal backend is already initialized; call Shutdown first";
      return false;
    }
    if (!borrowed_nsview) {
      error = "Native Metal Initialize requires a non-null borrowed NSView";
      return false;
    }
    NSView* parent = (__bridge NSView*)borrowed_nsview;
    if (![parent isKindOfClass:[NSView class]]) {
      error = "Native Metal Initialize borrowed object is not an NSView";
      return false;
    }
    if (@available(macOS 10.15.4, *)) {
      // Required for positive presentedTime accounting without UI dispatch.
    } else {
      error = "Native Metal lifecycle backend requires macOS 10.15.4 or later";
      return false;
    }
    id<MTLDevice> device = inject_device_failure ? nil : MTLCreateSystemDefaultDevice();
    if (!device) {
      error = inject_device_failure ? "Native Metal device failure (injected)"
                                    : "Native Metal has no system default device";
      return false;
    }
    size_t row_bytes = 0, byte_count = 0;
    if (!Layout(device, width, height, row_bytes, byte_count, error)) return false;
    id<MTLCommandQueue> queue = [device newCommandQueue];
    if (!queue) {
      error = "Native Metal could not allocate a command queue";
      return false;
    }
    id<MTLCommandQueue> present_queue = nil;
    id<MTLEvent> copy_ready = nil;
    id<MTLEvent> read_done = nil;
    if (GetNativeMetalSettings().separate_present_queue.Get()) {
      present_queue = [device newCommandQueue];
      copy_ready = [device newEvent];
      read_done = [device newEvent];
      if (!present_queue || !copy_ready || !read_done) {
        error = "Native Metal could not allocate the presentation queue and events";
        return false;
      }
      present_queue.label = @"Present.AsyncQuad";
      copy_ready.label = @"Present.CopyReady";
      read_done.label = @"Present.ReadDone";
    }
    NSView* child = [[CosmicMetalChildView alloc] initWithFrame:parent.bounds];
    CAMetalLayer* layer = [CAMetalLayer layer];
    if (!child || !layer) {
      error = "Native Metal could not allocate its child NSView/CAMetalLayer";
      return false;
    }
    layer.device = device;
    layer.pixelFormat = MTLPixelFormatBGRA8Unorm;
    layer.framebufferOnly = YES;
    layer.maximumDrawableCount = kSlotCount;
    layer.presentsWithTransaction = NO;
    auto present_mode = REX_SETTINGS().Find("nxr.present_mode");
    // Keep displaySyncEnabled = YES for both "vsync" and "mailbox" (tear-free scanout;
    // uncapped_present skips nextDrawable when all kSlotCount drawables are in flight).
    // Only disable displaySyncEnabled when explicitly requested via "immediate".
    const bool immediate_present =
        present_mode.has_value() && present_mode.value() &&
        present_mode.value()->GetText() == "immediate";
    layer.displaySyncEnabled = immediate_present ? NO : YES;
    auto gpu_vsync = REX_SETTINGS().Find("gpu.vsync");
    impl_->uncapped_present =
        (present_mode && *present_mode && (*present_mode)->GetText() == "mailbox") ||
        (gpu_vsync.has_value() && gpu_vsync.value() &&
         gpu_vsync.value()->GetText() == "false");
    // A hidden or occluded layer must not strand the worker during shutdown.
    layer.allowsNextDrawableTimeout = YES;
    layer.contentsScale = parent.window ? parent.window.backingScaleFactor : 1.0;
    layer.opaque = YES;
    layer.contentsGravity = kCAGravityResizeAspect;
    layer.colorspace = nullptr;
    layer.drawableSize = (width && height) ? CGSizeMake(width, height)
                                           : CGSizeMake(1, 1);
    child.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    child.wantsLayer = YES;
    child.layer = layer;
    layer.frame = child.bounds;
    child.hidden = (width == 0 || height == 0);
    // No assignment to parent.wantsLayer, parent.layer, or the parent's frame.
    [parent addSubview:child];
    [CATransaction flush];
    impl_->device = device;
    impl_->queue = queue;
    impl_->present_queue = present_queue;
    impl_->copy_ready = copy_ready;
    impl_->read_done = read_done;
    impl_->next_copy_value = impl_->last_read_value = 0;
    impl_->child = child;
    impl_->layer = layer;
    impl_->width = width;
    impl_->height = height;
    impl_->row_bytes = row_bytes;
    impl_->byte_count = byte_count;
    {
      std::lock_guard<std::mutex> lock(impl_->book->mutex);
      ++impl_->book->generation;
      impl_->book->active = true;
      impl_->book->stats = {};
      impl_->book->records = {};
      impl_->book->pending_callbacks = 0;
      impl_->book->presented_next = 0;
      impl_->book->presented_count = 0;
      impl_->book->pacing_in_flight = 0;
      impl_->book->drawables_in_flight = 0;
      impl_->book->last_drawable_submit = {};
    }
    impl_->initialized = true;
    return true;
  }
}

bool Backend::Resize(uint32_t width, uint32_t height, std::string& error) {
  if (!OnMainThread(error)) return false;
  @autoreleasepool {
    std::lock_guard<std::mutex> slot_lock(impl_->slot_mutex);
    if (!impl_->initialized) {
      error = "Native Metal Resize requires Initialize";
      return false;
    }
    if (!impl_->child.superview || impl_->child.layer != impl_->layer) {
      error = "Native Metal owned child view/layer is detached or replaced";
      return false;
    }
    const CGFloat scale = impl_->child.window ? impl_->child.window.backingScaleFactor : 1.0;
    if (impl_->layer.contentsScale != scale) impl_->layer.contentsScale = scale;
    const CGRect bounds = impl_->child.bounds;
    if (!CGRectEqualToRect(impl_->layer.frame, bounds)) impl_->layer.frame = bounds;
    if (impl_->width == width && impl_->height == height) return true;
    size_t row_bytes = 0, byte_count = 0;
    if (!Layout(impl_->device, width, height, row_bytes, byte_count, error)) return false;
    // Existing slots retain their own drawable, dimensions and aligned buffer.
    if (width && height) impl_->layer.drawableSize = CGSizeMake(width, height);
    impl_->child.hidden = (width == 0 || height == 0);
    impl_->width = width;
    impl_->height = height;
    impl_->row_bytes = row_bytes;
    impl_->byte_count = byte_count;
    return true;
  }
}

SubmitResult Backend::ClearPresent(uint32_t rgba,
                                   const std::filesystem::path& capture,
                                   std::string& error) {
  return Submit(rgba, {}, capture, error);
}

SubmitResult Backend::PresentPixels(std::span<const uint8_t> bgra,
                                   const std::filesystem::path& capture,
                                   std::string& error) {
  if (bgra.empty() || bgra.size()!=size_t(impl_->width)*impl_->height*4) {
    error="Native Metal guest composition size differs from drawable";
    return SubmitResult::error;
  }
  return Submit(0,bgra,capture,error);
}

SubmitResult Backend::PresentQuadAsync(uint32_t source_width, uint32_t source_height,
                                       uint32_t swizzle, const std::array<uint32_t, 256>& gamma,
                                       std::span<const float> letterbox_rect,
                                       void* front_texture, uint64_t guest_frame_id,
                                       double min_present_duration_s, std::string& error) {
  if (!front_texture || !source_width || !source_height || letterbox_rect.size() != 4) {
    error = "Native Metal PresentQuadAsync invalid source or letterbox";
    return SubmitResult::error;
  }
  if (!impl_->initialized) {
    error = "Native Metal PresentQuadAsync requires Initialize";
    return SubmitResult::error;
  }
  @autoreleasepool {
    id<MTLTexture> src_tex = (__bridge id<MTLTexture>)front_texture;
    if (src_tex.width < source_width || src_tex.height < source_height ||
        src_tex.pixelFormat != MTLPixelFormatRGBA8Unorm) {
      error = "Native Metal presentation source texture invalid";
      return SubmitResult::error;
    }
    size_t copy_idx = 0;
    id<MTLTexture> dst_tex = nil;
    bool superseded = false;
    {
      std::unique_lock<std::mutex> lock(impl_->async_mutex);
      if (impl_->async_worker_stop) {
        error = "Native Metal backend is shutting down";
        return SubmitResult::error;
      }
      if (!impl_->async_worker_running) {
        impl_->async_worker_stop = false;
        impl_->async_last_error.clear();
        impl_->async_worker_running = true;
        impl_->async_worker = std::thread([this]() {
          for (;;) {
            Impl::AsyncPresentJob job{};
            id<MTLTexture> job_tex = nil;
            {
              std::unique_lock<std::mutex> wlock(impl_->async_mutex);
              impl_->async_cv.wait(wlock, [&] {
                return impl_->async_count > 0 || impl_->async_worker_stop;
              });
              if (impl_->async_count == 0 && impl_->async_worker_stop) break;
              job = impl_->async_queue[impl_->async_head];
              impl_->async_head = (impl_->async_head + 1) % kSlotCount;
              --impl_->async_count;
              impl_->async_active_slot = job.copy_slot;
              impl_->async_job_active = true;
              job_tex = impl_->async_copies[job.copy_slot].texture;
            }
            std::string job_error;
            std::vector<uint8_t> dummy_bgra;
            const SubmitResult res = PresentQuadImpl(
                {}, job.source_width, job.source_height, job.swizzle, job.gamma,
                job.letterbox, dummy_bgra, {}, job_error, nullptr,
                (__bridge void*)job_tex, job.guest_frame_id, nullptr,
                job.min_present_duration_s, job.copy_value);
            {
              std::lock_guard<std::mutex> wlock(impl_->async_mutex);
              // Only committed reads signal read_done. A busy, skipped or
              // superseded job must never create an unsatisfiable GPU wait.
              if (res == SubmitResult::submitted)
                impl_->async_copies[job.copy_slot].last_read = job.copy_value;
              impl_->async_copies[job.copy_slot].in_use = false;
              impl_->async_active_slot = kSlotCount;
              impl_->async_job_active = false;
              if (res == SubmitResult::error && impl_->async_last_error.empty()) {
                impl_->async_last_error = job_error.empty() ? "async present failed" : job_error;
              }
            }
            impl_->async_cv.notify_all();
          }
        });
      }
      // Each ring entry owns its matching texture until the worker submits
      // its read. The worker removes the active entry before releasing this
      // mutex, so only the last still-queued gameplay job can be replaced.
      // Never jump across or replace a duration-paced movie frame.
      impl_->async_cv.wait(lock, [&] {
        if (impl_->async_worker_stop || !impl_->async_last_error.empty()) return true;
        copy_idx = impl_->async_tail;
        const bool full = impl_->async_copies[copy_idx].in_use;
        if (min_present_duration_s == 0.0 && impl_->async_count &&
            (impl_->uncapped_present || full)) {
          const size_t last = (copy_idx + kSlotCount - 1) % kSlotCount;
          if (last != impl_->async_active_slot &&
              impl_->async_queue[last].min_present_duration_s == 0.0) {
            copy_idx = last;
            superseded = true;
            return true;
          }
        }
        return !full;
      });
      if (!impl_->async_last_error.empty()) {
        error = impl_->async_last_error;
        return SubmitResult::error;
      }
      if (impl_->async_worker_stop) {
        error = "Native Metal backend is shutting down";
        return SubmitResult::error;
      }
      auto& slot_copy = impl_->async_copies[copy_idx];
      const uint32_t w = uint32_t(src_tex.width);
      const uint32_t h = uint32_t(src_tex.height);
      const MTLPixelFormat fmt = src_tex.pixelFormat;
      if (!slot_copy.texture || slot_copy.width != w || slot_copy.height != h ||
          slot_copy.format != fmt) {
        auto td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:fmt
                                                                     width:w
                                                                    height:h
                                                                 mipmapped:NO];
        td.storageMode = MTLStorageModePrivate;
        td.usage = MTLTextureUsageShaderRead;
        dst_tex = [impl_->device newTextureWithDescriptor:td];
        if (!dst_tex) {
          error = "Native Metal async present copy texture allocation failed";
          return SubmitResult::error;
        }
      } else {
        dst_tex = slot_copy.texture;
      }
      id<MTLCommandBuffer> blit_cmd = [impl_->queue commandBuffer];
      if (slot_copy.last_read && dst_tex == slot_copy.texture)
        [blit_cmd encodeWaitForEvent:impl_->read_done value:slot_copy.last_read];
      id<MTLBlitCommandEncoder> blit = blit_cmd ? [blit_cmd blitCommandEncoder] : nil;
      if (!blit) {
        error = "Native Metal async present blit encoder failed";
        return SubmitResult::error;
      }
      blit.label = @"Present.AsyncCopy";
      [blit copyFromTexture:src_tex
                sourceSlice:0
                sourceLevel:0
               sourceOrigin:MTLOriginMake(0, 0, 0)
                 sourceSize:MTLSizeMake(w, h, 1)
                  toTexture:dst_tex
           destinationSlice:0
           destinationLevel:0
          destinationOrigin:MTLOriginMake(0, 0, 0)];
      [blit endEncoding];
      const uint64_t copy_value = impl_->present_queue ? ++impl_->next_copy_value : 0;
      if (copy_value)
        [blit_cmd encodeSignalEvent:impl_->copy_ready value:copy_value];
      [blit_cmd commit];

      Impl::AsyncPresentJob job{};
      job.copy_value = copy_value;
      job.copy_slot = copy_idx;
      job.source_width = source_width;
      job.source_height = source_height;
      job.swizzle = swizzle;
      job.gamma = gamma;
      std::copy_n(letterbox_rect.data(), 4, job.letterbox.data());
      job.guest_frame_id = guest_frame_id;
      job.min_present_duration_s = min_present_duration_s;
      // Publish only after a successful blit commit. Allocation or encoder
      // failure leaves a superseded job and its original texture intact.
      slot_copy.texture = dst_tex;
      slot_copy.last_read = 0;  // Further copies are ordered on the guest queue.
      slot_copy.width = w;
      slot_copy.height = h;
      slot_copy.format = fmt;
      slot_copy.in_use = true;
      impl_->async_queue[copy_idx] = job;
      if (!superseded) {
        impl_->async_tail = (copy_idx + 1) % kSlotCount;
        ++impl_->async_count;
      }
    }
    if (superseded) {
      std::lock_guard<std::mutex> book_lock(impl_->book->mutex);
      ++impl_->book->stats.queued_replacements;
      ++impl_->book->stats.coalesced_presents;
    }
    impl_->async_cv.notify_one();
    return SubmitResult::submitted;
  }
}

SubmitResult Backend::PresentQuad(std::span<const uint8_t> rgba, uint32_t source_width,
                                  uint32_t source_height, uint32_t swizzle,
                                  const std::array<uint32_t,256>& gamma,
                                  std::span<const float> letterbox_rect,
                                  std::span<const uint8_t> expected_bgra,
                                  const std::filesystem::path& capture, std::string& error,
                                  const FrontBuffer* raw_front,
                                  void* front_texture, uint64_t guest_frame_id,
                                  const TemporalInputs* temporal,
                                  double min_present_duration_s) {
  if (!impl_->DrainAsyncWorker(error)) return SubmitResult::error;
  return PresentQuadImpl(rgba, source_width, source_height, swizzle, gamma,
                         letterbox_rect, expected_bgra, capture, error,
                         raw_front, front_texture, guest_frame_id, temporal,
                         min_present_duration_s);
}

SubmitResult Backend::PresentQuadImpl(std::span<const uint8_t> rgba, uint32_t source_width,
                                      uint32_t source_height, uint32_t swizzle,
                                      const std::array<uint32_t,256>& gamma,
                                      std::span<const float> letterbox_rect,
                                      std::span<const uint8_t> expected_bgra,
                                      const std::filesystem::path& capture, std::string& error,
                                      const FrontBuffer* raw_front,
                                      void* front_texture, uint64_t guest_frame_id,
                                      const TemporalInputs* temporal,
                                      double min_present_duration_s, uint64_t copy_ready_value) {
  if (!source_width || !source_height || (!front_texture && !raw_front && rgba.size()!=size_t(source_width)*source_height*4) ||
      letterbox_rect.size()!=4 ||
      (!capture.empty() && !expected_bgra.empty() && expected_bgra.size()!=size_t(impl_->width)*impl_->height*4)) {
    error="Native Metal PresentQuad invalid source or capture reference";
    return SubmitResult::error;
  }
  if(!front_texture && raw_front){
    FrontBuffer relative=*raw_front;relative.physical_address=0;
    std::vector<uint32_t> checked;
    if(relative.width!=source_width || relative.height!=source_height ||
       !FrontBufferAddresses(relative,rgba.size(),checked,error)) {
      if(error.empty())error="Presentation raw layout differs from source dimensions";
      return SubmitResult::error;
    }
  }
  // GPU-resident front_texture presentation uses CAMetalLayer with
  // presentsWithTransaction = NO, which is thread-safe off the AppKit thread
  // and avoids blocking Main XThread on a main-thread dispatch_sync.
  if (!front_texture && ![NSThread isMainThread]) {
    __block SubmitResult dispatched_res = SubmitResult::error;
    dispatch_sync(dispatch_get_main_queue(), ^{
      dispatched_res = this->PresentQuadImpl(rgba, source_width, source_height, swizzle, gamma,
                                             letterbox_rect, expected_bgra, capture, error,
                                             raw_front, front_texture, guest_frame_id, temporal,
                                             min_present_duration_s);
    });
    return dispatched_res;
  }
  @autoreleasepool {
    // Guest-path CPU pacing: wait for a pacing credit *before* acquiring
    // slot_mutex so AppKit Poll()/Retire()/Resize() are never blocked while
    // the consumer thread waits on GPU completion. Main-thread diagnostic
    // submits are not paced; they must never block AppKit.
    const bool paced_present = front_texture != nullptr;
    const bool nonblocking_uncapped = paced_present && capture.empty() && expected_bgra.empty() &&
                                      !temporal && min_present_duration_s == 0.0 &&
                                      impl_->uncapped_present;
    bool pacing_reserved = false;
    struct PacingGuard {
      Impl* impl;
      bool& reserved;
      ~PacingGuard() { if (reserved) impl->ReleasePacing(); }
    } pacing_guard{impl_.get(), pacing_reserved};
    if (paced_present) {
      const auto pacing = impl_->AcquirePresentPacing(nonblocking_uncapped, pacing_reserved, error);
      if (pacing == Impl::PacingStatus::busy) return SubmitResult::busy;
      if (pacing == Impl::PacingStatus::error) {
        std::lock_guard<std::mutex> slot_lock(impl_->slot_mutex);
        if (!impl_->initialized) error = "Native Metal PresentQuad requires Initialize";
        return SubmitResult::error;
      }
    }
    size_t index = 0;
    CAMetalLayer* layer = nil;
    {
      std::lock_guard<std::mutex> slot_lock(impl_->slot_mutex);
      if (!impl_->initialized) {
        error = "Native Metal PresentQuad requires Initialize";
        return SubmitResult::error;
      }
      if (impl_->width == 0 || impl_->height == 0) return SubmitResult::suspended;
      impl_->Retire();
      while (index < kSlotCount && (impl_->slots[index].frame || impl_->slot_reserved[index])) ++index;
      if (index == kSlotCount) {
        { std::lock_guard<std::mutex> lock(impl_->book->mutex); ++impl_->book->stats.dropped_busy_slots; }
        error = "Native Metal busy: three in-flight slots; call Poll to retire them";
        return SubmitResult::busy;
      }
      impl_->slot_reserved[index] = true;
      layer = impl_->layer;
      const BOOL framebuffer_only = capture.empty();
      if (layer.framebufferOnly != framebuffer_only)
        layer.framebufferOnly = framebuffer_only;
    }
    struct SlotReserveGuard {
      Impl* impl;
      size_t index;
      bool active = true;
      ~SlotReserveGuard() {
        if (active) {
          std::lock_guard<std::mutex> slot_lock(impl->slot_mutex);
          impl->slot_reserved[index] = false;
        }
      }
    } reserve_guard{impl_.get(), index};
    id<CAMetalDrawable> drawable = [layer nextDrawable];
    if (!drawable) {
      { std::lock_guard<std::mutex> lock(impl_->book->mutex); ++impl_->book->stats.dropped_no_drawable; }
      error = "Native Metal nextDrawable unavailable; pump AppKit and retry";
      return SubmitResult::busy;
    }
    std::lock_guard<std::mutex> slot_lock(impl_->slot_mutex);
    if (!impl_->initialized) {
      error = "Native Metal PresentQuad requires Initialize";
      return SubmitResult::error;
    }
    if (impl_->width == 0 || impl_->height == 0) return SubmitResult::suspended;
    id<MTLTexture> target_tex = drawable.texture;
    const uint32_t dst_w = uint32_t(target_tex.width);
    const uint32_t dst_h = uint32_t(target_tex.height);
    std::array<float, 4> vp = {letterbox_rect[0], letterbox_rect[1], letterbox_rect[2], letterbox_rect[3]};
    if (dst_w != impl_->width || dst_h != impl_->height ||
        vp[0] < 0.0f || vp[1] < 0.0f ||
        vp[0] + vp[2] > float(dst_w) + 0.5f ||
        vp[1] + vp[3] > float(dst_h) + 0.5f) {
      const float s = std::min(float(dst_w) / float(source_width), float(dst_h) / float(source_height));
      const uint32_t rw = std::max(1u, uint32_t(float(source_width) * s));
      const uint32_t rh = std::max(1u, uint32_t(float(source_height) * s));
      vp[0] = float((dst_w - rw) / 2);
      vp[1] = float((dst_h - rh) / 2);
      vp[2] = float(rw);
      vp[3] = float(rh);
    }
    id<MTLTexture> src_tex = nil;
    if (front_texture) {
      src_tex = (__bridge id<MTLTexture>)front_texture;
      if (src_tex.width < source_width || src_tex.height < source_height ||
          src_tex.pixelFormat != MTLPixelFormatRGBA8Unorm) {
        error = "Native Metal presentation source texture invalid";
        return SubmitResult::error;
      }
    } else {
      src_tex = impl_->present_sources[index];
      if (!src_tex || src_tex.width!=source_width || src_tex.height!=source_height) {
        auto td=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:source_width height:source_height mipmapped:NO];
        td.storageMode=MTLStorageModePrivate;td.usage=MTLTextureUsageShaderRead|MTLTextureUsageShaderWrite;
        src_tex=[impl_->device newTextureWithDescriptor:td];
        if(!src_tex){error="Native Metal presentation source allocation failed";return SubmitResult::error;}
        impl_->present_sources[index]=src_tex;
      }
      auto raw_buffer=impl_->present_raw[index];
      if(!raw_buffer || raw_buffer.length<rgba.size()) {
        raw_buffer=[impl_->device newBufferWithLength:rgba.size() options:MTLResourceStorageModeShared];
        impl_->present_raw[index]=raw_buffer;
      }
      if(!raw_buffer){error="Presentation staging allocation failed";return SubmitResult::error;}
      std::memcpy(raw_buffer.contents,rgba.data(),rgba.size());
    }

    static id<MTLRenderPipelineState> s_quad_pso = nil;
    static id<MTLComputePipelineState> s_decode_pso = nil;
    if (!s_quad_pso) {
      NSString* src = @R"(
        #include <metal_stdlib>
        using namespace metal;
        kernel void decode(device const uint* source [[buffer(0)]],constant uint4& p [[buffer(1)]],
                           texture2d<float,access::write> target [[texture(0)]],uint2 xy [[thread_position_in_grid]]) {
          if(xy.x>=target.get_width() || xy.y>=target.get_height())return;
          uint x=xy.x,y=xy.y,offset;
          if(p.y) {
            uint pitch=(p.x+31)&~31u;
            uint macro=((x>>5)+(y>>5)*(pitch>>5))<<9;
            uint micro=((x&7)+((y&14)<<2))<<2;
            uint o=macro+((micro&~15u)<<1)+(micro&15)+((y&1)<<4);
            offset=((o&~511u)<<3)+((y&16)<<7)+((o&448)<<2)+(((((y&8)>>2)+(x>>3))&3)<<6)+(o&63);
          } else offset=(y*p.x+x)*4;
          if(offset/4>=p.w)return;
          uint v=source[offset/4];
          if(p.z==1)v=((v<<8)&0xff00ff00u)|((v>>8)&0x00ff00ffu);
          else if(p.z==2)v=((v&255)<<24)|((v&65280)<<8)|((v>>8)&65280)|(v>>24);
          else if(p.z==3)v=(v>>16)|(v<<16);
          target.write(float4(v&255,(v>>8)&255,(v>>16)&255,v>>24)/255.0f,xy);
        }
        struct VertexOut { float4 pos [[position]]; float2 uv; };
        vertex VertexOut vs(uint vid [[vertex_id]]) {
          float2 pos[4] = { float2(-1, 1), float2(1, 1), float2(-1, -1), float2(1, -1) };
          float2 uv[4]  = { float2(0, 0), float2(1, 0), float2(0, 1), float2(1, 1) };
          VertexOut out;
          out.pos = float4(pos[vid], 0, 1);
          out.uv = uv[vid];
          return out;
        }
        struct PresentParams {
          uint swizzle;
          uint gamma_identity;
          float sharpness;
          uint fxaa;
          uint present_nearest;
        };
        static inline half3 sample_swizzled(texture2d<half,access::sample> tex, sampler s,
                                            float2 uv, uint sw) {
          half4 c = tex.sample(s, uv);
          if ((sw & 0x1ffu) == 0x88u) return c.rgb;
          uint ch0 = sw & 7u;
          uint ch1 = (sw >> 3) & 7u;
          uint ch2 = (sw >> 6) & 7u;
          return half3(ch0 < 4u ? c[ch0] : half(ch0 & 1u),
                       ch1 < 4u ? c[ch1] : half(ch1 & 1u),
                       ch2 < 4u ? c[ch2] : half(ch2 & 1u));
        }
        static inline half fxaa_luma(half3 rgb) {
          return dot(rgb, half3(0.299h, 0.587h, 0.114h));
        }
        fragment half4 ps(VertexOut in [[stage_in]],
                          texture2d<half,access::sample> tex [[texture(0)]],
                          texture2d<half,access::read> lut [[texture(1)]],
                          constant PresentParams& params [[buffer(0)]]) {
          constexpr sampler s(coord::normalized, address::clamp_to_edge, filter::linear);
          constexpr sampler s_nearest(coord::normalized, address::clamp_to_edge, filter::nearest);
          float2 inv_size = float2(1.0f / float(tex.get_width()), 1.0f / float(tex.get_height()));
          half3 rgb = (params.present_nearest != 0u)
              ? sample_swizzled(tex, s_nearest, in.uv, params.swizzle)
              : sample_swizzled(tex, s, in.uv, params.swizzle);
          if (params.fxaa != 0u) {
            half lumaM = fxaa_luma(rgb);
            half lumaN = fxaa_luma(sample_swizzled(tex, s, in.uv + float2(0.0f, -inv_size.y), params.swizzle));
            half lumaS = fxaa_luma(sample_swizzled(tex, s, in.uv + float2(0.0f, inv_size.y), params.swizzle));
            half lumaW = fxaa_luma(sample_swizzled(tex, s, in.uv + float2(-inv_size.x, 0.0f), params.swizzle));
            half lumaE = fxaa_luma(sample_swizzled(tex, s, in.uv + float2(inv_size.x, 0.0f), params.swizzle));
            half lumaMin = min(lumaM, min(min(lumaN, lumaS), min(lumaW, lumaE)));
            half lumaMax = max(lumaM, max(max(lumaN, lumaS), max(lumaW, lumaE)));
            half lumaRange = lumaMax - lumaMin;
            if (lumaRange >= max(half(0.0312h), lumaMax * half(0.125h))) {
              half lumaNW = fxaa_luma(sample_swizzled(tex, s, in.uv + float2(-inv_size.x, -inv_size.y), params.swizzle));
              half lumaNE = fxaa_luma(sample_swizzled(tex, s, in.uv + float2(inv_size.x, -inv_size.y), params.swizzle));
              half lumaSW = fxaa_luma(sample_swizzled(tex, s, in.uv + float2(-inv_size.x, inv_size.y), params.swizzle));
              half lumaSE = fxaa_luma(sample_swizzled(tex, s, in.uv + float2(inv_size.x, inv_size.y), params.swizzle));
              half lumaNS = lumaN + lumaS;
              half lumaWE = lumaW + lumaE;
              half subpixNSWE = lumaNS + lumaWE;
              half subpixNWSWNESE = lumaNW + lumaSW + lumaNE + lumaSE;
              half edgeH = abs(half(-2.0h) * lumaW + lumaNW + lumaSW) +
                           abs(half(-2.0h) * lumaM + lumaNS) * half(2.0h) +
                           abs(half(-2.0h) * lumaE + lumaNE + lumaSE);
              half edgeV = abs(half(-2.0h) * lumaN + lumaNW + lumaNE) +
                           abs(half(-2.0h) * lumaM + lumaWE) * half(2.0h) +
                           abs(half(-2.0h) * lumaS + lumaSW + lumaSE);
              bool isH = edgeH >= edgeV;
              float stepLen = isH ? inv_size.y : inv_size.x;
              half luma1 = isH ? lumaN : lumaW;
              half luma2 = isH ? lumaS : lumaE;
              half grad1 = luma1 - lumaM;
              half grad2 = luma2 - lumaM;
              bool is1Steepest = abs(grad1) >= abs(grad2);
              half gradScaled = half(0.25h) * max(abs(grad1), abs(grad2));
              half lumaLocalAvg;
              if (is1Steepest) {
                stepLen = -stepLen;
                lumaLocalAvg = half(0.5h) * (luma1 + lumaM);
              } else {
                lumaLocalAvg = half(0.5h) * (luma2 + lumaM);
              }
              float2 curUv = in.uv;
              if (isH) curUv.y += stepLen * 0.5f; else curUv.x += stepLen * 0.5f;
              float2 off = isH ? float2(inv_size.x, 0.0f) : float2(0.0f, inv_size.y);
              float2 uv1 = curUv - off;
              float2 uv2 = curUv + off;
              half lumaEnd1 = fxaa_luma(sample_swizzled(tex, s, uv1, params.swizzle)) - lumaLocalAvg;
              half lumaEnd2 = fxaa_luma(sample_swizzled(tex, s, uv2, params.swizzle)) - lumaLocalAvg;
              bool reached1 = abs(lumaEnd1) >= gradScaled;
              bool reached2 = abs(lumaEnd2) >= gradScaled;
              const float steps[7] = {1.5f, 2.0f, 2.0f, 2.0f, 4.0f, 8.0f, 8.0f};
              for (int k = 0; k < 7 && !(reached1 && reached2); ++k) {
                if (!reached1) {
                  uv1 -= off * steps[k];
                  lumaEnd1 = fxaa_luma(sample_swizzled(tex, s, uv1, params.swizzle)) - lumaLocalAvg;
                  reached1 = abs(lumaEnd1) >= gradScaled;
                }
                if (!reached2) {
                  uv2 += off * steps[k];
                  lumaEnd2 = fxaa_luma(sample_swizzled(tex, s, uv2, params.swizzle)) - lumaLocalAvg;
                  reached2 = abs(lumaEnd2) >= gradScaled;
                }
              }
              float dist1 = isH ? (in.uv.x - uv1.x) : (in.uv.y - uv1.y);
              float dist2 = isH ? (uv2.x - in.uv.x) : (uv2.y - in.uv.y);
              bool isDir1 = dist1 < dist2;
              float distMin = min(dist1, dist2);
              bool goodSpan = ((isDir1 ? lumaEnd1 : lumaEnd2) < half(0.0h)) != ((lumaM - lumaLocalAvg) < half(0.0h));
              float edgeOffset = goodSpan ? (-distMin / max(dist1 + dist2, 1e-6f) + 0.5f) : 0.0f;
              half subpixA = subpixNSWE * half(2.0h) + subpixNWSWNESE;
              half subpixB = clamp(abs((subpixA / half(12.0h)) - lumaM) / lumaRange, half(0.0h), half(1.0h));
              half subpixC = (half(-2.0h) * subpixB + half(3.0h)) * subpixB * subpixB;
              half subpixF = subpixC * subpixC * half(0.75h);
              float finalOffset = max(edgeOffset, float(subpixF));
              float2 finalUv = in.uv;
              if (isH) finalUv.y += finalOffset * stepLen; else finalUv.x += finalOffset * stepLen;
              rgb = sample_swizzled(tex, s, finalUv, params.swizzle);
            }
          }
          if (params.sharpness > 0.0f) {
            half3 e = rgb;
            half3 b = sample_swizzled(tex, s, in.uv + float2(0.0f, -inv_size.y), params.swizzle);
            half3 d = sample_swizzled(tex, s, in.uv + float2(-inv_size.x, 0.0f), params.swizzle);
            half3 f = sample_swizzled(tex, s, in.uv + float2(inv_size.x, 0.0f), params.swizzle);
            half3 h = sample_swizzled(tex, s, in.uv + float2(0.0f, inv_size.y), params.swizzle);
            half3 mn = min(min(min(b, d), min(f, h)), e);
            half3 mx = max(max(max(b, d), max(f, h)), e);
            half3 amp = sqrt(saturate(min(mn, half3(1.0h) - mx) / max(mx, half3(1e-4h))));
            half peak = half(-1.0f / mix(8.0f, 5.0f, params.sharpness));
            half3 w = amp * peak;
            rgb = saturate((e + (b + d + f + h) * w) / (half(1.0h) + half(4.0h) * w));
          }
          half3 swz = saturate(rgb);
          if (params.gamma_identity != 0) return half4(swz, half(1.0));
          uint3 idx = uint3(round(swz * half(255.0)));
          return half4(lut.read(uint2(idx.x, 0)).r,
                       lut.read(uint2(idx.y, 0)).g,
                       lut.read(uint2(idx.z, 0)).b, half(1.0));
        }
      )";
      NSError* n = nil;
      auto opt = [MTLCompileOptions new];
      if (@available(macOS 15.0, *)) {
        opt.mathMode = MTLMathModeFast;
      } else {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
        opt.fastMathEnabled = YES;
#pragma clang diagnostic pop
      }
      auto lib = [impl_->device newLibraryWithSource:src options:opt error:&n];
      if (!lib) { error = "Quad presentation library compilation failed: " + Text(n.localizedDescription); return SubmitResult::error; }
      s_decode_pso=[impl_->device newComputePipelineStateWithFunction:[lib newFunctionWithName:@"decode"] error:&n];
      if(!s_decode_pso){error="Presentation decode pipeline failed: "+Text(n.localizedDescription);return SubmitResult::error;}
      auto pd = [MTLRenderPipelineDescriptor new];
      pd.vertexFunction = [lib newFunctionWithName:@"vs"];
      pd.fragmentFunction = [lib newFunctionWithName:@"ps"];
      pd.colorAttachments[0].pixelFormat = target_tex.pixelFormat;
      s_quad_pso = [impl_->device newRenderPipelineStateWithDescriptor:pd error:&n];
      if (!s_quad_pso) { error = "Quad presentation PSO creation failed: " + Text(n.localizedDescription); return SubmitResult::error; }
    }

    id<MTLCommandQueue> quad_queue = copy_ready_value ? impl_->present_queue : impl_->queue;
    id<MTLCommandBuffer> command = [quad_queue commandBuffer];
    if (!command) {
      error = "Native Metal could not allocate the presentation command buffer";
      return SubmitResult::error;
    }
    if (copy_ready_value) {
      [command encodeWaitForEvent:impl_->copy_ready value:copy_ready_value];
    } else if (impl_->last_read_value) {
      // DrainAsyncWorker drains CPU submissions only. Order synchronous
      // captures and shared upscaler resources after the last async draw.
      [command encodeWaitForEvent:impl_->read_done value:impl_->last_read_value];
    }
    if (!front_texture) {
      auto compute=[command computeCommandEncoder];
      [compute setComputePipelineState:s_decode_pso];
      uint32_t decode_params[4]={raw_front?raw_front->pitch:source_width,raw_front?uint32_t(raw_front->tiled):0,raw_front?raw_front->endian:0,uint32_t(rgba.size()/4)};
      [compute setBuffer:impl_->present_raw[index] offset:0 atIndex:0];
      [compute setBytes:decode_params length:sizeof(decode_params) atIndex:1];
      [compute setTexture:src_tex atIndex:0];
      [compute dispatchThreads:MTLSizeMake(source_width,source_height,1) threadsPerThreadgroup:MTLSizeMake(8,8,1)];
      [compute endEncoding];
    }
    id<MTLTexture> sample_tex = src_tex;
    const uint32_t out_w = (vp[2] >= 1.0f) ? uint32_t(vp[2] + 0.5f) : dst_w;
    const uint32_t out_h = (vp[3] >= 1.0f) ? uint32_t(vp[3] + 0.5f) : dst_h;
    bool used_temporal_fx = false;
    const bool want_temporal_fx =
        GetNativeMetalSettings().metalfx.Get() &&
        GetNativeMetalSettings().metalfx_temporal.Get() &&
        capture.empty();
    if (want_temporal_fx && src_tex && src_tex.storageMode == MTLStorageModePrivate &&
        out_w >= uint32_t(src_tex.width) && out_h >= uint32_t(src_tex.height) &&
        temporal && temporal->depth_texture &&
        [MTLFXTemporalScalerDescriptor supportsDevice:impl_->device]) {
      id<MTLTexture> depth_in = (__bridge id<MTLTexture>)temporal->depth_texture;
      const uint32_t in_w = uint32_t(src_tex.width);
      const uint32_t in_h = uint32_t(src_tex.height);
      if (depth_in && depth_in.width == in_w && depth_in.height == in_h) {
        if (!impl_->temporal_mv_pso) {
          static NSString* const kMvMsl = @R"MSL(
#include <metal_stdlib>
using namespace metal;
struct MvParams {
  float4x4 cur_to_prev;
  uint width;
  uint height;
  uint has_matrix;
  uint depth_reversed;
};
static inline float2 compute_mv(uint2 gid, float z, constant MvParams& p) {
  if (!p.has_matrix) return float2(0.0f);
  if ((!p.depth_reversed && z >= 0.99999f) || (p.depth_reversed && z <= 0.00001f)) {
    return float2(0.0f);
  }
  float2 cur_px = float2(gid) + 0.5f;
  float2 ndc_xy = float2(cur_px.x / float(p.width) * 2.0f - 1.0f,
                         1.0f - cur_px.y / float(p.height) * 2.0f);
  float4 prev_clip = p.cur_to_prev * float4(ndc_xy, z, 1.0f);
  if (prev_clip.w <= 1e-5f) return float2(0.0f);
  float2 prev_ndc = prev_clip.xy / prev_clip.w;
  float2 prev_px = float2((prev_ndc.x * 0.5f + 0.5f) * float(p.width),
                          (0.5f - prev_ndc.y * 0.5f) * float(p.height));
  return prev_px - cur_px;
}
kernel void build_temporal_inputs(
    depth2d<float, access::read> depth_in [[texture(0)]],
    texture2d<float, access::write> depth_out [[texture(1)]],
    texture2d<half, access::write> motion_out [[texture(2)]],
    constant MvParams& p [[buffer(0)]],
    uint2 gid [[thread_position_in_grid]]) {
  if (gid.x >= p.width || gid.y >= p.height) return;
  float z = depth_in.read(gid);
  depth_out.write(float4(z, 0.0f, 0.0f, 1.0f), gid);
  float2 mv = compute_mv(gid, z, p);
  motion_out.write(half4(half(mv.x), half(mv.y), 0.0h, 0.0h), gid);
}
kernel void build_temporal_inputs_ms(
    depth2d_ms<float, access::read> depth_in [[texture(0)]],
    texture2d<float, access::write> depth_out [[texture(1)]],
    texture2d<half, access::write> motion_out [[texture(2)]],
    constant MvParams& p [[buffer(0)]],
    uint2 gid [[thread_position_in_grid]]) {
  if (gid.x >= p.width || gid.y >= p.height) return;
  float z = depth_in.read(gid, 0);
  depth_out.write(float4(z, 0.0f, 0.0f, 1.0f), gid);
  float2 mv = compute_mv(gid, z, p);
  motion_out.write(half4(half(mv.x), half(mv.y), 0.0h, 0.0h), gid);
}
)MSL";
          NSError* merr = nil;
          id<MTLLibrary> mlib = [impl_->device newLibraryWithSource:kMvMsl options:nil error:&merr];
          if (mlib) {
            impl_->temporal_mv_pso = [impl_->device newComputePipelineStateWithFunction:[mlib newFunctionWithName:@"build_temporal_inputs"] error:&merr];
            impl_->temporal_mv_ms_pso = [impl_->device newComputePipelineStateWithFunction:[mlib newFunctionWithName:@"build_temporal_inputs_ms"] error:&merr];
          } else {
            std::fprintf(stderr, "[METALFX_TEMPORAL] MV compute shader compile error: %s\n",
                         merr ? merr.localizedDescription.UTF8String : "unknown");
          }
        }
        if (!impl_->temporal_scaler || !impl_->temporal_output ||
            !impl_->temporal_depth || !impl_->temporal_motion ||
            impl_->temporal_in_w != in_w || impl_->temporal_in_h != in_h ||
            impl_->temporal_out_w != out_w || impl_->temporal_out_h != out_h) {
          auto desc = [MTLFXTemporalScalerDescriptor new];
          desc.colorTextureFormat = src_tex.pixelFormat;
          desc.depthTextureFormat = MTLPixelFormatR32Float;
          desc.motionTextureFormat = MTLPixelFormatRG16Float;
          desc.outputTextureFormat = src_tex.pixelFormat;
          desc.inputWidth = in_w;
          desc.inputHeight = in_h;
          desc.outputWidth = out_w;
          desc.outputHeight = out_h;
          desc.autoExposureEnabled = NO;
          impl_->temporal_scaler = [desc newTemporalScalerWithDevice:impl_->device];
          if (impl_->temporal_scaler) {
            auto dtd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR32Float
                                                                          width:in_w height:in_h mipmapped:NO];
            dtd.storageMode = MTLStorageModePrivate;
            dtd.usage = impl_->temporal_scaler.depthTextureUsage | MTLTextureUsageShaderWrite | MTLTextureUsageShaderRead;
            impl_->temporal_depth = [impl_->device newTextureWithDescriptor:dtd];

            auto mtd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRG16Float
                                                                          width:in_w height:in_h mipmapped:NO];
            mtd.storageMode = MTLStorageModePrivate;
            mtd.usage = impl_->temporal_scaler.motionTextureUsage | MTLTextureUsageShaderWrite | MTLTextureUsageShaderRead;
            impl_->temporal_motion = [impl_->device newTextureWithDescriptor:mtd];

            auto otd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:src_tex.pixelFormat
                                                                          width:out_w height:out_h mipmapped:NO];
            otd.storageMode = MTLStorageModePrivate;
            otd.usage = impl_->temporal_scaler.outputTextureUsage | MTLTextureUsageShaderRead;
            impl_->temporal_output = [impl_->device newTextureWithDescriptor:otd];
          } else {
            impl_->temporal_depth = nil;
            impl_->temporal_motion = nil;
            impl_->temporal_output = nil;
          }
          impl_->temporal_in_w = in_w;
          impl_->temporal_in_h = in_h;
          impl_->temporal_out_w = out_w;
          impl_->temporal_out_h = out_h;
        }
        id<MTLComputePipelineState> mv_pso =
            (depth_in.sampleCount > 1) ? impl_->temporal_mv_ms_pso : impl_->temporal_mv_pso;
        if (impl_->temporal_scaler && impl_->temporal_output && impl_->temporal_depth &&
            impl_->temporal_motion && mv_pso &&
            ((src_tex.usage & impl_->temporal_scaler.colorTextureUsage) ==
             impl_->temporal_scaler.colorTextureUsage)) {
          struct alignas(16) MvParams {
            float cur_to_prev[16];
            uint32_t width;
            uint32_t height;
            uint32_t has_matrix;
            uint32_t depth_reversed;
          } mv_params{};
          std::memcpy(mv_params.cur_to_prev, temporal->cur_to_prev_clip, 64);
          mv_params.width = in_w;
          mv_params.height = in_h;
          mv_params.has_matrix = temporal->has_motion_matrix ? 1u : 0u;
          mv_params.depth_reversed = temporal->depth_reversed ? 1u : 0u;

          auto cenc = [command computeCommandEncoder];
          cenc.label = @"MetalFX.TemporalMotionDepth";
          [cenc setComputePipelineState:mv_pso];
          [cenc setTexture:depth_in atIndex:0];
          [cenc setTexture:impl_->temporal_depth atIndex:1];
          [cenc setTexture:impl_->temporal_motion atIndex:2];
          [cenc setBytes:&mv_params length:sizeof(mv_params) atIndex:0];
          [cenc dispatchThreads:MTLSizeMake(in_w, in_h, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
          [cenc endEncoding];

          impl_->temporal_scaler.colorTexture = src_tex;
          impl_->temporal_scaler.depthTexture = impl_->temporal_depth;
          impl_->temporal_scaler.motionTexture = impl_->temporal_motion;
          impl_->temporal_scaler.outputTexture = impl_->temporal_output;
          impl_->temporal_scaler.inputContentWidth = in_w;
          impl_->temporal_scaler.inputContentHeight = in_h;
          impl_->temporal_scaler.jitterOffsetX = temporal->jitter_x;
          impl_->temporal_scaler.jitterOffsetY = temporal->jitter_y;
          impl_->temporal_scaler.motionVectorScaleX = 1.0f;
          impl_->temporal_scaler.motionVectorScaleY = 1.0f;
          impl_->temporal_scaler.depthReversed = temporal->depth_reversed ? YES : NO;
          impl_->temporal_scaler.reset = temporal->reset ? YES : NO;
          [impl_->temporal_scaler encodeToCommandBuffer:command];
          sample_tex = impl_->temporal_output;
          used_temporal_fx = true;
        }
      }
    }
    if (!used_temporal_fx && GetNativeMetalSettings().metalfx.Get() && capture.empty() && src_tex &&
        src_tex.storageMode == MTLStorageModePrivate &&
        out_w > uint32_t(src_tex.width) && out_h > uint32_t(src_tex.height) &&
        [MTLFXSpatialScalerDescriptor supportsDevice:impl_->device]) {
      const uint32_t in_w = uint32_t(src_tex.width);
      const uint32_t in_h = uint32_t(src_tex.height);
      if (!impl_->metalfx_scaler || !impl_->metalfx_output ||
          impl_->metalfx_in_w != in_w || impl_->metalfx_in_h != in_h ||
          impl_->metalfx_out_w != out_w || impl_->metalfx_out_h != out_h) {
        auto desc = [MTLFXSpatialScalerDescriptor new];
        desc.colorTextureFormat = src_tex.pixelFormat;
        desc.outputTextureFormat = src_tex.pixelFormat;
        desc.inputWidth = in_w;
        desc.inputHeight = in_h;
        desc.outputWidth = out_w;
        desc.outputHeight = out_h;
        desc.colorProcessingMode = MTLFXSpatialScalerColorProcessingModePerceptual;
        impl_->metalfx_scaler = [desc newSpatialScalerWithDevice:impl_->device];
        if (impl_->metalfx_scaler) {
          auto otd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:src_tex.pixelFormat
                                                                        width:out_w
                                                                       height:out_h
                                                                    mipmapped:NO];
          otd.storageMode = MTLStorageModePrivate;
          otd.usage = impl_->metalfx_scaler.outputTextureUsage | MTLTextureUsageShaderRead;
          impl_->metalfx_output = [impl_->device newTextureWithDescriptor:otd];
        } else {
          impl_->metalfx_output = nil;
        }
        impl_->metalfx_in_w = in_w;
        impl_->metalfx_in_h = in_h;
        impl_->metalfx_out_w = out_w;
        impl_->metalfx_out_h = out_h;
      }
      if (impl_->metalfx_scaler && impl_->metalfx_output &&
          ((src_tex.usage & impl_->metalfx_scaler.colorTextureUsage) ==
           impl_->metalfx_scaler.colorTextureUsage)) {
        impl_->metalfx_scaler.colorTexture = src_tex;
        impl_->metalfx_scaler.inputContentWidth = in_w;
        impl_->metalfx_scaler.inputContentHeight = in_h;
        impl_->metalfx_scaler.outputTexture = impl_->metalfx_output;
        [impl_->metalfx_scaler encodeToCommandBuffer:command];
        sample_tex = impl_->metalfx_output;
      }
    }
    MTLRenderPassDescriptor* pass = [MTLRenderPassDescriptor renderPassDescriptor];
    pass.colorAttachments[0].texture = target_tex;
    const bool full_drawable =
        vp[0] <= 0.0f && vp[1] <= 0.0f &&
        vp[2] >= float(dst_w) && vp[3] >= float(dst_h);
    pass.colorAttachments[0].loadAction = full_drawable ? MTLLoadActionDontCare : MTLLoadActionClear;
    pass.colorAttachments[0].storeAction = MTLStoreActionStore;
    pass.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 1);
    auto enc = [command renderCommandEncoderWithDescriptor:pass];
    enc.label = @"Present.ScaleGamma";
    [enc setRenderPipelineState:s_quad_pso];
    [enc setViewport:{vp[0], vp[1], vp[2], vp[3], 0.0, 1.0}];
    [enc setFragmentTexture:sample_tex atIndex:0];
    if (!impl_->slot_gamma_valid[index] || impl_->slot_last_gamma[index] != gamma || !impl_->gamma_textures[index]) {
      std::array<uint8_t, 256 * 4> lut_bytes{};
      bool is_identity = true;
      for (unsigned v = 0; v < 256; ++v) {
        for (unsigned c = 0; c < 3; ++c) {
          float half_value = float(_Float16(float((gamma[v] >> (20 - 10 * c)) & 1023) / 1023.0f));
          uint8_t q = uint8_t(std::clamp(int(half_value * 255.0f + 0.5f), 0, 255));
          lut_bytes[v * 4 + c] = q;
          if (q != v) is_identity = false;
        }
        lut_bytes[v * 4 + 3] = 255;
      }
      if (!impl_->gamma_textures[index]) {
        auto td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                                                     width:256 height:1 mipmapped:NO];
        td.storageMode = MTLStorageModeShared;
        td.usage = MTLTextureUsageShaderRead;
        impl_->gamma_textures[index] = [impl_->device newTextureWithDescriptor:td];
        if (!impl_->gamma_textures[index]) {
          error = "Native Metal gamma LUT texture allocation failed";
          return SubmitResult::error;
        }
      }
      [impl_->gamma_textures[index] replaceRegion:MTLRegionMake2D(0, 0, 256, 1)
                                       mipmapLevel:0
                                         withBytes:lut_bytes.data()
                                       bytesPerRow:256 * 4];
      impl_->slot_last_gamma[index] = gamma;
      impl_->slot_gamma_identity[index] = is_identity;
      impl_->slot_gamma_valid[index] = true;
    }
    [enc setFragmentTexture:impl_->gamma_textures[index] atIndex:1];
    struct PresentParams {
      uint32_t swizzle;
      uint32_t gamma_identity;
      float sharpness;
      uint32_t fxaa;
      uint32_t present_nearest;
    };
    const bool nearest_present = GetNativeMetalSettings().present_nearest.Get();
    const uint32_t cas_setting = GetNativeMetalSettings().cas_sharpness.Get();
    const float cas_sharpness =
        (!nearest_present && (capture.empty() || expected_bgra.empty()) && cas_setting > 0)
            ? float(std::clamp(cas_setting, 0u, 100u)) / 100.0f
            : 0.0f;
    const uint32_t fxaa_enabled =
        (!nearest_present && (capture.empty() || expected_bgra.empty()) && GetNativeMetalSettings().fxaa.Get())
            ? 1u
            : 0u;
    PresentParams present_params{swizzle, impl_->slot_gamma_identity[index] ? 1u : 0u, cas_sharpness,
                               fxaa_enabled, nearest_present ? 1u : 0u};
    const char* upscaler_kind = used_temporal_fx ? "metalfx_temporal"
                                                 : (sample_tex == impl_->metalfx_output ? "metalfx_spatial" : "none");
    RecordPresentAudit(uint32_t(src_tex.width), uint32_t(src_tex.height),
                       uint32_t(sample_tex.width), uint32_t(sample_tex.height),
                       impl_->width, impl_->height, upscaler_kind, nearest_present);
    [enc setFragmentBytes:&present_params length:sizeof(present_params) atIndex:0];
    [enc drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
    [enc endEncoding];
    if (copy_ready_value)
      [command encodeSignalEvent:impl_->read_done value:copy_ready_value];

    id<MTLBuffer> readback = nil;
    if (!capture.empty()) {
      auto& storage = impl_->readbacks[index];
      if (storage.length < impl_->byte_count)
        storage = [impl_->device newBufferWithLength:impl_->byte_count options:MTLResourceStorageModeShared];
      readback = storage;
      if (!readback) {
        error = "Native Metal could not allocate shared aligned readback storage";
        return SubmitResult::error;
      }
      auto blit = [command blitCommandEncoder];
      [blit copyFromTexture:target_tex sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0,0,0)
                 sourceSize:MTLSizeMake(impl_->width, impl_->height, 1) toBuffer:readback destinationOffset:0
     destinationBytesPerRow:impl_->row_bytes destinationBytesPerImage:impl_->byte_count];
      [blit endEncoding];
    }

    Impl::Slot& slot = impl_->slots[index];
    slot.capture = capture;
    slot.drawable = drawable;
    slot.command = command;
    slot.readback = readback;
    slot.width = impl_->width;
    slot.height = impl_->height;
    slot.rgba = 0;
    slot.expected.assign(expected_bgra.begin(),expected_bgra.end());
    slot.verify_pixels = !expected_bgra.empty();
    // GPU interpolation and UNORM conversion can differ from CPU float
    // evaluation by one quantization step. Other paths remain exact.
    slot.comparison_tolerance=1;
    slot.row_bytes = impl_->row_bytes;
    slot.frame = impl_->next_frame++;
    impl_->slot_reserved[index] = false;
    reserve_guard.active = false;
    const uint64_t frame = slot.frame;
    const std::shared_ptr<Bookkeeping> book = impl_->book;
    // The completion callback owns the pacing reservation from here on.
    const bool paced = pacing_reserved;
    pacing_reserved = false;
    uint64_t generation;
    {
      std::lock_guard<std::mutex> lock(book->mutex);
      generation = book->generation;
      book->records[index] = {frame, false};
      ++book->pending_callbacks;
      ++book->stats.submitted;
      if (copy_ready_value) ++book->stats.separate_queue_submits;
      ++book->stats.in_flight;
    }
    auto census = MetalGpuCensus::GetGlobalInstance();
    std::shared_ptr<GpuSubmissionRecord> pres_record = nullptr;
    if (census && census->IsEnabled()) {
      pres_record = census->AllocateSubmissionRecord(guest_frame_id, frame, true, 0);
      if ([command respondsToSelector:@selector(setLabel:)]) {
        command.label = @"Presentation";
      }
    }
    [command addCompletedHandler:^(id<MTLCommandBuffer> completed) {
      if (pres_record) {
        uint64_t start_ns = 0;
        uint64_t end_ns = 0;
        if (completed.status == MTLCommandBufferStatusCompleted) {
          const CFTimeInterval start_s = completed.GPUStartTime;
          const CFTimeInterval end_s = completed.GPUEndTime;
          if (start_s > 0.0) start_ns = static_cast<uint64_t>(start_s * 1e9);
          if (end_s > 0.0) end_ns = static_cast<uint64_t>(end_s * 1e9);
        }
        auto global_census = MetalGpuCensus::GetGlobalInstance();
        if (global_census && global_census->IsEnabled()) {
          global_census->OnSubmissionCompleted(
              pres_record, start_ns, end_ns,
              static_cast<uint32_t>(completed.status));
        }
      }
      {
        std::lock_guard<std::mutex> lock(book->mutex);
        if (paced && book->pacing_in_flight) --book->pacing_in_flight;
        if (book->active && book->generation == generation) {
          for (auto& record : book->records) {
            if (record.frame == frame && !record.done) {
              record.done = true;
              ++book->stats.completed;
              --book->pending_callbacks;
              break;
            }
          }
        }
      }
      book->cv.notify_all();
    }];
    const std::weak_ptr<Bookkeeping> weak_book = book;
    [drawable addPresentedHandler:^(id<MTLDrawable> presented) {
      {
        const auto state = weak_book.lock();
        if (!state) return;
        std::lock_guard<std::mutex> lock(state->mutex);
        if (state->active && state->generation == generation) {
          if (state->drawables_in_flight) --state->drawables_in_flight;
          ++state->stats.presentation_callbacks;
          if (presented.presentedTime > 0) {
            // A coalesced present reports 0; only a real display timestamp
            // updates the ring and the last presented time.
            state->stats.last_presented_time = presented.presentedTime;
            ++state->stats.presented;
            state->presented_times[state->presented_next] = presented.presentedTime;
            state->presented_next = (state->presented_next + 1) % Bookkeeping::kPresentedRing;
            if (state->presented_count < Bookkeeping::kPresentedRing)
              ++state->presented_count;
          } else {
            ++state->stats.coalesced_presents;
          }
        }
      }
      auto global_census = MetalGpuCensus::GetGlobalInstance();
      if (pres_record && global_census && global_census->IsEnabled()) {
        global_census->RecordDrawableOutcome(pres_record, presented.presentedTime);
      }
    }];
    {
      std::lock_guard<std::mutex> lock(book->mutex);
      ++book->drawables_in_flight;
      book->last_drawable_submit = std::chrono::steady_clock::now();
    }
    if (min_present_duration_s > 0.0) {
      [command presentDrawable:drawable afterMinimumDuration:min_present_duration_s];
    } else {
      [command presentDrawable:drawable];
    }
    [command commit];
    if (copy_ready_value) impl_->last_read_value = copy_ready_value;
    return SubmitResult::submitted;
  }
}

SubmitResult Backend::Submit(uint32_t rgba, std::span<const uint8_t> bgra,
                            const std::filesystem::path& capture,
                            std::string& error) {
  if (!OnMainThread(error)) return SubmitResult::error;
  if (!impl_->DrainAsyncWorker(error)) return SubmitResult::error;
  @autoreleasepool {
    std::lock_guard<std::mutex> slot_lock(impl_->slot_mutex);
    if (!impl_->initialized) {
      error = "Native Metal ClearPresent requires Initialize";
      return SubmitResult::error;
    }
    if (impl_->width == 0 || impl_->height == 0) return SubmitResult::suspended;
    size_t index = 0;
    while (index < kSlotCount && impl_->slots[index].frame) ++index;
    if (index == kSlotCount) {
      { std::lock_guard<std::mutex> lock(impl_->book->mutex); ++impl_->book->stats.dropped_busy_slots; }
      error = "Native Metal busy: three in-flight slots; call Poll to retire them";
      return SubmitResult::busy;
    }
    if (!impl_->child.superview || impl_->child.layer != impl_->layer ||
        impl_->layer.device != impl_->device ||
        impl_->layer.pixelFormat != MTLPixelFormatBGRA8Unorm ||
        impl_->layer.drawableSize.width != impl_->width ||
        impl_->layer.drawableSize.height != impl_->height) {
      error = "Native Metal child/layer configuration is detached, replaced, or invalid";
      return SubmitResult::error;
    }
    if (impl_->next_frame == std::numeric_limits<uint64_t>::max()) {
      error = "Native Metal frame identifiers are exhausted";
      return SubmitResult::error;
    }
    const BOOL framebuffer_only = bgra.empty() && capture.empty();
    if (impl_->layer.framebufferOnly != framebuffer_only)
      impl_->layer.framebufferOnly = framebuffer_only;
    // A nil drawable cannot distinguish occlusion from timeout or resource pressure.
    id<CAMetalDrawable> drawable = [impl_->layer nextDrawable];
    if (!drawable) {
      { std::lock_guard<std::mutex> lock(impl_->book->mutex); ++impl_->book->stats.dropped_no_drawable; }
      error = "Native Metal nextDrawable unavailable (bounded timeout, occlusion, "
              "or resource pressure); pump AppKit and retry";
      return SubmitResult::busy;
    }
    id<MTLTexture> texture = drawable.texture;
    if (!texture || texture.width != impl_->width || texture.height != impl_->height ||
        texture.pixelFormat != MTLPixelFormatBGRA8Unorm) {
      error = "Native Metal drawable has a missing or unexpected texture/size/format";
      return SubmitResult::error;
    }
    id<MTLBuffer> readback = nil;
    if (!capture.empty()) {
      auto& storage = impl_->readbacks[index];
      if (storage.length < impl_->byte_count)
        storage = [impl_->device newBufferWithLength:impl_->byte_count options:MTLResourceStorageModeShared];
      readback = storage;
      if (!readback) {
        error = "Native Metal could not allocate shared aligned readback storage";
        return SubmitResult::error;
      }
    }
    id<MTLCommandBuffer> command = [impl_->queue commandBuffer];
    if (!command) {
      error = "Native Metal could not allocate a command buffer";
      return SubmitResult::error;
    }
    if (impl_->last_read_value)
      [command encodeWaitForEvent:impl_->read_done value:impl_->last_read_value];
    if (bgra.empty()) {
    MTLRenderPassDescriptor* pass = [MTLRenderPassDescriptor renderPassDescriptor];
    MTLRenderPassColorAttachmentDescriptor* color = pass.colorAttachments[0];
    if (!pass || !color) {
      error = "Native Metal could not allocate a render pass/attachment descriptor";
      return SubmitResult::error;
    }
    color.texture = texture;
    color.loadAction = MTLLoadActionClear;
    color.storeAction = MTLStoreActionStore;
    color.clearColor = MTLClearColorMake(((rgba >> 24) & 255) / 255.0,
                                        ((rgba >> 16) & 255) / 255.0,
                                        ((rgba >> 8) & 255) / 255.0,
                                        (rgba & 255) / 255.0);
    id<MTLRenderCommandEncoder> render = [command renderCommandEncoderWithDescriptor:pass];
    if (!render) {
      error = "Native Metal could not allocate a clear render encoder";
      return SubmitResult::error;
    }
    [render endEncoding];
    }
    id<MTLBlitCommandEncoder> blit = nil;
    if (!bgra.empty() || !capture.empty()) {
      blit = [command blitCommandEncoder];
      if (!blit) {
        error = "Native Metal could not allocate a presentation blit encoder";
        return SubmitResult::error;
      }
    }
    if (!bgra.empty()) {
      static id<MTLBuffer> s_upload_buffer = nil;
      static size_t s_upload_capacity = 0;
      if (!s_upload_buffer || s_upload_capacity < impl_->byte_count) {
        s_upload_capacity = std::max(impl_->byte_count, size_t(2560 * 1440 * 4));
        s_upload_buffer = [impl_->device newBufferWithLength:s_upload_capacity options:MTLResourceStorageModeShared];
      }
      id<MTLBuffer> upload = s_upload_buffer;
      if(!upload || !upload.contents){error="Native Metal guest upload allocation failed";return SubmitResult::error;}
      for(uint32_t y=0;y<impl_->height;++y)
        std::memcpy(static_cast<uint8_t*>(upload.contents)+y*impl_->row_bytes,bgra.data()+size_t(y)*impl_->width*4,impl_->width*4);
      [blit copyFromBuffer:upload sourceOffset:0 sourceBytesPerRow:impl_->row_bytes sourceBytesPerImage:impl_->byte_count
                sourceSize:MTLSizeMake(impl_->width,impl_->height,1) toTexture:texture destinationSlice:0 destinationLevel:0 destinationOrigin:MTLOriginMake(0,0,0)];
    }
    if (!capture.empty()) {
      [blit copyFromTexture:texture sourceSlice:0 sourceLevel:0
              sourceOrigin:MTLOriginMake(0, 0, 0)
                sourceSize:MTLSizeMake(impl_->width, impl_->height, 1)
                  toBuffer:readback destinationOffset:0
     destinationBytesPerRow:impl_->row_bytes
   destinationBytesPerImage:impl_->byte_count];
    }
    [blit endEncoding];

    Impl::Slot& slot = impl_->slots[index];
    slot.capture = capture;
    slot.drawable = drawable;
    slot.command = command;
    slot.readback = readback;
    slot.width = impl_->width;
    slot.height = impl_->height;
    slot.rgba = rgba;
    slot.expected.assign(bgra.begin(),bgra.end());
    slot.row_bytes = impl_->row_bytes;
    slot.frame = impl_->next_frame++;
    const uint64_t frame = slot.frame;
    const std::shared_ptr<Bookkeeping> book = impl_->book;
    uint64_t generation;
    {
      std::lock_guard<std::mutex> lock(book->mutex);
      generation = book->generation;
      book->records[index] = {frame, false};
      ++book->pending_callbacks;
      ++book->stats.submitted;
      ++book->stats.in_flight;
    }
    auto census = MetalGpuCensus::GetGlobalInstance();
    std::shared_ptr<GpuSubmissionRecord> pres_record = nullptr;
    if (census && census->IsEnabled()) {
      pres_record = census->AllocateSubmissionRecord(UINT64_MAX, frame, true, 0);
      if ([command respondsToSelector:@selector(setLabel:)]) {
        command.label = @"Presentation";
      }
    }
    [command addCompletedHandler:^(id<MTLCommandBuffer> completed) {
      if (pres_record) {
        uint64_t start_ns = 0;
        uint64_t end_ns = 0;
        if (completed.status == MTLCommandBufferStatusCompleted) {
          const CFTimeInterval start_s = completed.GPUStartTime;
          const CFTimeInterval end_s = completed.GPUEndTime;
          if (start_s > 0.0) start_ns = static_cast<uint64_t>(start_s * 1e9);
          if (end_s > 0.0) end_ns = static_cast<uint64_t>(end_s * 1e9);
        }
        auto global_census = MetalGpuCensus::GetGlobalInstance();
        if (global_census && global_census->IsEnabled()) {
          global_census->OnSubmissionCompleted(
              pres_record, start_ns, end_ns,
              static_cast<uint32_t>(completed.status));
        }
      }
      {
        std::lock_guard<std::mutex> lock(book->mutex);
        if (!book->active || book->generation != generation) return;
        for (auto& record : book->records) {
          if (record.frame == frame && !record.done) {
            record.done = true;
            ++book->stats.completed;
            --book->pending_callbacks;
            break;
          }
        }
      }
      book->cv.notify_all();
    }];
    const std::weak_ptr<Bookkeeping> weak_book = book;
    [drawable addPresentedHandler:^(id<MTLDrawable> presented) {
      // Capturing the drawable would create a retain cycle and exhaust the pool.
      {
        const auto state = weak_book.lock();
        if (!state) return;
        std::lock_guard<std::mutex> lock(state->mutex);
        if (state->active && state->generation == generation) {
          if (state->drawables_in_flight) --state->drawables_in_flight;
          ++state->stats.presentation_callbacks;
          if (presented.presentedTime > 0) {
            // A coalesced present reports 0; only a real display timestamp
            // updates the ring and the last presented time.
            state->stats.last_presented_time = presented.presentedTime;
            ++state->stats.presented;
            state->presented_times[state->presented_next] = presented.presentedTime;
            state->presented_next = (state->presented_next + 1) % Bookkeeping::kPresentedRing;
            if (state->presented_count < Bookkeeping::kPresentedRing)
              ++state->presented_count;
          } else {
            ++state->stats.coalesced_presents;
          }
        }
      }
      auto global_census = MetalGpuCensus::GetGlobalInstance();
      if (pres_record && global_census && global_census->IsEnabled()) {
        global_census->RecordDrawableOutcome(pres_record, presented.presentedTime);
      }
    }];
    {
      std::lock_guard<std::mutex> lock(book->mutex);
      ++book->drawables_in_flight;
      book->last_drawable_submit = std::chrono::steady_clock::now();
    }
    [command presentDrawable:drawable];
    [command commit];
    return SubmitResult::submitted;
  }
}

std::vector<Completion> Backend::Poll() {
  @autoreleasepool {
    std::lock_guard<std::mutex> slot_lock(impl_->slot_mutex);
    impl_->Retire();
    std::vector<Completion> result;
    result.swap(impl_->ready);
    return result;
  }
}

bool Backend::WaitForPresentation(uint64_t before_callbacks, std::chrono::milliseconds timeout) {
  std::unique_lock<std::mutex> lock(impl_->book->mutex);
  return impl_->book->cv.wait_for(lock, timeout, [&] {
    return impl_->book->stats.presentation_callbacks > before_callbacks || !impl_->book->active;
  });
}

Stats Backend::statistics() const {
  std::lock_guard<std::mutex> lock(impl_->book->mutex);
  return impl_->book->stats;
}

DisplayMetrics Backend::displayMetrics(double window_seconds, bool compute_percentiles) const {
  DisplayMetrics out;
  std::array<double, Bookkeeping::kPresentedRing> times{};
  size_t count = 0;
  {
    std::lock_guard<std::mutex> lock(impl_->book->mutex);
    out.presented = impl_->book->stats.presented;
    out.coalesced = impl_->book->stats.coalesced_presents;
    out.last_presented_time = impl_->book->stats.last_presented_time;
    const auto& ring = impl_->book->presented_times;
    count = impl_->book->presented_count;
    const size_t start = (impl_->book->presented_next + ring.size() - count) % ring.size();
    for (size_t i = 0; i < count; ++i) times[i] = ring[(start + i) % ring.size()];
  }
  if (count < 2) return out;
  out.last_interval_ms = (times[count - 1] - times[count - 2]) * 1000.0;
  // Ring is chronological; keep only samples inside the window ending at the
  // most recent displayed frame.
  const double cutoff = times[count - 1] - std::max(0.0, window_seconds);
  size_t first = 0;
  while (first + 1 < count && times[first] < cutoff) ++first;
  std::array<double, Bookkeeping::kPresentedRing> deltas_ms{};
  size_t delta_count = 0;
  double sum = 0.0;
  for (size_t i = first + 1; i < count; ++i) {
    const double delta = (times[i] - times[i - 1]) * 1000.0;
    if (delta > 0.0) {
      deltas_ms[delta_count++] = delta;
      sum += delta;
    }
  }
  if (delta_count == 0) return out;
  out.samples = delta_count;
  out.frame_time_ms = sum / double(delta_count);
  out.fps = out.frame_time_ms > 0.0 ? 1000.0 / out.frame_time_ms : 0.0;
  if (compute_percentiles) {
    std::sort(deltas_ms.begin(), deltas_ms.begin() + delta_count);
    out.median_ms = deltas_ms[delta_count / 2];
    out.p99_ms = deltas_ms[size_t(0.99 * double(delta_count - 1))];
  }
  return out;
}

uint32_t Backend::width() const { return impl_->width; }
uint32_t Backend::height() const { return impl_->height; }

void* Backend::borrowed_device() const { return (__bridge void*)impl_->device; }
void* Backend::borrowed_queue() const { return (__bridge void*)impl_->queue; }
uint32_t Backend::window_number() const { return uint32_t(impl_->child.window.windowNumber); }
std::string Backend::surface_description() const {
  return Text([NSString stringWithFormat:@"window=%@ visible=%d occlusion=%lu\nchild=%@ hidden=%d bounds=%@\nparent=%@\nparent children=%@\nparent layer=%@ sublayers=%@\nowned layer=%@ sublayers=%@\n",
      impl_->child.window,impl_->child.window.visible,(unsigned long)impl_->child.window.occlusionState,
      impl_->child,impl_->child.hidden,NSStringFromRect(impl_->child.bounds),impl_->child.superview,
      impl_->child.superview.subviews,impl_->child.superview.layer,impl_->child.superview.layer.sublayers,
      impl_->layer,impl_->layer.sublayers]) + "layer frame=" + Text(NSStringFromRect(NSRectFromCGRect(impl_->layer.frame))) +
      " bounds=" + Text(NSStringFromRect(NSRectFromCGRect(impl_->layer.bounds))) +
      "\nwindow frame=" + Text(NSStringFromRect(impl_->child.window.frame)) +
      " screen frame=" + Text(NSStringFromRect(impl_->child.window.screen.frame)) + "\n";
}

std::string Backend::device_name() const {
  return Text(impl_->device.name);
}

bool Backend::Shutdown(std::string& error) {
  if (!OnMainThread(error)) return false;
  const auto worker_error = impl_->StopAsyncWorker();
  @autoreleasepool {
    std::lock_guard<std::mutex> slot_lock(impl_->slot_mutex);
    if (!impl_->initialized) return true;
    // GPU execution completion alone does not prove the accounting callback ran.
    for (auto& slot : impl_->slots)
      if (slot.command) [slot.command waitUntilCompleted];
    {
      std::unique_lock<std::mutex> lock(impl_->book->mutex);
      impl_->book->cv.wait(lock, [&] { return impl_->book->pending_callbacks == 0; });
    }
    error = impl_->Retire();  // Check/capture and release slots before detaching.
    if (error.empty()) error = worker_error;
    {
      std::lock_guard<std::mutex> lock(impl_->book->mutex);
      impl_->book->active = false;
      ++impl_->book->generation;
    }
    impl_->book->cv.notify_all();
    // Skipped drawables may never present; late callbacks use weak generation checks.
    [impl_->child removeFromSuperview];
    impl_->child.layer = nil;
    impl_->layer.device = nil;
    impl_->gamma_textures.fill(nil);
    impl_->slot_gamma_valid.fill(false);
    impl_->slot_gamma_identity.fill(false);
    impl_->metalfx_scaler = nil;
    impl_->metalfx_output = nil;
    impl_->metalfx_in_w = impl_->metalfx_in_h = 0;
    impl_->metalfx_out_w = impl_->metalfx_out_h = 0;
    impl_->child = nil;
    impl_->layer = nil;
    impl_->readbacks.fill(nil);
    impl_->present_queue = nil;
    impl_->copy_ready = nil;
    impl_->read_done = nil;
    impl_->queue = nil;
    impl_->device = nil;
    impl_->width = impl_->height = 0;
    impl_->row_bytes = impl_->byte_count = 0;
    impl_->initialized = false;
    return error.empty();
  }
}

}  // namespace cosmic::metal
