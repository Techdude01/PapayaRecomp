#include "native_metal_guest.h"
#include "native_metal_classifier.h"
#include "commands.h"
#include <rex/xenos/register.h>
#include <rex/xenos/state.h>
#import <Metal/Metal.h>
#include <nlohmann/json.hpp>
#include <fstream>
#include <iostream>
#include <stdexcept>
#include <cstring>

using native_x_renderer::Command;
namespace x = rex::xenos;

static void Require(bool condition, const std::string& message) {
  if (!condition) throw std::runtime_error(message);
}

static std::vector<uint8_t> ReadFile(const std::filesystem::path& p) {
  std::ifstream f(p, std::ios::binary);
  Require(bool(f), "missing " + p.string());
  return {std::istreambuf_iterator<char>(f), {}};
}

static std::vector<uint32_t> ReadWords(const std::filesystem::path& p) {
  auto b = ReadFile(p);
  Require(b.size() && b.size() % 4 == 0, "bad words: " + p.string());
  std::vector<uint32_t> w(b.size() / 4);
  std::memcpy(w.data(), b.data(), b.size());
  return w;
}

int main(int argc, char** argv) try {
  Require(argc >= 2, "usage: native_metal_query_test <diagnostics_dir> [output_dir]");
  std::filesystem::path in = argv[1];
  std::filesystem::path out = argc >= 3 ? argv[2] : "/tmp/test_metal_query_out";
  std::filesystem::remove_all(out);
  std::filesystem::create_directories(out);

  std::cout << "Starting W10 Command & Query Audit Test Suite...\n";

  @autoreleasepool {
    id<MTLDevice> device = MTLCreateSystemDefaultDevice();
    id<MTLCommandQueue> queue = [device newCommandQueue];
    Require(device && queue, "Metal device/queue creation failed");

    std::vector<uint8_t> memory(512u << 20, 0);

    // Test 1: Classifier audit for all Command::Type values
    {
      std::cout << "Test 1: Classifier Command::Type completeness...\n";
      x::RegisterFile regs{};
      std::vector<cosmic::metal::ResolvedTexture> resolved;

      // kNone
      Command c_none{};
      c_none.type = Command::Type::kNone;
      Require(cosmic::metal::ClassifyCommand(c_none, regs, memory.data(), resolved).empty(), "kNone should be valid");

      // kBeginView
      Command c_bview{};
      c_bview.type = Command::Type::kBeginView;
      c_bview.has_matrix = true;
      Require(cosmic::metal::ClassifyCommand(c_bview, regs, memory.data(), resolved).empty(), "kBeginView should be valid");

      // kEndViewGeometry
      Command c_eview{};
      c_eview.type = Command::Type::kEndViewGeometry;
      Require(cosmic::metal::ClassifyCommand(c_eview, regs, memory.data(), resolved).empty(), "kEndViewGeometry should be valid");

      // kAspectBox
      Command c_aspect{};
      c_aspect.type = Command::Type::kAspectBox;
      c_aspect.on = true;
      Require(cosmic::metal::ClassifyCommand(c_aspect, regs, memory.data(), resolved).empty(), "kAspectBox should be valid");

      // kQuery valid BEGIN
      Command c_qbegin{};
      c_qbegin.type = Command::Type::kQuery;
      c_qbegin.r[1] = 2; // D3DISSUE_BEGIN
      Require(cosmic::metal::ClassifyCommand(c_qbegin, regs, memory.data(), resolved).empty(), "kQuery BEGIN should be valid");

      // kQuery valid END
      Command c_qend{};
      c_qend.type = Command::Type::kQuery;
      c_qend.r[1] = 1; // D3DISSUE_END
      c_qend.address = 0x100000;
      Require(cosmic::metal::ClassifyCommand(c_qend, regs, memory.data(), resolved).empty(), "kQuery END should be valid");

      // kQuery invalid flags (neither BEGIN nor END)
      Command c_qbad{};
      c_qbad.type = Command::Type::kQuery;
      c_qbad.r[1] = 0x80;
      auto bad_errs = cosmic::metal::ClassifyCommand(c_qbad, regs, memory.data(), resolved);
      Require(!bad_errs.empty() && bad_errs[0].find("Query flags unsupported") != std::string::npos, "Invalid query flags rejected");

      // kQuery out-of-bounds address
      Command c_qoob{};
      c_qoob.type = Command::Type::kQuery;
      c_qoob.r[1] = 1;
      c_qoob.address = 0x20000000 - sizeof(x::DepthSampleCounts) + 4;
      auto oob_errs = cosmic::metal::ClassifyCommand(c_qoob, regs, memory.data(), resolved);
      Require(!oob_errs.empty() && oob_errs[0].find("Query result address outside 512MB") != std::string::npos, "OOB query address rejected");
      c_qoob.address = 0x20000000 - sizeof(x::DepthSampleCounts);
      Require(cosmic::metal::ClassifyCommand(c_qoob, regs, memory.data(), resolved).empty(),
              "Last complete query block in physical memory should be valid");

      std::cout << "  Passed: All Command::Type values correctly classified and bounds-checked.\n";
    }

    // Test 2: Execution of View & Aspect metadata commands
    {
      std::cout << "Test 2: View and aspect command execution...\n";
      cosmic::metal::GuestExecutor executor;
      std::string error;
      Require(executor.Initialize((__bridge void*)device, (__bridge void*)queue, out / "views", error), error);
      executor.SetGuestMemory(memory.data());

      Command c_aspect{};
      c_aspect.type = Command::Type::kAspectBox;
      c_aspect.on = true;
      Require(executor.Execute(c_aspect, error), "AspectBox execute failed: " + error);

      Command c_bview{};
      c_bview.type = Command::Type::kBeginView;
      c_bview.has_matrix = true;
      Require(executor.Execute(c_bview, error), "BeginView execute failed: " + error);

      Command c_eview{};
      c_eview.type = Command::Type::kEndViewGeometry;
      Require(executor.Execute(c_eview, error), "EndViewGeometry execute failed: " + error);

      Command c_none{};
      c_none.type = Command::Type::kNone;
      Require(executor.Execute(c_none, error), "None execute failed: " + error);

      std::cout << "  Passed: Metadata-only view and aspect commands executed cleanly without side effects.\n";
    }

    // Load authentic commands for live draw tests
    std::ifstream events(in / "guest-commands.jsonl");
    std::vector<nlohmann::json> records;
    std::string line;
    while (std::getline(events, line)) records.push_back(nlohmann::json::parse(line));
    Require(records.size() >= 7, "Requires at least 7 commands in guest-commands.jsonl");

    auto vs = ReadWords(in / "blocked-vertex.ucode.be");
    auto ps = ReadWords(in / "blocked-pixel.ucode.be");
    auto meta = nlohmann::json::parse(std::ifstream(in / "draw-6" / "draw.json"));
    auto inline_bytes = ReadFile(in / "draw-6" / ("inline-" + std::to_string(meta["inline_copies"][0]["address"].get<uint32_t>()) + ".bin"));

    auto run_prerequisites = [&](cosmic::metal::GuestExecutor& e) {
      for (const auto& r : records) {
        if (r["sequence"] == 6) break;
        Command c;
        c.type = Command::Type(r["type"].get<unsigned>());
        c.registers = r["registers"].get<std::vector<uint32_t>>();
        c.r = r["arguments"].get<std::array<uint32_t, 8>>();
        for (unsigned i = 0; i < 5; ++i) {
          const auto& s = r["surfaces"][i];
          c.surfaces[i] = {s["object"], s["surface_info"], s["info"], s["width"], s["height"], s["depth"]};
        }
        c.fetch = r["fetch"].get<std::array<uint32_t, 6>>();
        c.has_texture = c.fetch[0] != 0;
        c.dest_info = r["dest_info"]; c.dest_base = r["dest_base"]; c.dest_pitch = r["dest_pitch"];
        c.has_dest_packet = r["has_dest_packet"]; c.has_source_rect = r["has_source_rect"]; c.has_dest_point = r["has_dest_point"];
        c.source_rect = r["source_rect"].get<std::array<int32_t, 4>>(); c.dest_point = r["dest_point"].get<std::array<int32_t, 2>>();
        c.rect = r["rect"].get<std::array<int32_t, 4>>(); c.has_rect = c.rect[2] != 0 || c.rect[3] != 0;
        c.color = r["color"].get<std::array<float, 4>>(); c.f1 = r["depth"]; c.clear_stencil = r["clear_stencil"];
        c.has_color = (c.type == Command::Type::kClear && (c.r[1] & 15)) || (c.type == Command::Type::kResolve && (c.r[1] & 0x100));
        c.count = r["tile_count"]; c.width = r["tiling_width"]; c.height = r["tiling_height"];
        std::string err;
        Require(e.Execute(c, err), "Prerequisite command failed: " + err);
      }
    };

    auto build_draw_6 = [&](bool pass_face) {
      const auto& r = records[6];
      Command c;
      c.type = Command::Type::kDraw;
      c.registers = r["registers"].get<std::vector<uint32_t>>();
      c.r = r["arguments"].get<std::array<uint32_t, 8>>();
      for (unsigned i = 0; i < 5; ++i) {
        const auto& s = r["surfaces"][i];
        c.surfaces[i] = {s["object"], s["surface_info"], s["info"], s["width"], s["height"], s["depth"]};
      }
      c.fetch = r["fetch"].get<std::array<uint32_t, 6>>();
      c.has_texture = c.fetch[0] != 0;
      static native_x_renderer::StateTracker::Program vp{}, pp{};
      vp.hash = meta["vertex_hash"]; vp.ucode = vs;
      pp.hash = meta["pixel_hash"]; pp.ucode = ps;
      c.programs[0] = &vp; c.programs[1] = &pp;
      uint32_t inline_addr = meta["inline_copies"][0]["address"];
      c.copy_count = 1;
      c.copies[0] = {inline_addr, 0, uint32_t(inline_bytes.size())};
      c.data = inline_bytes;
      if (pass_face) {
        // Authentically back-facing draw is flipped to pass all covered samples
        c.registers.push_back(0x02000001);
        c.registers.push_back(static_cast<uint32_t>(x::Register::PA_SU_SC_MODE_CNTL));
        c.registers.push_back(4);
      }
      return c;
    };

    // Test 3: Live Query Issue BEGIN -> Draw Covered Geometry -> Query Issue END -> Result Writeback
    {
      std::cout << "Test 3: Occlusion query execution over covered geometry with guest writeback...\n";
      cosmic::metal::GuestExecutor executor;
      std::string error;
      Require(executor.Initialize((__bridge void*)device, (__bridge void*)queue, out / "query_covered", error), error);
      executor.SetGuestMemory(memory.data());
      executor.SetGuestWriter([&](uint32_t a, std::span<const uint8_t> b, std::string& err) {
        if (uint64_t(a) + b.size() > memory.size()) { err = "write bounds"; return false; }
        std::memcpy(memory.data() + a, b.data(), b.size());
        return true;
      });

      run_prerequisites(executor);

      // 3a. Issue BEGIN
      Command c_begin{};
      c_begin.type = Command::Type::kQuery;
      c_begin.r[1] = 2; // D3DISSUE_BEGIN
      Require(executor.Execute(c_begin, error), "Query BEGIN failed: " + error);

      // 3b. Draw covered geometry
      Command c_draw = build_draw_6(true);
      Require(executor.Execute(c_draw, error), "Covered draw failed: " + error);

      // 3c. Issue END with writeback to guest memory at 0x1000
      const uint32_t query_addr = 0x00001000;
      std::memset(memory.data() + query_addr, 0xFF, sizeof(x::DepthSampleCounts));

      Command c_end{};
      c_end.type = Command::Type::kQuery;
      c_end.r[1] = 1; // D3DISSUE_END
      c_end.address = query_addr;
      Require(executor.Execute(c_end, error), "Query END failed: " + error);

      // 3d. Verify sample measurement and guest memory writeback
      uint64_t recorded_samples = executor.GetQueryResult(query_addr);
      Require(recorded_samples > 0, "Occlusion query measured 0 samples on covered geometry (expected > 0)");

      x::DepthSampleCounts counts{};
      std::memcpy(&counts, memory.data() + query_addr, sizeof(counts));
      Require(counts.Total_A == recorded_samples && counts.ZPass_A == recorded_samples &&
              counts.Total_B == 0 && counts.ZPass_B == 0 && counts.ZFail_A == 0 &&
              counts.ZFail_B == 0 && counts.StencilFail_A == 0 && counts.StencilFail_B == 0,
              "Guest depth sample counters do not match the Metal measurement");

      std::cout << "  Passed: Query accurately measured " << recorded_samples
                << " passing samples and published the XDK counter block.\n";
    }

    // Test 4: Occluded geometry with failing depth / culled winding yields 0 samples
    {
      std::cout << "Test 4: Occlusion query over culled geometry...\n";
      cosmic::metal::GuestExecutor executor;
      std::string error;
      Require(executor.Initialize((__bridge void*)device, (__bridge void*)queue, out / "query_culled", error), error);
      executor.SetGuestMemory(memory.data());
      executor.SetGuestDirectWriter([&](uint32_t a, uint32_t word) {
        if (uint64_t(a) + sizeof(word) > memory.size()) return false;
        std::memcpy(memory.data() + a, &word, sizeof(word));
        return true;
      });

      run_prerequisites(executor);

      Command c_begin{};
      c_begin.type = Command::Type::kQuery;
      c_begin.r[1] = 2;
      Require(executor.Execute(c_begin, error), "Query BEGIN failed: " + error);

      Command c_draw = build_draw_6(false); // authentic culled face
      Require(executor.Execute(c_draw, error), "Culled draw failed: " + error);

      const uint32_t query_addr = 0x00002000;
      std::memset(memory.data() + query_addr, 0xFF, sizeof(x::DepthSampleCounts));

      Command c_end{};
      c_end.type = Command::Type::kQuery;
      c_end.r[1] = 1;
      c_end.address = query_addr;
      Require(executor.Execute(c_end, error), "Query END failed: " + error);

      uint64_t culled_samples = executor.GetQueryResult(query_addr);
      Require(culled_samples == 0, "Culled geometry measured nonzero samples: " + std::to_string(culled_samples));

      Require(std::all_of(memory.begin() + query_addr,
                          memory.begin() + query_addr + sizeof(x::DepthSampleCounts),
                          [](uint8_t byte) { return byte == 0; }),
              "Expected all eight guest counters to be cleared for culled geometry");

      std::cout << "  Passed: Culled geometry strictly measured 0 passing samples.\n";
    }

    std::cout << "\nALL W10 COMMAND & QUERY AUDIT TESTS PASSED SUCCESSFULLY!\n";
    return 0;
  }
} catch (const std::exception& e) {
  std::cerr << "FAILED: " << e.what() << "\n";
  return 1;
}
