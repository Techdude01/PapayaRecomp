#pragma once

#include <cstdint>
#include <string>
#include <vector>
#include <array>
#include <unordered_map>
#include <filesystem>
#include <nlohmann/json.hpp>
#include <rex/graphics/register_file.h>
#include <rex/graphics/xenos.h>
#include "commands.h"
#include "native_metal_draw.h"

namespace cosmic::metal {

struct TextureSlotInfo {
  uint32_t slot = 0;
  uint32_t format = 0;
  uint32_t address = 0;
  uint32_t width = 0;
  uint32_t height = 0;
  uint32_t endian = 0;
  bool tiled = false;

  nlohmann::json ToJson() const {
    return {
      {"slot", slot},
      {"format", format},
      {"address", address},
      {"width", width},
      {"height", height},
      {"endian", endian},
      {"tiled", tiled}
    };
  }
};

struct CommandSignature {
  uint32_t sequence = 0;
  uint8_t command_type = 0;
  uint8_t prim_type = 0;
  uint32_t index_count = 0;
  uint64_t vs_hash = 0;
  uint64_t ps_hash = 0;
  uint32_t target_w = 0;
  uint32_t target_h = 0;
  uint8_t msaa_enum = 0;
  uint8_t sample_count = 1;
  uint8_t tex_format = 0;
  uint32_t tex_addr = 0;
  std::vector<TextureSlotInfo> textures;

  uint64_t Hash() const {
    uint64_t h = 14695981039346656037ull;
    h = (h ^ command_type) * 1099511628211ull;
    h = (h ^ prim_type) * 1099511628211ull;
    h = (h ^ index_count) * 1099511628211ull;
    h = (h ^ vs_hash) * 1099511628211ull;
    h = (h ^ ps_hash) * 1099511628211ull;
    h = (h ^ target_w) * 1099511628211ull;
    h = (h ^ target_h) * 1099511628211ull;
    h = (h ^ msaa_enum) * 1099511628211ull;
    h = (h ^ sample_count) * 1099511628211ull;
    h = (h ^ tex_format) * 1099511628211ull;
    h = (h ^ tex_addr) * 1099511628211ull;
    for (const auto& t : textures) {
      h = (h ^ t.slot) * 1099511628211ull;
      h = (h ^ t.format) * 1099511628211ull;
      h = (h ^ t.address) * 1099511628211ull;
    }
    return h;
  }

  nlohmann::json ToJson() const {
    nlohmann::json tex_arr = nlohmann::json::array();
    for (const auto& t : textures) {
      tex_arr.push_back(t.ToJson());
    }
    return {
      {"sequence", sequence},
      {"command_type", command_type},
      {"prim_type", prim_type},
      {"index_count", index_count},
      {"vs_hash", vs_hash},
      {"ps_hash", ps_hash},
      {"target_size", {target_w, target_h}},
      {"msaa_enum", msaa_enum},
      {"sample_count", sample_count},
      {"tex_format", tex_format},
      {"tex_addr", tex_addr},
      {"textures", tex_arr}
    };
  }
};

class SignatureTracker {
 public:
  static constexpr size_t kRingCapacity = 64;
  static constexpr size_t kMaxSignatures = 256;

  void Record(const CommandSignature& sig) {
    ring_[cursor_ % kRingCapacity] = sig;
    ++cursor_;
    uint64_t h = sig.Hash();
    auto it = counts_.find(h);
    if (it != counts_.end()) {
      it->second.count++;
    } else if (counts_.size() < kMaxSignatures) {
      counts_[h] = {sig, 1};
    }
  }

  size_t TotalEvents() const { return cursor_; }
  size_t UniqueSignatures() const { return counts_.size(); }

  nlohmann::json SummaryJson() const {
    nlohmann::json recent = nlohmann::json::array();
    size_t count = std::min(cursor_, kRingCapacity);
    size_t start = cursor_ > kRingCapacity ? (cursor_ % kRingCapacity) : 0;
    for (size_t i = 0; i < count; ++i) {
      size_t idx = (start + i) % kRingCapacity;
      recent.push_back(ring_[idx].ToJson());
    }

    nlohmann::json top_signatures = nlohmann::json::array();
    for (const auto& [hash, entry] : counts_) {
      top_signatures.push_back({
        {"count", entry.count},
        {"signature", entry.sig.ToJson()}
      });
    }

    return {
      {"total_commands_recorded", cursor_},
      {"unique_signatures", counts_.size()},
      {"recent_ring", recent},
      {"signature_counts", top_signatures}
    };
  }

 private:
  struct AggregateEntry {
    CommandSignature sig;
    uint64_t count = 0;
  };

  std::array<CommandSignature, kRingCapacity> ring_{};
  size_t cursor_ = 0;
  std::unordered_map<uint64_t, AggregateEntry> counts_;
};

// Pure read-only capability classifier: inspects all requirements and returns ALL missing/unsupported features.
std::vector<std::string> ClassifyCommand(
    const native_x_renderer::Command& c,
    const rex::graphics::RegisterFile& regs,
    const uint8_t* guest_memory,
    const std::vector<ResolvedTexture>& resolved);

CommandSignature ExtractSignature(
    uint32_t sequence,
    const native_x_renderer::Command& c,
    const rex::graphics::RegisterFile& regs);

// Flushes a failure bundle to directory on failure, even when bulk evidence is disabled.
bool WriteFailureReceipt(
    const std::filesystem::path& dir,
    uint32_t sequence,
    const native_x_renderer::Command& c,
    const rex::graphics::RegisterFile& regs,
    const uint8_t* guest_memory,
    const std::vector<std::string>& errors,
    std::string& write_error);

}  // namespace cosmic::metal
