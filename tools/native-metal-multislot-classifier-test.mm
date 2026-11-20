#include "native_metal_classifier.h"
#include <iostream>
#include <fstream>
#include <filesystem>
#include <vector>
#include <stdexcept>
#include <rex/graphics/registers.h>
#include <rex/graphics/register_file.h>

static void Require(bool condition, const std::string& message) {
  if (!condition) {
    std::cerr << "CHECK FAILED: " << message << "\n";
    std::exit(1);
  }
}

int main(int argc, char* argv[]) {
  std::cout << "Starting R1 Multi-Slot Classifier and Failure Receipt Test...\n";

  std::filesystem::path diag_dir = "out/runs/20261115T005954Z-metal-gap-integration-0118b4/diagnostics/draw-127686";
  Require(std::filesystem::exists(diag_dir / "registers.bin"), "registers.bin must exist at draw-127686");

  rex::graphics::RegisterFile regs{};
  std::ifstream reg_file(diag_dir / "registers.bin", std::ios::binary);
  Require(reg_file.is_open(), "failed opening registers.bin");
  reg_file.read(reinterpret_cast<char*>(regs.values), sizeof(regs.values));
  reg_file.close();

  native_x_renderer::Command cmd{};
  cmd.type = native_x_renderer::Command::Type::kDraw;
  // Surface 0: 1280x720, 1x MSAA (enum 0)
  cmd.surfaces[0] = {1, 64, 0, 1280, 720, false};

  // Test 1: ExtractSignature inventories multi-slot texture fetch dependencies
  auto sig = cosmic::metal::ExtractSignature(127686, cmd, regs);
  Require(sig.sequence == 127686, "sequence mismatch");
  Require(sig.msaa_enum == 0, "msaa_enum should be 0 (1X)");
  Require(sig.sample_count == 1, "sample_count should be 1");
  Require(sig.textures.size() == 4, "expected 4 active texture slots (4, 11, 12, 13), got " + std::to_string(sig.textures.size()));

  bool found_slot4 = false, found_slot11 = false, found_slot12 = false, found_slot13 = false;
  for (const auto& t : sig.textures) {
    if (t.slot == 4) {
      Require(t.format == 18, "slot 4 format must be 18 (BC1)");
      Require(t.address == 0x0c058000, "slot 4 address must be 0x0c058000");
      Require(t.width == 256 && t.height == 256, "slot 4 dimensions 256x256");
      found_slot4 = true;
    } else if (t.slot == 11) {
      Require(t.format == 22, "slot 11 format must be 22 (k_24_8)");
      Require(t.address == 0x0e1b8000, "slot 11 address must be 0x0e1b8000");
      Require(t.width == 1280 && t.height == 720, "slot 11 dimensions 1280x720");
      found_slot11 = true;
    } else if (t.slot == 12) {
      Require(t.format == 6, "slot 12 format must be 6 (RGBA8)");
      Require(t.address == 0x0e550000, "slot 12 address must be 0x0e550000");
      found_slot12 = true;
    } else if (t.slot == 13) {
      Require(t.format == 6, "slot 13 format must be 6 (RGBA8)");
      Require(t.address == 0x0e550000, "slot 13 address must be 0x0e550000");
      found_slot13 = true;
    }
  }
  Require(found_slot4 && found_slot11 && found_slot12 && found_slot13, "all 4 slots must be present in signature");
  std::cout << "  Passed: Multi-slot signature extracted active slots (4, 11, 12, 13) and distinguished MSAA enum from sample count.\n";

  // Test 2: WriteFailureReceipt creates structured failure receipt with missing inputs named
  std::filesystem::path out_dir = "/tmp/test_r1_failure_receipt";
  std::filesystem::remove_all(out_dir);
  std::string write_err;
  std::vector<std::string> errors = {"texture format 22 unsupported (RGBA8, guest DXT1/DXT4_5, or R8 only)"};
  Require(cosmic::metal::WriteFailureReceipt(out_dir, 127686, cmd, regs, nullptr, errors, write_err), "WriteFailureReceipt failed: " + write_err);

  std::ifstream sum_file(out_dir / "failure-summary.json");
  Require(sum_file.is_open(), "failure-summary.json missing");
  nlohmann::json summary;
  sum_file >> summary;
  sum_file.close();

  Require(summary["sequence"] == 127686, "json sequence mismatch");
  Require(summary["msaa_enum"] == 0, "json msaa_enum mismatch");
  Require(summary["sample_count"] == 1, "json sample_count mismatch");
  Require(summary["active_textures"].size() == 4, "json active_textures count mismatch");
  Require(summary["missing_inputs"].size() > 0, "json missing_inputs must list unmapped memory");
  std::cout << "  Passed: Failure receipt structured summary names missing inputs and captures active texture inventory.\n";

  // Test 3: Bounded Ownership Interval Set
  {
    cosmic::metal::ClearGuestMemoryOwnership();
    Require(!cosmic::metal::HasGuestMemoryOwnership(0x1000, 0x1000), "Initial state must be empty");

    // 1. Register [0x1000, 0x2000)
    cosmic::metal::RegisterGuestMemoryRange(0x1000, 0x1000);
    Require(cosmic::metal::HasGuestMemoryOwnership(0x1000, 0x1000), "Exact range must be owned");
    Require(cosmic::metal::HasGuestMemoryOwnership(0x1400, 0x200), "Sub-range must be owned");
    Require(!cosmic::metal::HasGuestMemoryOwnership(0x0800, 0x1000), "Pre-range must not be owned");

    // 2. Duplicate registration must not duplicate or corrupt
    cosmic::metal::RegisterGuestMemoryRange(0x1000, 0x1000);
    Require(cosmic::metal::HasGuestMemoryOwnership(0x1000, 0x1000), "Duplicate registration must remain owned");

    // 3. Adjacent / overlapping range coalescing: [0x1800, 0x3000) merges with [0x1000, 0x2000) into [0x1000, 0x3000)
    cosmic::metal::RegisterGuestMemoryRange(0x1800, 0x1800);
    Require(cosmic::metal::HasGuestMemoryOwnership(0x1000, 0x2000), "Coalesced range must be owned");
    Require(cosmic::metal::HasGuestMemoryOwnership(0x1000, 0x1000), "First sub-range must be owned");
    Require(cosmic::metal::HasGuestMemoryOwnership(0x2000, 0x1000), "Second sub-range must be owned");

    // 4. Partial removal / splitting: remove [0x1800, 0x2000) splits [0x1000, 0x3000) into [0x1000, 0x1800) and [0x2000, 0x3000)
    cosmic::metal::UnregisterGuestMemoryRange(0x1800, 0x800);
    Require(cosmic::metal::HasGuestMemoryOwnership(0x1000, 0x800), "Left split must remain owned");
    Require(cosmic::metal::HasGuestMemoryOwnership(0x2000, 0x1000), "Right split must remain owned");
    Require(!cosmic::metal::HasGuestMemoryOwnership(0x1800, 0x800), "Unregistered hole must not be owned");
    Require(!cosmic::metal::HasGuestMemoryOwnership(0x1000, 0x2000), "Full span across hole must not be owned");

    // 5. 512 MB overflow and boundary checks
    Require(!cosmic::metal::HasGuestMemoryOwnership((512u << 20) - 0x1000, 0x2000), "Out of bounds range must not be owned");
    cosmic::metal::RegisterGuestMemoryRange((512u << 20) - 0x1000, 0x2000); // Clamped to 512 MB
    Require(cosmic::metal::HasGuestMemoryOwnership((512u << 20) - 0x1000, 0x1000), "Clamped in-bounds portion must be owned");
    Require(!cosmic::metal::HasGuestMemoryOwnership((512u << 20) - 0x1000, 0x2000), "Beyond 512MB must remain false");

    cosmic::metal::ClearGuestMemoryOwnership();
    Require(!cosmic::metal::HasGuestMemoryOwnership(0x1000, 0x800), "Ownership cleared cleanly");
    std::cout << "  Passed: Bounded ownership coalescing, splitting, and clamping verified.\n";
  }

  std::cout << "\nALL R1 MULTI-SLOT CLASSIFIER TESTS PASSED SUCCESSFULLY!\n";
  return 0;
}
