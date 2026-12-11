#pragma once

#include <array>
#include <cstdint>
#include <filesystem>
#include <fstream>
#include <span>
#include <string>
#include <unordered_map>
#include <vector>

#include "commands.h"
#include "native_metal_classifier.h"
#include "native_metal_color_ops.h"
#include "native_metal_draw.h"
#include "native_metal_edram.h"
#include "native_metal_guest.h"
#include "native_metal_present.h"
#include "native_metal_timing.h"

namespace rex::xenos {
class RegisterFile;
}

namespace cosmic::metal {
class MetalGpuCensus;
}

namespace cosmic::metal::oracle {

struct LightAuditSnapshot {
  uint64_t draws = 0;
  uint64_t stencil_tests = 0;
  uint64_t depth_writes = 0;
  uint64_t groups = 0;
  uint64_t interrupted = 0;
  uint64_t resolves = 0;
  uint64_t reconstructed = 0;
};

struct TimingRecordInput {
  uint32_t render_scale = 1;
  uint64_t frame_index = 0;
  uint64_t last_sequence = 0;
  bool complete = false;
  std::string error;
  double interval_ms = 0.0;
  double outside_total_ms = 0.0;
  double outside_balance_ms = 0.0;
  double outside_residual_ms = 0.0;
  double inter_command_gap_ms = 0.0;
  double post_present_gap_ms = 0.0;
  double last_timing_serialization_ms = 0.0;
  uint64_t notif_calls = 0;
  uint64_t notif_bytes = 0;
  const timing::Frame& frame_timing;
  const GuestFrameStats& live_snapshot;
  const LightAuditSnapshot& light_audit;
  uint64_t edram_skipped_delta = 0;
  uint64_t edram_touched_delta = 0;
  uint64_t edram_skipped_total = 0;
  uint64_t edram_touched_total = 0;
  const std::array<uint64_t, 6>& edram_deltas;
  const std::array<uint64_t, 6>& edram_totals;
  double fence_poll_park_ms = 0.0;
  uint64_t max_async_in_flight = 0;
};

// Encapsulates opt-in oracle verification, diagnostic evidence capture, GPU
// capture lifecycle, and structured JSON/JSONL telemetry formatting outside the
// production GuestExecutor fast path.
class OracleHarness {
 public:
  static constexpr uint32_t kRetainedPerKind = 4;

  SignatureTracker tracker;
  std::unordered_map<unsigned, uint32_t> kind_counts;
  uint64_t pruned_bytes = 0;
  uint64_t pruned_files = 0;
  std::unordered_map<uint64_t, bool> probe_captured;
  uint32_t active_probe_frame = UINT32_MAX;
  bool probe_quad_captured = false;
  uint32_t capture_steady_presents = 0;
  bool capture_open = false;
  bool capture_attempted = false;
  uint64_t census_started_frame = UINT64_MAX;
  uint64_t census_exported_frame = UINT64_MAX;

  bool ProbeFrame(uint32_t present_commands) const noexcept {
    return present_commands == active_probe_frame;
  }

  void AdvanceGpuCapture(const std::filesystem::path& directory, void* device_ptr,
                         void* queue_ptr, uint32_t presents, bool present_ok,
                         uint32_t draws_in_frame);

  void ExportCensusJsonl(const std::filesystem::path& directory, MetalGpuCensus& census);

  void PruneEvidence(const std::filesystem::path& directory,
                     const native_x_renderer::Command& c, uint64_t seq, bool retain_all);

  void WriteResultJson(const std::filesystem::path& directory, bool ok,
                       const std::string& error, uint32_t render_scale,
                       uint64_t sequence, uint32_t draws, uint32_t present_commands,
                       uint32_t presents, bool retain_all,
                       const std::vector<std::string>& unmet = {}) const;

  std::string FormatTimingRecord(const TimingRecordInput& in) const;

  bool CaptureDrawInputEvidence(const std::filesystem::path& directory, uint64_t sequence,
                                const native_x_renderer::Command& c,
                                const rex::xenos::RegisterFile& regs,
                                std::string& error) const;

  bool CaptureProbeGeometry(const std::filesystem::path& directory, uint64_t sequence,
                            const native_x_renderer::Command& c,
                            rex::xenos::RegisterFile& regs, const uint8_t* guest_memory,
                            uint32_t render_scale, std::string& error) const;

  bool ReadbackUniformClearColor(void* device_ptr, void* queue_ptr, void* texture_ptr,
                                 const cosmic::metal::Rect& rect, ClearedEdram& cleared_edram,
                                 const ClearedEdram::Layout& layout,
                                 std::string& error) const;

  bool VerifyAndTransferEdramInheritance(const std::filesystem::path& directory,
                                         uint64_t sequence, void* device_ptr,
                                         void* queue_ptr, void* target_ptr,
                                         uint32_t guest_msaa,
                                         const ClearedEdram::Layout& edram_layout,
                                         uint32_t render_scale,
                                         ClearedEdram& cleared_edram, bool& undefined,
                                         std::string& error) const;

  bool RecordUndefinedTargetSentinel(const std::filesystem::path& directory,
                                     uint64_t sequence, void* device_ptr,
                                     void* queue_ptr, void* target_ptr,
                                     std::string& error) const;

  bool EvaluateSceneProbe(const std::filesystem::path& directory, uint64_t sequence,
                          void* device_ptr, void* queue_ptr, void* target_ptr,
                          void* depth_tex_ptr, const native_x_renderer::Command& c,
                          const rex::xenos::RegisterFile& regs,
                          const uint8_t* guest_memory,
                          const std::vector<ResolvedTexture>& resolved,
                          std::span<const InlineCopy> copies,
                          const DrawResult& result, bool capture,
                          const std::filesystem::path& draw_dir,
                          uint32_t render_scale, std::string& error) const;

  bool WriteDrawValidationEvidence(const std::filesystem::path& draw_dir,
                                   bool undefined, const DrawResult& result,
                                   bool accepted, std::string& error) const;

  bool WritePresentEvidence(const std::filesystem::path& dir,
                            const cosmic::metal::FrontBuffer& front_surface,
                            const std::vector<uint8_t>& rgba, bool gpu_resolved_source,
                            std::string& error) const;

  void RecordCommandFailure(const std::filesystem::path& directory, uint64_t sequence,
                            const native_x_renderer::Command& c,
                            const rex::xenos::RegisterFile& regs,
                            const uint8_t* guest_memory,
                            const std::vector<ResolvedTexture>& resolved,
                            const std::string& error, uint32_t render_scale,
                            uint32_t draws, uint32_t present_commands,
                            uint32_t presents, bool retain_all,
                            std::ofstream* events_stream) const;

  void RecordProbeCommand(const std::filesystem::path& directory, uint64_t sequence,
                          const native_x_renderer::Command& c, bool tiled,
                          uint32_t width, uint32_t height) const;

  bool LogOracleCommandEvent(std::ofstream& events_stream, uint64_t seq_written,
                             const native_x_renderer::Command& c, bool ok,
                             const std::string& error) const;

 private:
  void RemoveFileTracked(const std::filesystem::path& p);
};

}  // namespace cosmic::metal::oracle
