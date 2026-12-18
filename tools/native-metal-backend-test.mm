#include "native_metal_backend.h"
#include "native_metal_settings.h"
#include "native_metal_fence.h"
#include "native_metal_submission.h"

#import <AppKit/AppKit.h>
#import <Metal/Metal.h>
#import <QuartzCore/CAMetalLayer.h>
#import <QuartzCore/CATransaction.h>

#include <rex/setting.h>
#include <rex/settings_registry.h>

#include <array>
#include <algorithm>
#include <atomic>
#include <chrono>
#include <cmath>
#include <condition_variable>
#include <filesystem>
#include <fstream>
#include <iomanip>
#include <iostream>
#include <iterator>
#include <limits>
#include <mutex>
#include <random>
#include <sstream>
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

struct BenchConfig {
  bool enabled = false;
  std::string screen = "max-hz";
  uint32_t width = 2560;
  uint32_t height = 1440;
  std::vector<std::string> modes = {"vsync", "mailbox", "immediate"};
  double gpu_ms = 4.5;
  double target_ratio = 0.94;
  double target_hz = 0.0;
  double jitter_ms = 0.35;
  double hitch_ms = 30.0;
  int frames = 0;
};

BenchConfig ParseBenchArgs(int argc, char** argv) {
  BenchConfig cfg;
  for (int i = 1; i < argc; ++i) {
    const std::string arg = argv[i];
    if (arg == "--present-queue-bench") {
      cfg.enabled = true;
    } else if (arg.rfind("--screen=", 0) == 0) {
      cfg.screen = arg.substr(9);
    } else if (arg.rfind("--width=", 0) == 0) {
      cfg.width = static_cast<uint32_t>(std::stoul(arg.substr(8)));
    } else if (arg.rfind("--height=", 0) == 0) {
      cfg.height = static_cast<uint32_t>(std::stoul(arg.substr(9)));
    } else if (arg.rfind("--modes=", 0) == 0) {
      cfg.modes.clear();
      std::stringstream ss(arg.substr(8));
      std::string item;
      while (std::getline(ss, item, ',')) {
        if (!item.empty()) cfg.modes.push_back(item);
      }
      Require(!cfg.modes.empty(), "--modes requires at least one mode");
    } else if (arg.rfind("--gpu-ms=", 0) == 0) {
      cfg.gpu_ms = std::stod(arg.substr(9));
    } else if (arg.rfind("--target-ratio=", 0) == 0) {
      cfg.target_ratio = std::stod(arg.substr(15));
    } else if (arg.rfind("--target-hz=", 0) == 0) {
      cfg.target_hz = std::stod(arg.substr(12));
    } else if (arg.rfind("--jitter-ms=", 0) == 0) {
      cfg.jitter_ms = std::stod(arg.substr(12));
    } else if (arg.rfind("--hitch-ms=", 0) == 0) {
      cfg.hitch_ms = std::stod(arg.substr(11));
    } else if (arg.rfind("--frames=", 0) == 0) {
      cfg.frames = std::stoi(arg.substr(9));
    }
  }
  Require(cfg.width > 0 && cfg.height > 0, "benchmark dimensions must be positive");
  Require(cfg.gpu_ms >= 0.0, "--gpu-ms must be non-negative");
  Require(cfg.target_ratio > 0.0, "--target-ratio must be positive");
  Require(cfg.target_hz >= 0.0, "--target-hz must be non-negative");
  Require(cfg.jitter_ms >= 0.0, "--jitter-ms must be non-negative");
  Require(cfg.hitch_ms >= 0.0, "--hitch-ms must be non-negative");
  return cfg;
}

NSScreen* SelectScreen(const BenchConfig& bench) {
  NSArray<NSScreen*>* screens = [NSScreen screens];
  if (!screens || screens.count == 0) return [NSScreen mainScreen];
  if (!bench.enabled || bench.screen == "main") {
    return [NSScreen mainScreen] ? [NSScreen mainScreen] : screens.firstObject;
  }
  if (bench.screen == "max-hz") {
    NSScreen* best = [NSScreen mainScreen] ? [NSScreen mainScreen] : screens.firstObject;
    NSInteger best_hz = best ? best.maximumFramesPerSecond : 0;
    for (NSScreen* s in screens) {
      if (s.maximumFramesPerSecond > best_hz) {
        best = s;
        best_hz = s.maximumFramesPerSecond;
      }
    }
    return best;
  }
  size_t pos = 0;
  unsigned long idx = std::stoul(bench.screen, &pos);
  Require(pos == bench.screen.size() && idx < screens.count,
          "invalid --screen selection: " + bench.screen);
  return screens[idx];
}

void PumpOnce(double runloop_slice_s) {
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
    [[NSRunLoop currentRunLoop]
        runMode:NSDefaultRunLoopMode
        beforeDate:[NSDate dateWithTimeIntervalSinceNow:runloop_slice_s]];
  }
}

void Run(NSView* parent, NSView* sentinel, const BenchConfig& bench,
         long screen_hz, const std::string& screen_name) {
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
    auto queue = (__bridge id<MTLCommandQueue>)uncapped.borrowed_queue();
    auto clear = [queue commandBuffer];
    auto pass = [MTLRenderPassDescriptor renderPassDescriptor];
    pass.colorAttachments[0].texture = front_tex;
    pass.colorAttachments[0].loadAction = MTLLoadActionClear;
    pass.colorAttachments[0].clearColor = MTLClearColorMake(0.2, 0.4, 0.8, 1);
    pass.colorAttachments[0].storeAction = MTLStoreActionStore;
    [[clear renderCommandEncoderWithDescriptor:pass] endEncoding];
    [clear commit];
    [clear waitUntilCompleted];
    Require(clear.status == MTLCommandBufferStatusCompleted, "front texture clear failed");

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
      for (const auto& c : uncapped.Poll()) Require(c.error.empty(), c.error);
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
    for (const auto& c : uncapped.Poll()) Require(c.error.empty(), c.error);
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

    // Exercise both policies with gpu.vsync enabled, including transitions
    // across duration-paced frames. No AppKit pumping during the burst.
    (void)REX_SETTINGS().SetText(rex::SettingLayer::kTitle, "gpu.vsync", "true");
    // Hold the *next* guest command for one 180 Hz tick after the copy.
    // The quad only needs the preceding copy, so it can finish during that
    // hold if it really runs independently. Always release before asserting.
    if (bench.enabled) {
      const double eff_target_hz =
          bench.target_hz > 0.0 ? bench.target_hz : double(screen_hz) * bench.target_ratio;
      const int bench_frames =
          bench.frames > 0 ? bench.frames : std::max(180, int(std::lround(double(screen_hz) * 1.5)));
      std::cout << std::fixed << std::setprecision(2)
                << "bench_env screen=\"" << screen_name << "\" screen_hz=" << screen_hz
                << " res=" << bench.width << "x" << bench.height
                << " target_hz=" << eff_target_hz
                << " gpu_ms=" << bench.gpu_ms
                << " jitter_ms=" << bench.jitter_ms
                << " hitch_ms=" << bench.hitch_ms
                << " frames=" << bench_frames << std::endl;

      auto btd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                                                    width:bench.width
                                                                   height:bench.height
                                                                mipmapped:NO];
      btd.storageMode = MTLStorageModePrivate;
      btd.usage = MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget;
      id<MTLTexture> bench_front_tex = [dev newTextureWithDescriptor:btd];
      Require(bench_front_tex != nil, "failed to allocate benchmark front texture");
      {
        auto bclear = [queue commandBuffer];
        auto bpass = [MTLRenderPassDescriptor renderPassDescriptor];
        bpass.colorAttachments[0].texture = bench_front_tex;
        bpass.colorAttachments[0].loadAction = MTLLoadActionClear;
        bpass.colorAttachments[0].clearColor = MTLClearColorMake(0.15, 0.35, 0.75, 1.0);
        bpass.colorAttachments[0].storeAction = MTLStoreActionStore;
        [[bclear renderCommandEncoderWithDescriptor:bpass] endEncoding];
        [bclear commit];
        [bclear waitUntilCompleted];
        Require(bclear.status == MTLCommandBufferStatusCompleted, "benchmark texture clear failed");
      }
      const std::array<float, 4> bench_letterbox{
          0.0f, 0.0f, static_cast<float>(bench.width), static_cast<float>(bench.height)};

      id<MTLComputePipelineState> burn_pso = nil;
      id<MTLBuffer> burn_buf = nil;
      uint32_t burn_iters = 0;
      constexpr uint32_t kBurnThreads = 1024;
      if (bench.gpu_ms > 0.0) {
        NSString* msl = @R"(
          #include <metal_stdlib>
          using namespace metal;
          kernel void burn(device uint* dst [[buffer(0)]],
                           constant uint& iters [[buffer(1)]],
                           uint gid [[thread_position_in_grid]]) {
            uint x = gid * 747796405u + 2891336453u;
            for (uint i = 0; i < iters; ++i) {
              x ^= x << 13;
              x ^= x >> 17;
              x ^= x << 5;
            }
            dst[gid] = x;
          }
        )";
        NSError* ns_err = nil;
        id<MTLLibrary> lib = [dev newLibraryWithSource:msl options:nil error:&ns_err];
        Require(lib != nil, std::string("burn MSL compile failed: ") +
                                (ns_err ? ns_err.localizedDescription.UTF8String : ""));
        id<MTLFunction> fn = [lib newFunctionWithName:@"burn"];
        Require(fn != nil, "missing burn compute function");
        burn_pso = [dev newComputePipelineStateWithFunction:fn error:&ns_err];
        Require(burn_pso != nil, std::string("burn PSO failed: ") +
                                     (ns_err ? ns_err.localizedDescription.UTF8String : ""));
        burn_buf = [dev newBufferWithLength:kBurnThreads * sizeof(uint32_t)
                                    options:MTLResourceStorageModePrivate];
        Require(burn_buf != nil, "burn buffer allocation failed");

        auto run_burn_probe = [&](uint32_t iters) {
          auto cb = [queue commandBuffer];
          auto enc = [cb computeCommandEncoder];
          [enc setComputePipelineState:burn_pso];
          [enc setBuffer:burn_buf offset:0 atIndex:0];
          [enc setBytes:&iters length:sizeof(iters) atIndex:1];
          const NSUInteger tg = std::min<NSUInteger>(kBurnThreads, burn_pso.maxTotalThreadsPerThreadgroup);
          [enc dispatchThreads:MTLSizeMake(kBurnThreads, 1, 1)
              threadsPerThreadgroup:MTLSizeMake(tg, 1, 1)];
          [enc endEncoding];
          const auto t_start = Clock::now();
          [cb commit];
          [cb waitUntilCompleted];
          const double wall_ms = std::chrono::duration<double, std::milli>(Clock::now() - t_start).count();
          Require(cb.status == MTLCommandBufferStatusCompleted, "burn calibration failed");
          if (cb.GPUEndTime > cb.GPUStartTime) {
            return (cb.GPUEndTime - cb.GPUStartTime) * 1000.0;
          }
          return wall_ms;
        };
        (void)run_burn_probe(20000);
        uint32_t probe_iters = 100000;
        double probe_ms = std::max(0.05, run_burn_probe(probe_iters));
        burn_iters = static_cast<uint32_t>(std::clamp(
            std::llround(double(probe_iters) * (bench.gpu_ms / probe_ms)), 1000LL, 50000000LL));
        double check_ms = std::max(0.05, run_burn_probe(burn_iters));
        burn_iters = static_cast<uint32_t>(std::clamp(
            std::llround(double(burn_iters) * (bench.gpu_ms / check_ms)), 1000LL, 50000000LL));
        double final_ms = run_burn_probe(burn_iters);
        std::cout << "calibrated_gpu_ms=" << final_ms << " iters=" << burn_iters << std::endl;
      }

      // Phase 1: Verify presentation queue independence against a blocked guest queue.
      const int64_t tick_us = std::max<int64_t>(1000, std::llround(1e6 / double(screen_hz)));
      for (bool separate : {false, true}) {
        @autoreleasepool {
          auto& setting = cosmic::metal::GetNativeMetalSettings().separate_present_queue;
          (void)setting.Set(separate);
          (void)REX_SETTINGS().SetText(rex::SettingLayer::kTitle, "nxr.present_mode", "vsync");
          (void)REX_SETTINGS().SetText(rex::SettingLayer::kTitle, "gpu.vsync", "true");
          Backend probe;
          Require(probe.Initialize(view, bench.width, bench.height, error), error);
          Pump(std::chrono::milliseconds(50));
          auto guest = (__bridge id<MTLCommandQueue>)probe.borrowed_queue();
          id<MTLSharedEvent> gate = [guest.device newSharedEvent];
          Require(gate != nil, "could not create guest workload gate");
          auto submit = [&](uint64_t frame) {
            Require(probe.PresentQuadAsync(bench.width, bench.height, 0, gamma, bench_letterbox,
                                           (__bridge void*)bench_front_tex, frame, 0.0, error) ==
                        SubmitResult::submitted,
                    "probe submission failed: " + error);
          };
          submit(1);
          Check(Wait(probe, 1)[0], 1, bench.width, bench.height);
          Pump(std::chrono::milliseconds(25));
          constexpr int trials = 16;
          int early = 0;
          std::vector<double> latency;
          latency.reserve(trials);
          for (int i = 1; i <= trials; ++i) {
            auto next = [guest commandBuffer];
            Require(next != nil, "guest workload command allocation failed");
            [next encodeWaitForEvent:gate value:i];
            const auto start = Clock::now();
            submit(i + 1);
            [next commit];
            const auto release = Clock::now() + std::chrono::microseconds(tick_us);
            auto completed = [&] { return probe.statistics().completed == uint64_t(i + 1); };
            while (!completed() && Clock::now() < release)
              std::this_thread::sleep_for(std::chrono::microseconds(50));
            const bool independent = completed();
            auto finish = Clock::now();
            std::this_thread::sleep_until(release);
            gate.signaledValue = i;
            if (independent) {
              ++early;
            } else {
              while (!completed() && Clock::now() < release + std::chrono::seconds(1))
                std::this_thread::sleep_for(std::chrono::microseconds(50));
              finish = Clock::now();
            }
            latency.push_back(std::chrono::duration<double, std::milli>(finish - start).count());
            [next waitUntilCompleted];
            Require(next.status == MTLCommandBufferStatusCompleted, "guest gate failed");
            Check(Wait(probe, 1)[0], i + 1, bench.width, bench.height);
            Pump(std::chrono::milliseconds(15));
          }
          Require(probe.Shutdown(error), error);
          std::sort(latency.begin(), latency.end());
          std::cout << "queue=" << (separate ? "dedicated" : "shared")
                    << " completed_before_release=" << early << "/" << trials
                    << " median_ms=" << (latency[trials / 2 - 1] + latency[trials / 2]) / 2.0
                    << " p95_ms=" << latency[size_t(0.95 * double(trials - 1))] << std::endl;
        }
      }

      // Phase 2: Pipelined background producer with calibrated GPU work & hitch recovery.
      for (const auto& mode : bench.modes) {
        Require(mode == "vsync" || mode == "mailbox" || mode == "immediate",
                "unsupported present mode in --modes: " + mode);
        for (bool separate : {false, true}) {
          @autoreleasepool {
            auto& setting = cosmic::metal::GetNativeMetalSettings().separate_present_queue;
            (void)setting.Set(separate);
            (void)REX_SETTINGS().SetText(rex::SettingLayer::kTitle, "nxr.present_mode", mode);
            (void)REX_SETTINGS().SetText(rex::SettingLayer::kTitle, "gpu.vsync",
                                         mode == "vsync" ? "true" : "false");
            Backend probe;
            Require(probe.Initialize(view, bench.width, bench.height, error), error);
            Pump(std::chrono::milliseconds(50));
            auto guest = (__bridge id<MTLCommandQueue>)probe.borrowed_queue();

            auto drain_display = [&] {
              const auto deadline = Clock::now() + std::chrono::seconds(2);
              while (Clock::now() < deadline) {
                const auto stats = probe.statistics();
                if (stats.presentation_callbacks == stats.submitted) return;
                Pump(std::chrono::milliseconds(2));
              }
              Require(false, "display callbacks did not drain");
            };

            // Warmup before capturing steady-state + hitch cadence.
            for (int w = 1; w <= 3; ++w) {
              Require(probe.PresentQuadAsync(bench.width, bench.height, 0, gamma, bench_letterbox,
                                             (__bridge void*)bench_front_tex, uint64_t(w), 0.0, error) ==
                          SubmitResult::submitted,
                      "warmup submission failed: " + error);
              Pump(std::chrono::milliseconds(10));
            }
            drain_display();
            for (const auto& c : probe.Poll()) Require(c.error.empty(), c.error);

            const auto before = probe.statistics();
            std::mutex gpu_mtx;
            std::condition_variable gpu_cv;
            int gpu_in_flight = 0;
            bool stop_gpu = false;
            std::atomic<bool> producer_done{false};
            std::string producer_error;
            std::vector<double> calls;
            calls.reserve(size_t(bench_frames));

            std::thread producer([&]() {
              @autoreleasepool {
                std::mt19937 rng(0xC051C);
                std::uniform_real_distribution<double> jitter_dist(-bench.jitter_ms, bench.jitter_ms);
                auto next_tp = Clock::now();
                const int hitch_frame = bench_frames / 3;
                for (int i = 0; i < bench_frames; ++i) {
                  double step_ms = 1000.0 / eff_target_hz +
                                   (bench.jitter_ms > 0.0 ? jitter_dist(rng) : 0.0);
                  if (bench.hitch_ms > 0.0 && i == hitch_frame) step_ms += bench.hitch_ms;
                  next_tp += std::chrono::microseconds(std::max<int64_t>(100, std::llround(step_ms * 1000.0)));
                  std::this_thread::sleep_until(next_tp);

                  if (burn_pso != nil) {
                    {
                      std::unique_lock<std::mutex> lk(gpu_mtx);
                      gpu_cv.wait(lk, [&] { return gpu_in_flight < 2 || stop_gpu; });
                      if (stop_gpu) break;
                      ++gpu_in_flight;
                    }
                    id<MTLCommandBuffer> gcmd = [guest commandBuffer];
                    if (!gcmd) {
                      {
                        std::lock_guard<std::mutex> lk(gpu_mtx);
                        --gpu_in_flight;
                      }
                      gpu_cv.notify_all();
                      producer_error = "guest GPU command buffer allocation failed";
                      break;
                    }
                    auto enc = [gcmd computeCommandEncoder];
                    [enc setComputePipelineState:burn_pso];
                    [enc setBuffer:burn_buf offset:0 atIndex:0];
                    [enc setBytes:&burn_iters length:sizeof(burn_iters) atIndex:1];
                    const NSUInteger tg = std::min<NSUInteger>(
                        kBurnThreads, burn_pso.maxTotalThreadsPerThreadgroup);
                    [enc dispatchThreads:MTLSizeMake(kBurnThreads, 1, 1)
                        threadsPerThreadgroup:MTLSizeMake(tg, 1, 1)];
                    [enc endEncoding];
                    [gcmd addCompletedHandler:^(id<MTLCommandBuffer>) {
                      {
                        std::lock_guard<std::mutex> lk(gpu_mtx);
                        if (gpu_in_flight > 0) --gpu_in_flight;
                      }
                      gpu_cv.notify_all();
                    }];
                    [gcmd commit];
                  }

                  std::string p_err;
                  const auto t0 = Clock::now();
                  const SubmitResult res = probe.PresentQuadAsync(
                      bench.width, bench.height, 0, gamma, bench_letterbox,
                      (__bridge void*)bench_front_tex, uint64_t(100 + i), 0.0, p_err);
                  calls.push_back(std::chrono::duration<double, std::milli>(Clock::now() - t0).count());
                  if (res == SubmitResult::error) {
                    producer_error = p_err;
                    break;
                  }
                }
                producer_done.store(true, std::memory_order_release);
              }
            });
            struct ProducerJoinGuard {
              std::thread& t;
              std::mutex& mtx;
              std::condition_variable& cv;
              bool& stop;
              ~ProducerJoinGuard() {
                {
                  std::lock_guard<std::mutex> lk(mtx);
                  stop = true;
                }
                cv.notify_all();
                if (t.joinable()) t.join();
              }
            } producer_guard{producer, gpu_mtx, gpu_cv, stop_gpu};

            std::vector<double> presented_times;
            presented_times.reserve(size_t(bench_frames));
            uint64_t last_presented_count = before.presented;
            double last_presented_time = probe.displayMetrics(1.0, false).last_presented_time;
            auto record_display_sample = [&]() {
              const auto dm = probe.displayMetrics(1.0, false);
              if (dm.presented > last_presented_count && dm.last_presented_time > last_presented_time) {
                presented_times.push_back(dm.last_presented_time);
                last_presented_count = dm.presented;
                last_presented_time = dm.last_presented_time;
              }
            };

            const auto bench_epoch = Clock::now();
            while (!producer_done.load(std::memory_order_acquire)) {
              for (const auto& c : probe.Poll()) Require(c.error.empty(), c.error);
              record_display_sample();
              PumpOnce(0.0005);
            }
            if (producer.joinable()) producer.join();
            const double bench_seconds = std::chrono::duration<double>(Clock::now() - bench_epoch).count();

            {
              std::unique_lock<std::mutex> lk(gpu_mtx);
              stop_gpu = true;
              gpu_cv.notify_all();
              gpu_cv.wait(lk, [&] { return gpu_in_flight == 0; });
            }
            const auto tail_end = Clock::now() + std::chrono::milliseconds(100);
            while (Clock::now() < tail_end) {
              for (const auto& c : probe.Poll()) Require(c.error.empty(), c.error);
              record_display_sample();
              PumpOnce(0.0005);
            }
            drain_display();
            record_display_sample();
            Require(producer_error.empty(), producer_error);
            Require(probe.Shutdown(error), error);
            const auto after = probe.statistics();
            for (const auto& c : probe.Poll()) Require(c.error.empty(), c.error);

            Require(after.submitted == after.completed && after.in_flight == 0 &&
                        after.separate_queue_submits == (separate ? after.submitted : 0),
                    "probe did not drain the selected queue");
            const uint64_t sub_d = after.submitted - before.submitted;
            const uint64_t repl_d = after.queued_replacements - before.queued_replacements;
            const uint64_t skip_d = after.pacing_skips - before.pacing_skips;
            const uint64_t busy_d = after.dropped_busy_slots - before.dropped_busy_slots;
            const uint64_t nodraw_d = after.dropped_no_drawable - before.dropped_no_drawable;
            const uint64_t coal_d = after.coalesced_presents - before.coalesced_presents;
            const uint64_t zero_cb_d = coal_d > (repl_d + skip_d) ? (coal_d - repl_d - skip_d) : 0;
            const uint64_t pres_d = after.presented - before.presented;
            const uint64_t timeout_d = after.pacing_timeouts - before.pacing_timeouts;
            Require(after.submitted == after.presentation_callbacks &&
                        sub_d + repl_d + skip_d + busy_d + nodraw_d == calls.size(),
                    "incomplete queue benchmark accounting");

            std::vector<double> dt_ms;
            int t1 = 0, t2 = 0, t3p = 0;
            int cur_half_streak = 0, max_half_streak = 0;
            for (size_t k = 1; k < presented_times.size(); ++k) {
              const double d = (presented_times[k] - presented_times[k - 1]) * 1000.0;
              if (d <= 0.0) continue;
              dt_ms.push_back(d);
              const int ticks = std::max(1, int(std::lround(d * double(screen_hz) / 1000.0)));
              if (ticks == 1) {
                ++t1;
                cur_half_streak = 0;
              } else {
                if (ticks == 2) ++t2;
                else ++t3p;
                ++cur_half_streak;
                max_half_streak = std::max(max_half_streak, cur_half_streak);
              }
            }
            double disp_fps = 0.0;
            if (presented_times.size() >= 2 && presented_times.back() > presented_times.front()) {
              disp_fps = double(pres_d > 1 ? pres_d - 1 : presented_times.size() - 1) /
                         (presented_times.back() - presented_times.front());
            } else if (bench_seconds > 0.0) {
              disp_fps = double(pres_d) / bench_seconds;
            }
            const double hz_pct = 100.0 * disp_fps / double(screen_hz);
            double p50 = 0.0, p95 = 0.0, p99 = 0.0, dmax = 0.0;
            if (!dt_ms.empty()) {
              std::sort(dt_ms.begin(), dt_ms.end());
              p50 = dt_ms[dt_ms.size() / 2];
              p95 = dt_ms[size_t(0.95 * double(dt_ms.size() - 1))];
              p99 = dt_ms[size_t(0.99 * double(dt_ms.size() - 1))];
              dmax = dt_ms.back();
            }
            std::sort(calls.begin(), calls.end());
            const double sub_p95 = calls.empty() ? 0.0 : calls[size_t(0.95 * double(calls.size() - 1))];
            const double sub_max = calls.empty() ? 0.0 : calls.back();
            const ptrdiff_t sub_ge_05 = calls.end() - std::lower_bound(calls.begin(), calls.end(), 0.5);

            std::cout << "mode=" << mode
                      << " queue=" << (separate ? "dedicated" : "shared")
                      << " submitted=" << sub_d << "/" << calls.size()
                      << " displayed=" << pres_d
                      << " disp_fps=" << disp_fps << " (" << hz_pct << "%_hz)"
                      << " disp_ms[p50/p95/p99/max]=" << p50 << "/" << p95 << "/" << p99 << "/" << dmax
                      << " ticks[1/2/3+]=" << t1 << "/" << t2 << "/" << t3p
                      << " max_half_streak=" << max_half_streak
                      << " submit_ms[p95/max/ge0.5]=" << sub_p95 << "/" << sub_max << "/" << sub_ge_05
                      << " drops[repl/skip/busy/nodraw/zerocb]=" << repl_d << "/" << skip_d << "/"
                      << busy_d << "/" << nodraw_d << "/" << zero_cb_d
                      << " timeouts=" << timeout_d << std::endl;
          }
        }
      }
      (void)cosmic::metal::GetNativeMetalSettings().separate_present_queue.Set(false);
      (void)REX_SETTINGS().SetText(rex::SettingLayer::kTitle, "nxr.present_mode", "vsync");
      (void)REX_SETTINGS().SetText(rex::SettingLayer::kTitle, "gpu.vsync", "true");
    }
    auto exercise_queue = [&](const char* mode, bool separate) {
      auto& setting = cosmic::metal::GetNativeMetalSettings().separate_present_queue;
      (void)setting.Set(separate);
      Require(setting.Get() == separate, "failed to configure presentation queue");
      (void)REX_SETTINGS().SetText(rex::SettingLayer::kTitle, "nxr.present_mode", mode);
      Backend paced;
      Require(paced.Initialize(view, 67, 23, error), error);
      Pump(std::chrono::milliseconds(50));
      CAMetalLayer* paced_layer = (CAMetalLayer*)parent.subviews.lastObject.layer;
      Require(paced_layer.displaySyncEnabled, "gameplay disabled display sync");
      auto enqueue = [&](size_t id, double duration) {
        Require(paced.PresentQuadAsync(67, 23, 0, gamma, letterbox,
                    (__bridge void*)front_tex, id, duration, error) == SubmitResult::submitted,
                "paced async submission failed: " + error);
      };
      for (size_t i = 1; i <= 5; ++i) enqueue(i, 1.0 / 60.0);
      const auto start = Clock::now();
      for (size_t i = 6; i <= 101; ++i) enqueue(i, 0.0);
      Require(Clock::now() - start < std::chrono::milliseconds(250),
              "full gameplay queue stalled the executor");
      enqueue(102, 1.0 / 60.0);
      Require(paced.Shutdown(error), error);
      const auto stats = paced.statistics();
      Require(stats.submitted >= 6 && stats.coalesced_presents > 0 && stats.in_flight == 0,
              "expected movie submissions, gameplay coalescing and a drained queue");
      Require(stats.separate_queue_submits == (separate ? stats.submitted : 0),
              "async quad used the wrong command queue");
      Require(stats.submitted == stats.completed &&
                  stats.submitted + stats.queued_replacements + stats.pacing_skips +
                      stats.dropped_busy_slots + stats.dropped_no_drawable == 102,
              "async frame accounting lost a submission or replacement");
    };
    for (const char* mode : {"mailbox", "vsync"}) {
      exercise_queue(mode, false);
      exercise_queue(mode, true);
    }
    (void)cosmic::metal::GetNativeMetalSettings().separate_present_queue.Set(false);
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

int main(int argc, char** argv) {
  @autoreleasepool {
    if (![NSThread isMainThread]) {
      std::cerr << "native Metal lifecycle test must run on the main thread\n";
      return 1;
    }
    NSWindow* window = nil;
    try {
      const BenchConfig bench = ParseBenchArgs(argc, argv);
      [NSApplication sharedApplication];
      [NSApp setActivationPolicy:NSApplicationActivationPolicyRegular];
      [NSApp finishLaunching];
      NSScreen* target_screen = SelectScreen(bench);
      NSRect win_rect = NSMakeRect(100, 100, 320, 240);
      if (bench.enabled && target_screen) {
        const NSRect vf = target_screen.visibleFrame;
        win_rect = NSMakeRect(vf.origin.x + std::min<CGFloat>(80.0, std::max<CGFloat>(0.0, vf.size.width - 320.0)),
                              vf.origin.y + std::min<CGFloat>(80.0, std::max<CGFloat>(0.0, vf.size.height - 240.0)),
                              320, 240);
      }
      window = [[NSWindow alloc] initWithContentRect:win_rect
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
      NSScreen* active_screen = window.screen ? window.screen : target_screen;
      long screen_hz = active_screen ? static_cast<long>(active_screen.maximumFramesPerSecond) : 60;
      if (screen_hz <= 0) screen_hz = 60;
      std::string screen_name = "unknown";
      if (active_screen && active_screen.localizedName.UTF8String) {
        screen_name = active_screen.localizedName.UTF8String;
      }
      Run(parent, sentinel, bench, screen_hz, screen_name);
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
