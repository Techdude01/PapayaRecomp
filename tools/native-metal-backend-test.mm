#include "native_metal_backend.h"
#include "native_metal_fence.h"
#include "native_metal_submission.h"

#import <AppKit/AppKit.h>
#import <Metal/Metal.h>
#import <QuartzCore/CAMetalLayer.h>
#import <QuartzCore/CATransaction.h>

#include <rex/setting.h>
#include <rex/settings_registry.h>

#include <array>
#include <chrono>
#include <filesystem>
#include <fstream>
#include <iostream>
#include <iterator>
#include <limits>
#include <stdexcept>
#include <string>
#include <thread>
#include <utility>
#include <vector>

#if !__has_feature(objc_arc)
#error "native-metal-backend-test.mm requires target-local ARC"
#endif

namespace {
using cosmic::metal::Backend;
using cosmic::metal::Completion;
using cosmic::metal::Stats;
using cosmic::metal::SubmitResult;
using Clock = std::chrono::steady_clock;

// Deliberately not assert(): every check remains active in Release/NDEBUG builds.
void Require(bool condition, const std::string& message) {
  if (!condition) throw std::runtime_error(message);
}

void Pump(std::chrono::milliseconds duration) {
  const auto deadline = Clock::now() + duration;
  do {
    @autoreleasepool {
      for (unsigned n = 0; n < 64; ++n) {
        NSEvent* event = [NSApp nextEventMatchingMask:NSEventMaskAny
                                           untilDate:[NSDate date]
                                              inMode:NSDefaultRunLoopMode
                                             dequeue:YES];
        if (!event) break;
        [NSApp sendEvent:event];
      }
      [NSApp updateWindows];
      [CATransaction flush];
      [[NSRunLoop currentRunLoop] runMode:NSDefaultRunLoopMode
                              beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.002]];
    }
  } while (Clock::now() < deadline);
}

void Submit(Backend& backend, uint32_t rgba, const std::filesystem::path& path = {}) {
  const auto deadline = Clock::now() + std::chrono::seconds(10);
  std::string error;
  do {
    const SubmitResult result = backend.ClearPresent(rgba, path, error);
    if (result == SubmitResult::submitted) {
      Require(error.empty(), "successful submission left an error: " + error);
      return;
    }
    Require(result == SubmitResult::busy, "clear submission failed: " + error);
  // This helper is only used with fewer than three occupied slots. Busy here
    // means nextDrawable unavailability, not a need to discard Poll results.
    Pump(std::chrono::milliseconds(8));
  } while (Clock::now() < deadline);
  throw std::runtime_error("timed out acquiring a real drawable: " + error);
}

std::vector<Completion> Wait(Backend& backend, size_t count) {
  const auto deadline = Clock::now() + std::chrono::seconds(10);
  std::vector<Completion> result;
  do {
    auto batch = backend.Poll();
    for (auto& completion : batch) result.push_back(std::move(completion));
    Require(result.size() <= count, "Poll returned unexpected extra completions");
    if (result.size() == count) return result;
    Pump(std::chrono::milliseconds(8));
  } while (Clock::now() < deadline);
  throw std::runtime_error("timed out waiting for real GPU completion callbacks");
}

void Check(const Completion& completion, uint64_t frame,
           uint32_t width, uint32_t height) {
  Require(completion.frame == frame, "incorrect/unsorted frame identifier");
  Require(completion.width == width && completion.height == height,
          "completion dimensions changed while its submission was pending");
  Require(completion.pixels_match,
          "exact clear/readback validation failed: " + completion.error);
  Require(completion.error.empty(), "completion error: " + completion.error);
}

void CheckPPM(const std::filesystem::path& path, uint32_t rgba,
              uint32_t width, uint32_t height) {
  std::ifstream in(path, std::ios::binary);
  Require(in.good(), "missing requested capture: " + path.string());
  std::string magic;
  uint32_t actual_width = 0, actual_height = 0, maximum = 0;
  in >> magic >> actual_width >> actual_height >> maximum;
  Require(in.good() && magic == "P6" && actual_width == width &&
              actual_height == height && maximum == 255,
          "incorrect PPM header: " + path.string());
  Require(in.get() == '\n', "missing PPM header/payload separator");
  const std::array<uint8_t, 3> expected = {
      static_cast<uint8_t>(rgba >> 24), static_cast<uint8_t>(rgba >> 16),
      static_cast<uint8_t>(rgba >> 8)};
  std::vector<uint8_t> row(static_cast<size_t>(width) * 3);
  for (uint32_t y = 0; y < height; ++y) {
    in.read(reinterpret_cast<char*>(row.data()), static_cast<std::streamsize>(row.size()));
    Require(in.gcount() == static_cast<std::streamsize>(row.size()),
            "truncated PPM payload");
    for (uint32_t x = 0; x < width; ++x)
      for (size_t c = 0; c < expected.size(); ++c)
        Require(row[static_cast<size_t>(x) * 3 + c] == expected[c],
                "PPM RGB channel/order/row-alignment mismatch");
  }
  Require(in.get() == std::char_traits<char>::eof(), "PPM has unexpected trailing bytes");
}

bool SameStats(const Stats& a, const Stats& b) {
  return a.submitted == b.submitted && a.completed == b.completed &&
         a.presented == b.presented && a.in_flight == b.in_flight;
}

struct Scratch {
  std::filesystem::path path;
  Scratch() {
    NSString* name = [@"cosmicR-native-metal-test-"
        stringByAppendingString:[NSUUID UUID].UUIDString];
    NSString* directory = [NSTemporaryDirectory() stringByAppendingPathComponent:name];
    const char* representation = directory.fileSystemRepresentation;
    Require(representation != nullptr, "temporary directory has no filesystem representation");
    path = representation;
    Require(std::filesystem::create_directory(path), "could not create owned capture directory");
  }
  ~Scratch() {
    std::error_code ignored;
    std::filesystem::remove_all(path, ignored);
  }
};

void Run(NSView* parent, NSView* sentinel) {
  Scratch scratch;
  Backend backend;
  std::string error;
  const NSUInteger original_count = parent.subviews.count;
  CALayer* original_layer = parent.layer;
  const BOOL original_wants_layer = parent.wantsLayer;
  // No bridge-retain or ownership transfer of the borrowed NSView.
  void* view = (__bridge void*)parent;
  auto intact = [&] {
    Require(parent.subviews.count == original_count && sentinel.superview == parent,
            "cleanup removed a sibling or left the owned child attached");
    Require(parent.layer == original_layer && parent.wantsLayer == original_wants_layer,
            "backend changed the borrowed parent's backing layer");
  };

  Require(!backend.Initialize(nullptr, 65, 37, error) && !error.empty(),
          "null view Initialize must report an error");
  NSObject* wrong_object = [NSObject new];
  Require(!backend.Initialize((__bridge void*)wrong_object, 65, 37, error) && !error.empty(),
          "non-NSView borrowed object must be rejected");
  Require(!backend.Resize(65, 37, error) && !error.empty(),
          "Resize before Initialize must fail");
  Require(backend.ClearPresent(0xFF0000FF, {}, error) == SubmitResult::error && !error.empty(),
          "ClearPresent before Initialize must fail");
  Require(!backend.Initialize(view, 65, 37, error, true) &&
              error.find("injected") != std::string::npos,
          "device-failure injection must roll back and report its cause");
  intact();
  Require(backend.device_name().empty() && SameStats(backend.statistics(), Stats{}),
          "failed initialization leaked device/statistics state");
  constexpr uint32_t huge = std::numeric_limits<uint32_t>::max();
  for (const auto dimensions : {std::array<uint32_t, 2>{16385, 37},
                                std::array<uint32_t, 2>{65, huge},
                                std::array<uint32_t, 2>{huge, huge},
                                std::array<uint32_t, 2>{0, huge}}) {
    Require(!backend.Initialize(view, dimensions[0], dimensions[1], error) && !error.empty(),
            "invalid Initialize dimensions were accepted");
    intact();
  }
  Require(backend.Shutdown(error) && error.empty(), "Shutdown after failed Initialize failed");
  Require(backend.Shutdown(error) && error.empty(), "empty Shutdown is not idempotent");
  Require(backend.Poll().empty(), "failed Initialize fabricated a completion");

  Require(backend.Initialize(view, 65, 37, error) && error.empty(),
          "real Metal Initialize failed: " + error);
  Require(!backend.device_name().empty(), "real device name is empty");
  std::cout << "Testing real Metal device: " << backend.device_name() << '\n';
  Require(parent.subviews.count == original_count + 1, "Initialize did not attach exactly one child");
  NSView* child = parent.subviews.lastObject;
  Require(child != sentinel && child.superview == parent, "wrong owned child attachment");
  Require([child.layer isKindOfClass:[CAMetalLayer class]], "child has no CAMetalLayer");
  CAMetalLayer* layer = (CAMetalLayer*)child.layer;
  Require(layer.device != nil && layer.pixelFormat == MTLPixelFormatBGRA8Unorm &&
               layer.framebufferOnly && layer.maximumDrawableCount == 3 &&
              layer.allowsNextDrawableTimeout && !layer.presentsWithTransaction,
          "incorrect native layer format/lifetime/timeout configuration");
  Require(parent.layer == original_layer && parent.wantsLayer == original_wants_layer,
          "Initialize changed the borrowed backing layer");
  Require(!backend.Initialize(view, 65, 37, error) && !error.empty() &&
              parent.subviews.count == original_count + 1,
          "double Initialize changed an active session");
  const NSRect original_frame = parent.frame;
  [parent setFrameSize:NSMakeSize(original_frame.size.width + 16,
                                 original_frame.size.height + 12)];
  Pump(std::chrono::milliseconds(20));
  Require(NSEqualRects(child.frame, parent.bounds), "owned child did not autoresize");
  parent.frame = original_frame;
  Pump(std::chrono::milliseconds(50));
  for (const auto dimensions : {std::array<uint32_t, 2>{16385, 1},
                                std::array<uint32_t, 2>{1, huge},
                                std::array<uint32_t, 2>{huge, huge},
                                std::array<uint32_t, 2>{0, huge}}) {
    Require(!backend.Resize(dimensions[0], dimensions[1], error) && !error.empty(),
            "invalid Resize dimensions were accepted");
    Require(CGSizeEqualToSize(layer.drawableSize, CGSizeMake(65, 37)) && !child.hidden,
            "rejected Resize mutated the active drawable configuration");
  }

  // 65 * 4 bytes is not 256-aligned: validating the full image tests row padding.
  const auto red = scratch.path / "red.ppm";
  Submit(backend, 0xFF0000FF, red);
  Require(!layer.framebufferOnly, "captured drawable lacks blit access");
  Submit(backend, 0x00FF00FF);
  Require(layer.framebufferOnly, "uncaptured drawable is not framebuffer-only");
  Submit(backend, 0x0000FFFF);
  Require(!std::filesystem::exists(red), "capture was written before Poll retired GPU work");
  Require(backend.statistics().submitted == 3 && backend.statistics().in_flight == 3,
          "incorrect three-slot submission accounting");
  Require(backend.ClearPresent(0xFFFFFFFF, {}, error) == SubmitResult::busy &&
              error.find("three in-flight") != std::string::npos,
          "fourth submission must be explicitly busy until Poll releases capacity");
  Require(backend.statistics().submitted == 3, "busy submission incremented frame statistics");
  auto first = Wait(backend, 3);
  Check(first[0], 1, 65, 37);
  Check(first[1], 2, 65, 37);
  Check(first[2], 3, 65, 37);
  CheckPPM(red, 0xFF0000FF, 65, 37);
  Require(backend.Poll().empty(), "Poll returned a duplicate completion");
  Require(backend.statistics().completed == 3 && backend.statistics().in_flight == 0,
          "completion/retirement accounting is incorrect");
  Require(std::distance(std::filesystem::directory_iterator(scratch.path),
                        std::filesystem::directory_iterator{}) == 1,
          "empty capture path generated an unwanted file");

  for (const auto dimensions : {std::array<uint32_t, 2>{0, 37},
                                std::array<uint32_t, 2>{65, 0},
                                std::array<uint32_t, 2>{0, 0}}) {
    Require(backend.Resize(dimensions[0], dimensions[1], error) && error.empty(),
            "zero-dimension Resize did not suspend");
    const auto before = backend.statistics();
    Require(backend.ClearPresent(0xFFFFFFFF, scratch.path / "suspended.ppm", error) ==
                SubmitResult::suspended && error.empty(),
            "zero width OR zero height must return suspended, not busy/error");
    const auto after = backend.statistics();
    // Presentation may arrive independently while the UI caller is suspended.
    Require(before.submitted == after.submitted && before.completed == after.completed &&
                before.in_flight == after.in_flight && after.presented <= after.submitted &&
                child.hidden,
            "suspended submission changed execution counters or exposed its child");
  }
  Require(!std::filesystem::exists(scratch.path / "suspended.ppm"),
          "suspended submission created a capture");
  Require(!backend.Resize(0, huge, error) && !error.empty() && child.hidden,
          "invalid dimension must be rejected even while suspended");
  Require(backend.Resize(65, 37, error) && error.empty() && !child.hidden,
          "valid Resize did not resume");

  Submit(backend, 0x0000FFFF);
  Require(backend.Resize(0, 19, error) && error.empty(), "pending suspension failed");
  Require(backend.ClearPresent(0, {}, error) == SubmitResult::suspended,
          "pending GPU work prevented suspension");
  Require(backend.Resize(67, 19, error) && error.empty(), "pending resize/resume failed");
  const auto magenta = scratch.path / "magenta.ppm";
  Submit(backend, 0xFF00FF00, magenta);  // Colored RGB, zero alpha: no premultiplication.
  Require(backend.statistics().in_flight == 2, "pending resize dropped in-flight slots");
  // Intentionally no AppKit pump between the last commit and Shutdown.
  Require(backend.Shutdown(error) && error.empty(), "pending drain failed: " + error);
  Require(child.superview == nil, "Shutdown did not detach the owned child");
  intact();
  auto drained = backend.Poll();
  Require(drained.size() == 2, "Shutdown discarded pending completions");
  Check(drained[0], 4, 65, 37);
  Check(drained[1], 5, 67, 19);
  CheckPPM(magenta, 0xFF00FF00, 67, 19);
  const auto frozen = backend.statistics();
  Require(frozen.submitted == 5 && frozen.completed == 5 && frozen.in_flight == 0,
          "Shutdown returned before execution/callback accounting drained");
  Require(backend.device_name().empty(), "Shutdown retained its device");
  Pump(std::chrono::milliseconds(50));
  Require(SameStats(frozen, backend.statistics()), "late callback changed shutdown statistics");
  Require(backend.Shutdown(error) && error.empty(), "drained Shutdown is not idempotent");

  Require(backend.Initialize(view, 0, 19, error) && error.empty(),
          "zero-size reusable Initialize failed: " + error);
  Require(SameStats(backend.statistics(), Stats{}), "reinitialization did not reset statistics");
  Require(backend.ClearPresent(0, {}, error) == SubmitResult::suspended,
          "zero-size Initialize did not suspend");
  Require(backend.Resize(67, 23, error) && error.empty(), "reinitialized Resize failed");
  uint64_t frame = 6;
  // Endpoint channels (0 or 1) avoid relying on fractional UNorm rounding.
  constexpr std::array<uint32_t, 6> colors = {
      0xFF0000FF, 0x00FF00FF, 0x0000FFFF, 0xFFFFFFFF, 0x000000FF, 0x00000000};
  for (uint32_t color : colors) {
    const auto capture = scratch.path / ("color-" + std::to_string(frame) + ".ppm");
    Submit(backend, color, capture);
    auto completion = Wait(backend, 1);
    Check(completion[0], frame++, 67, 23);
    CheckPPM(capture, color, 67, 23);
  }
  const auto presented_deadline = Clock::now() + std::chrono::seconds(10);
  while (backend.statistics().presented == 0 && Clock::now() < presented_deadline)
    Pump(std::chrono::milliseconds(10));
  Require(backend.statistics().presented > 0 &&
              backend.statistics().presented <= backend.statistics().submitted,
          "no positive real drawable presentedTime (requires a usable AppKit display)");
  Require(backend.Shutdown(error) && error.empty(), "reinitialized Shutdown failed");
  intact();

  // Capture I/O failures are consumer-visible, but must not strand resources.
  Require(backend.Initialize(view, 65, 17, error), "capture-failure session init failed");
  const auto missing_parent = scratch.path / "does-not-exist" / "failure.ppm";
  Submit(backend, 0xFF0000FF, missing_parent);
  Require(!backend.Shutdown(error) && error.find("capture") != std::string::npos,
          "Shutdown suppressed a pending capture I/O failure");
  intact();
  auto failed_capture = backend.Poll();
  Require(failed_capture.size() == 1 && failed_capture[0].frame == frame++ &&
              failed_capture[0].width == 65 && failed_capture[0].height == 17 &&
              failed_capture[0].pixels_match && !failed_capture[0].error.empty(),
          "capture failure obscured successful exact GPU readback");
  Require(!std::filesystem::exists(missing_parent.parent_path()),
          "backend created unsolicited capture parent directories");
  Require(backend.statistics().completed == 1 && backend.statistics().in_flight == 0,
          "failed capture stranded an in-flight slot");
  Require(backend.Shutdown(error) && error.empty(), "failed-capture Shutdown is not idempotent");
  Require(backend.Initialize(view, 65, 17, error), "reuse after capture failure failed");
  Submit(backend, 0xFFFFFFFF);
  Require(backend.Shutdown(error) && error.empty(), "reuse after capture failure did not drain");
  auto reused = backend.Poll();
  Require(reused.size() == 1, "reuse after failure lost completion");
  Check(reused[0], frame++, 65, 17);
  intact();

  // Scope destruction has the same drain-before-detach guarantee.
  const auto destructor_capture = scratch.path / "destructor.ppm";
  {
    Backend scoped;
    Require(scoped.Initialize(view, 65, 13, error), "destructor session init failed");
    Submit(scoped, 0x00FFFFFF, destructor_capture);
  }
  intact();
  CheckPPM(destructor_capture, 0x00FFFFFF, 65, 13);
  // Guest upload uses aligned rows and validates all four readback channels.
  {
    Backend pixels;Require(pixels.Initialize(view,67,23,error),error);
    std::vector<uint8_t> bytes(67*23*4);
    for(size_t i=0;i<bytes.size();++i)bytes[i]=uint8_t(i*37+i/268);
    Require(pixels.PresentPixels({}, {},error)==SubmitResult::error,"empty guest image accepted");
    Require(pixels.PresentPixels({bytes.data(),bytes.size()-1},{},error)==SubmitResult::error,"short guest image accepted");
    Require(pixels.PresentPixels(bytes,scratch.path/"guest.ppm",error)==SubmitResult::submitted,error);
    Check(Wait(pixels,1)[0],1,67,23);
    const auto deadline=Clock::now()+std::chrono::seconds(3);
    while(!pixels.statistics().presented && Clock::now()<deadline)Pump(std::chrono::milliseconds(10));
    Require(pixels.statistics().presented==1,"single uploaded drawable never received positive presentedTime");
    Require(pixels.Shutdown(error),error);
  }
  intact();

  // Uncapped PresentQuad must never block in AcquirePacing when slots/drawables fill.
  {
    struct UncappedSettingsOwner : rex::SettingOwner {
      UncappedSettingsOwner() : rex::SettingOwner("gpu") {}
      REX_SETTING(bool, vsync, false, "test vsync flag");
    };
    struct NxrSettingsOwner : rex::SettingOwner {
      NxrSettingsOwner() : rex::SettingOwner("nxr") {}
      REX_SETTING(std::string, present_mode, "mailbox", "test present mode");
    };
    static UncappedSettingsOwner s_gpu_settings;
    static NxrSettingsOwner s_nxr_settings;
    static bool s_registered = false;
    if (!s_registered) {
      s_registered = true;
      (void)REX_SETTINGS().Register(s_gpu_settings);
      (void)REX_SETTINGS().Register(s_nxr_settings);
    }
    (void)REX_SETTINGS().SetText(rex::SettingLayer::kTitle, "gpu.vsync", "false");
    (void)REX_SETTINGS().SetText(rex::SettingLayer::kTitle, "nxr.present_mode", "mailbox");

    Backend uncapped;
    Require(uncapped.Initialize(view, 67, 23, error), error);
    // Let AppKit commit the new layer before timing the unpumped burst.
    Pump(std::chrono::milliseconds(50));
    id<MTLDevice> dev = (__bridge id<MTLDevice>)uncapped.borrowed_device();
    auto td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                                                 width:67
                                                                height:23
                                                             mipmapped:NO];
    td.storageMode = MTLStorageModePrivate;
    td.usage = MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget;
    id<MTLTexture> front_tex = [dev newTextureWithDescriptor:td];
    Require(front_tex != nil, "failed to create uncapped front texture");

    std::array<uint32_t, 256> gamma{};
    for (uint32_t v = 0; v < 256; ++v) {
      const uint32_t ten = (v * 1023u + 127u) / 255u;
      gamma[v] = (ten << 20) | (ten << 10) | ten;
    }
    const std::array<float, 4> letterbox{0.0f, 0.0f, 67.0f, 23.0f};
    const auto t0 = Clock::now();
    size_t submitted = 0;
    size_t busy = 0;
    for (size_t i = 0; i < 8; ++i) {
      const SubmitResult res = uncapped.PresentQuad(
          {}, 67, 23, 0, gamma, letterbox, {}, {}, error, nullptr,
          (__bridge void*)front_tex, i + 1);
      if (res == SubmitResult::submitted) ++submitted;
      else if (res == SubmitResult::busy) ++busy;
      else Require(false, "uncapped PresentQuad errored: " + error);
      (void)uncapped.Poll();
    }
    const auto elapsed_ms =
        std::chrono::duration_cast<std::chrono::milliseconds>(Clock::now() - t0).count();
    Require(submitted > 0, "uncapped PresentQuad never submitted a frame");
    Require(elapsed_ms < 250, "uncapped PresentQuad stalled (" + std::to_string(elapsed_ms) + " ms)");
    Require(uncapped.statistics().pacing_timeouts == 0, "uncapped PresentQuad hit a pacing timeout");
    const auto deadline = Clock::now() + std::chrono::seconds(3);
    while (uncapped.statistics().presented == 0 && Clock::now() < deadline)
      Pump(std::chrono::milliseconds(10));
    const auto uncapped_stats = uncapped.statistics();
    Require(uncapped_stats.presented > 0,
            "uncapped PresentQuad never presented (submitted=" + std::to_string(uncapped_stats.submitted) +
            " completed=" + std::to_string(uncapped_stats.completed) +
            " coalesced=" + std::to_string(uncapped_stats.coalesced_presents) +
            " callbacks=" + std::to_string(uncapped_stats.presentation_callbacks) +
            " busy=" + std::to_string(busy) + ")");
    // Drive the production snapshot path without pumping AppKit between
    // submissions. The render thread must not wait for a drawable.
    const auto async_start = Clock::now();
    size_t queued = 0;
    for (size_t i = 0; i < 32; ++i) {
      const auto result = uncapped.PresentQuadAsync(
          67, 23, 0, gamma, letterbox, (__bridge void*)front_tex, 9 + i, 0.0, error);
      if (result == SubmitResult::submitted) ++queued;
      else Require(result == SubmitResult::busy, "async present failed: " + error);
    }
    Require(queued > 0, "async presenter accepted no snapshots");
    Require(Clock::now() - async_start < std::chrono::milliseconds(250),
            "uncapped snapshot queue blocked the producer");
    Require(uncapped.Shutdown(error), error);
    Require(uncapped.statistics().in_flight == 0, "async shutdown left live drawable slots");
  }
  intact();

  // SubmissionBatch must bound pending GPU batches to kMaxAsyncInFlight (2).
  {
    id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
    id<MTLCommandQueue> q = [dev newCommandQueue];
    Require(dev != nil && q != nil, "failed to create Metal queue for SubmissionBatch test");
    cosmic::metal::SubmissionBatch batch;
    using cosmic::metal::FenceWriteback;
    static_assert(FenceWriteback::Pending(1, 0xffffffffu, 0xfffffffeu));
    static_assert(!FenceWriteback::Pending(1, 0xffffffffu, 0));
    static_assert(!FenceWriteback::Pending(7, 6, 6));
    FenceWriteback fence;
    uint32_t writeback = 0;
    fence.WaitForProgress(writeback, 1, 1);
    Require(writeback == 0, "a timeout advanced the guest fence");
    std::atomic<bool> callback_failed{false};
    cosmic::metal::timing::Frame frame_timing;
    cosmic::metal::timing::Activate active(frame_timing);
    for (size_t i = 0; i < 6; ++i) {
      Require(batch.Prepare(error), "SubmissionBatch Prepare failed: " + error);
      size_t non_nil = 0;
      for (auto cmd : batch.pending) {
        if (cmd != nil) ++non_nil;
      }
      Require(non_nil < cosmic::metal::SubmissionBatch::kMaxAsyncInFlight,
              "SubmissionBatch exceeded kMaxAsyncInFlight in Prepare: " + std::to_string(non_nil));
      batch.queue = q;
      batch.command = [q commandBuffer];
      Require(batch.command != nil, "failed to allocate batch command buffer");
      const uint32_t target = uint32_t(i + 1);
      batch.AttachCompletion([&, target](bool ok, uint32_t) {
        if (!ok || batch.async_in_flight.load() == 0) callback_failed.store(true);
        if (ok) fence.Store(writeback, __builtin_bswap32(target));
      }, target);
      Require(std::atomic_ref(writeback).load() != __builtin_bswap32(target),
              "retirement published before commit");
      Require(batch.Flush(error, /*async=*/true), "SubmissionBatch async Flush failed: " + error);
    }
    const auto deadline = Clock::now() + std::chrono::seconds(3);
    while (std::atomic_ref(writeback).load() != __builtin_bswap32(6u) && Clock::now() < deadline) {
      fence.WaitForProgress(writeback, 6, 6);
    }
    Require(batch.Drain(error), "SubmissionBatch Drain failed: " + error);
    Require(!callback_failed.load() && batch.async_in_flight.load() == 0,
            "completion outlived batch accounting");
    Require(std::atomic_ref(writeback).load() == __builtin_bswap32(6u),
            "final fence was not published in submission order");
    Require(frame_timing.gpu_completed_buffers == 6,
            "unexpected completed batch count: " + std::to_string(frame_timing.gpu_completed_buffers));
  }
  intact();
}

}  // namespace

int main() {
  @autoreleasepool {
    if (![NSThread isMainThread]) {
      std::cerr << "native Metal lifecycle test must run on the main thread\n";
      return 1;
    }
    NSWindow* window = nil;
    try {
      [NSApplication sharedApplication];
      [NSApp setActivationPolicy:NSApplicationActivationPolicyRegular];
      [NSApp finishLaunching];
      window = [[NSWindow alloc] initWithContentRect:NSMakeRect(100, 100, 320, 240)
                                          styleMask:NSWindowStyleMaskTitled
                                            backing:NSBackingStoreBuffered
                                              defer:NO];
      Require(window != nil, "could not allocate a real AppKit window");
      window.releasedWhenClosed = NO;
      window.title = @"cosmicR native Metal lifecycle test";
      NSView* parent = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, 320, 240)];
      Require(parent != nil, "could not allocate borrowed NSView");
      // Preserve a pre-existing custom parent backing and unrelated child.
      parent.wantsLayer = YES;
      CALayer* backing = [CALayer layer];
      Require(backing != nil, "could not allocate existing parent backing");
      parent.layer = backing;
      NSView* sentinel = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, 1, 1)];
      Require(sentinel != nil, "could not allocate sentinel sibling");
      [parent addSubview:sentinel];
      window.contentView = parent;
      [window makeKeyAndOrderFront:nil];
      [NSApp activateIgnoringOtherApps:YES];
      Pump(std::chrono::milliseconds(100));
      Run(parent, sentinel);
      // Also prove attachment/cleanup does not turn a layerless host into a
      // layer-backed one. No drawable is requested from this unattached host.
      NSView* layerless = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, 80, 60)];
      Require(layerless != nil && !layerless.wantsLayer && layerless.layer == nil,
              "could not create a layerless borrowed host");
      {
        Backend layerless_backend;
        std::string error;
        Require(layerless_backend.Initialize((__bridge void*)layerless, 65, 13, error),
                "layerless host Initialize failed");
        Require(!layerless.wantsLayer && layerless.layer == nil && layerless.subviews.count == 1,
                "Initialize changed layerless parent backing");
        Require(layerless_backend.Shutdown(error) && error.empty(),
                "layerless host Shutdown failed");
      }
      Require(!layerless.wantsLayer && layerless.layer == nil && layerless.subviews.count == 0,
              "cleanup changed layerless parent backing or left a child");
      [window close];
      std::cout << "Native Metal lifecycle checks passed; no guest rendering tested.\n";
      return 0;
    } catch (const std::exception& failure) {
      if (window) [window close];
      std::cerr << "Native Metal lifecycle test FAILED: " << failure.what() << '\n';
      return 1;
    }
  }
}
