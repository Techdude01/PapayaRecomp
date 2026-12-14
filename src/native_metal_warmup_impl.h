// Built in the Metal shader target alongside the draw pipeline builders.
#pragma once
#include "native_metal_recipes.h"
#include <algorithm>
#include <atomic>
#include <bit>
#include <chrono>
#include <fstream>
#include <mach-o/dyld.h>
#include <map>
#include <pthread.h>
#include <set>
#include <thread>
#include <unordered_set>
#include <xxhash.h>

namespace cosmic::metal {
namespace {

std::filesystem::path ResolveSeedRecipePath() {
  uint32_t size = 0;
  _NSGetExecutablePath(nullptr, &size);
  if (size == 0) return {};
  std::string buf(size, '\0');
  if (_NSGetExecutablePath(buf.data(), &size) != 0) return {};
  std::error_code ec;
  auto exe = std::filesystem::weakly_canonical(std::filesystem::path(buf.c_str()), ec);
  if (ec || exe.empty()) return {};
  auto dir = exe.parent_path();
  for (const auto& candidate : {
           dir / "../Resources/cosmic_destruct_pso_seed.bin",
           dir / "../../../app-resources/cosmic_destruct_pso_seed.bin",
       }) {
    if (std::filesystem::is_regular_file(candidate, ec)) return candidate;
  }
  return {};
}

// Reads all authentic guest .vsc / .psc microcode blobs from the user's own
// game/global/shaders/ directory, indexed by XXH3_64bits hash.
void LoadGameShaderBlobs(const std::filesystem::path& game_root,
                         std::map<uint64_t, std::vector<uint32_t>>& blobs) {
  if (game_root.empty()) return;
  std::error_code ec;
  std::filesystem::directory_iterator it(game_root / "global/shaders", ec), end;
  for (; !ec && it != end; it.increment(ec)) {
    const auto ext = it->path().extension();
    if (ext != ".psc" && ext != ".vsc") continue;
    std::ifstream file(it->path(), std::ios::binary | std::ios::ate);
    const std::streamoff size = file.tellg();
    uint32_t header[7];
    if (size < std::streamoff(sizeof(header)) ||
        !file.seekg(0).read(reinterpret_cast<char*>(header), sizeof(header)))
      continue;
    const uint32_t section_start = std::byteswap(header[1]);
    const uint32_t section_size = std::byteswap(header[2]);
    const uint32_t descriptor_start = std::byteswap(header[6]);
    uint32_t descriptor[2];
    if (std::byteswap(header[0]) != 0x102a1100 ||
        uint64_t(section_start) + section_size != uint64_t(size) ||
        descriptor_start < sizeof(header) ||
        uint64_t(descriptor_start) + sizeof(descriptor) > section_start ||
        !file.seekg(descriptor_start)
             .read(reinterpret_cast<char*>(descriptor), sizeof(descriptor)))
      continue;
    const uint32_t offset = std::byteswap(descriptor[0]);
    const uint32_t length = std::byteswap(descriptor[1]);
    if (!length || length % sizeof(uint32_t) || length > 4 * 1024 * 1024 ||
        uint64_t(offset) + length > section_size)
      continue;
    std::vector<uint32_t> words(length / 4);
    if (!file.seekg(uint64_t(section_start) + offset)
             .read(reinterpret_cast<char*>(words.data()), length))
      continue;
    const uint64_t h = XXH3_64bits(words.data(), length);
    blobs.try_emplace(h, std::move(words));
  }
}

void MergeSeedIntoSnapshot(const std::filesystem::path& game_root, recipes::Snapshot& snapshot,
                           bool always_load_game_blobs) {
  const auto seed_path = ResolveSeedRecipePath();
  if (!seed_path.empty()) {
    auto seed = recipes::LoadSeed(seed_path);
    std::set<recipes::Pair> pair_set(snapshot.pairs.begin(), snapshot.pairs.end());
    for (const auto& p : seed.pairs) {
      if (pair_set.insert(p).second) snapshot.pairs.push_back(p);
    }
    std::set<recipes::Pipeline> pipe_set(snapshot.pipelines.begin(), snapshot.pipelines.end());
    for (const auto& pl : seed.pipelines) {
      if (pipe_set.insert(pl).second) snapshot.pipelines.push_back(pl);
    }
  }
  bool missing_blob = always_load_game_blobs;
  if (!missing_blob) {
    for (const auto& p : snapshot.pairs) {
      if (!snapshot.blobs.contains(p.vh) || (p.has_ps && !snapshot.blobs.contains(p.ph))) {
        missing_blob = true;
        break;
      }
    }
  }
  if (missing_blob) {
    LoadGameShaderBlobs(game_root, snapshot.blobs);
  }
}

void RunWarmupImpl(void* device, const std::filesystem::path& game_root,
                   const std::vector<uint32_t>& scales, bool blocking_precache) {
  if (!device || scales.empty()) return;
  const qos_class_t qos = blocking_precache ? QOS_CLASS_USER_INITIATED : QOS_CLASS_UTILITY;
  pthread_set_qos_class_self_np(qos, 0);
  const auto started = std::chrono::steady_clock::now();
  const uint32_t scale = scales.front();
  std::string resolve_error;
  if (!WarmupColorResolvePipelines(device, resolve_error)) {
    std::fprintf(stderr, "[METAL_WARMUP] color resolve will retry on demand: %s\n",
                 resolve_error.c_str());
  }
  auto snapshot = recipes::Load();
  MergeSeedIntoSnapshot(game_root, snapshot, blocking_precache);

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
      pair_index.try_emplace(Programs{replay_scale, p.vh, p.vmod, 0, 0, false}, i);
    }
  }
  for (const auto& p : snapshot.pipelines) {
    auto match = pair_index.find({p.render_scale, p.vh, p.vmod, p.ph, p.pmod, bool(p.flags & 1)});
    if (match != pair_index.end()) pipelines[match->second].push_back(&p);
  }

  std::atomic<size_t> next{0};
  std::atomic<size_t> pairs_ready{0}, pipelines_ready{0};
  const size_t count = pair_jobs.size();
  auto work = [&] {
    pthread_set_qos_class_self_np(qos, 0);
    for (;;) {
      size_t i = next.fetch_add(1, std::memory_order_relaxed);
      if (i >= count) return;
      @autoreleasepool {
        const size_t pair_idx = pair_jobs[i];
        const auto& recipe = snapshot.pairs[pair_idx];
        if (const auto* shaders = ReplayShaderPair(recipe, snapshot)) {
          if (WarmupMetalFunctions(device, *shaders)) {
            ++pairs_ready;
            if (blocking_precache) {
              if (auto it = snapshot.blobs.find(recipe.vh); it != snapshot.blobs.end()) {
                recipes::RecordBlob(recipe.vh, it->second);
              }
              if (recipe.has_ps) {
                if (auto it = snapshot.blobs.find(recipe.ph); it != snapshot.blobs.end()) {
                  recipes::RecordBlob(recipe.ph, it->second);
                }
              }
              recipes::RecordPair(recipe);
            }
          }
          for (const auto* p : pipelines[pair_idx]) {
            if (WarmupMetalPipeline(device, *p, *shaders)) ++pipelines_ready;
          }
        }
      }
    }
  };
  const size_t max_threads = blocking_precache
      ? std::min<size_t>(8, std::max<size_t>(2, std::thread::hardware_concurrency()))
      : size_t(6);
  std::vector<std::jthread> workers;
  for (size_t i = 1; i < std::min(max_threads, count); ++i) workers.emplace_back(work);
  work();
  workers.clear();

  if (blocking_precache) {
    FlushPsoBinaryArchive();
    recipes::Flush();
  }
  const auto elapsed_ms =
      std::chrono::duration_cast<std::chrono::milliseconds>(std::chrono::steady_clock::now() - started)
          .count();
  std::fprintf(stderr,
               "[%s] scale=%u replay_scales=%zu blobs=%zu pairs_ready=%zu/%zu "
               "pipelines_ready=%zu elapsed_ms=%lld\n",
               blocking_precache ? "METAL_PRECACHE" : "METAL_WARMUP", scale, scales.size(),
               snapshot.blobs.size(), pairs_ready.load(), count, pipelines_ready.load(),
               static_cast<long long>(elapsed_ms));
}

}  // namespace

void RunMetalShaderWarmup(void* device, const std::filesystem::path& game_root,
                          const std::vector<uint32_t>& scales) {
  RunWarmupImpl(device, game_root, scales, /*blocking_precache=*/false);
}

bool RunMetalShaderPrecache(const std::filesystem::path& game_root,
                            const std::vector<uint32_t>& scales) {
  @autoreleasepool {
    id<MTLDevice> device = MTLCreateSystemDefaultDevice();
    if (!device) return false;
    RunWarmupImpl((__bridge void*)device, game_root, scales, /*blocking_precache=*/true);
    return true;
  }
}

void FlushMetalWarmupWrites() {
  FlushPsoBinaryArchive();
  recipes::Flush();
}

}  // namespace cosmic::metal
