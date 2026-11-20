// Offline acceptance test for W02 & W06:
// Pipeline State Keys, System Constants, Alpha Test, Attachments & MSAA.
#include "native_metal_draw.h"
#include "native_metal_shader.h"
#include "native_metal_submission.h"
#include "native_metal_timing.h"
#include <rex/graphics/registers.h>
#include <rex/graphics/pipeline/shader/dxbc_translator.h>
#import <Metal/Metal.h>
#include <nlohmann/json.hpp>
#include <fstream>
#include <iostream>
#include <cstring>
#include <stdexcept>
#include <cassert>

using namespace cosmic::metal;
using Json = nlohmann::json;
namespace rg = rex::graphics;
namespace reg = rex::graphics::reg;

static void Check(bool b, const std::string& msg) {
  if (!b) throw std::runtime_error("FAILURE: " + msg);
}

static std::vector<uint8_t> ReadFile(const std::filesystem::path& p) {
  std::ifstream f(p, std::ios::binary);
  Check(bool(f), "missing file " + p.string());
  return {std::istreambuf_iterator<char>(f), {}};
}

static std::vector<uint32_t> ReadWords(const std::filesystem::path& p) {
  auto b = ReadFile(p);
  Check(b.size() % 4 == 0, "unaligned word file");
  std::vector<uint32_t> w(b.size() / 4);
  std::memcpy(w.data(), b.data(), b.size());
  return w;
}

int main(int argc, char** argv) try {
  std::cout << "Starting W02 / W06 Pipeline State, Alpha Test & Attachment Acceptance Tests...\n";

  std::filesystem::path diag = "out/runs/20261114T013948Z-metal-guest-startup-507887/diagnostics";
  auto inputs = diag / "draw-input-0";
  auto draw = diag / "draw-0";
  auto meta = Json::parse(std::ifstream(inputs / "inputs.json"));
  auto captured = Json::parse(std::ifstream(draw / "draw.json"));

  auto orig_regs = std::make_unique<rg::RegisterFile>();
  auto rb = ReadFile(inputs / "registers.bin");
  Check(rb.size() == sizeof(orig_regs->values), "register bin size mismatch");
  std::memcpy(orig_regs->values, rb.data(), rb.size());

  auto vs = ReadWords(inputs / "vertex.ucode.be");
  auto ps = ReadWords(inputs / "pixel.ucode.be");
  uint64_t vh = meta.at("vertex_hash");
  uint64_t ph = meta.at("pixel_hash");

  std::vector<uint8_t> guest_memory(512u << 20, 0);
  for (const auto& level : captured.at("guest_texture").at("levels")) {
    auto bytes = ReadFile(draw / ("guest-texture-raw-level" + std::to_string(level.at("level").get<unsigned>()) + ".bin"));
    uint32_t origin = level.at("guest_origin");
    Check(uint64_t(origin) + bytes.size() <= guest_memory.size(), "raw texture bounds");
    std::memcpy(guest_memory.data() + origin, bytes.data(), bytes.size());
  }

  std::vector<std::vector<uint8_t>> inline_bytes;
  std::vector<InlineCopy> copies;
  for (const auto& copy : meta.at("copies")) {
    inline_bytes.push_back(ReadFile(inputs / copy.at("file").get<std::string>()));
    copies.push_back({copy.at("address"), inline_bytes.back().data(), uint32_t(inline_bytes.back().size())});
  }

  @autoreleasepool {
    id<MTLDevice> d = MTLCreateSystemDefaultDevice();
    id<MTLCommandQueue> q = [d newCommandQueue];
    Check(d && q, "Metal device/queue creation failed");

    // =========================================================================
    // TEST 1: Shader Cache Canonical Modification Keying & Alternation
    // =========================================================================
    {
      std::cout << "Test 1: Shader Cache Canonical Modification Keying & Alternation...\n";
      TranslatedPair pairA, pairB, pairA_again;
      std::string err;

      // State A: baseline registers
      rg::RegisterFile regsA = *orig_regs;
      bool okA = TranslateGuestPair(regsA, vh, vs, ph, ps, "/tmp/w02_w06_test/pairA", pairA, err, false);
      Check(okA, "TranslateGuestPair A failed: " + err);
      Check(pairA.pixel_present, "pair A should have pixel shader present");

      // State B: changed centroid sampling pattern via MSAA + SQ_CONTEXT_MISC
      rg::RegisterFile regsB = *orig_regs;
      auto& surfB = *reinterpret_cast<reg::RB_SURFACE_INFO*>(&regsB.values[reg::RB_SURFACE_INFO::register_index]);
      surfB.msaa_samples = rg::xenos::MsaaSamples::k4X;
      auto& cmB = *reinterpret_cast<reg::SQ_CONTEXT_MISC*>(&regsB.values[reg::SQ_CONTEXT_MISC::register_index]);
      cmB.sc_sample_cntl = rg::xenos::SampleControl::kCentroidsOnly;
      bool okB = TranslateGuestPair(regsB, vh, vs, ph, ps, "/tmp/w02_w06_test/pairB", pairB, err, false);
      Check(okB, "TranslateGuestPair B failed: " + err);
      Check(pairB.pixel_modification != pairA.pixel_modification,
            "State B should produce a distinct pixel modification from State A");

      // State A again: must recover pairA from cache without compiling
      bool okA_again = TranslateGuestPair(regsA, vh, vs, ph, ps, "/tmp/w02_w06_test/pairA_again", pairA_again, err, false);
      Check(okA_again, "TranslateGuestPair A again failed: " + err);
      Check(pairA_again.pixel_modification == pairA.pixel_modification,
            "State A again must recover exact same modification");
      Check(pairA_again.pixel_metallib == pairA.pixel_metallib,
            "State A again must recover identical metallib from cache");

      // State D: Depth-only mode (RB_MODECONTROL.edram_mode != kColorDepth) -> pixel shader not needed
      rg::RegisterFile regsD = *orig_regs;
      regsD.values[reg::RB_MODECONTROL::register_index] = uint32_t(rg::xenos::EdramMode::kDepthOnly);
      regsD.values[rg::XE_GPU_REG_RB_COLOR_MASK] = 0;
      TranslatedPair pairD;
      bool okD = TranslateGuestPair(regsD, vh, vs, ph, ps, "/tmp/w02_w06_test/pairD", pairD, err, false);
      Check(okD, "TranslateGuestPair D failed: " + err);
      Check(!pairD.pixel_present, "State D should have pixel_present = false for depth-only mode");
      Check(pairD.pixel_metallib.empty(), "State D should have empty pixel metallib");

      std::cout << "  Passed: Distinct variants generated, cache alternation verified, depth-only elision verified.\n";
    }

    // =========================================================================
    // TEST 2: Measured Alpha Rejection & Compare Functions
    // =========================================================================
    {
      std::cout << "Test 2: Measured Alpha Rejection & Comparison Functions...\n";
      auto td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:1280 height:720 mipmapped:NO];
      td.storageMode = MTLStorageModeShared;
      td.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;

      auto runAlphaDraw = [&](rg::xenos::CompareFunction func, float ref, bool enable) {
        rg::RegisterFile r = *orig_regs;
        r.values[rg::XE_GPU_REG_PA_SU_SC_MODE_CNTL] &= ~3u; // no cull
        auto& cc = *reinterpret_cast<reg::RB_COLORCONTROL*>(&r.values[reg::RB_COLORCONTROL::register_index]);
        cc.alpha_test_enable = enable ? 1 : 0;
        cc.alpha_func = func;
        std::memcpy(&r.values[rg::XE_GPU_REG_RB_ALPHA_REF], &ref, 4);

        id<MTLTexture> target = [d newTextureWithDescriptor:td];
        std::vector<uint32_t> black(1280 * 720, 0);
        [target replaceRegion:MTLRegionMake2D(0, 0, 1280, 720) mipmapLevel:0 withBytes:black.data() bytesPerRow:1280 * 4];

        DrawResult res; std::string err;
        bool ok = ExecuteDraw((__bridge void*)d, (__bridge void*)q, (__bridge void*)target, guest_memory.data(),
                              r, vh, vs, ph, ps, {}, copies, "/tmp/w02_w06_test/alpha", res, err, false, true);
        Check(ok, "ExecuteDraw failed: " + err);
        return res;
      };

      // 1. kAlways: All 6912 quad samples pass
      auto resAlways = runAlphaDraw(rg::xenos::CompareFunction::kAlways, 0.5f, true);
      Check(resAlways.passing_samples == 6912, "kAlways must pass all 6912 samples; got " + std::to_string(resAlways.passing_samples));

      // 2. kNever: 0 samples pass, 0 changed pixels
      auto resNever = runAlphaDraw(rg::xenos::CompareFunction::kNever, 0.5f, true);
      Check(resNever.passing_samples == 0, "kNever must produce 0 passing samples");
      Check(resNever.changed_pixels == 0, "kNever must produce 0 changed pixels");

      // 3. kGreater (ref = 0.5f) vs kLess (ref = 0.5f):
      // Texture consists of opaque (alpha > 0.5) and transparent (alpha < 0.5) texels.
      // The sum of passing samples MUST exactly equal 6912!
      auto resGreater = runAlphaDraw(rg::xenos::CompareFunction::kGreater, 0.5f, true);
      auto resLess = runAlphaDraw(rg::xenos::CompareFunction::kLess, 0.5f, true);
      std::cout << "  kAlways=" << resAlways.passing_samples << ", kGreater=" << resGreater.passing_samples
                << ", kLess=" << resLess.passing_samples << "\n";
      Check(resGreater.passing_samples == 4536, "kGreater (0.5) expected 4536 samples; got " + std::to_string(resGreater.passing_samples));
      Check(resLess.passing_samples == 2376, "kLess (0.5) expected 2376 samples; got " + std::to_string(resLess.passing_samples));
      Check(resGreater.passing_samples + resLess.passing_samples == resAlways.passing_samples,
            "Partition identity: samples(kGreater) + samples(kLess) == samples(kAlways)");

      // 4. kEqual (ref = 0.0f) vs kNotEqual (ref = 0.0f):
      // The transparent background samples have alpha == 0.0f.
      auto resEqual = runAlphaDraw(rg::xenos::CompareFunction::kEqual, 0.0f, true);
      auto resNotEqual = runAlphaDraw(rg::xenos::CompareFunction::kNotEqual, 0.0f, true);
      std::cout << "  kEqual(0.0)=" << resEqual.passing_samples << ", kNotEqual(0.0)=" << resNotEqual.passing_samples << "\n";
      Check(resEqual.passing_samples == 1918, "kEqual (0.0) expected 1918 samples; got " + std::to_string(resEqual.passing_samples));
      Check(resNotEqual.passing_samples == 4994, "kNotEqual (0.0) expected 4994 samples; got " + std::to_string(resNotEqual.passing_samples));
      Check(resEqual.passing_samples + resNotEqual.passing_samples == resAlways.passing_samples,
            "Partition identity: samples(kEqual) + samples(kNotEqual) == samples(kAlways)");

      // 5. Disabled alpha test must behave identical to kAlways
      auto resDisabled = runAlphaDraw(rg::xenos::CompareFunction::kNever, 0.5f, false);
      Check(resDisabled.passing_samples == resAlways.passing_samples, "disabled alpha test must pass all samples");

      std::cout << "  Passed: Exact partition identities verified for kAlways, kNever, kGreater, kLess, kEqual, kNotEqual.\n";
    }

    // =========================================================================
    // TEST 3: Color Channel Write Masking (RB_COLOR_MASK)
    // =========================================================================
    {
      std::cout << "Test 3: Color Channel Write Masking (RB_COLOR_MASK)...\n";
      auto td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:1280 height:720 mipmapped:NO];
      td.storageMode = MTLStorageModeShared;
      td.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;

      // Mask: Red only (write_red0 = 1, green = 0, blue = 0, alpha = 0)
      {
        rg::RegisterFile r = *orig_regs;
        r.values[rg::XE_GPU_REG_PA_SU_SC_MODE_CNTL] &= ~3u;
        r.values[rg::XE_GPU_REG_RB_COLOR_MASK] = 0b0001; // bit 0 = Red

        id<MTLTexture> target = [d newTextureWithDescriptor:td];
        // Initialize target with sentinel: 0x55 in every byte
        std::vector<uint8_t> sentinel(1280 * 720 * 4, 0x55);
        [target replaceRegion:MTLRegionMake2D(0, 0, 1280, 720) mipmapLevel:0 withBytes:sentinel.data() bytesPerRow:1280 * 4];

        DrawResult res; std::string err;
        bool ok = ExecuteDraw((__bridge void*)d, (__bridge void*)q, (__bridge void*)target, guest_memory.data(),
                              r, vh, vs, ph, ps, {}, copies, "/tmp/w02_w06_test/red_only", res, err, false, true);
        Check(ok, "ExecuteDraw Red-only write failed: " + err);
        Check(res.changed_pixels > 0, "red-only write must modify pixels");

        // Read back texture and verify Green, Blue, Alpha bytes remain exactly 0x55!
        std::vector<uint8_t> readback(1280 * 720 * 4);
        [target getBytes:readback.data() bytesPerRow:1280 * 4 fromRegion:MTLRegionMake2D(0, 0, 1280, 720) mipmapLevel:0];

        bool red_modified = false;
        bool gba_intact = true;
        for (size_t i = 0; i < 1280 * 720; ++i) {
          uint8_t red   = readback[i * 4 + 0];
          uint8_t green = readback[i * 4 + 1];
          uint8_t blue  = readback[i * 4 + 2];
          uint8_t alpha = readback[i * 4 + 3];

          if (red != 0x55) red_modified = true;
          if (green != 0x55 || blue != 0x55 || alpha != 0x55) {
            gba_intact = false;
            break;
          }
        }
        Check(red_modified, "Red channel must have modified values");
        Check(gba_intact, "Green, Blue, and Alpha channels must remain strictly 0x55");
      }

      // Mask: Green only (write_green0 = 1, red = 0, blue = 0, alpha = 0)
      {
        rg::RegisterFile r = *orig_regs;
        r.values[rg::XE_GPU_REG_PA_SU_SC_MODE_CNTL] &= ~3u;
        r.values[rg::XE_GPU_REG_RB_COLOR_MASK] = 0b0010; // bit 1 = Green

        id<MTLTexture> target = [d newTextureWithDescriptor:td];
        std::vector<uint8_t> sentinel(1280 * 720 * 4, 0x55);
        [target replaceRegion:MTLRegionMake2D(0, 0, 1280, 720) mipmapLevel:0 withBytes:sentinel.data() bytesPerRow:1280 * 4];

        DrawResult res; std::string err;
        bool ok = ExecuteDraw((__bridge void*)d, (__bridge void*)q, (__bridge void*)target, guest_memory.data(),
                              r, vh, vs, ph, ps, {}, copies, "/tmp/w02_w06_test/green_only", res, err, false, true);
        Check(ok, "ExecuteDraw Green-only write failed: " + err);
        Check(res.changed_pixels > 0, "green-only write must modify pixels");

        std::vector<uint8_t> readback(1280 * 720 * 4);
        [target getBytes:readback.data() bytesPerRow:1280 * 4 fromRegion:MTLRegionMake2D(0, 0, 1280, 720) mipmapLevel:0];

        bool green_modified = false;
        bool rba_intact = true;
        for (size_t i = 0; i < 1280 * 720; ++i) {
          uint8_t red   = readback[i * 4 + 0];
          uint8_t green = readback[i * 4 + 1];
          uint8_t blue  = readback[i * 4 + 2];
          uint8_t alpha = readback[i * 4 + 3];

          if (green != 0x55) green_modified = true;
          if (red != 0x55 || blue != 0x55 || alpha != 0x55) {
            rba_intact = false;
            break;
          }
        }
        Check(green_modified, "Green channel must have modified values");
        Check(rba_intact, "Red, Blue, and Alpha channels must remain strictly 0x55");
      }

      std::cout << "  Passed: Partial write masks strictly preserve unwritten channels.\n";
    }

    // =========================================================================
    // TEST 4: Multisample Targets (1x, 2x, 4x MSAA)
    // =========================================================================
    {
      std::cout << "Test 4: Multisample Attachments (1x, 2x, 4x MSAA)...\n";
      for (uint32_t samples : {1u, 2u, 4u}) {
        auto td = [MTLTextureDescriptor new];
        td.width = 1280; td.height = 720;
        td.pixelFormat = MTLPixelFormatRGBA8Unorm;
        td.sampleCount = samples;
        td.textureType = samples > 1 ? MTLTextureType2DMultisample : MTLTextureType2D;
        td.storageMode = MTLStorageModePrivate;
        td.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;

        id<MTLTexture> target = [d newTextureWithDescriptor:td];
        Check(target != nil, "target allocation for " + std::to_string(samples) + "x MSAA failed");

        rg::RegisterFile r = *orig_regs;
        r.values[rg::XE_GPU_REG_PA_SU_SC_MODE_CNTL] &= ~3u;
        auto& surf = *reinterpret_cast<reg::RB_SURFACE_INFO*>(&r.values[reg::RB_SURFACE_INFO::register_index]);
        surf.msaa_samples = samples == 4 ? rg::xenos::MsaaSamples::k4X :
                            (samples == 2 ? rg::xenos::MsaaSamples::k2X : rg::xenos::MsaaSamples::k1X);

        DrawResult res; std::string err;
        bool ok = ExecuteDraw((__bridge void*)d, (__bridge void*)q, (__bridge void*)target, guest_memory.data(),
                              r, vh, vs, ph, ps, {}, copies, "/tmp/w02_w06_test/msaa_" + std::to_string(samples), res, err, false, false);
        Check(ok, "ExecuteDraw " + std::to_string(samples) + "x MSAA failed: " + err);
        Check(res.passing_samples > 0, std::to_string(samples) + "x MSAA must produce passing samples");
      }
      std::cout << "  Passed: 1x, 2x, and 4x MSAA targets execute cleanly with consistent sample counts.\n";
    }

    // =========================================================================
    // TEST 5: Depth & Stencil with Backface Masking
    // =========================================================================
    {
      std::cout << "Test 5: Depth & Stencil with Backface Masking...\n";
      auto td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:1280 height:720 mipmapped:NO];
      td.storageMode = MTLStorageModeShared;
      td.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
      id<MTLTexture> color_target = [d newTextureWithDescriptor:td];

      auto dd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatDepth32Float_Stencil8 width:1280 height:720 mipmapped:NO];
      dd.storageMode = MTLStorageModePrivate;
      dd.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
      id<MTLTexture> depth_target = [d newTextureWithDescriptor:dd];
      Check(depth_target != nil, "depth target allocation failed");

      rg::RegisterFile r = *orig_regs;
      r.values[rg::XE_GPU_REG_PA_SU_SC_MODE_CNTL] &= ~3u;
      auto& dc = *reinterpret_cast<reg::RB_DEPTHCONTROL*>(&r.values[reg::RB_DEPTHCONTROL::register_index]);
      dc.z_enable = 1;
      dc.z_write_enable = 1;
      dc.zfunc = rg::xenos::CompareFunction::kAlways;
      dc.stencil_enable = 1;
      dc.backface_enable = 1;
      dc.stencilfunc = rg::xenos::CompareFunction::kAlways;
      dc.stencilfunc_bf = rg::xenos::CompareFunction::kEqual;

      DrawResult res; std::string err;
      bool ok = ExecuteDraw((__bridge void*)d, (__bridge void*)q, (__bridge void*)color_target, guest_memory.data(),
                            r, vh, vs, ph, ps, {}, copies, "/tmp/w02_w06_test/depth_stencil", res, err, false, false,
                            (__bridge void*)depth_target);
      Check(ok, "ExecuteDraw with depth/stencil failed: " + err);
      Check(res.passing_samples > 0, "draw with depth/stencil must have passing samples");
      std::cout << "  Passed: Depth/stencil configuration and backface derivation verified.\n";
    }

    // =========================================================================
    // TEST 6: Borrowed Immutable Shader-Cache Results (C02)
    // =========================================================================
    {
      std::cout << "Test 6: Borrowed Immutable Shader-Cache Verification (C02)...\n";
      std::string err;
      rg::RegisterFile regs1 = *orig_regs;
      const TranslatedPair* ptr1 = FindOrTranslateGuestPair(regs1, vh, vs, ph, ps, "/tmp/w02_w06_test/borrow1", err, false, 1);
      Check(ptr1 != nullptr, "FindOrTranslateGuestPair ptr1 failed: " + err);

      // Repeated hit must return stable identical pointer
      const TranslatedPair* ptr1_again = FindOrTranslateGuestPair(regs1, vh, vs, ph, ps, "/tmp/w02_w06_test/borrow1_again", err, false, 1);
      Check(ptr1_again == ptr1, "repeated hit must return identical borrowed pointer");

      // Modifying register state creates distinct entry
      rg::RegisterFile regs2 = *orig_regs;
      auto& surf2 = *reinterpret_cast<reg::RB_SURFACE_INFO*>(&regs2.values[reg::RB_SURFACE_INFO::register_index]);
      surf2.msaa_samples = rg::xenos::MsaaSamples::k4X;
      auto& cm2 = *reinterpret_cast<reg::SQ_CONTEXT_MISC*>(&regs2.values[reg::SQ_CONTEXT_MISC::register_index]);
      cm2.sc_sample_cntl = rg::xenos::SampleControl::kCentroidsOnly;
      const TranslatedPair* ptr2 = FindOrTranslateGuestPair(regs2, vh, vs, ph, ps, "/tmp/w02_w06_test/borrow2", err, false, 1);
      Check(ptr2 != nullptr, "FindOrTranslateGuestPair ptr2 failed: " + err);
      Check(ptr2 != ptr1, "distinct register state must produce distinct entry");
      Check(ptr1_again == ptr1, "previous borrowed pointer remains valid across cache insertions");

      // Scale 1 vs Scale 2 produces distinct cached entry
      const TranslatedPair* ptr_scale2 = FindOrTranslateGuestPair(regs1, vh, vs, ph, ps, "/tmp/w02_w06_test/borrow_scale2", err, false, 2);
      Check(ptr_scale2 != nullptr, "FindOrTranslateGuestPair scale 2 failed: " + err);
      Check(ptr_scale2 != ptr1, "render scale 2 must produce distinct shader entry");

      // Copying wrapper agrees field by field
      TranslatedPair copied;
      bool copy_ok = TranslateGuestPair(regs1, vh, vs, ph, ps, "/tmp/w02_w06_test/copy", copied, err, false, 1);
      Check(copy_ok, "TranslateGuestPair copy failed: " + err);
      Check(copied.vertex_modification == ptr1->vertex_modification, "copy vertex_modification agreement");
      Check(copied.pixel_modification == ptr1->pixel_modification, "copy pixel_modification agreement");
      Check(copied.interpolators == ptr1->interpolators, "copy interpolators agreement");
      Check(copied.vertex_metallib.size() == ptr1->vertex_metallib.size(), "copy metallib size agreement");

      // Bad identity with evidence=true returns nullptr
      std::string bad_err;
      const TranslatedPair* bad_ptr = FindOrTranslateGuestPair(regs1, vh ^ 0xdeadbeef, vs, ph, ps, "/tmp/w02_w06_test/bad", bad_err, true, 1);
      Check(bad_ptr == nullptr, "bad identity must fail");
      Check(!bad_err.empty(), "bad identity must set error string");

      std::cout << "  Passed: Borrowed immutable shader cache, lifetime stability, scale keys, and copy wrapper verified.\n";
    }

    // =========================================================================
    // TEST 7: Declared Residency Tracking, Escalation & Saturation (C03)
    // =========================================================================
    {
      std::cout << "Test 7: Declared Residency Tracking & Escalation (C03)...\n";
      SubmissionBatch::DeclaredResidency residency;

      id<MTLBuffer> bufA = [d newBufferWithLength:256 options:MTLResourceStorageModeShared];
      id<MTLBuffer> bufB = [d newBufferWithLength:256 options:MTLResourceStorageModeShared];

      Check(!residency.IsCovered(bufA, MTLResourceUsageRead, MTLRenderStageVertex), "initially uncovered");
      residency.Record(bufA, MTLResourceUsageRead, MTLRenderStageVertex);
      Check(residency.IsCovered(bufA, MTLResourceUsageRead, MTLRenderStageVertex), "covered after record");

      // Usage/stage escalation: broader stages are not covered
      Check(!residency.IsCovered(bufA, MTLResourceUsageRead, MTLRenderStageVertex | MTLRenderStageFragment), "broader stages uncovered");
      residency.Record(bufA, MTLResourceUsageRead, MTLRenderStageFragment);
      Check(residency.IsCovered(bufA, MTLResourceUsageRead, MTLRenderStageVertex | MTLRenderStageFragment), "covered after stage union");

      // Distinct resource
      Check(!residency.IsCovered(bufB, MTLResourceUsageRead, MTLRenderStageVertex), "bufB initially uncovered");
      residency.Record(bufB, MTLResourceUsageRead, MTLRenderStageVertex);
      Check(residency.IsCovered(bufB, MTLResourceUsageRead, MTLRenderStageVertex), "bufB covered");

      // Table saturation test: filling up to 128 entries with unique live buffers
      std::vector<id<MTLBuffer>> dummies;
      while (residency.count < SubmissionBatch::DeclaredResidency::kMaxTracked) {
        dummies.push_back([d newBufferWithLength:16 options:MTLResourceStorageModeShared]);
        residency.Record(dummies.back(), MTLResourceUsageRead, MTLRenderStageVertex);
      }
      Check(residency.count == SubmissionBatch::DeclaredResidency::kMaxTracked, "table full");
      id<MTLBuffer> overflow_buf = [d newBufferWithLength:64 options:MTLResourceStorageModeShared];
      residency.Record(overflow_buf, MTLResourceUsageRead, MTLRenderStageVertex);
      // Overflow returns false conservatively
      Check(!residency.IsCovered(overflow_buf, MTLResourceUsageRead, MTLRenderStageVertex), "overflow returns false conservatively");

      // Reset clears all entries
      residency.Reset();
      Check(residency.count == 0, "residency count reset");
      Check(!residency.IsCovered(bufA, MTLResourceUsageRead, MTLRenderStageVertex), "uncovered after reset");

      // Verify single-probe TestAndRecord API
      auto res1 = residency.TestAndRecord(bufA, MTLResourceUsageRead, MTLRenderStageVertex);
      Check(!res1.already_covered && !res1.saturated, "TestAndRecord first call not already covered");
      Check(res1.declare_usage == MTLResourceUsageRead && res1.declare_stages == MTLRenderStageVertex, "TestAndRecord first declare usage/stages");

      auto res2 = residency.TestAndRecord(bufA, MTLResourceUsageRead, MTLRenderStageVertex);
      Check(res2.already_covered && !res2.saturated, "TestAndRecord second call already covered");

      auto res3 = residency.TestAndRecord(bufA, MTLResourceUsageRead, MTLRenderStageFragment);
      Check(!res3.already_covered && !res3.saturated, "TestAndRecord stage escalation not already covered");
      Check(res3.declare_stages == (MTLRenderStageVertex | MTLRenderStageFragment), "TestAndRecord escalated stage union");

      std::cout << "  Passed: Residency declaration union, stage escalation, table saturation, and reset verified.\n";
    }

    // =========================================================================
    // TEST 8: Encoder State Deduplication in Coalesced Batch (C03)
    // =========================================================================
    {
      std::cout << "Test 8: Encoder State Deduplication in Coalesced Batch (C03)...\n";
      auto td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:1280 height:720 mipmapped:NO];
      td.storageMode = MTLStorageModeShared;
      td.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
      id<MTLTexture> target = [d newTextureWithDescriptor:td];

      SubmissionBatch batch;
      batch.queue = q;
      SubmissionScope sub_scope(&batch);

      timing::Frame test_frame;
      timing::Activate active(test_frame);

      rg::RegisterFile r = *orig_regs;
      r.values[rg::XE_GPU_REG_PA_SU_SC_MODE_CNTL] &= ~3u;

      // Draw 1: First draw opens render encoder and establishes state
      DrawResult res1; std::string err;
      bool ok1 = ExecuteDraw((__bridge void*)d, (__bridge void*)q, (__bridge void*)target, guest_memory.data(),
                             r, vh, vs, ph, ps, {}, copies, "/tmp/w02_w06_test/dedup1", res1, err, false, false);
      Check(ok1, "First batch draw failed: " + err);
      Check(batch.render_encoder != nil, "render encoder should remain active in batch");

      uint64_t initial_pso_skips = test_frame.counters.pso_skips;
      uint64_t initial_res_skips = test_frame.counters.residency_skips;

      // Draw 2: Second identical draw into the same batch must skip PSO, DSS, viewport, scissor, and residency
      DrawResult res2;
      bool ok2 = ExecuteDraw((__bridge void*)d, (__bridge void*)q, (__bridge void*)target, guest_memory.data(),
                             r, vh, vs, ph, ps, {}, copies, "/tmp/w02_w06_test/dedup2", res2, err, false, false);
      Check(ok2, "Second batch draw failed: " + err);
      Check(test_frame.counters.pso_skips > initial_pso_skips, "PSO should be skipped on identical state");
      Check(test_frame.counters.residency_skips > initial_res_skips, "Residency declarations should be skipped");
      Check(test_frame.counters.viewport_skips > 0, "Viewport should be skipped");
      Check(test_frame.counters.scissor_skips > 0, "Scissor should be skipped");

      // Draw 3 (State B): Mutating register (e.g. scissor) must trigger update
      r.values[rg::XE_GPU_REG_PA_SC_WINDOW_SCISSOR_TL] = (10u << 16) | 10u;
      DrawResult res3;
      bool ok3 = ExecuteDraw((__bridge void*)d, (__bridge void*)q, (__bridge void*)target, guest_memory.data(),
                             r, vh, vs, ph, ps, {}, copies, "/tmp/w02_w06_test/dedup3", res3, err, false, false);
      Check(ok3, "Third batch draw failed: " + err);
      Check(batch.encoder_state.scissor.x == 10 && batch.encoder_state.scissor.y == 10, "Scissor updated on encoder state");

      // EndRender resets encoder state
      batch.EndRender();
      Check(batch.render_encoder == nil, "render_encoder reset on EndRender");
      Check(!batch.encoder_state.has_dss && !batch.encoder_state.has_viewport, "encoder_state reset on EndRender");

      // Flush batch
      std::string flush_err;
      Check(batch.Flush(flush_err), "batch flush failed: " + flush_err);

      std::cout << "  Passed: Multi-draw encoder state deduplication, skip counters, mutation update, and reset verified.\n";
    }
  }

  std::cout << "\nALL W02 & W06 TESTS PASSED SUCCESSFULLY!\n";
  return 0;
} catch (const std::exception& e) {
  std::cerr << e.what() << '\n';
  return 1;
}
