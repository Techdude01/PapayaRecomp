#include "native_metal_upscale_audit.h"
#include "native_metal_draw.h"
#include "native_metal_settings.h"

#include <filesystem>
#include <fstream>
#include <nlohmann/json.hpp>

namespace cosmic::metal {

UpscaleAuditState& UpscaleAuditState::Get() {
  static UpscaleAuditState s_state;
  return s_state;
}

bool UpscaleAuditState::Enabled() {
  return !GetNativeMetalSettings().upscale_audit_path.Get().empty();
}

void RecordRenderTargetAudit(const char* kind, uint32_t guest_addr, uint32_t guest_w,
                             uint32_t guest_h, uint32_t host_w, uint32_t host_h,
                             uint32_t scale, uint32_t sample_count,
                             const char* pixel_format, const char* note) {
  if (!UpscaleAuditState::Enabled()) return;
  auto& audit = UpscaleAuditState::Get();
  std::lock_guard<std::mutex> lock(audit.mutex);
  audit.targets.insert(UpscaleAuditState::TargetRecord{
      kind ? kind : "", guest_addr, guest_w, guest_h, host_w, host_h, scale, sample_count,
      pixel_format ? pixel_format : "", note ? note : ""});
}

void RecordPresentAudit(uint32_t src_w, uint32_t src_h, uint32_t sample_w,
                        uint32_t sample_h, uint32_t out_w, uint32_t out_h,
                        const char* upscaler, bool nearest) {
  if (!UpscaleAuditState::Enabled()) return;
  auto& audit = UpscaleAuditState::Get();
  UpscaleAuditState::PresentRecord rec{
      src_w, src_h, sample_w, sample_h, out_w, out_h, upscaler ? upscaler : "none", nearest};
  std::lock_guard<std::mutex> lock(audit.mutex);
  audit.presents.insert(rec);
  audit.latest_present = std::move(rec);
  audit.has_latest_present = true;
}

void FlushUpscaleAuditIfConfigured() {
  const std::string& path_str = GetNativeMetalSettings().upscale_audit_path.Get();
  if (path_str.empty()) return;
  auto& audit = UpscaleAuditState::Get();
  nlohmann::json j;
  {
    std::lock_guard<std::mutex> lock(audit.mutex);
    nlohmann::json targets = nlohmann::json::array();
    nlohmann::json unscaled = nlohmann::json::array();
    for (const auto& t : audit.targets) {
      nlohmann::json entry = {
          {"kind", t.kind},
          {"guest_addr", t.guest_addr},
          {"guest_w", t.guest_w},
          {"guest_h", t.guest_h},
          {"host_w", t.host_w},
          {"host_h", t.host_h},
          {"scale", t.scale},
          {"sample_count", t.sample_count},
          {"pixel_format", t.pixel_format},
          {"note", t.note},
      };
      targets.push_back(entry);
      if (t.host_w == t.guest_w && t.host_h == t.guest_h) {
        unscaled.push_back(entry);
      }
    }
    nlohmann::json presents = nlohmann::json::array();
    for (const auto& p : audit.presents) {
      presents.push_back({
          {"src_w", p.src_w},
          {"src_h", p.src_h},
          {"sample_w", p.sample_w},
          {"sample_h", p.sample_h},
          {"out_w", p.out_w},
          {"out_h", p.out_h},
          {"upscaler", p.upscaler},
          {"nearest", p.nearest},
      });
    }
    nlohmann::json viewports = nlohmann::json::array();
    for (const auto& v : audit.viewports) {
      viewports.push_back({
          {"vp_w", v.vp_w},
          {"vp_h", v.vp_h},
          {"sc_x", v.sc_x},
          {"sc_y", v.sc_y},
          {"sc_w", v.sc_w},
          {"sc_h", v.sc_h},
          {"bound_w", v.bound_w},
          {"bound_h", v.bound_h},
      });
    }
    nlohmann::json samplers = nlohmann::json::array();
    for (const auto& s : audit.samplers) {
      samplers.push_back({
          {"mip_min_level", s.mip_min_level},
          {"mip_max_level", s.mip_max_level},
          {"lod_bias", s.lod_bias},
          {"max_aniso", s.max_aniso},
          {"base_map", s.base_map},
          {"hd_replaced", s.hd_replaced},
      });
    }
    nlohmann::json extra_hits = nlohmann::json::object();
    for (const auto& [h, info] : audit.extra_hits_info) {
      extra_hits[h] = {{"guest_w", info.w}, {"guest_h", info.h}, {"format", info.format},
                       {"host_w", info.host_w}, {"host_h", info.host_h}, {"mips", info.mips}};
    }
    nlohmann::json missed = nlohmann::json::object();
    for (const auto& [h, info] : audit.missed_hashes_info) {
      missed[h] = {{"guest_w", info.w}, {"guest_h", info.h}, {"format", info.format}};
    }
    j = {
        {"render_targets", targets},
        {"unscaled_targets", unscaled},
        {"presents", presents},
        {"latest_present", audit.has_latest_present
                               ? nlohmann::json{{"src_w", audit.latest_present.src_w},
                                                {"src_h", audit.latest_present.src_h},
                                                {"sample_w", audit.latest_present.sample_w},
                                                {"sample_h", audit.latest_present.sample_h},
                                                {"out_w", audit.latest_present.out_w},
                                                {"out_h", audit.latest_present.out_h},
                                                {"upscaler", audit.latest_present.upscaler},
                                                {"nearest", audit.latest_present.nearest}}
                               : nlohmann::json(nullptr)},
        {"viewports_scissors", viewports},
        {"textures",
         {
             {"hd_primary_hits", audit.hd_primary_hits.load(std::memory_order_relaxed)},
             {"hd_extra_hits", audit.hd_extra_hits.load(std::memory_order_relaxed)},
             {"hd_async_pending", audit.hd_async_pending.load(std::memory_order_relaxed)},
             {"hd_hash_misses", audit.hd_hash_misses.load(std::memory_order_relaxed)},
             {"r8_upscaled_hits", audit.r8_upscaled_hits.load(std::memory_order_relaxed)},
             {"r8_skipped_hits", audit.r8_skipped_hits.load(std::memory_order_relaxed)},
             {"resolved_samples_scaled", audit.resolved_samples_scaled.load(std::memory_order_relaxed)},
             {"resolved_samples_1x", audit.resolved_samples_1x.load(std::memory_order_relaxed)},
             {"extra_hits_hashes", extra_hits},
             {"missed_hashes", missed},
         }},
        {"samplers",
         {
             {"hd_sampled_draws", audit.hd_sampled_draws.load(std::memory_order_relaxed)},
             {"hd_mip0_allowed_draws", audit.hd_mip0_allowed_draws.load(std::memory_order_relaxed)},
             {"hd_lod_min_nonzero_draws", audit.hd_lod_min_nonzero_draws.load(std::memory_order_relaxed)},
             {"min_lod_bias", audit.has_lod_bias ? audit.min_lod_bias : 0.0},
             {"max_lod_bias", audit.has_lod_bias ? audit.max_lod_bias : 0.0},
             {"unique", samplers},
         }},
    };
  }
  const std::filesystem::path out_path(path_str);
  std::error_code ec;
  if (out_path.has_parent_path()) {
    std::filesystem::create_directories(out_path.parent_path(), ec);
  }
  const std::filesystem::path tmp_path = out_path.string() + ".tmp";
  std::ofstream out(tmp_path);
  out << j.dump(2) << '\n';
  out.close();
  if (out) {
    std::filesystem::rename(tmp_path, out_path, ec);
  }
}

}  // namespace cosmic::metal
