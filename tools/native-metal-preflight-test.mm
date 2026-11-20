#include "native_metal_classifier.h"
#include <rex/input/input_trace.h>
#include <rex/graphics/registers.h>
#include <filesystem>
#include <fstream>
#include <iostream>
#include <cassert>
#include <stdexcept>

using namespace cosmic::metal;
namespace rg = rex::graphics;
namespace reg = rex::graphics::reg;
namespace x = rex::graphics::xenos;

static void Require(bool cond, const std::string& msg) {
  if (!cond) throw std::runtime_error(msg);
}

int main(int argc, char** argv) try {
  std::cout << "Starting W01 Diagnostics & Trace Preflight Test...\n";

  // 1. Trace Preflight: heavy-scene trace must pass OpenReplay
  {
    std::filesystem::path trace_path = "out/run-inputs/heavy-scene/input.trace";
    if (std::filesystem::exists(trace_path)) {
      rex::input::InputTrace trace;
      bool ok = trace.OpenReplay(trace_path, false);
      Require(ok, "Established heavy-scene input trace failed OpenReplay: " + trace.error());
      Require(trace.replaying(), "Trace OpenReplay returned true but trace not marked replaying");
      std::cout << "Test 1a: Established trace passed OpenReplay successfully.\n";
    } else {
      std::cout << "Test 1a skipped: heavy-scene trace not found at " << trace_path << "\n";
    }
  }

  // 2. Trace Preflight: malformed approach0 trace must be rejected
  {
    std::filesystem::path bad_trace = "out/menu-approach0/gameplay-route.trace";
    if (std::filesystem::exists(bad_trace)) {
      rex::input::InputTrace trace;
      bool ok = trace.OpenReplay(bad_trace, false);
      Require(!ok, "Malformed approach0 trace was unexpectedly accepted by OpenReplay!");
      Require(!trace.error().empty(), "Malformed trace failed but gave no error message");
      std::cout << "Test 1b: Malformed approach0 trace was correctly rejected: " << trace.error() << "\n";
    }
  }

  // 3. Multi-error Classifier Test: reports ALL unmet requirements at once
  {
    native_x_renderer::Command c{};
    c.type = native_x_renderer::Command::Type::kDraw;

    // Surface 0: valid color
    c.surfaces[0] = {1, 64 | (1u << 16), 0, 64, 32, false};
    // Surface 1 & 2: illegal MRTs
    c.surfaces[1] = {2, 64 | (1u << 16), 0, 64, 32, false};
    c.surfaces[2] = {3, 64 | (1u << 16), 0, 64, 32, false};

    rg::RegisterFile regs{};
    // Set unsupported primitive type (e.g. 31 = undefined/unsupported)
    regs.values[rg::XE_GPU_REG_VGT_DRAW_INITIATOR] = 31 | (1 << 6); // prim_type=31, count=1

    // Set unsupported texture format (e.g. 99) and non-zero signs
    auto& fetch = reinterpret_cast<x::xe_gpu_texture_fetch_t&>(regs.values[rg::XE_GPU_REG_SHADER_CONSTANT_FETCH_00_0]);
    fetch.type = x::FetchConstantType::kTexture;
    fetch.format = x::TextureFormat(99);
    fetch.sign_x = x::TextureSign::kSigned; // unsupported signs
    fetch.base_address = 0x01000;

    std::vector<ResolvedTexture> resolved;
    auto errors = ClassifyCommand(c, regs, nullptr, resolved);

    std::cout << "ClassifyCommand detected " << errors.size() << " errors:\n";
    for (const auto& err : errors) {
      std::cout << "  - " << err << "\n";
    }

    Require(errors.size() >= 3, "Classifier failed to report multiple errors simultaneously");
    bool found_mrt = false, found_prim = false, found_tex = false;
    for (const auto& err : errors) {
      if (err.find("Multiple render targets") != std::string::npos) found_mrt = true;
      if (err.find("Primitive type") != std::string::npos) found_prim = true;
      if (err.find("Texture format") != std::string::npos) found_tex = true;
    }
    Require(found_mrt, "Missing MRT error in classification report");
    Require(found_prim, "Missing primitive type error in classification report");
    Require(found_tex, "Missing texture format error in classification report");
    std::cout << "Test 2: Multi-error classifier verified (reported all distinct unmet requirements).\n";
  }

  // 4. Bounded Signature Ring Tracker Test
  {
    SignatureTracker tracker;
    for (uint32_t i = 0; i < 200; ++i) {
      CommandSignature sig{};
      sig.sequence = i;
      sig.command_type = (i % 5);
      sig.prim_type = (i % 2) ? 4 : 2;
      sig.index_count = 144;
      sig.vs_hash = 0x12345678ull;
      sig.ps_hash = 0x87654321ull;
      tracker.Record(sig);
    }

    Require(tracker.TotalEvents() == 200, "Tracker failed to record total event count");
    auto summary = tracker.SummaryJson();
    Require(summary["recent_ring"].size() == SignatureTracker::kRingCapacity, "Ring buffer was not bounded to capacity");
    Require(summary["unique_signatures"].get<size_t>() <= 10, "Unique signature count overflowed expected variants");
    std::cout << "Test 3: Signature tracker bounded ring (capacity " << SignatureTracker::kRingCapacity << ") and aggregate counts verified.\n";
  }

  // 5. Failure Receipt Writer Test
  {
    std::filesystem::path test_dir = "/tmp/test_metal_failure_receipt";
    std::error_code ec;
    std::filesystem::remove_all(test_dir, ec);

    native_x_renderer::Command c{};
    c.type = native_x_renderer::Command::Type::kDraw;
    native_x_renderer::StateTracker::Program vs{}, ps{};
    vs.hash = 0xAAAA1111ull;
    vs.ucode = {0x11111111, 0x22222222};
    ps.hash = 0xBBBB2222ull;
    ps.ucode = {0x33333333, 0x44444444};
    c.programs[0] = &vs;
    c.programs[1] = &ps;

    rg::RegisterFile regs{};
    regs.values[0] = 0xCAFEBABE;

    std::vector<std::string> errors = {"Simulated failure A", "Simulated failure B"};
    std::string write_err;
    bool ok = WriteFailureReceipt(test_dir, 42, c, regs, nullptr, errors, write_err);
    Require(ok, "WriteFailureReceipt failed: " + write_err);
    Require(std::filesystem::exists(test_dir / "failure-summary.json"), "failure-summary.json missing");
    Require(std::filesystem::exists(test_dir / "registers.bin"), "registers.bin missing");
    Require(std::filesystem::file_size(test_dir / "registers.bin") == sizeof(regs.values), "registers.bin bad size");
    Require(std::filesystem::exists(test_dir / "blocked-vertex.ucode.be"), "blocked-vertex.ucode.be missing");
    Require(std::filesystem::exists(test_dir / "blocked-pixel.ucode.be"), "blocked-pixel.ucode.be missing");

    std::ifstream summary_f(test_dir / "failure-summary.json");
    auto json = nlohmann::json::parse(summary_f);
    Require(json["sequence"] == 42, "failure-summary sequence mismatch");
    Require(json["unmet_requirements"].size() == 2, "failure-summary errors count mismatch");
    std::cout << "Test 4: Failure receipt files, registers, programs, and JSON summary verified.\n";
  }

  std::cout << "ALL W01 DIAGNOSTICS & REPLAY PREFLIGHT TESTS PASSED!\n";
  return 0;
} catch (const std::exception& e) {
  std::cerr << "EXCEPTION: " << e.what() << "\n";
  return 1;
}
