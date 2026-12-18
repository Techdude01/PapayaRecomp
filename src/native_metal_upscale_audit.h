#pragma once

#include <atomic>
#include <cstddef>
#include <cstdint>
#include <map>
#include <mutex>
#include <set>
#include <string>
#include <tuple>

namespace cosmic::metal {

struct UpscaleAuditState {
  static constexpr size_t kMaxUniqueSamplers = 256;
  static constexpr size_t kMaxUniqueMissedHashes = 512;

  struct TargetRecord {
    std::string kind;
    uint32_t guest_addr = 0;
    uint32_t guest_w = 0;
    uint32_t guest_h = 0;
    uint32_t host_w = 0;
    uint32_t host_h = 0;
    uint32_t scale = 1;
    uint32_t sample_count = 1;
    std::string pixel_format;
    std::string note;
    auto operator<=>(const TargetRecord&) const = default;
  };

  struct PresentRecord {
    uint32_t src_w = 0;
    uint32_t src_h = 0;
    uint32_t sample_w = 0;
    uint32_t sample_h = 0;
    uint32_t out_w = 0;
    uint32_t out_h = 0;
    std::string upscaler;
    bool nearest = false;
    auto operator<=>(const PresentRecord&) const = default;
  };

  struct ViewportScissorRecord {
    double vp_w = 0.0;
    double vp_h = 0.0;
    uint32_t sc_x = 0;
    uint32_t sc_y = 0;
    uint32_t sc_w = 0;
    uint32_t sc_h = 0;
    uint32_t bound_w = 0;
    uint32_t bound_h = 0;
    auto operator<=>(const ViewportScissorRecord&) const = default;
  };

  struct SamplerRecord {
    uint32_t mip_min_level = 0;
    uint32_t mip_max_level = 0;
    float lod_bias = 0.0f;
    uint32_t max_aniso = 1;
    bool base_map = false;
    bool hd_replaced = false;
    bool operator<(const SamplerRecord& o) const {
      return std::tie(mip_min_level, mip_max_level, lod_bias, max_aniso, base_map, hd_replaced) <
             std::tie(o.mip_min_level, o.mip_max_level, o.lod_bias, o.max_aniso, o.base_map,
                      o.hd_replaced);
    }
  };

  struct HashTextureInfo {
    uint32_t w = 0;
    uint32_t h = 0;
    uint32_t format = 0;
    uint32_t host_w = 0;
    uint32_t host_h = 0;
    uint32_t mips = 1;
  };

  std::mutex mutex;
  std::set<TargetRecord> targets;
  std::set<PresentRecord> presents;
  PresentRecord latest_present{};
  bool has_latest_present = false;
  std::set<ViewportScissorRecord> viewports;
  std::set<SamplerRecord> samplers;
  std::map<std::string, HashTextureInfo> extra_hits_info;
  std::map<std::string, HashTextureInfo> missed_hashes_info;

  std::atomic<uint64_t> hd_primary_hits{0};
  std::atomic<uint64_t> hd_extra_hits{0};
  std::atomic<uint64_t> hd_async_pending{0};
  std::atomic<uint64_t> hd_hash_misses{0};
  std::atomic<uint64_t> r8_upscaled_hits{0};
  std::atomic<uint64_t> r8_skipped_hits{0};
  std::atomic<uint64_t> resolved_samples_scaled{0};
  std::atomic<uint64_t> resolved_samples_1x{0};
  std::atomic<uint64_t> hd_sampled_draws{0};
  std::atomic<uint64_t> hd_mip0_allowed_draws{0};
  std::atomic<uint64_t> hd_lod_min_nonzero_draws{0};
  double min_lod_bias = 0.0;
  double max_lod_bias = 0.0;
  bool has_lod_bias = false;

  static UpscaleAuditState& Get();
  static bool Enabled();
};

}  // namespace cosmic::metal
