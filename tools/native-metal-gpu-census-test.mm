#include "native_metal_census.h"
#include "native_metal_deferred_clear.h"
#include "native_metal_guest.h"
#include "commands.h"
#include <iostream>
#include <stdexcept>
#include <vector>
#include <array>
#include <thread>
#include <chrono>
#import <Metal/Metal.h>

using namespace cosmic::metal;
using native_x_renderer::Command;

static void Require(bool condition, const std::string& message) {
  if (!condition) {
    throw std::runtime_error("FAILURE: " + message);
  }
}

static void TestCensusBasicsAndLifecycle() {
  std::cout << "Running TestCensusBasicsAndLifecycle...\n";
  auto census = std::make_shared<MetalGpuCensus>();
  Require(!census->IsEnabled(), "Census must be disabled by default");

  // While disabled, operations must be safe no-ops
  census->BeginFrame(1);
  census->RecordEncoderStart(1, EncoderKind::kRender, EncoderRole::kDrawAttachmentGroup,
                             EncoderBreakReason::kInitialEncoder, ClearEligibility::kNone, {});
  census->EndFrame(1);
  Require(census->SnapshotFrames().empty(), "Snapshot must be empty when disabled");

  // Enable census
  census->SetEnabled(true);
  Require(census->IsEnabled(), "Census must report enabled");

  census->BeginFrame(10);
  AttachmentSignature sig{};
  sig.width = 1280;
  sig.height = 720;
  sig.sample_count = 2;
  sig.color_pixel_format = static_cast<uint32_t>(MTLPixelFormatRGBA8Unorm);
  census->RecordEncoderStart(10, EncoderKind::kRender, EncoderRole::kDrawAttachmentGroup,
                             EncoderBreakReason::kInitialEncoder, ClearEligibility::kFullAttachment, sig);
  census->RecordEncoderStart(10, EncoderKind::kCompute, EncoderRole::kColorResolve,
                             EncoderBreakReason::kComputeResolve, ClearEligibility::kNone, sig);
  census->RecordEncoderStart(10, EncoderKind::kBlit, EncoderRole::kLogicalCrop,
                             EncoderBreakReason::kCrop, ClearEligibility::kNone, sig);
  census->EndFrame(10);

  auto frames = census->SnapshotFrames();
  Require(frames.size() == 1, "Must have exactly 1 frame recorded");
  Require(frames[0].guest_frame_id == 10, "Frame ID must match");
  Require(frames[0].total_encoders == 3, "Total encoders must be 3");
  Require(frames[0].render_encoders == 1, "Render encoders must be 1");
  Require(frames[0].compute_encoders == 1, "Compute encoders must be 1");
  Require(frames[0].blit_encoders == 1, "Blit encoders must be 1");
  Require(frames[0].break_counts[static_cast<size_t>(EncoderBreakReason::kInitialEncoder)] == 1, "Break count 0");
  Require(frames[0].break_counts[static_cast<size_t>(EncoderBreakReason::kComputeResolve)] == 1, "Break count 2");
  Require(frames[0].break_counts[static_cast<size_t>(EncoderBreakReason::kCrop)] == 1, "Break count 5");
  Require(frames[0].clear_eligibility_counts[static_cast<size_t>(ClearEligibility::kFullAttachment)] == 1, "Clear eligibility full");

  // Reset clears state
  census->Reset();
  Require(census->SnapshotFrames().empty(), "Snapshot must be empty after Reset");
  std::cout << "TestCensusBasicsAndLifecycle passed.\n";
}

static void TestCensusCompletionAndBoundedStorage() {
  std::cout << "Running TestCensusCompletionAndBoundedStorage...\n";
  auto census = std::make_shared<MetalGpuCensus>();
  census->SetEnabled(true);

  // Allocate 10 submissions
  std::vector<std::shared_ptr<GpuSubmissionRecord>> records;
  for (uint64_t i = 1; i <= 10; ++i) {
    records.push_back(census->AllocateSubmissionRecord(i, i, i % 2 == 0, 1000 * i));
  }
  Require(records.size() == 10, "Allocated 10 records");

  // Complete them out of order
  census->OnSubmissionCompleted(records[5], 2000, 3000, 1);
  census->OnSubmissionCompleted(records[2], 1500, 2200, 1);
  census->OnSubmissionCompleted(records[8], 4000, 5000, 1);

  // Mark presentation dispositions
  census->RecordPresentAttempt(6);
  census->RecordDrawableOutcome(records[5], 0.000004);
  census->RecordDrawableOutcome(records[3], 0.0);
  auto events = census->DrainPresentEvents();
  Require(events.size() == 8, "Five submits, one guest attempt and two callbacks");
  Require(events[5].stage == PresentEvent::Stage::kGuestAttempt && events[5].guest_frame_id == 6,
          "Guest attempt has the originating frame");
  Require(events[6].present_id == 6 && events[6].displayed_time_ns == 4000 &&
          events[7].present_id == 4 && events[7].displayed_time_ns == 0,
          "Out-of-order drawable callbacks retain display timestamps and IDs");

  auto completed = census->DrainCompletedSubmissions();
  Require(completed.size() == 3, "Must have drained 3 completed submissions");
  Require(completed[0].submission_id == records[5]->submission_id, "Order preserved in drain");
  Require(completed[0].gpu_duration_ns == 1000, "Duration calculated correctly");
  Require(completed[1].gpu_duration_ns == 700, "Duration calculated correctly");
  Require(completed[2].gpu_duration_ns == 1000, "Duration calculated correctly");

  // Test session epoch invalidation: after reset, older records dropped
  census->Reset();
  census->OnSubmissionCompleted(records[0], 500, 900, 1); // From old epoch
  auto stale_drained = census->DrainCompletedSubmissions();
  Require(stale_drained.empty(), "Old session epoch submission must be ignored after reset");

  // Test buffer capacity cap (512 limit)
  for (size_t i = 0; i < 550; ++i) {
    auto rec = census->AllocateSubmissionRecord(100 + i, 100 + i, false, 0);
    census->OnSubmissionCompleted(rec, 100, 200, 1);
  }
  Require(census->DroppedSubmissionCount() == (550 - kMaxCompletedSubmissions),
          "Overflow count must match excess submissions");

  std::cout << "TestCensusCompletionAndBoundedStorage passed.\n";
}

static void TestDeferredClearEligibilityAndCoalescing() {
  std::cout << "Running TestDeferredClearEligibilityAndCoalescing...\n";
  MetalDeferredClearTracker tracker;
  Require(!tracker.IsEnabled(), "Tracker disabled by default");

  // Authentic coverage checks
  const int32_t full_rect[4] = {0, 0, 1280, 720};
  const int32_t partial_rect[4] = {0, 0, 640, 720};
  const int32_t offset_rect[4] = {10, 0, 1280, 720};

  Require(MetalDeferredClearTracker::IsFullAttachmentCoverage(false, nullptr, 1280, 720), "No rect is full coverage");
  Require(MetalDeferredClearTracker::IsFullAttachmentCoverage(true, full_rect, 1280, 720), "Exact rect is full coverage");
  Require(!MetalDeferredClearTracker::IsFullAttachmentCoverage(true, partial_rect, 1280, 720), "Partial width is not full coverage");
  Require(!MetalDeferredClearTracker::IsFullAttachmentCoverage(true, offset_rect, 1280, 720), "Offset x is not full coverage");

  tracker.SetEnabled(true);
  id<MTLDevice> device = MTLCreateSystemDefaultDevice();
  Require(device != nil, "Metal device required");

  auto desc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:64 height:32 mipmapped:NO];
  desc.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
  id<MTLTexture> color_tex = [device newTextureWithDescriptor:desc];

  auto ds_desc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatDepth32Float_Stencil8 width:64 height:32 mipmapped:NO];
  ds_desc.usage = MTLTextureUsageRenderTarget;
  id<MTLTexture> ds_tex = [device newTextureWithDescriptor:ds_desc];

  // Record color clear
  bool coalesced = false;
  Require(tracker.RecordDeferredClearColor(color_tex, {{1.0f, 0.0f, 0.0f, 1.0f}}, 0, 10, coalesced), "Record color");
  Require(!coalesced, "First clear is not coalesced");
  Require(tracker.HasPendingClears(), "Has pending clears");
  Require(tracker.PendingTargetCount() == 1, "1 target pending");

  // Record replacement color clear -> must coalesce
  Require(tracker.RecordDeferredClearColor(color_tex, {{0.0f, 1.0f, 0.0f, 1.0f}}, 0, 10, coalesced), "Record color 2");
  Require(coalesced, "Second clear must coalesce");
  Require(tracker.PendingTargetCount() == 1, "Still 1 target pending");

  // Record depth stencil clear
  Require(tracker.RecordDeferredClearDepthStencil(ds_tex, true, 0.75f, true, 0xAB, 10, 10, coalesced), "Record DS");
  Require(!coalesced, "First DS is not coalesced");
  Require(tracker.PendingTargetCount() == 2, "2 targets pending");

  // Coalesce stencil only
  Require(tracker.RecordDeferredClearDepthStencil(ds_tex, false, 0.0f, true, 0xCD, 10, 10, coalesced), "Record S");
  Require(coalesced, "Second DS is coalesced");

  // Reset
  tracker.Reset();
  Require(!tracker.HasPendingClears(), "No pending after reset");
  Require(tracker.PendingTargetCount() == 0, "0 targets after reset");

  std::cout << "TestDeferredClearEligibilityAndCoalescing passed.\n";
}

static void TestDeferredClearDrawPassMerging() {
  std::cout << "Running TestDeferredClearDrawPassMerging...\n";
  MetalDeferredClearTracker tracker;
  tracker.SetEnabled(true);
  id<MTLDevice> device = MTLCreateSystemDefaultDevice();
  Require(device != nil, "Metal device required");

  auto desc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:64 height:32 mipmapped:NO];
  desc.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
  id<MTLTexture> color_tex = [device newTextureWithDescriptor:desc];

  auto ds_desc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatDepth32Float_Stencil8 width:64 height:32 mipmapped:NO];
  ds_desc.usage = MTLTextureUsageRenderTarget;
  id<MTLTexture> ds_tex = [device newTextureWithDescriptor:ds_desc];

  bool coalesced = false;
  tracker.RecordDeferredClearColor(color_tex, {{0.25f, 0.5f, 0.75f, 1.0f}}, 0, 10, coalesced);
  tracker.RecordDeferredClearDepthStencil(ds_tex, true, 0.625f, true, 0x42, 10, 10, coalesced);

  ConsumedLoadClear color_consumed{}, ds_consumed{};
  bool merged = tracker.ConsumeForDrawPass(color_tex, ds_tex, color_consumed, ds_consumed);
  Require(merged, "Must have merged into draw pass");
  Require(color_consumed.use_clear_color, "Color clear consumed");
  Require(color_consumed.color_rgba[0] == 0.25f && color_consumed.color_rgba[1] == 0.5f, "Color values correct");
  Require(ds_consumed.use_clear_depth, "Depth clear consumed");
  Require(ds_consumed.clear_depth == 0.625f, "Depth value correct");
  Require(ds_consumed.use_clear_stencil, "Stencil clear consumed");
  Require(ds_consumed.clear_stencil == 0x42, "Stencil value correct");

  Require(!tracker.HasPendingClears(), "Pending clears consumed");

  // Subsequent consume on same targets must yield nothing
  ConsumedLoadClear color2{}, ds2{};
  Require(!tracker.ConsumeForDrawPass(color_tex, ds_tex, color2, ds2), "Nothing to consume on second draw");
  Require(!color2.use_clear_color && !ds2.use_clear_depth && !ds2.use_clear_stencil, "Flags clear");

  std::cout << "TestDeferredClearDrawPassMerging passed.\n";
}

static void TestDeferredClearObservationMaterialization() {
  std::cout << "Running TestDeferredClearObservationMaterialization...\n";
  MetalDeferredClearTracker tracker;
  tracker.SetEnabled(true);
  id<MTLDevice> device = MTLCreateSystemDefaultDevice();
  Require(device != nil, "Metal device required");

  auto desc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:64 height:32 mipmapped:NO];
  desc.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
  id<MTLTexture> tex1 = [device newTextureWithDescriptor:desc];
  id<MTLTexture> tex2 = [device newTextureWithDescriptor:desc];

  std::vector<ClearMaterializeReason> materialized_reasons;
  tracker.SetMaterializeCallback([&](const PendingClearEntry& entry, ClearMaterializeReason reason, std::string&) -> bool {
    (void)entry;
    materialized_reasons.push_back(reason);
    return true;
  });

  bool coalesced = false;
  tracker.RecordDeferredClearColor(tex1, {{1, 0, 0, 1}}, 0, 10, coalesced);
  tracker.RecordDeferredClearColor(tex2, {{0, 1, 0, 1}}, 20, 10, coalesced);
  Require(tracker.PendingTargetCount() == 2, "2 pending targets");

  // Materialize specific target (e.g. resolve or shader sampling tex1)
  std::string error;
  Require(tracker.MaterializeTarget(tex1, ClearMaterializeReason::kResolve, error), "Materialize target");
  Require(materialized_reasons.size() == 1, "1 materialized callback");
  Require(materialized_reasons[0] == ClearMaterializeReason::kResolve, "Resolve reason");
  Require(tracker.PendingTargetCount() == 1, "1 target still pending (tex2)");

  // Materialize remaining (e.g. at flush/commit boundary)
  Require(tracker.MaterializeAll(ClearMaterializeReason::kCommandBufferFlush, error), "Materialize all");
  Require(materialized_reasons.size() == 2, "2 total materialized callbacks");
  Require(materialized_reasons[1] == ClearMaterializeReason::kCommandBufferFlush, "Flush reason");
  Require(!tracker.HasPendingClears(), "No pending after materialize all");

  std::cout << "TestDeferredClearObservationMaterialization passed.\n";
}

static void TestDeferredClearAspectSubsetsAndQuantization() {
  std::cout << "Running TestDeferredClearAspectSubsetsAndQuantization...\n";
  MetalDeferredClearTracker tracker;
  tracker.SetEnabled(true);
  id<MTLDevice> device = MTLCreateSystemDefaultDevice();
  Require(device != nil, "Metal device required");

  auto ds_desc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatDepth32Float_Stencil8 width:64 height:32 mipmapped:NO];
  ds_desc.usage = MTLTextureUsageRenderTarget;
  id<MTLTexture> ds_tex = [device newTextureWithDescriptor:ds_desc];

  // Depth-only clear
  bool coalesced = false;
  float quantized_depth = float(std::min(16777215u, uint32_t(std::clamp(0.5f, 0.0f, 1.0f) * 16777215.0f + 0.5f))) / 16777215.0f;
  tracker.RecordDeferredClearDepthStencil(ds_tex, true, quantized_depth, false, 0, 0, 10, coalesced);

  ConsumedLoadClear color_c{}, ds_c{};
  tracker.ConsumeForDrawPass(nil, ds_tex, color_c, ds_c);
  Require(!color_c.use_clear_color, "No color");
  Require(ds_c.use_clear_depth, "Depth clear present");
  Require(!ds_c.use_clear_stencil, "Stencil clear NOT present (aspect subset preserved)");
  Require(ds_c.clear_depth == quantized_depth, "Depth value matches quantization exactly");

  // Stencil-only clear
  tracker.RecordDeferredClearDepthStencil(ds_tex, false, 0.0f, true, 0x7E, 0, 10, coalesced);
  ConsumedLoadClear color_c2{}, ds_c2{};
  tracker.ConsumeForDrawPass(nil, ds_tex, color_c2, ds_c2);
  Require(!ds_c2.use_clear_depth, "Depth clear NOT present");
  Require(ds_c2.use_clear_stencil, "Stencil clear present");
  Require(ds_c2.clear_stencil == 0x7E, "Stencil value correct");

  std::cout << "TestDeferredClearAspectSubsetsAndQuantization passed.\n";
}

static void TestDeferredClearErrorPropagation() {
  std::cout << "Running TestDeferredClearErrorPropagation...\n";
  MetalDeferredClearTracker tracker;
  tracker.SetEnabled(true);
  id<MTLDevice> device = MTLCreateSystemDefaultDevice();
  Require(device != nil, "Metal device required");

  auto desc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:64 height:32 mipmapped:NO];
  id<MTLTexture> tex = [device newTextureWithDescriptor:desc];

  tracker.SetMaterializeCallback([](const PendingClearEntry&, ClearMaterializeReason, std::string& err) -> bool {
    err = "Simulated allocation failure";
    return false;
  });

  bool coalesced = false;
  tracker.RecordDeferredClearColor(tex, {{1, 1, 1, 1}}, 0, 10, coalesced);

  std::string error;
  bool ok = tracker.MaterializeAll(ClearMaterializeReason::kResolve, error);
  Require(!ok, "MaterializeAll must fail when callback returns false");
  Require(error == "Simulated allocation failure", "Error string must propagate");
  Require(tracker.HasPendingClears(), "Pending clears must not be discarded on error");

  std::cout << "TestDeferredClearErrorPropagation passed.\n";
}

int main() try {
  @autoreleasepool {
    TestCensusBasicsAndLifecycle();
    TestCensusCompletionAndBoundedStorage();
    TestDeferredClearEligibilityAndCoalescing();
    TestDeferredClearDrawPassMerging();
    TestDeferredClearObservationMaterialization();
    TestDeferredClearAspectSubsetsAndQuantization();
    TestDeferredClearErrorPropagation();
  }
  std::cout << "ALL native Metal GPU census and deferred clear unit tests PASSED (exit 0).\n";
  return 0;
} catch (const std::exception& e) {
  std::cerr << "EXCEPTION: " << e.what() << '\n';
  return 1;
}
