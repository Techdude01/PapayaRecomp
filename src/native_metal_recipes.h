#pragma once

#include <compare>
#include <cstdint>
#include <map>
#include <span>
#include <vector>

namespace cosmic::metal::recipes {

struct Pair {
  uint64_t vh, ph, vmod, pmod;
  uint8_t has_ps;
  uint32_t render_scale;
  auto operator<=>(const Pair&) const = default;
};

struct Pipeline {
  uint64_t vh, vmod, ph, pmod;
  uint32_t color_fmt, write_mask, blend_val, depth_fmt, sample_count, render_scale, flags;
  auto operator<=>(const Pipeline&) const = default;
};

struct Snapshot {
  std::map<uint64_t, std::vector<uint32_t>> blobs;
  std::vector<Pair> pairs;
  std::vector<Pipeline> pipelines;
};

Snapshot Load();
Snapshot LoadSeed(const std::filesystem::path& path);
void RecordBlob(uint64_t hash, std::span<const uint32_t> words);
void RecordPair(Pair pair);
void RecordPipeline(Pipeline pipeline);
void Flush();

}  // namespace cosmic::metal::recipes
