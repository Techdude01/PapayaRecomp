// Built in the Metal shader target alongside the draw pipeline builders.
#pragma once
#include "native_metal_recipes.h"
#include <algorithm>
#include <atomic>
#include <chrono>
#include <bit>
#include <fstream>
#include <map>
#include <pthread.h>
#include <thread>
#include <unordered_set>
#include <xxhash.h>

namespace cosmic::metal {
namespace {
using PixelPrograms = std::vector<std::vector<uint32_t>>;

PixelPrograms ReadPixelPrograms(const std::filesystem::path& game_root, uint64_t& program_set) {
  PixelPrograms programs;
  if (game_root.empty()) return programs;
  std::unordered_set<uint64_t> seen;
  std::error_code ec;
  std::filesystem::directory_iterator it(game_root / "global/shaders", ec), end;
  for (; !ec && it != end; it.increment(ec)) {
    if (it->path().extension() != ".psc") continue;
    std::ifstream file(it->path(), std::ios::binary | std::ios::ate);
    const std::streamoff size = file.tellg();
    uint32_t header[7];
    if (size < std::streamoff(sizeof(header)) ||
        !file.seekg(0).read(reinterpret_cast<char*>(header), sizeof(header))) continue;
    const uint32_t section_start = std::byteswap(header[1]);
    const uint32_t section_size = std::byteswap(header[2]);
    const uint32_t descriptor_start = std::byteswap(header[6]);
    uint32_t descriptor[2];
    if (std::byteswap(header[0]) != 0x102a1100 ||
        uint64_t(section_start) + section_size != uint64_t(size) ||
        descriptor_start < sizeof(header) ||
        uint64_t(descriptor_start) + sizeof(descriptor) > section_start ||
        !file.seekg(descriptor_start).read(reinterpret_cast<char*>(descriptor), sizeof(descriptor))) continue;
    // The descriptor gives the microcode's offset within the data section and its byte length.
    const uint32_t offset = std::byteswap(descriptor[0]);
    const uint32_t length = std::byteswap(descriptor[1]);
    if (!length || length % sizeof(uint32_t) || length > 4 * 1024 * 1024 ||
        uint64_t(offset) + length > section_size) continue;
    std::vector<uint32_t> words(length / 4);
    if (!file.seekg(uint64_t(section_start) + offset).read(reinterpret_cast<char*>(words.data()), length)) continue;
    if (seen.insert(XXH3_64bits(words.data(), length)).second) programs.push_back(std::move(words));
  }
  if (ec || programs.empty()) return {};
  std::vector<uint64_t> hashes(seen.begin(), seen.end());
  std::sort(hashes.begin(), hashes.end());
  program_set = XXH3_64bits(hashes.data(), hashes.size() * sizeof(uint64_t));
  return programs;
}
}  // namespace

void RunMetalShaderWarmup(void* device, const std::filesystem::path& game_root,
                          const std::vector<uint32_t>& scales) {
  if (scales.empty()) return;
  pthread_set_qos_class_self_np(QOS_CLASS_UTILITY, 0);
  const auto started = std::chrono::steady_clock::now();
  const uint32_t scale = scales.front();
  WarmupGuestColorDetile(device);
  const auto cached_pixels = PreloadMetalShaderLibraries();
  const auto snapshot = recipes::Load();
  uint64_t program_set = 0;
  auto pixels = ReadPixelPrograms(game_root, program_set);
  if (!pixels.empty() && HasPretranslatedPixelShaders(scale, program_set)) pixels.clear();
  std::vector<std::vector<uint64_t>> pixel_keys(pixels.size());

  using Programs = std::tuple<uint32_t, uint64_t, uint64_t, uint64_t, uint64_t, bool>;
  std::map<Programs, size_t> pair_index;
  std::vector<size_t> pair_jobs;
  std::vector<std::vector<const recipes::Pipeline*>> pipelines(snapshot.pairs.size());
  for (uint32_t replay_scale : scales) {
    for (size_t i = 0; i < snapshot.pairs.size(); ++i) {
      const auto& p = snapshot.pairs[i];
      if (p.render_scale != replay_scale) continue;
      pair_jobs.push_back(i);
      pair_index.try_emplace(Programs{replay_scale, p.vh, p.vmod, p.ph, p.pmod, bool(p.has_ps)}, i);
      // A draw may omit a side-effect-free fragment function for a masked target.
      pair_index.try_emplace(Programs{replay_scale, p.vh, p.vmod, 0, 0, false}, i);
    }
  }
  for (const auto& p : snapshot.pipelines) {
    auto match = pair_index.find({p.render_scale, p.vh, p.vmod, p.ph, p.pmod, bool(p.flags & 1)});
    if (match != pair_index.end()) pipelines[match->second].push_back(&p);
  }
  std::atomic<size_t> next{0};
  std::atomic<size_t> pairs_ready{0}, pipelines_ready{0}, pixels_ready{0};
  const size_t count = pair_jobs.size() + pixels.size();
  auto work = [&] {
    pthread_set_qos_class_self_np(QOS_CLASS_UTILITY, 0);
    for (;;) {
      size_t i = next.fetch_add(1, std::memory_order_relaxed);
      if (i >= count) return;
      @autoreleasepool {
        if (i >= pair_jobs.size()) {
          const size_t pixel = i - pair_jobs.size();
          std::vector<std::string> msl_sources;
          if (PretranslatePixelShaderMsl(pixels[pixel], scale, msl_sources)) {
            bool all_ok = true;
            for (const auto& src : msl_sources) {
              if (!WarmupMetalPixelMsl(device, src)) all_ok = false;
            }
            if (all_ok) ++pixels_ready;
          }
        } else {
          const size_t pair = pair_jobs[i];
          if (const auto* shaders = ReplayShaderPair(snapshot.pairs[pair], snapshot)) {
            if (WarmupMetalFunctions(device, *shaders)) ++pairs_ready;
            for (const auto* p : pipelines[pair]) {
              if (WarmupMetalPipeline(device, *p, *shaders)) ++pipelines_ready;
            }
          }
        }
      }
    }
  };
  std::vector<std::jthread> workers;
  for (size_t i = 1; i < std::min<size_t>(6, count); ++i) workers.emplace_back(work);
  work();
  workers.clear();

  std::vector<uint64_t> library_keys;
  for (const auto& keys : pixel_keys) library_keys.insert(library_keys.end(), keys.begin(), keys.end());
  std::sort(library_keys.begin(), library_keys.end());
  library_keys.erase(std::unique(library_keys.begin(), library_keys.end()), library_keys.end());
  if (pixels_ready == pixels.size()) SavePretranslatedPixelShaders(scale, program_set, library_keys);
  const auto elapsed_ms = std::chrono::duration_cast<std::chrono::milliseconds>(
      std::chrono::steady_clock::now() - started).count();
  std::fprintf(stderr, "[METAL_WARMUP] scale=%u replay_scales=%zu disk_pixels=%zu psc_ready=%zu/%zu "
                       "psc_libraries=%zu pairs_ready=%zu pipelines_ready=%zu elapsed_ms=%lld\n",
               scale, scales.size(), cached_pixels, pixels_ready.load(), pixels.size(),
               library_keys.size(), pairs_ready.load(), pipelines_ready.load(),
               static_cast<long long>(elapsed_ms));
}

void FlushMetalWarmupWrites() {
  FlushMetalShaderWrites();
  recipes::Flush();
}
}  // namespace cosmic::metal
