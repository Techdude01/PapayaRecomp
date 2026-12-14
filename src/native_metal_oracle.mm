#include "native_metal_oracle.h"

#include <Metal/Metal.h>
#include <algorithm>
#include <cstdio>
#include <nlohmann/json.hpp>

#include "native_metal_census.h"
#include "native_metal_color_ops.h"
#include "native_metal_depth_resolve.h"
#include "native_metal_scale.h"
#include "native_metal_settings.h"
#include "native_metal_submission.h"
#include "gpu/xenos/draw_state.h"
#include <rex/xenos/register.h>

namespace cosmic::metal::oracle {
namespace xenos = rex::xenos;
namespace reg = rex::xenos::reg;
namespace rg = rex::gpu;

void OracleHarness::RemoveFileTracked(const std::filesystem::path& p) {
  std::error_code ec;
  if (!std::filesystem::is_regular_file(p, ec)) return;
  auto n = std::filesystem::file_size(p, ec);
  if (std::filesystem::remove(p, ec)) {
    pruned_bytes += n;
    ++pruned_files;
  }
}

void OracleHarness::AdvanceGpuCapture(const std::filesystem::path& directory, void* device_ptr,
                                      void* queue_ptr, uint32_t presents, bool present_ok,
                                      uint32_t draws_in_frame) {
  auto device = (__bridge id<MTLDevice>)device_ptr;
  auto queue = (__bridge id<MTLCommandQueue>)queue_ptr;
  auto manager = [MTLCaptureManager sharedCaptureManager];
  const auto path = directory / "gameplay.gputrace";
  const uint32_t target_frame = GetNativeMetalSettings().capture_gpu_frame_index.Get();
  auto receipt = [&](std::string error) {
    const auto pending = directory / "gpu-frame-capture.json.tmp";
    std::ofstream out(pending);
    out << nlohmann::json{{"success", error.empty()},
                          {"error", error},
                          {"frame", presents},
                          {"draws", draws_in_frame},
                          {"capture", path.filename().string()},
                          {"scope", GetNativeMetalSettings().capture_device.Get() ? "device" : "queue"}}
               .dump(2)
        << '\n';
    out.close();
    std::error_code ec;
    if (out) std::filesystem::rename(pending, directory / "gpu-frame-capture.json", ec);
    if (!out || ec) {
      std::fprintf(stderr, "could not publish Metal capture receipt: %s\n", ec.message().c_str());
    }
  };
  if (capture_open) {
    [manager stopCapture];
    capture_open = false;
    if (!present_ok || (target_frame == 0 && draws_in_frame < 200))
      receipt("GPU capture ended outside the steady gameplay workload");
    else
      receipt(std::filesystem::exists(path) ? "" : "Metal did not write the GPU trace document");
    return;
  }
  if (capture_attempted || !present_ok) return;
  if (target_frame > 0) {
    if (presents + 1 < target_frame) return;
  } else {
    if (draws_in_frame < 200) {
      capture_steady_presents = 0;
      return;
    }
    if (++capture_steady_presents < 25) return;
  }
  capture_attempted = true;
  if (![manager supportsDestination:MTLCaptureDestinationGPUTraceDocument]) {
    receipt("Metal GPU trace documents are unavailable");
    return;
  }
  std::error_code rm_ec;
  std::filesystem::remove_all(path, rm_ec);
  auto descriptor = [MTLCaptureDescriptor new];
  descriptor.captureObject = GetNativeMetalSettings().capture_device.Get() ? (id)device : (id)queue;
  descriptor.destination = MTLCaptureDestinationGPUTraceDocument;
  descriptor.outputURL = [NSURL fileURLWithPath:[NSString stringWithUTF8String:path.c_str()]];
  NSError* failure = nil;
  capture_open = [manager startCaptureWithDescriptor:descriptor error:&failure];
  if (!capture_open) {
    receipt(failure.localizedDescription.UTF8String ?: "Metal capture startup failed");
  }
}

void OracleHarness::ExportCensusJsonl(const std::filesystem::path& directory, MetalGpuCensus& census) {
  if (!census.IsEnabled() || directory.empty()) return;
  auto frames = census.SnapshotFrames();
  std::sort(frames.begin(), frames.end(), [](const auto& a, const auto& b) {
    return a.guest_frame_id < b.guest_frame_id;
  });
  std::ofstream output(directory / "gpu-census.jsonl", std::ios::app);
  for (const auto& f : frames) {
    if (census_exported_frame != UINT64_MAX && f.guest_frame_id <= census_exported_frame) continue;
    nlohmann::json encoders = nlohmann::json::array();
    for (const auto& e : f.encoders) {
      encoders.push_back({
          {"kind", unsigned(e.kind)},
          {"role", unsigned(e.role)},
          {"break_reason", unsigned(e.break_reason)},
          {"size", {e.target.width, e.target.height}},
          {"samples", e.target.sample_count},
          {"color_format", e.target.color_pixel_format},
          {"depth_format", e.target.depth_pixel_format},
          {"load", {e.target.color_load_action, e.target.depth_load_action, e.target.stencil_load_action}},
          {"store", {e.target.color_store_action, e.target.depth_store_action, e.target.stencil_store_action}},
      });
    }
    output << nlohmann::json({{"type", "frame"},
                              {"frame", f.guest_frame_id},
                              {"encoders", encoders},
                              {"encoder_count", f.total_encoders},
                              {"encoder_overflow", f.encoder_record_overflow},
                              {"resolves", f.total_resolves},
                              {"logical_texture_bytes", f.total_logical_texture_bytes},
                              {"logical_ram_bytes", f.total_logical_ram_bytes},
                              {"deferred_clears", f.deferred_clears_recorded},
                              {"merged_clears", f.deferred_clears_merged_into_draw},
                              {"materialized_clears", f.deferred_clears_materialized_standalone}})
                  .dump()
           << '\n';
    census_exported_frame = f.guest_frame_id;
  }
  for (const auto& r : census.DrainCompletedSubmissions()) {
    output << nlohmann::json({{"type", "submission"},
                              {"submission", r.submission_id},
                              {"frame", r.guest_frame_id},
                              {"present", r.present_id},
                              {"session", r.session_epoch},
                              {"presentation", r.is_presentation},
                              {"gpu_start_ns", r.gpu_start_ns},
                              {"gpu_end_ns", r.gpu_end_ns},
                              {"gpu_duration_ns", r.gpu_duration_ns},
                              {"status", r.command_buffer_status},
                              {"cpu_submit_ns", r.cpu_submit_ns}})
                  .dump()
           << '\n';
  }
  for (const auto& event : census.DrainPresentEvents()) {
    constexpr const char* stages[] = {"guest_present", "drawable_submit", "drawable_callback"};
    output << nlohmann::json({{"type", stages[unsigned(event.stage)]},
                              {"frame", event.guest_frame_id},
                              {"present", event.present_id},
                              {"cpu_time_ns", event.cpu_time_ns},
                              {"displayed_time_ns", event.displayed_time_ns}})
                  .dump()
           << '\n';
  }
  output << nlohmann::json({{"type", "checkpoint"},
                            {"dropped_records", census.DroppedSubmissionCount()}})
                .dump()
         << '\n';
}

void OracleHarness::PruneEvidence(const std::filesystem::path& directory,
                                  const native_x_renderer::Command& c, uint64_t seq,
                                  bool retain_all) {
  if (retain_all || ++kind_counts[unsigned(c.type)] <= kRetainedPerKind) return;
  const auto s = std::to_string(seq);
  switch (c.type) {
    case native_x_renderer::Command::Type::kClear:
      for (int i = 0; i < 4; ++i) {
        RemoveFileTracked(directory / ("clear-" + s + "-rt" + std::to_string(i) + ".rgba"));
      }
      break;
    case native_x_renderer::Command::Type::kResolve:
      for (const char* k : {"color-resolve-", "depth-resolve-"}) {
        RemoveFileTracked(directory / (k + s + ".packed"));
        RemoveFileTracked(directory / (k + s + ".writes"));
      }
      for (int i = 0; i < 2; ++i) {
        for (const char* k : {"-color-sample", "-depth-sample"}) {
          RemoveFileTracked(directory / ("post-resolve-" + s + k + std::to_string(i) + ".packed"));
        }
      }
      break;
    case native_x_renderer::Command::Type::kDraw:
      for (const char* f : {"target-before.rgba", "target-after.rgba", "target-before.packed",
                            "target-after.packed"}) {
        RemoveFileTracked(directory / ("draw-" + s) / f);
      }
      break;
    case native_x_renderer::Command::Type::kPresent: {
      auto d = directory / ("present-" + s);
      std::error_code ec;
      if (std::filesystem::exists(d / "window.png", ec) ||
          std::filesystem::exists(d / "window-positive.png", ec) ||
          std::filesystem::exists(d / "window-content.png", ec) ||
          std::filesystem::exists(d / "window-video.png", ec) ||
          std::filesystem::exists(d / "window-title.png", ec)) {
        break;
      }
      for (const char* f : {"drawable.bgra", "drawable.ppm", "front-buffer.rgba"}) {
        RemoveFileTracked(d / f);
      }
      break;
    }
    default:
      break;
  }
}

void OracleHarness::WriteResultJson(const std::filesystem::path& directory, bool ok,
                                    const std::string& error, uint32_t render_scale,
                                    uint64_t sequence, uint32_t draws,
                                    uint32_t present_commands, uint32_t presents,
                                    bool retain_all, const std::vector<std::string>& unmet) const {
  if (directory.empty()) return;
  std::ofstream result(directory / "metal-guest.json");
  nlohmann::json unmet_json = nlohmann::json::array();
  for (const auto& u : unmet) unmet_json.push_back(u);
  result << nlohmann::json({{"success", ok && presents > 0},
                            {"render_scale", render_scale},
                            {"milestone_complete", false},
                            {"synthetic", false},
                            {"guest_commands", sequence},
                            {"first_unsupported", error},
                            {"unmet_requirements", unmet_json},
                            {"draws", draws},
                            {"present_commands_completed", present_commands},
                            {"presented", presents},
                            {"signature_summary", tracker.SummaryJson()},
                            {"evidence_retention",
                             retain_all ? "all"
                                        : "first-4-per-kind+window-captured-presents+failure"},
                            {"pruned_files", pruned_files},
                            {"pruned_bytes", pruned_bytes}})
                .dump(2)
         << '\n';
}

std::string OracleHarness::FormatTimingRecord(const TimingRecordInput& in) const {
  nlohmann::json wall = nlohmann::json::object(), calls = nlohmann::json::object(),
                 self = nlohmann::json::object();
  for (unsigned i = 0; i < timing::Count; ++i) {
    wall[std::string(timing::names[i])] = in.frame_timing.wall_ms[i];
    self[std::string(timing::names[i])] = std::max(0.0, in.frame_timing.self_ms[i]);
    calls[std::string(timing::names[i])] = in.frame_timing.calls[i];
  }
  nlohmann::json resources = nlohmann::json::array();
  for (size_t i = 0; i < in.frame_timing.resource_stat_count; ++i) {
    const auto& r = in.frame_timing.resource_stats[i];
    resources.push_back({{"address", r.address},
                         {"mip_address", r.mip_address},
                         {"format", r.format},
                         {"width", r.width},
                         {"height", r.height},
                         {"pitch", r.pitch},
                         {"endian", r.endian},
                         {"tiled", r.tiled},
                         {"rejection", unsigned(r.rejection)},
                         {"producer_sequence", r.producer_sequence},
                         {"calls", r.calls},
                         {"hash_changed", r.hash_changed},
                         {"hashed_bytes", r.hashed_bytes},
                         {"decoded_bytes", r.decoded_bytes},
                         {"uploaded_bytes", r.uploaded_bytes}});
  }
  nlohmann::json depth_traces = nlohmann::json::array();
  for (size_t i = 0; i < in.frame_timing.depth_producer_trace_count; ++i) {
    const auto& d = in.frame_timing.depth_producer_traces[i];
    depth_traces.push_back({{"sequence", d.sequence},
                            {"source_surface_info", d.source_surface_info},
                            {"source_info", d.source_info},
                            {"source_size", {d.source_width, d.source_height}},
                            {"source_samples", d.source_samples},
                            {"captured_surface_size", {d.captured_width, d.captured_height}},
                            {"tiled", d.tiled},
                            {"tiling_size", {d.tiling_width, d.tiling_height}},
                            {"has_source_rect", d.has_source_rect},
                            {"source_rect_xywh", d.source_rect},
                            {"has_dest_point", d.has_dest_point},
                            {"dest_point", d.dest_point},
                            {"dest_base", d.dest_base},
                            {"dest_pitch", d.dest_pitch},
                            {"dest_height", d.dest_height},
                            {"selected_sample", d.selected_sample},
                            {"coverage_before_ltrb", d.coverage_before},
                            {"coverage_after_ltrb", d.coverage_after}});
  }
  constexpr std::array<const char*, 6> edram_work_names = {
      "flag_store_bytes", "value_store_bytes", "initialization_bytes",
      "flag_words_scanned", "uniform_tile_updates", "tile_materializations"};
  nlohmann::json edram_deltas = nlohmann::json::object();
  nlohmann::json edram_totals = nlohmann::json::object();
  for (size_t i = 0; i < edram_work_names.size(); ++i) {
    edram_deltas[edram_work_names[i]] = in.edram_deltas[i];
    edram_totals[edram_work_names[i]] = in.edram_totals[i];
  }
  return nlohmann::json({
      {"metric_schema", 4},
      {"render_scale", in.render_scale},
      {"resource_events", resources},
      {"edram_work_schema", 2},
      {"edram_work", edram_deltas},
      {"edram_work_totals", edram_totals},
      {"balanced_lights",
       {{"draws", in.light_audit.draws},
        {"stencil_tests", in.light_audit.stencil_tests},
        {"depth_writes", in.light_audit.depth_writes},
        {"groups", in.light_audit.groups},
        {"interrupted", in.light_audit.interrupted},
        {"resolves", in.light_audit.resolves},
        {"reconstructed", in.light_audit.reconstructed}}},
      {"depth_producer_traces", depth_traces},
      {"depth_producer_traces_dropped", in.frame_timing.depth_producer_traces_dropped},
      {"edram_skipped_unknown_updates", in.edram_skipped_delta},
      {"edram_span_words_touched", in.edram_touched_delta},
      {"edram_skipped_unknown_updates_total", in.edram_skipped_total},
      {"edram_span_words_touched_total", in.edram_touched_total},
      {"frame", in.frame_index},
      {"last_sequence", in.last_sequence},
      {"complete_present", in.complete},
      {"error", in.error},
      {"interval_ms", in.interval_ms},
      {"guest_present_fps", in.complete && in.interval_ms > 0 ? 1000 / in.interval_ms : 0},
      {"first_interval", in.frame_index == 0},
      {"cpu_wall_ms_inclusive", wall},
      {"cpu_wall_ms_self", self},
      {"fence_poll_park_ms", in.fence_poll_park_ms},
      {"max_async_in_flight_cbs", in.max_async_in_flight},
      {"calls", calls},
      {"snapshot_bytes", in.frame_timing.snapshot_bytes},
      {"outside_executor_ms", in.outside_total_ms},
      {"outside_executor_balance_ms", in.outside_balance_ms},
      {"outside_executor_residual_ms", in.outside_residual_ms},
      {"inter_command_gap_ms", in.inter_command_gap_ms},
      {"post_present_gap_ms", in.post_present_gap_ms},
      {"timing_serialization_ms", in.last_timing_serialization_ms},
      {"previous_frame_timing_serialization_ms", in.last_timing_serialization_ms},
      {"cpu_invalidation_calls", in.notif_calls},
      {"cpu_invalidation_bytes", in.notif_bytes},
      {"gpu_execution_ms", in.frame_timing.gpu_execution_ms},
      {"gpu_envelope_ms", in.frame_timing.gpu_execution_ms},
      {"gpu_envelope_semantics",
       "Overlapping in-flight executor envelope (sum of GPUStartTime..GPUEndTime attributed "
       "when waited); not exclusive per-frame GPU time. See gpu_submission_streams for "
       "union/busy."},
      {"executor_command_buffer_envelope_ms", in.frame_timing.gpu_execution_ms},
      {"displayed_fps", in.live_snapshot.fps},
      {"displayed_frame_time_ms", in.live_snapshot.frame_time_ms},
      {"displayed_frame_count", in.live_snapshot.frame_count},
      {"displayed_coalesced_count", in.live_snapshot.coalesced_count},
      {"displayed_interval_ms", in.live_snapshot.displayed_interval_ms},
      {"guest_submit_fps", in.live_snapshot.submit_fps},
      {"guest_submit_frame_time_ms", in.live_snapshot.submit_frame_time_ms},
      {"guest_submit_frame_count", in.live_snapshot.submit_count},
      {"gpu_completed_buffers", in.frame_timing.gpu_completed_buffers},
      {"gpu_timestamped_buffers", in.frame_timing.gpu_timestamped_buffers},
      {"gpu_scope", "executor buffers only; excludes drawable submission on UI thread"},
      {"flushes_sync", in.frame_timing.flushes_sync},
      {"flushes_async", in.frame_timing.flushes_async},
      {"flushes_ring_wrap", in.frame_timing.flushes_ring_wrap},
      {"draws_deferred", in.frame_timing.draws_deferred},
      {"draws_synchronous", in.frame_timing.draws_synchronous},
      {"counters",
       {{"pending_gpu_fallback_syncs", in.frame_timing.counters.pending_gpu_fallback_syncs},
        {"gpu_partial_resolve_detiles", in.frame_timing.counters.gpu_partial_resolve_detiles},
        {"direct_single_color_resolves", in.frame_timing.counters.direct_single_color_resolves},
        {"resolve_crop_blits", in.frame_timing.counters.resolve_crop_blits},
        {"resolve_crop_bytes", in.frame_timing.counters.resolve_crop_bytes},
        {"depth_stores_discarded", in.frame_timing.counters.depth_stores_discarded},
        {"stencil_stores_discarded", in.frame_timing.counters.stencil_stores_discarded},
        {"resource_table_dropped_entries", in.frame_timing.counters.resource_table_dropped_entries},
        {"resource_table_dropped_bytes", in.frame_timing.counters.resource_table_dropped_bytes},
        {"dxt_cache_lookups", in.frame_timing.counters.dxt_cache_lookups},
        {"dxt_cache_hits", in.frame_timing.counters.dxt_cache_hits},
        {"dxt_cache_collision_hits", in.frame_timing.counters.dxt_cache_collision_hits},
        {"guest_texture_hits", in.frame_timing.counters.guest_texture_hits},
        {"guest_texture_verification_hits", in.frame_timing.counters.guest_texture_verification_hits},
        {"guest_texture_hash_calls", in.frame_timing.counters.guest_texture_hash_calls},
        {"guest_texture_hashed_bytes", in.frame_timing.counters.guest_texture_hashed_bytes},
        {"guest_texture_decode_bytes", in.frame_timing.counters.guest_texture_decode_bytes},
        {"guest_texture_upload_bytes", in.frame_timing.counters.guest_texture_upload_bytes},
        {"guest_texture_private_uploads", in.frame_timing.counters.guest_texture_private_uploads},
        {"constant_ring_overflows", in.frame_timing.counters.constant_ring_overflows},
        {"r8_decode_upload_calls", in.frame_timing.counters.r8_decode_upload_calls},
        {"r8_decode_bytes", in.frame_timing.counters.r8_decode_bytes},
        {"r8_upload_bytes", in.frame_timing.counters.r8_upload_bytes},
        {"index_decoded_bytes", in.frame_timing.counters.index_decoded_bytes},
        {"index_converted_bytes", in.frame_timing.counters.index_converted_bytes},
        {"new_metal_allocations", in.frame_timing.counters.new_metal_allocations},
        {"scratch_capacity_growth", in.frame_timing.counters.scratch_capacity_growth},
        {"ownership_intervals", in.frame_timing.counters.ownership_intervals},
        {"ownership_intervals_highwater", in.frame_timing.counters.ownership_intervals_highwater},
        {"shader_cache_hits", in.frame_timing.counters.shader_cache_hits},
        {"shader_cache_misses", in.frame_timing.counters.shader_cache_misses},
        {"shader_cache_borrowed_hits", in.frame_timing.counters.shader_cache_borrowed_hits},
        {"vertex_watch_armed", in.frame_timing.counters.vertex_watch_armed},
        {"vertex_watch_clean", in.frame_timing.counters.vertex_watch_clean},
        {"vertex_watch_skipped_compares", in.frame_timing.counters.vertex_watch_skipped_compares},
        {"vertex_watch_invalidated", in.frame_timing.counters.vertex_watch_invalidated},
        {"vertex_watch_false_clean", in.frame_timing.counters.vertex_watch_false_clean},
        {"vertex_watch_clean_bytes", in.frame_timing.counters.vertex_watch_clean_bytes},
        {"pso_skips", in.frame_timing.counters.pso_skips},
        {"dss_skips", in.frame_timing.counters.dss_skips},
        {"viewport_skips", in.frame_timing.counters.viewport_skips},
        {"scissor_skips", in.frame_timing.counters.scissor_skips},
        {"residency_skips", in.frame_timing.counters.residency_skips},
        {"presenter_busy_drops", in.frame_timing.counters.presenter_busy_drops},
        {"total_draws", in.frame_timing.counters.total_draws},
        {"total_primitives", in.frame_timing.counters.total_primitives},
        {"total_indices", in.frame_timing.counters.total_indices},
        {"unique_textures", in.frame_timing.counters.unique_textures},
        {"unique_shaders", in.frame_timing.counters.unique_shaders},
        {"depth_offset_builds", in.frame_timing.counters.depth_offset_builds},
        {"depth_offset_hits", in.frame_timing.counters.depth_offset_hits},
        {"stencil_view_creations", in.frame_timing.counters.stencil_view_creations},
        {"stencil_view_hits", in.frame_timing.counters.stencil_view_hits},
        {"clear_state_creations", in.frame_timing.counters.clear_state_creations},
        {"clear_state_hits", in.frame_timing.counters.clear_state_hits}}},
      {"note", "cpu_wall_ms_inclusive: child scopes overlap parents (never sum rows). "
               "cpu_wall_ms_self: exclusive time per scope. fence_poll_park_ms: guest-thread "
               "time parked waiting for GPU fence publication. GPU time overlaps CPU waits. "
               "Diagnostic, not benchmark."},
  }).dump() + "\n";
}

bool OracleHarness::CaptureDrawInputEvidence(const std::filesystem::path& directory,
                                             uint64_t sequence,
                                             const native_x_renderer::Command& c,
                                             const rex::xenos::RegisterFile& regs,
                                             std::string& error) const {
  const auto inputs = directory / ("draw-input-" + std::to_string(sequence));
  std::filesystem::create_directories(inputs);
  auto save = [&](const std::filesystem::path& name, const void* bytes, size_t size) {
    std::ofstream f(inputs / name, std::ios::binary);
    f.write(static_cast<const char*>(bytes), size);
    f.close();
    return bool(f);
  };
  if (!save("registers.bin", regs.values, sizeof(regs.values)) ||
      !save("vertex.ucode.be", c.programs[0]->ucode.data(), c.programs[0]->ucode.size() * 4) ||
      !save("pixel.ucode.be", c.programs[1]->ucode.data(), c.programs[1]->ucode.size() * 4)) {
    error = "draw input evidence write failed";
    return false;
  }
  nlohmann::json inline_inputs = nlohmann::json::array();
  for (uint32_t i = 0; i < c.copy_count; ++i) {
    if (i >= c.copies.size() || uint64_t(c.copies[i].offset) + c.copies[i].size > c.data.size()) {
      error = "draw input copy bounds invalid";
      return false;
    }
    auto name = "inline-" + std::to_string(i) + ".bin";
    if (!save(name, c.data.data() + c.copies[i].offset, c.copies[i].size)) {
      error = "draw inline evidence write failed";
      return false;
    }
    inline_inputs.push_back(
        {{"address", c.copies[i].address}, {"size", c.copies[i].size}, {"file", name}});
  }
  std::ofstream metadata(inputs / "inputs.json");
  metadata << nlohmann::json({{"synthetic", false},
                              {"sequence", sequence},
                              {"vertex_hash", c.programs[0]->hash},
                              {"pixel_hash", c.programs[1]->hash},
                              {"copies", inline_inputs}})
                  .dump(2);
  metadata.close();
  if (!metadata) {
    error = "draw input metadata write failed";
    return false;
  }
  return true;
}

bool OracleHarness::CaptureProbeGeometry(const std::filesystem::path& directory, uint64_t sequence,
                                         const native_x_renderer::Command& c,
                                         rex::xenos::RegisterFile& regs,
                                         const uint8_t* guest_memory, uint32_t render_scale,
                                         std::string& error) const {
  const auto geometry_dir = directory / ("draw-" + std::to_string(sequence));
  std::filesystem::create_directories(geometry_dir);
  auto snapshot = [&](uint32_t address, size_t bytes, const std::string& file) {
    if (uint64_t(address) + bytes > (512ull << 20) || bytes > (4u << 20)) return false;
    std::vector<uint8_t> data(guest_memory + address, guest_memory + address + bytes);
    for (uint32_t i = 0; i < c.copy_count; ++i) {
      const auto& copy = c.copies[i];
      const uint64_t start = copy.address & 0x1fffffffu;
      const uint64_t lo = std::max<uint64_t>(start, address);
      const uint64_t hi = std::min<uint64_t>(start + copy.size, uint64_t(address) + bytes);
      if (lo < hi) {
        std::memcpy(data.data() + lo - address, c.data.data() + copy.offset + lo - start, hi - lo);
      }
    }
    std::ofstream out(geometry_dir / file, std::ios::binary);
    out.write(reinterpret_cast<const char*>(data.data()), data.size());
    out.close();
    return bool(out);
  };
  nlohmann::json ranges = nlohmann::json::array();
  const TranslatedPair* layout = FindOrTranslateGuestPair(
      regs, c.programs[0]->hash, c.programs[0]->ucode, c.programs[1]->hash, c.programs[1]->ucode,
      {}, error, false, render_scale);
  if (!layout) return false;
  for (uint32_t slot = 0; slot < 96; ++slot) {
    if (!(layout->vertex_constants.vertex_fetch_bitmap[slot / 32] & (1u << (slot % 32)))) {
      continue;
    }
    auto f = regs.GetVertexFetch(slot);
    if (f.type != xenos::FetchConstantType::kVertex || !f.size) continue;
    uint32_t address = f.address << 2, bytes = f.size << 2;
    auto file = "vertex-fetch-" + std::to_string(slot) + ".bin";
    if (snapshot(address, bytes, file)) {
      ranges.push_back({{"slot", slot}, {"address", address}, {"size", bytes}, {"file", file}});
    }
  }
  std::ofstream range_file(geometry_dir / "vertex-fetches.json");
  range_file << ranges.dump(2);
  range_file.close();
  if (!range_file) {
    error = "probe geometry ranges write failed";
    return false;
  }
  const auto probe_init = regs.Get<reg::VGT_DRAW_INITIATOR>();
  if (probe_init.source_select == xenos::SourceSelect::kDMA &&
      !snapshot(regs[xenos::Register::VGT_DMA_BASE] & 0x1fffffffu,
                size_t(probe_init.num_indices) *
                    (probe_init.index_size == xenos::IndexFormat::kInt16 ? 2 : 4),
                "indices-guest.bin")) {
    error = "probe geometry index capture failed";
    return false;
  }
  return true;
}

bool OracleHarness::ReadbackUniformClearColor(void* device_ptr, void* queue_ptr, void* texture_ptr,
                                              const cosmic::metal::Rect& rect,
                                              ClearedEdram& cleared_edram,
                                              const ClearedEdram::Layout& layout,
                                              std::string& error) const {
  auto t = (__bridge id<MTLTexture>)texture_ptr;
  std::vector<uint32_t> words;
  uint32_t value = 0;
  for (uint32_t sample = 0; sample < t.sampleCount; ++sample) {
    if (!ReadColor(device_ptr, queue_ptr, texture_ptr, rect,
                   t.sampleCount > 1 ? int32_t(sample) : -1, false, words, error)) {
      return false;
    }
    if (!sample) value = words.front();
    if (!std::all_of(words.begin(), words.end(), [&](uint32_t w) { return w == value; })) {
      error = "guest clear readback is not uniform across pixels/samples";
      return false;
    }
  }
  cleared_edram.Update(layout, rect.x, rect.y, rect.width, rect.height, true, value);
  return true;
}

bool OracleHarness::VerifyAndTransferEdramInheritance(
    const std::filesystem::path& directory, uint64_t sequence, void* device_ptr, void* queue_ptr,
    void* target_ptr, uint32_t guest_msaa, const ClearedEdram::Layout& edram_layout,
    uint32_t render_scale, ClearedEdram& cleared_edram, bool& undefined,
    std::string& error) const {
  auto device = (__bridge id<MTLDevice>)device_ptr;
  auto queue = (__bridge id<MTLCommandQueue>)queue_ptr;
  auto target = (__bridge id<MTLTexture>)target_ptr;
  const RenderScale draw_rs{render_scale};
  std::vector<uint32_t> inherited;
  if (!cleared_edram.Read(edram_layout, draw_rs.GuestCoord(uint32_t(target.width)),
                          draw_rs.GuestCoord(uint32_t(target.height)), inherited)) {
    return true;
  }
  if (draw_rs.IsScaled()) {
    std::vector<uint32_t> host_words(target.width * target.height);
    const size_t guest_width = draw_rs.GuestCoord(uint32_t(target.width));
    for (size_t y = 0; y < target.height; ++y) {
      for (size_t x = 0; x < target.width; ++x) {
        host_words[y * target.width + x] =
            inherited[draw_rs.GuestCoord(uint32_t(y)) * guest_width + draw_rs.GuestCoord(uint32_t(x))];
      }
    }
    inherited = std::move(host_words);
  }
  auto upload = [device newBufferWithBytes:inherited.data()
                                    length:inherited.size() * 4
                                   options:MTLResourceStorageModeShared];
  auto command = BatchCommand(queue);
  auto blit = [command blitCommandEncoder];
  if (!upload || !command || !blit) {
    error = "EDRAM clear transfer allocation failed";
    return false;
  }
  [blit copyFromBuffer:upload
              sourceOffset:0
         sourceBytesPerRow:target.width * 4
       sourceBytesPerImage:inherited.size() * 4
                sourceSize:MTLSizeMake(target.width, target.height, 1)
                 toTexture:target
          destinationSlice:0
          destinationLevel:0
         destinationOrigin:MTLOriginMake(0, 0, 0)];
  [blit endEncoding];
  if (!FinishBatchCommand(command, error)) return false;
  std::vector<uint32_t> verified;
  if (!ReadColor(device_ptr, queue_ptr, target_ptr,
                 {0, 0, uint32_t(target.width), uint32_t(target.height)}, -1, false, verified,
                 error)) {
    return false;
  }
  if (verified != inherited) {
    error = "EDRAM inherited clear readback mismatch";
    return false;
  }
  std::ofstream evidence(directory / ("draw-" + std::to_string(sequence) + "-edram-inheritance.json"));
  evidence << nlohmann::json({{"source", "completed guest clear GPU readback at physical EDRAM words"},
                              {"texels", inherited.size()},
                              {"all_words_known", true},
                              {"readback_matches", true},
                              {"destination_msaa", guest_msaa}})
                  .dump(2);
  evidence.close();
  if (!evidence) {
    error = "EDRAM transfer evidence write failed";
    return false;
  }
  undefined = false;
  return true;
}

bool OracleHarness::RecordUndefinedTargetSentinel(const std::filesystem::path& directory,
                                                uint64_t sequence, void* device_ptr,
                                                void* queue_ptr, void* target_ptr,
                                                std::string& error) const {
  auto target = (__bridge id<MTLTexture>)target_ptr;
  if (!FillRect(device_ptr, queue_ptr, target_ptr,
                {0, 0, uint32_t(target.width), uint32_t(target.height)}, {1, 0, 1, 1}, false, 0,
                false, 0, error)) {
    return false;
  }
  std::ofstream(directory / ("draw-" + std::to_string(sequence) + "-undefined-target-sentinel.txt"))
      << "rgba8=ff00ffff\nreason=never-written guest target; diagnostic only\n";
  return true;
}

bool OracleHarness::EvaluateSceneProbe(
    const std::filesystem::path& directory, uint64_t sequence, void* device_ptr, void* queue_ptr,
    void* target_ptr, void* depth_tex_ptr, const native_x_renderer::Command& c,
    const rex::xenos::RegisterFile& regs, const uint8_t* guest_memory,
    const std::vector<ResolvedTexture>& resolved, std::span<const InlineCopy> copies,
    const DrawResult& result, bool capture, const std::filesystem::path& draw_dir,
    uint32_t render_scale, std::string& error) const {
  auto device = (__bridge id<MTLDevice>)device_ptr;
  auto target = (__bridge id<MTLTexture>)target_ptr;
  auto depth_tex = (__bridge id<MTLTexture>)depth_tex_ptr;
  std::vector<uint32_t> pixels;
  if (!ReadColor(device_ptr, queue_ptr, target_ptr,
                 {0, 0, uint32_t(target.width), uint32_t(target.height)}, -1, false, pixels,
                 error)) {
    return false;
  }
  uint64_t nonblack = 0;
  for (auto v : pixels) nonblack += (v & 0xffffffu) != 0;
  auto dc = rg::draw_state::GetNormalizedDepthControl(regs);
  nlohmann::json row = {{"sequence", sequence},
                        {"vs", c.programs[0]->hash},
                        {"ps", c.programs[1]->hash},
                        {"samples", result.passing_samples},
                        {"nonblack", nonblack},
                        {"size", {target.width, target.height}},
                        {"msaa", target.sampleCount},
                        {"surface", c.surfaces[0].info},
                        {"has_depth", bool(depth_tex)},
                        {"depth_control", dc.value},
                        {"raster", regs[xenos::Register::PA_SU_SC_MODE_CNTL]},
                        {"color_mask", regs[xenos::Register::RB_COLOR_MASK]},
                        {"captured", capture}};
  if (capture) {
    std::ofstream raw(draw_dir / "probe-color.rgba", std::ios::binary);
    raw.write(reinterpret_cast<const char*>(pixels.data()), pixels.size() * 4);
    raw.close();
    if (!raw) {
      error = "scene probe color write failed";
      return false;
    }
    if (depth_tex) {
      std::vector<uint32_t> z;
      if (!ReadDepthSample(device_ptr, queue_ptr, depth_tex_ptr, 0, depth_tex.width,
                           depth_tex.height, z, error)) {
        return false;
      }
      auto mm = std::minmax_element(z.begin(), z.end());
      row["depth_min"] = *mm.first;
      row["depth_max"] = *mm.second;
    }
    if (target.sampleCount > 1) {
      row["controls"] = nlohmann::json::array();
      for (unsigned variant = 0; variant < 6; ++variant) {
        auto test_regs = regs;
        test_regs[xenos::Register::RB_DEPTHCONTROL] &= ~4u;
        if (variant == 0 || variant >= 2) test_regs[xenos::Register::RB_COLORCONTROL] &= ~8u;
        if (variant >= 1) test_regs[xenos::Register::RB_DEPTHCONTROL] &= ~7u;
        if (variant >= 3) test_regs[xenos::Register::PA_SU_SC_MODE_CNTL] &= ~3u;
        if (variant == 4) test_regs[xenos::Register::RB_SURFACE_INFO] &= ~(3u << 16);
        if (variant == 5) {
          test_regs[xenos::Register::PA_SC_WINDOW_SCISSOR_TL] = 0x80000000u;
          test_regs[xenos::Register::PA_SC_WINDOW_SCISSOR_BR] =
              uint32_t(target.width) | (uint32_t(target.height) << 16);
          test_regs[xenos::Register::PA_SC_SCREEN_SCISSOR_TL] = 0;
          test_regs[xenos::Register::PA_SC_SCREEN_SCISSOR_BR] =
              uint32_t(target.width) | (uint32_t(target.height) << 16);
        }
        auto td = [MTLTextureDescriptor new];
        td.width = target.width;
        td.height = target.height;
        td.pixelFormat = target.pixelFormat;
        td.sampleCount = target.sampleCount;
        td.textureType = target.textureType;
        td.storageMode = MTLStorageModePrivate;
        td.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
        auto scratch = [device newTextureWithDescriptor:td];
        if (!scratch) {
          error = "scene probe scratch allocation failed";
          return false;
        }
        if (!FillRect(device_ptr, queue_ptr, (__bridge void*)scratch,
                      {0, 0, uint32_t(target.width), uint32_t(target.height)}, {0, 0, 0, 0}, false,
                      0, false, 0, error)) {
          return false;
        }
        DrawResult measured;
        std::string test_error;
        bool ok = ExecuteDraw(
            device_ptr, queue_ptr, (__bridge void*)scratch, guest_memory, test_regs,
            c.programs[0]->hash, c.programs[0]->ucode, c.programs[1]->hash, c.programs[1]->ucode,
            resolved, copies, {}, measured, test_error, false, false,
            variant == 0 ? depth_tex_ptr : nullptr, true, render_scale);
        row["controls"].push_back({{"variant", variant},
                                   {"success", ok},
                                   {"error", test_error},
                                   {"samples", measured.passing_samples}});
      }
    }
  }
  std::ofstream log(directory / "scene-probe.jsonl", std::ios::app);
  log << row.dump() << '\n';
  log.close();
  if (!log) {
    error = "scene probe write failed";
    return false;
  }
  return true;
}

bool OracleHarness::WriteDrawValidationEvidence(const std::filesystem::path& draw_dir,
                                                bool undefined, const DrawResult& result,
                                                bool accepted, std::string& error) const {
  std::ofstream validation(draw_dir / "draw-validation.json");
  validation << nlohmann::json(
                    {{"target_initialized_before", !undefined},
                     {"gpu_completed", true},
                     {"changed_pixels", result.changed_pixels},
                     {"passing_samples", result.passing_samples},
                     {"accepted", accepted},
                     {"rule", "initialized attachments may retain identical values; undefined "
                              "attachments must replace every sentinel texel"}})
                    .dump(2);
  validation.close();
  if (!validation) {
    error = "draw validation evidence write failed";
    return false;
  }
  return true;
}

bool OracleHarness::WritePresentEvidence(const std::filesystem::path& dir,
                                         const cosmic::metal::FrontBuffer& front_surface,
                                         const std::vector<uint8_t>& rgba,
                                         bool gpu_resolved_source, std::string& error) const {
  std::filesystem::create_directories(dir);
  std::ofstream raw(dir / "front-buffer.rgba", std::ios::binary);
  raw.write(reinterpret_cast<const char*>(rgba.data()), rgba.size());
  raw.close();
  std::ofstream contract(dir / "contract.json");
  contract << nlohmann::json(
                  {{"virtual_address", front_surface.virtual_address},
                   {"physical_address", front_surface.physical_address},
                   {"width", front_surface.width},
                   {"height", front_surface.height},
                   {"pitch", front_surface.pitch},
                   {"tiled", front_surface.tiled},
                   {"endian", front_surface.endian},
                   {"swizzle", front_surface.swizzle},
                   {"all_texels_written", true},
                   {"source", gpu_resolved_source ? "gpu resolved texture" : "guest physical memory"}})
                  .dump(2);
  contract.close();
  if (!raw || !contract) {
    error = "front buffer evidence write failed";
    return false;
  }
  return true;
}

void OracleHarness::RecordCommandFailure(const std::filesystem::path& directory, uint64_t sequence,
                                         const native_x_renderer::Command& c,
                                         const rex::xenos::RegisterFile& regs,
                                         const uint8_t* guest_memory,
                                         const std::vector<ResolvedTexture>& resolved,
                                         const std::string& error, uint32_t render_scale,
                                         uint32_t draws, uint32_t present_commands,
                                         uint32_t presents, bool retain_all,
                                         std::ofstream* events_stream) const {
  auto unmet = ClassifyCommand(c, regs, guest_memory, resolved);
  if (unmet.empty() && !error.empty()) unmet.push_back(error);
  std::string write_err;
  auto fail_dir = directory / ("draw-" + std::to_string(sequence));
  WriteFailureReceipt(fail_dir, uint32_t(sequence), c, regs, guest_memory, unmet, write_err);
  WriteResultJson(directory, false, error, render_scale, sequence, draws, present_commands,
                  presents, retain_all, unmet);
  if (events_stream && events_stream->is_open()) {
    nlohmann::json event = {{"sequence", sequence},
                            {"synthetic", false},
                            {"type", unsigned(c.type)},
                            {"completed", false},
                            {"error", error},
                            {"unmet_requirements", unmet},
                            {"registers", c.registers}};
    (*events_stream) << event.dump() << '\n';
    events_stream->flush();
  }
}

void OracleHarness::RecordProbeCommand(const std::filesystem::path& directory, uint64_t sequence,
                                       const native_x_renderer::Command& c, bool tiled,
                                       uint32_t width, uint32_t height) const {
  nlohmann::json surfaces = nlohmann::json::array();
  for (const auto& s : c.surfaces) {
    surfaces.push_back({s.surface_info, s.info, s.width, s.height, s.depth});
  }
  std::ofstream(directory / "probe-commands.jsonl", std::ios::app)
      << nlohmann::json({{"sequence", sequence},
                         {"type", unsigned(c.type)},
                         {"surfaces", surfaces},
                         {"arguments", c.r},
                         {"dest_base", c.dest_base},
                         {"source_rect", c.source_rect},
                         {"dest_point", c.dest_point},
                         {"color", c.color},
                         {"tiling", tiled},
                         {"tile_size", {width, height}},
                         {"vs", c.programs[0] ? c.programs[0]->hash : 0},
                         {"ps", c.programs[1] ? c.programs[1]->hash : 0}})
             .dump()
      << '\n';
}

bool OracleHarness::LogOracleCommandEvent(std::ofstream& events_stream, uint64_t seq_written,
                                          const native_x_renderer::Command& c, bool ok,
                                          const std::string& error) const {
  nlohmann::json surfaces = nlohmann::json::array();
  for (const auto& s : c.surfaces) {
    surfaces.push_back({{"object", s.object},
                        {"surface_info", s.surface_info},
                        {"info", s.info},
                        {"width", s.width},
                        {"height", s.height},
                        {"depth", s.depth}});
  }
  nlohmann::json event = {{"sequence", seq_written},
                          {"synthetic", false},
                          {"type", unsigned(c.type)},
                          {"completed", ok},
                          {"error", error},
                          {"registers", c.registers},
                          {"surfaces", surfaces},
                          {"arguments", c.r},
                          {"fetch", c.fetch},
                          {"rect", c.rect},
                          {"source_rect", c.source_rect},
                          {"dest_info", c.dest_info},
                          {"dest_base", c.dest_base},
                          {"dest_pitch", c.dest_pitch},
                          {"has_dest_packet", c.has_dest_packet},
                          {"has_source_rect", c.has_source_rect},
                          {"has_dest_point", c.has_dest_point},
                          {"dest_point", c.dest_point},
                          {"clear_stencil", c.clear_stencil},
                          {"color", c.color},
                          {"depth", c.f1},
                          {"tile_count", c.count},
                          {"tiling_width", c.width},
                          {"tiling_height", c.height}};
  events_stream << event.dump() << '\n';
  events_stream.flush();
  return bool(events_stream);
}

}  // namespace cosmic::metal::oracle
