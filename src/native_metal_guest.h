#pragma once
#include <atomic>
#include <filesystem>
#include <memory>
#include <string>
#include <cstdint>
#include <functional>
#include <span>
namespace native_x_renderer { struct Command; struct GuestSurface; }
namespace cosmic::metal {
class MetalGpuCensus;
struct FrontBuffer;
struct ResolvedTexture;
struct TemporalInputs;
struct GuestFrameStats {
  // Display truth, pushed from the backend's presentedTime metrics. HUD and
  // window readouts use these so the in-game number matches the window.
  double frame_time_ms = 0.0;
  double fps = 0.0;
  uint64_t frame_count = 0;
  uint64_t coalesced_count = 0;
  double displayed_interval_ms = 0.0;
  // Guest submit cadence (Present call spacing), over a sliding interval
  // window. Diagnostic only: this is not what the display shows.
  double submit_frame_time_ms = 0.0;
  double submit_fps = 0.0;
  uint64_t submit_count = 0;
};
// Authentic captured commands only. Deliberately separate from ClearPresent.
class GuestExecutor {
 public:
  GuestExecutor();
  ~GuestExecutor();
  bool Initialize(void* borrowed_device, void* borrowed_queue,
                  const std::filesystem::path&, std::string&);
  // Borrowed guest physical memory base; required for live draws.
  void SetGuestMemory(const uint8_t* physical_base);
  using GuestWriter = std::function<bool(uint32_t, std::span<const uint8_t>, std::string&)>;
  void SetGuestWriter(GuestWriter writer);
  using DirectWriter = std::function<bool(uint32_t address, uint32_t word)>;
  void SetGuestDirectWriter(DirectWriter writer);
  struct SyncAction {
    enum class Kind : uint8_t { kWrite32, kInterrupt, kWaitMem };
    Kind kind = Kind::kWrite32;
    uint32_t a = 0;
    uint32_t b = 0;
    uint32_t c = 0;
    uint32_t d = 0;
  };
  using GpuInterruptDispatcher = std::function<void(std::vector<SyncAction>)>;
  void SetGpuInterruptDispatcher(GpuInterruptDispatcher dispatcher);
  void SetVblankCounterSource(const std::atomic<uint32_t>* counter);
  using AddressTranslator = std::function<uint32_t(uint32_t)>;
  using Presenter = std::function<bool(const FrontBuffer&, std::span<const uint8_t>,
                                       void* front_texture,
                                       const std::filesystem::path&, bool& displayed, std::string&)>;
  void SetPresenter(AddressTranslator translator, Presenter presenter);
  // Bounded by default: bulky per-command dumps are retained for the first
  // kRetainedPerKind commands of each kind, any Present with a window capture,
  // and the failing command (pruning happens only after success). Small JSON,
  // draw inputs and the command log are always kept. true keeps everything.
  void SetRetainAllEvidence(bool retain_all);
  void SetFastPath(bool fast_path);
  // Fixed at startup before any command. Guest memory stays at guest resolution.
  bool SetRenderScale(uint32_t scale,std::string& error);
  uint32_t GetRenderScale() const;
  std::vector<uint32_t> GetShaderReplayScales() const;
  void SetDeferColorResolve(bool defer);
  void SetGpuCensusEnabled(bool enabled);
  bool IsGpuCensusEnabled() const;
  void SetDeferFullClears(bool defer);
  bool IsDeferFullClearsEnabled() const;
  void SetResidencyDedupEnabled(bool enabled);
  bool IsResidencyDedupEnabled() const;
  void SetDirectSingleColorResolve(bool enabled);
  std::shared_ptr<MetalGpuCensus> GetCensus() const;
  void InvalidateRange(uint32_t address, uint32_t size);
  using CpuWriteWatch = std::function<void(uint32_t,uint32_t)>;
  // Coverage requires notifications for every writer, including host physical
  // and GPU writes. The SDK's one-shot guest alias watch alone is insufficient.
  using CpuWriteCoverage = std::function<bool(uint32_t,uint32_t)>;
  void SetCpuWriteWatch(CpuWriteWatch arm, CpuWriteCoverage covers_all_writes = {});
  // Safe from the SDK physical-memory invalidation callback; applied on the
  // executor thread before its next command. Does not touch Metal or vectors.
  void NotifyCpuWrite(uint32_t address,uint32_t size);
  uint64_t GetQueryResult(uint32_t address) const;
  void* GetExistingTexture(const native_x_renderer::GuestSurface& s) const;
  // Borrowed producer metadata; pointer valid until the next Execute call.
  const ResolvedTexture* GetResolvedTexture(uint32_t address,uint32_t format) const;
  // Explicit CPU observation boundary for offline diagnostics, never per draw.
  bool Synchronize(std::string& error);
  GuestFrameStats GetFrameStats() const;
  // Display truth from the backend's presentedTime metrics. Safe to call from
  // the presenter thread; the HUD reads it via GetFrameStats.
  void SetDisplayStats(double fps, double frame_time_ms, uint64_t frame_count,
                       uint64_t coalesced_count, double last_interval_ms);
  bool Execute(const native_x_renderer::Command&, std::string&);
  void FlushPendingRetirementsIfIdle();
  bool GetTemporalInputs(TemporalInputs& out) const;
  bool LastFrameWasFmv() const;
 private:
  struct Impl;
  std::unique_ptr<Impl> impl_;
};
}
