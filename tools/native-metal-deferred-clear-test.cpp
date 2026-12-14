// Offline parity + Frame-4500 simulation test for MetalDeferredClearTracker + ClearedEdram.
#include "native_metal_deferred_clear.h"
#include "native_metal_edram.h"

#include <algorithm>
#include <array>
#include <cstdint>
#include <cstdio>
#include <cstring>
#include <stdexcept>
#include <string>
#include <unordered_map>
#include <vector>

using cosmic::metal::ClearAspectMask;
using cosmic::metal::ClearedEdram;
using cosmic::metal::ClearMaterializeReason;
using cosmic::metal::ConsumedLoadClear;
using cosmic::metal::MetalDeferredClearTracker;
using cosmic::metal::PendingClearEntry;

namespace {

void Check(bool ok, const char* msg) {
  if (!ok) throw std::runtime_error(msg);
}

uint32_t PackRgba8(const std::array<float, 4>& rgba) {
  uint32_t out = 0;
  for (uint32_t i = 0; i < 4; ++i) {
    float clamped = std::clamp(rgba[i], 0.0f, 1.0f);
    uint32_t c = static_cast<uint32_t>(clamped * 255.0f + 0.5f);
    out |= (c & 0xFFu) << (i * 8u);
  }
  return out;
}

struct SimTarget {
  uint32_t id = 0;
  uint32_t width = 0;
  uint32_t height = 0;
  uint32_t edram_base = 0;
  uint32_t pitch = 0;
  uint8_t msaa = 0;
  bool is_depth = false;
  std::vector<uint32_t> color;
  std::vector<float> depth;
  std::vector<uint8_t> stencil;

  void Init(uint32_t tid, uint32_t w, uint32_t h, uint32_t base, uint32_t p, uint8_t m, bool d) {
    id = tid;
    width = w;
    height = h;
    edram_base = base;
    pitch = p;
    msaa = m;
    is_depth = d;
    const size_t n = size_t(w) * h;
    if (d) {
      depth.assign(n, 0.25f);
      stencil.assign(n, 0x5Au);
    } else {
      color.assign(n, 0x12345678u);
    }
  }

  ClearedEdram::Layout Layout() const {
    return {edram_base, pitch, msaa, is_depth};
  }

  uint32_t TileCount() const {
    const uint32_t pt = ((pitch << (msaa >= 2)) + 79u) / 80u;
    const uint32_t ht = ((height << (msaa >= 1)) + 15u) / 16u;
    return pt * ht;
  }
};

struct Rect {
  uint32_t x, y, w, h;
};

struct SimMetrics {
  uint64_t standalone_f_clear = 0;
  uint64_t merged_clears = 0;
  uint64_t resolves = 0;
  uint64_t draws = 0;
};

// Simulates both eager Reference GPU and deferred GPU (Baseline vs Candidate policy).
struct SimGpu {
  bool deferred_mode = false;
  bool candidate_elide = false;
  std::unordered_map<void*, SimTarget> targets;
  ClearedEdram edram;
  MetalDeferredClearTracker tracker;
  std::vector<std::vector<uint32_t>> resolved_rams;
  SimMetrics metrics;

  SimGpu(bool deferred, bool cand) : deferred_mode(deferred), candidate_elide(cand) {
    tracker.SetEnabled(deferred_mode);
    tracker.SetMaterializeCallback(
        [this](const PendingClearEntry& e, ClearMaterializeReason, std::string&) -> bool {
          ApplyMaterialize(e);
          return true;
        });
  }

  SimTarget* AddTarget(uint32_t id, uint32_t w, uint32_t h, uint32_t base, uint32_t pitch,
                       uint8_t msaa, bool is_depth) {
    void* key = reinterpret_cast<void*>(uintptr_t(id));
    auto& t = targets[key];
    t.Init(id, w, h, base, pitch, msaa, is_depth);
    return &t;
  }

  void ApplyFillColor(SimTarget& t, Rect r, const std::array<float, 4>& rgba) {
    const uint32_t packed = PackRgba8(rgba);
    for (uint32_t y = r.y; y < r.y + r.h; ++y) {
      for (uint32_t x = r.x; x < r.x + r.w; ++x) {
        t.color[size_t(y) * t.width + x] = packed;
      }
    }
  }

  void ApplyFillDepthStencil(SimTarget& t, Rect r, bool cd, float d, bool cs, uint8_t s) {
    for (uint32_t y = r.y; y < r.y + r.h; ++y) {
      for (uint32_t x = r.x; x < r.x + r.w; ++x) {
        if (cd) t.depth[size_t(y) * t.width + x] = d;
        if (cs) t.stencil[size_t(y) * t.width + x] = s;
      }
    }
  }

  void ApplyMaterialize(const PendingClearEntry& e) {
    ++metrics.standalone_f_clear;
    auto it = targets.find(e.texture_ptr);
    Check(it != targets.end(), "missing target on materialize");
    SimTarget& t = it->second;
    if (!e.is_depth_stencil && e.color_pending) {
      ApplyFillColor(t, {0, 0, t.width, t.height}, e.color_rgba);
    } else if (e.is_depth_stencil) {
      ApplyFillDepthStencil(t, {0, 0, t.width, t.height},
                            e.depth_pending, e.clear_depth,
                            e.stencil_pending, e.clear_stencil);
    }
  }

  void Clear(SimTarget* color_t, SimTarget* depth_t, Rect r, bool do_c,
             const std::array<float, 4>& rgba, bool do_d, float qz, bool do_s, uint8_t st) {
    std::string err;
    if (do_c && color_t) {
      const bool full = (r.x == 0 && r.y == 0 && r.w == color_t->width && r.h == color_t->height);
      edram.Update(color_t->Layout(), r.x, r.y, r.w, r.h, true, PackRgba8(rgba));
      bool coalesced = false;
      if (deferred_mode && full &&
          tracker.RecordDeferredClearColorPtr(color_t_ptr(color_t), color_t->width, color_t->height,
                                              1u << color_t->msaa, rgba, color_t->edram_base,
                                              color_t->TileCount(), coalesced)) {
      } else {
        if (deferred_mode) tracker.MaterializeTargetPtr(color_t_ptr(color_t), ClearMaterializeReason::kLogicalCrop, err);
        ++metrics.standalone_f_clear;
        ApplyFillColor(*color_t, r, rgba);
      }
    }
    if ((do_d || do_s) && depth_t) {
      const bool full = (r.x == 0 && r.y == 0 && r.w == depth_t->width && r.h == depth_t->height);
      edram.Update(depth_t->Layout(), r.x, r.y, r.w, r.h, false);
      bool coalesced = false;
      if (deferred_mode && full &&
          tracker.RecordDeferredClearDepthStencilPtr(color_t_ptr(depth_t), depth_t->width, depth_t->height,
                                                     1u << depth_t->msaa, do_d, qz, do_s, st,
                                                     depth_t->edram_base, depth_t->TileCount(), coalesced)) {
      } else {
        if (deferred_mode) tracker.MaterializeTargetPtr(color_t_ptr(depth_t), ClearMaterializeReason::kLogicalCrop, err);
        ++metrics.standalone_f_clear;
        ApplyFillDepthStencil(*depth_t, r, do_d, qz, do_s, st);
      }
    }
  }

  void Draw(SimTarget* color_t, SimTarget* depth_t, uint32_t seed) {
    ++metrics.draws;
    ConsumedLoadClear cc{}, dc{};
    if (deferred_mode &&
        tracker.ConsumeForDrawPassPtr(color_t ? color_t_ptr(color_t) : nullptr,
                                      depth_t ? color_t_ptr(depth_t) : nullptr, cc, dc)) {
      ++metrics.merged_clears;
      if (cc.use_clear_color && color_t) {
        ApplyFillColor(*color_t, {0, 0, color_t->width, color_t->height}, cc.color_rgba);
      }
      if ((dc.use_clear_depth || dc.use_clear_stencil) && depth_t) {
        ApplyFillDepthStencil(*depth_t, {0, 0, depth_t->width, depth_t->height},
                              dc.use_clear_depth, dc.clear_depth,
                              dc.use_clear_stencil, dc.clear_stencil);
      }
    }
    if (color_t) {
      // Simulate draw touching pixels deterministically over current attachment state.
      for (size_t i = 0; i < color_t->color.size(); ++i) {
        color_t->color[i] ^= (seed + uint32_t(i * 17u));
      }
      edram.Update(color_t->Layout(), 0, 0, color_t->width, color_t->height, false);
    }
    if (depth_t) {
      for (size_t i = 0; i < depth_t->depth.size(); ++i) {
        depth_t->depth[i] = depth_t->depth[i] * 0.5f + 0.1f * float((seed + i) & 3u);
        depth_t->stencil[i] ^= uint8_t(seed + i);
      }
      edram.Update(depth_t->Layout(), 0, 0, depth_t->width, depth_t->height, false);
    }
  }

  void ResolveColor(SimTarget* src_color, SimTarget* depth_t, Rect r,
                    bool do_color_clear, const std::array<float, 4>& rgba,
                    bool do_depth_clear, float qz, uint8_t stencil_val) {
    ++metrics.resolves;
    std::string err;
    const bool is_full_color =
        !do_color_clear || (r.x == 0 && r.y == 0 && r.w == src_color->width && r.h == src_color->height);
    const bool is_full_depth =
        !do_depth_clear || !depth_t || (r.x == 0 && r.y == 0 && r.w == depth_t->width && r.h == depth_t->height);

    if (deferred_mode) {
      // Must materialize resolve source before reading it (unless candidate proves uniform EDRAM skip,
      // here we always preserve resolve_tex read correctness).
      tracker.MaterializeTargetPtr(color_t_ptr(src_color), ClearMaterializeReason::kResolve, err);
      if (!candidate_elide) {
        tracker.MaterializeEdramRange(src_color->edram_base, src_color->TileCount(),
                                      ClearMaterializeReason::kResolve, err);
        if (do_depth_clear && depth_t) {
          tracker.MaterializeTargetPtr(color_t_ptr(depth_t), ClearMaterializeReason::kResolve, err);
        }
      } else {
        // Candidate policy:
        // - ResolveColor only reads src_color (already materialized above).
        // - If depth_t will NOT be 100% overwritten (partial depth clear), materialize prior depth/stencil clears.
        // - If depth_t WILL be 100% overwritten (is_full_depth clears BOTH depth and stencil), discard pending clear.
        if (do_depth_clear && depth_t) {
          if (!is_full_depth) {
            tracker.MaterializeTargetPtr(color_t_ptr(depth_t), ClearMaterializeReason::kResolve, err);
          } else {
            tracker.DiscardPendingClearPtr(color_t_ptr(depth_t), ClearAspectMask::kDepthStencil);
          }
        }
      }
    }

    // Copy resolve rect to guest RAM.
    std::vector<uint32_t> out(size_t(r.w) * r.h);
    for (uint32_t y = 0; y < r.h; ++y) {
      for (uint32_t x = 0; x < r.w; ++x) {
        out[size_t(y) * r.w + x] = src_color->color[size_t(r.y + y) * src_color->width + (r.x + x)];
      }
    }
    resolved_rams.push_back(std::move(out));

    // Post-resolve clears
    if (do_color_clear) {
      edram.Update(src_color->Layout(), r.x, r.y, r.w, r.h, true, PackRgba8(rgba));
      bool coalesced = false;
      if (deferred_mode && is_full_color &&
          tracker.RecordDeferredClearColorPtr(color_t_ptr(src_color), src_color->width, src_color->height,
                                              1u << src_color->msaa, rgba, src_color->edram_base,
                                              src_color->TileCount(), coalesced)) {
      } else {
        if (deferred_mode) tracker.MaterializeTargetPtr(color_t_ptr(src_color), ClearMaterializeReason::kLogicalCrop, err);
        ++metrics.standalone_f_clear;
        ApplyFillColor(*src_color, r, rgba);
      }
    }
    if (do_depth_clear && depth_t) {
      edram.Update(depth_t->Layout(), r.x, r.y, r.w, r.h, false);
      bool coalesced = false;
      if (deferred_mode && is_full_depth &&
          tracker.RecordDeferredClearDepthStencilPtr(color_t_ptr(depth_t), depth_t->width, depth_t->height,
                                                     1u << depth_t->msaa, true, qz, true, stencil_val,
                                                     depth_t->edram_base, depth_t->TileCount(), coalesced)) {
      } else {
        if (deferred_mode) tracker.MaterializeTargetPtr(color_t_ptr(depth_t), ClearMaterializeReason::kLogicalCrop, err);
        ++metrics.standalone_f_clear;
        ApplyFillDepthStencil(*depth_t, r, true, qz, true, stencil_val);
      }
    }
  }

  void FinishFrame() {
    std::string err;
    if (deferred_mode) tracker.MaterializeAll(ClearMaterializeReason::kPresentation, err);
  }

  static void* color_t_ptr(SimTarget* t) { return reinterpret_cast<void*>(uintptr_t(t->id)); }
};

void AssertGpuMatch(const SimGpu& ref, const SimGpu& test, const char* label) {
  Check(ref.resolved_rams == test.resolved_rams,
        (std::string(label) + ": resolved guest RAM mismatch").c_str());
  Check(ref.targets.size() == test.targets.size(),
        (std::string(label) + ": target count mismatch").c_str());
  for (const auto& [k, rt] : ref.targets) {
    const auto it = test.targets.find(k);
    Check(it != test.targets.end(), (std::string(label) + ": missing target").c_str());
    Check(rt.color == it->second.color, (std::string(label) + ": color pixels mismatch").c_str());
    Check(rt.depth == it->second.depth, (std::string(label) + ": depth pixels mismatch").c_str());
    Check(rt.stencil == it->second.stencil, (std::string(label) + ": stencil pixels mismatch").c_str());
  }
}

void RunTest1_FullDepthClearOnResolve() {
  SimGpu ref(false, false), base(true, false), cand(true, true);
  for (SimGpu* g : {&ref, &base, &cand}) {
    auto* c = g->AddTarget(1, 160, 90, 0, 160, 0, false);
    auto* d = g->AddTarget(2, 160, 90, 512, 160, 0, true);
    g->Clear(nullptr, d, {0, 0, 160, 90}, false, {}, true, 0.5f, true, 0x11u);
    g->Draw(c, nullptr, 1);
    g->ResolveColor(c, d, {0, 0, 160, 90}, true, {0.2f, 0.4f, 0.6f, 1.0f}, true, 1.0f, 0x00u);
    g->Draw(c, d, 2);
    g->FinishFrame();
  }
  AssertGpuMatch(ref, base, "T1_base");
  AssertGpuMatch(ref, cand, "T1_cand");
  Check(base.metrics.standalone_f_clear == 1 && cand.metrics.standalone_f_clear == 0,
        "T1: expected candidate to elide standalone depth f_clear before ResolveColor");
}

void RunTest2_PartialDepthClearOnResolve() {
  SimGpu ref(false, false), base(true, false), cand(true, true);
  for (SimGpu* g : {&ref, &base, &cand}) {
    auto* c = g->AddTarget(1, 160, 90, 0, 160, 0, false);
    auto* d = g->AddTarget(2, 160, 90, 512, 160, 0, true);
    g->Clear(nullptr, d, {0, 0, 160, 90}, false, {}, true, 0.75f, true, 0x33u);
    g->Draw(c, nullptr, 5);
    g->ResolveColor(c, d, {16, 16, 64, 48}, false, {}, true, 1.0f, 0x00u);
    g->FinishFrame();
  }
  AssertGpuMatch(ref, base, "T2_base");
  AssertGpuMatch(ref, cand, "T2_cand");
}

void RunTest3_PendingColorClearOnResolveSource() {
  SimGpu ref(false, false), base(true, false), cand(true, true);
  for (SimGpu* g : {&ref, &base, &cand}) {
    auto* c = g->AddTarget(1, 160, 90, 0, 160, 0, false);
    g->Clear(c, nullptr, {0, 0, 160, 90}, true, {0.9f, 0.1f, 0.3f, 1.0f}, false, 0.0f, false, 0);
    g->ResolveColor(c, nullptr, {0, 0, 160, 90}, false, {}, false, 0.0f, 0);
    g->FinishFrame();
  }
  AssertGpuMatch(ref, base, "T3_base");
  AssertGpuMatch(ref, cand, "T3_cand");
}

void RunTest4_AliasedEdramTargets() {
  SimGpu ref(false, false), base(true, false), cand(true, true);
  for (SimGpu* g : {&ref, &base, &cand}) {
    auto* main_c = g->AddTarget(1, 160, 90, 0, 160, 0, false);
    auto* tile_c = g->AddTarget(2, 160, 48, 0, 160, 0, false);  // shares EDRAM base 0
    g->Draw(main_c, nullptr, 10);
    g->Clear(tile_c, nullptr, {0, 0, 160, 48}, true, {0.1f, 0.2f, 0.3f, 1.0f}, false, 0.0f, false, 0);
    // Resolve main_c while tile_c has a pending clear on overlapping EDRAM range.
    g->ResolveColor(main_c, nullptr, {0, 0, 160, 90}, true, {0, 0, 0, 1}, false, 0.0f, 0);
    g->Draw(tile_c, nullptr, 11);
    g->FinishFrame();
  }
  AssertGpuMatch(ref, base, "T4_base");
  AssertGpuMatch(ref, cand, "T4_cand");
  Check(base.metrics.standalone_f_clear > cand.metrics.standalone_f_clear,
        "T4: expected candidate to avoid forcing EDRAM-aliased target materialize before draw");
}

void RunTest5_Frame4500WorkloadReplay(SimMetrics& out_base, SimMetrics& out_cand) {
  SimGpu ref(false, false), base(true, false), cand(true, true);
  for (SimGpu* g : {&ref, &base, &cand}) {
    auto* shadow_d = g->AddTarget(1, 128, 128, 0, 160, 0, true);
    auto* main_c = g->AddTarget(2, 160, 90, 0, 160, 0, false);
    auto* main_d = g->AddTarget(3, 160, 90, 512, 160, 0, true);
    auto* half_c = g->AddTarget(4, 80, 48, 0, 80, 0, false);
    auto* bloom_c = g->AddTarget(5, 40, 24, 256, 80, 0, false);

    // 2 shadow passes (clear + draw + resolve + post-resolve clear)
    for (int s = 0; s < 2; ++s) {
      g->Clear(nullptr, shadow_d, {0, 0, 128, 128}, false, {}, true, 1.0f, true, 0);
      g->Draw(nullptr, shadow_d, uint32_t(100 + s));
    }
    // Deferred depth+color clear on main, then predication-style resolve with color+depth clear
    g->Clear(main_c, main_d, {0, 0, 160, 90}, true, {0, 0, 0, 1}, true, 1.0f, true, 0);
    g->Draw(main_c, main_d, 200);
    for (int t = 0; t < 4; ++t) {
      // Simulate tiled resolves clearing pending depth/color while aliased half_c also holds deferred clear.
      g->Clear(half_c, nullptr, {0, 0, 80, 48}, true, {0, 0, 0, 0}, false, 0, false, 0);
      g->ResolveColor(main_c, main_d, {0, 0, 160, 90}, true, {0, 0, 0, 1}, true, 1.0f, 0);
      g->Draw(main_c, main_d, uint32_t(300 + t));
    }
    // Half-res light & bloom resolves (indices 13..21 pattern)
    g->Draw(half_c, main_d, 400);
    for (int p = 0; p < 8; ++p) {
      g->Draw(bloom_c, nullptr, uint32_t(500 + p));
      g->ResolveColor(bloom_c, nullptr, {0, 0, 40, 24}, true, {0, 0, 0, 0}, false, 0, 0);
    }
    g->ResolveColor(main_c, main_d, {0, 0, 160, 90}, false, {}, false, 0, 0);
    g->FinishFrame();
  }
  AssertGpuMatch(ref, base, "T5_base");
  AssertGpuMatch(ref, cand, "T5_cand");
  out_base = base.metrics;
  out_cand = cand.metrics;
}

void RunTest6_DepthOnlyClearMustPreserveStencil() {
  SimGpu ref(false, false), cand(true, true);
  for (SimGpu* g : {&ref, &cand}) {
    auto* d = g->AddTarget(2, 80, 48, 512, 80, 0, true);
    g->Clear(nullptr, d, {0, 0, 80, 48}, false, {}, true, 0.5f, true, 0xAAu);
    // Clear ONLY depth (stencil NOT cleared) -> candidate discards ONLY kDepth; kStencil merges into next draw.
    g->tracker.DiscardPendingClearPtr(SimGpu::color_t_ptr(d), ClearAspectMask::kDepth);
    g->ApplyFillDepthStencil(*d, {0, 0, 80, 48}, true, 1.0f, false, 0);
    g->Draw(nullptr, d, 77);
    g->FinishFrame();
  }
  AssertGpuMatch(ref, cand, "T6_cand");
}

}  // namespace

int main() try {
  RunTest1_FullDepthClearOnResolve();
  RunTest2_PartialDepthClearOnResolve();
  RunTest3_PendingColorClearOnResolveSource();
  RunTest4_AliasedEdramTargets();
  SimMetrics m_base{}, m_cand{};
  RunTest5_Frame4500WorkloadReplay(m_base, m_cand);
  RunTest6_DepthOnlyClearMustPreserveStencil();

  std::printf("DeferredClear parity: PASSED all 6 reference/alias/safety suites.\n");
  std::printf("Frame-4500 replay standalone_f_clear: baseline=%llu -> candidate=%llu (-%llu passes)\n",
              (unsigned long long)m_base.standalone_f_clear,
              (unsigned long long)m_cand.standalone_f_clear,
              (unsigned long long)(m_base.standalone_f_clear - m_cand.standalone_f_clear));
  return 0;
} catch (const std::exception& exc) {
  std::fprintf(stderr, "FAILED: %s\n", exc.what());
  return 1;
}
