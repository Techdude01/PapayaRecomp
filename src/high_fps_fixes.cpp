// cosmic_destruct - High-FPS (>60 Hz) timing and Havok physics fixes
//
// Hooks guest functions that hard-clamp dt to >= 1/60s (0x82005090 = 0.016666668f):
//   1. sub_82318698 (hkpKeyFrameUtility::applyHardKeyFrame): 6 call sites clamp
//      dt = max(dt, 1/60) before computing inv_dt = 1.0f / dt. At 180 Hz this caps
//      inv_dt at 60 instead of 180, making keyframed Havok bodies (doors, bridges,
//      moving platforms, character controllers) move at 1/3 speed per physics step.
//   2. sub_8219FA78 (camera/controller integrator): clamps dt = max(dt, 1/60) in f31
//      before calling sub_821A5AD0 (lr = 0x8219FAE0), then multiplies angular/linear
//      rates by f31. At 180 Hz this integrates 3x too fast.
//   3. sub_821250A8 & sub_821DDB68 (Candidate #3): instrumented with hit-count probes
//      to confirm empirically whether they are one-shot setup or per-frame steppers.

#include "high_fps_fixes.h"

#include <rex/logging/log_category.h>
#include <rex/ppc/context.h>
#include <rex/ppc/hook.h>

#include <algorithm>
#include <array>
#include <atomic>
#include <cstdint>
#include <cstdlib>
#include <cstring>

namespace cosmic {

namespace {

constexpr float kSixtieth = 1.0f / 60.0f;
constexpr float kMinSafeDt = 1e-4f;

std::atomic<bool> g_enabled{true};
std::atomic<float> g_draw_distance_scale{1.0f};
std::atomic<float> g_max_scaled_far{0.0f};
std::atomic<uint64_t> g_frustum_scaled_calls{0};
std::atomic<uint64_t> g_proj_zfar_raised_calls{0};
std::atomic<bool> g_summary_printed{false};

struct KeyframeSiteStats {
  uint32_t lr;
  const char* name;
  std::atomic<uint64_t> calls{0};
  std::atomic<uint64_t> unclamped{0};
};

std::array<KeyframeSiteStats, 6> g_kf_sites = {{
    {0x82142BF0u, "sub_821421A8"},
    {0x821F4A98u, "sub_821F45C0"},
    {0x821F5E34u, "sub_821F58D8"},
    {0x8220FD68u, "sub_8220F670"},
    {0x82210CE8u, "sub_82210890"},
    {0x821CE918u, "sub_821CE818"},
}};

std::atomic<uint64_t> g_kf_other_calls{0};
std::atomic<uint64_t> g_8219fa78_calls{0};
std::atomic<uint64_t> g_8219fa78_unclamped{0};
std::atomic<uint64_t> g_821250a8_calls{0};
std::atomic<uint64_t> g_821ddb68_calls{0};

struct Sub8219FA78Tls {
  bool active = false;
  float orig_dt = 0.0f;
};

thread_local Sub8219FA78Tls t_8219fa78;

}  // namespace

void SetHighFpsFixesEnabled(bool enabled) {
  g_enabled.store(enabled, std::memory_order_relaxed);
  REXLOG_INFO("[HIGH_FPS_FIX] cosmic.high_fps_fixes={}", enabled);
  static std::atomic<bool> atexit_registered{false};
  if (!atexit_registered.exchange(true, std::memory_order_relaxed)) {
    std::atexit(PrintHighFpsFixesSummary);
  }
}

bool AreHighFpsFixesEnabled() {
  return g_enabled.load(std::memory_order_relaxed);
}

void SetDrawDistanceScale(float scale) {
  const float clamped = std::clamp(scale, 1.0f, 10.0f);
  g_draw_distance_scale.store(clamped, std::memory_order_relaxed);
  REXLOG_INFO("[DRAW_DIST] cosmic.draw_distance_scale={:.2f}", clamped);
}

float GetDrawDistanceScale() {
  return g_draw_distance_scale.load(std::memory_order_relaxed);
}

void PrintHighFpsFixesSummary() {
  if (g_summary_printed.exchange(true, std::memory_order_relaxed)) {
    return;
  }
  REXLOG_INFO("=== High-FPS Fixes Summary (enabled={}) ===", AreHighFpsFixesEnabled());
  for (const auto& site : g_kf_sites) {
    REXLOG_INFO("  applyHardKeyFrame {:12s} (lr=0x{:08X}): calls={} unclamped={}",
                site.name, site.lr, site.calls.load(std::memory_order_relaxed),
                site.unclamped.load(std::memory_order_relaxed));
  }
  REXLOG_INFO("  applyHardKeyFrame <other>                     : calls={}",
              g_kf_other_calls.load(std::memory_order_relaxed));
  REXLOG_INFO("  sub_8219FA78      (dt floor -> sub_821A5AD0)  : calls={} unclamped={}",
              g_8219fa78_calls.load(std::memory_order_relaxed),
              g_8219fa78_unclamped.load(std::memory_order_relaxed));
  REXLOG_INFO("  sub_821250A8      (probe: 0.033f)             : calls={}",
              g_821250a8_calls.load(std::memory_order_relaxed));
  REXLOG_INFO("  sub_821DDB68      (probe: 1/30f)              : calls={}",
              g_821ddb68_calls.load(std::memory_order_relaxed));
  REXLOG_INFO("===============================================");
}

}  // namespace cosmic

// Candidate #1: hkpKeyFrameUtility::applyHardKeyFrame (0x82318698)
REX_EXTERN(__imp__sub_82318698);
REX_HOOK_RAW(sub_82318698) {
  const uint32_t lr = static_cast<uint32_t>(ctx.lr);
  int site_idx = -1;
  float orig_dt = 0.0f;
  switch (lr) {
    case 0x82142BF0u:  // sub_821421A8
      site_idx = 0;
      orig_dt = static_cast<float>(ctx.f29.f64);
      break;
    case 0x821F4A98u:  // sub_821F45C0
      site_idx = 1;
      orig_dt = static_cast<float>(ctx.f31.f64);
      break;
    case 0x821F5E34u:  // sub_821F58D8
      site_idx = 2;
      orig_dt = static_cast<float>(ctx.f30.f64);
      break;
    case 0x8220FD68u:  // sub_8220F670
      site_idx = 3;
      orig_dt = static_cast<float>(ctx.f24.f64);
      break;
    case 0x82210CE8u:  // sub_82210890
      site_idx = 4;
      orig_dt = static_cast<float>(ctx.f26.f64);
      break;
    case 0x821CE918u:  // sub_821CE818
      site_idx = 5;
      orig_dt = static_cast<float>(ctx.f29.f64);
      break;
    default:
      cosmic::g_kf_other_calls.fetch_add(1, std::memory_order_relaxed);
      break;
  }

  if (site_idx >= 0) {
    auto& site = cosmic::g_kf_sites[static_cast<size_t>(site_idx)];
    const uint64_t call_n = site.calls.fetch_add(1, std::memory_order_relaxed);
    const float prev_inv_dt = static_cast<float>(ctx.f1.f64);
    if (call_n == 0) {
      REXLOG_INFO("[HIGH_FPS_FIX] {} (lr=0x{:08X}) first call: orig_dt={:.6f} inv_dt={:.2f}",
                  site.name, lr, orig_dt, prev_inv_dt);
    }
    if (cosmic::g_enabled.load(std::memory_order_relaxed) && orig_dt > 0.0f &&
        orig_dt < cosmic::kSixtieth) {
      const float safe_dt = std::max(orig_dt, cosmic::kMinSafeDt);
      const float fixed_inv_dt = 1.0f / safe_dt;
      ctx.f1.f64 = static_cast<double>(fixed_inv_dt);
      const uint64_t fix_n = site.unclamped.fetch_add(1, std::memory_order_relaxed);
      if (fix_n == 0) {
        REXLOG_INFO(
            "[HIGH_FPS_FIX] {} (lr=0x{:08X}) first active unclamp: orig_dt={:.6f} -> inv_dt={:.2f} "
            "(was {:.2f})",
            site.name, lr, orig_dt, fixed_inv_dt, prev_inv_dt);
      }
    }
  }

  __imp__sub_82318698(ctx, base);
}

// Candidate #2: sub_8219FA78 clamps f31 = max(f1, 1/60) before calling sub_821A5AD0
// (lr = 0x8219FAE0), then multiplies integration rates by f31 (never divides by f31).
REX_EXTERN(__imp__sub_8219FA78);
REX_HOOK_RAW(sub_8219FA78) {
  const uint64_t call_n = cosmic::g_8219fa78_calls.fetch_add(1, std::memory_order_relaxed);
  const float orig_dt = static_cast<float>(ctx.f1.f64);
  if (call_n == 0) {
    REXLOG_INFO("[HIGH_FPS_FIX] sub_8219FA78 first call: orig_dt={:.6f}", orig_dt);
  }
  const auto prev = cosmic::t_8219fa78;
  cosmic::t_8219fa78 = {true, orig_dt};
  __imp__sub_8219FA78(ctx, base);
  cosmic::t_8219fa78 = prev;
}

REX_EXTERN(__imp__sub_821A5AD0);
REX_HOOK_RAW(sub_821A5AD0) {
  const uint32_t lr = static_cast<uint32_t>(ctx.lr);
  __imp__sub_821A5AD0(ctx, base);
  if (lr == 0x8219FAE0u && cosmic::t_8219fa78.active &&
      cosmic::g_enabled.load(std::memory_order_relaxed)) {
    const float orig_dt = cosmic::t_8219fa78.orig_dt;
    if (orig_dt > 0.0f && orig_dt < cosmic::kSixtieth) {
      const float safe_dt = std::max(orig_dt, cosmic::kMinSafeDt);
      const float prev_dt = static_cast<float>(ctx.f31.f64);
      ctx.f31.f64 = static_cast<double>(safe_dt);
      const uint64_t fix_n = cosmic::g_8219fa78_unclamped.fetch_add(1, std::memory_order_relaxed);
      if (fix_n == 0) {
        REXLOG_INFO(
            "[HIGH_FPS_FIX] sub_8219FA78 first active unclamp: orig_dt={:.6f} -> f31={:.6f} "
            "(was {:.6f})",
            orig_dt, safe_dt, prev_dt);
      }
    }
  }
}

// Candidate #3 probes: observe hit counts without mutating behavior.
REX_EXTERN(__imp__sub_821250A8);
REX_HOOK_RAW(sub_821250A8) {
  const uint64_t n = cosmic::g_821250a8_calls.fetch_add(1, std::memory_order_relaxed) + 1;
  if (n == 1 || (n % 1000 == 0)) {
    REXLOG_INFO("[HIGH_FPS_PROBE] sub_821250A8 hit #{} lr=0x{:08X}", n,
                static_cast<uint32_t>(ctx.lr));
  }
  __imp__sub_821250A8(ctx, base);
}

REX_EXTERN(__imp__sub_821DDB68);
REX_HOOK_RAW(sub_821DDB68) {
  const uint64_t n = cosmic::g_821ddb68_calls.fetch_add(1, std::memory_order_relaxed) + 1;
  if (n == 1 || (n % 1000 == 0)) {
    REXLOG_INFO("[HIGH_FPS_PROBE] sub_821DDB68 hit #{} lr=0x{:08X}", n,
                static_cast<uint32_t>(ctx.lr));
  }
  __imp__sub_821DDB68(ctx, base);
}

// Draw distance #1: CPU View-Frustum far plane (Frustum::Build).
// Scales farClip (f1), farHalfW (f2), and farHalfH (f3) equally to preserve
// exact left/right/top/bottom frustum plane angles while pushing only the far plane.
REX_EXTERN(__imp__sub_821A5F40);
REX_HOOK_RAW(sub_821A5F40) {
  const float scale = cosmic::g_draw_distance_scale.load(std::memory_order_relaxed);
  if (scale > 1.0f && ctx.f1.f64 > 0.0) {
    const float orig_far = static_cast<float>(ctx.f1.f64);
    const float new_far = orig_far * scale;
    ctx.f1.f64 = static_cast<double>(new_far);
    ctx.f2.f64 = static_cast<double>(static_cast<float>(ctx.f2.f64) * scale);
    ctx.f3.f64 = static_cast<double>(static_cast<float>(ctx.f3.f64) * scale);
    float prev_max = cosmic::g_max_scaled_far.load(std::memory_order_relaxed);
    while (new_far > prev_max &&
           !cosmic::g_max_scaled_far.compare_exchange_weak(
               prev_max, new_far, std::memory_order_relaxed)) {}
    const uint64_t n = cosmic::g_frustum_scaled_calls.fetch_add(1, std::memory_order_relaxed);
    if (n == 0) {
      REXLOG_INFO("[DRAW_DIST] sub_821A5F40 first active scale: farClip {:.1f} -> {:.1f} ({:.2f}x)",
                  orig_far, new_far, scale);
    }
  }
  __imp__sub_821A5F40(ctx, base);
}

// Draw distance #2: GPU Perspective Projection zFar (Camera::BuildProjectionMatrix).
// Temporarily ensures zFar at *(float*)(cam + 76) covers scaled farClip (capped at 16000
// to preserve 24-bit depth buffer precision), restoring original guest memory right after.
REX_EXTERN(__imp__sub_821A5898);
REX_HOOK_RAW(sub_821A5898) {
  const float scale = cosmic::g_draw_distance_scale.load(std::memory_order_relaxed);
  const uint32_t cam_addr = ctx.r3.u32;
  if (scale > 1.0f && cam_addr != 0 && base != nullptr) {
    uint8_t* zfar_ptr = base + cam_addr + 76u;
    uint32_t raw_be = 0;
    std::memcpy(&raw_be, zfar_ptr, sizeof(raw_be));
    const uint32_t raw_le = __builtin_bswap32(raw_be);
    float orig_zfar = 0.0f;
    std::memcpy(&orig_zfar, &raw_le, sizeof(orig_zfar));
    const float needed = std::min(
        std::max(orig_zfar, cosmic::g_max_scaled_far.load(std::memory_order_relaxed) * 1.1f),
        16000.0f);
    if (orig_zfar > 0.0f && needed > orig_zfar) {
      uint32_t new_le = 0;
      std::memcpy(&new_le, &needed, sizeof(new_le));
      const uint32_t new_be = __builtin_bswap32(new_le);
      std::memcpy(zfar_ptr, &new_be, sizeof(new_be));
      const uint64_t n = cosmic::g_proj_zfar_raised_calls.fetch_add(1, std::memory_order_relaxed);
      if (n == 0) {
        REXLOG_INFO("[DRAW_DIST] sub_821A5898 first zFar raise: {:.1f} -> {:.1f}",
                    orig_zfar, needed);
      }
      __imp__sub_821A5898(ctx, base);
      std::memcpy(zfar_ptr, &raw_be, sizeof(raw_be));
      return;
    }
  }
  __imp__sub_821A5898(ctx, base);
}
