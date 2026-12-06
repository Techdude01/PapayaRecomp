#include "launcher_webview.h"
#include "launcher_platform.h"
#import <AppKit/AppKit.h>
#import <WebKit/WebKit.h>
#include <nlohmann/json.hpp>
#include <algorithm>
#include <chrono>
#include <unordered_set>

namespace cosmic::launcher {
using namespace settings;

namespace {

std::string ResolutionToStr(RenderResolution r) {
  switch (r) {
    case RenderResolution::Native720: return "720p";
    case RenderResolution::Native1080: return "1080p";
    case RenderResolution::Native1440: return "1440p";
    case RenderResolution::Native4K: return "4K";
    case RenderResolution::Automatic: return "auto";
  }
  return "1440p";
}

int RateToInt(FrameRateMode m) {
  switch (m) {
    case FrameRateMode::Fps30: return 30;
    case FrameRateMode::Fps60: return 60;
    case FrameRateMode::Fps120: return 120;
    case FrameRateMode::Fps180: return 180;
    case FrameRateMode::Uncapped240: return 240;
  }
  return 180;
}

std::string MsaaToStr(MetalMsaa m) {
  switch (m) {
    case MetalMsaa::Auto: return "Auto";
    case MetalMsaa::Msaa1x: return "1x";
    case MetalMsaa::Msaa2x: return "2x";
    case MetalMsaa::Msaa4x: return "4x";
  }
  return "Auto";
}

std::string MetalAaToStr(const Values& d) {
  if (d.metal_fxaa) return "FXAA";
  if (d.metal_msaa == MetalMsaa::Msaa1x) return "Off";
  if (d.metal_msaa == MetalMsaa::Msaa4x) return "4x MSAA";
  if (d.metal_msaa == MetalMsaa::Auto && d.metal_fx) return "Off";
  return "2x MSAA";
}

std::string ShadowScaleToStr(MetalShadowScale s) {
  switch (s) {
    case MetalShadowScale::Auto: return "Auto";
    case MetalShadowScale::Scale1x: return "1x";
    case MetalShadowScale::Scale2x: return "2x";
    case MetalShadowScale::Scale3x: return "3x";
  }
  return "Auto";
}

std::string AaToStr(Antialiasing a) {
  switch (a) {
    case Antialiasing::Off: return "Off";
    case Antialiasing::Fxaa: return "FXAA";
    case Antialiasing::Smaa: return "SMAA";
  }
  return "FXAA";
}

struct HdUiState {
  int installed_count = 0;
  int ready_count = 0;
  bool running = false;
  int done = 0;
  int total = 0;
  std::string message;
};

std::filesystem::path EffectiveHdPackDir(const Values& d,
                                         const std::optional<MultiGameConfig>& mg = std::nullopt) {
  if (!d.hd_texture_pack_dir.empty()) return std::filesystem::path(d.hd_texture_pack_dir);
  if (mg && mg->default_hd_pack_dir) return mg->default_hd_pack_dir(mg->selected_id);
  return DefaultHdTexturePackDir();
}

std::filesystem::path EffectiveHdDumpDir(const std::optional<MultiGameConfig>& mg = std::nullopt) {
  if (mg && mg->default_hd_dump_dir) return mg->default_hd_dump_dir(mg->selected_id);
  return DefaultHdTextureDumpDir();
}

void ScanHdTextureCounts(const std::filesystem::path& pack_dir,
                         const std::filesystem::path& dump_dir,
                         int& installed_count,
                         int& ready_count) {
  installed_count = 0;
  ready_count = 0;
  std::unordered_set<std::string> installed_stems;
  std::error_code ec;
  if (!pack_dir.empty() && std::filesystem::is_directory(pack_dir, ec)) {
    for (const auto& entry : std::filesystem::directory_iterator(pack_dir, ec)) {
      if (ec) break;
      if (entry.is_regular_file(ec) && entry.path().extension() == ".dds") {
        ++installed_count;
        installed_stems.insert(entry.path().stem().string());
      }
    }
  }
  ec.clear();
  if (!dump_dir.empty() && std::filesystem::is_directory(dump_dir, ec)) {
    for (const auto& entry : std::filesystem::directory_iterator(dump_dir, ec)) {
      if (ec) break;
      if (entry.is_regular_file(ec) && entry.path().extension() == ".png") {
        if (installed_stems.find(entry.path().stem().string()) == installed_stems.end()) {
          ++ready_count;
        }
      }
    }
  }
}

std::string BuildStateJson(Model& model, const HdUiState& hd,
                           const std::optional<MultiGameConfig>& mg = std::nullopt) {
  const auto& d = model.Draft();
  const auto pack_dir = EffectiveHdPackDir(d, mg);
  nlohmann::json games_json = nlohmann::json::array();
  std::string brand_name = "COSMICR";
  std::string brand_sub = "ULTIMATE ALIEN";
  std::string title_id = "445007F7";
  std::string selected_game_id;
  std::string selected_game_title;
  if (mg) {
    brand_name = mg->brand_name;
    brand_sub = mg->brand_sub;
    selected_game_id = mg->selected_id;
    for (const auto& g : mg->games) {
      if (g.id == mg->selected_id) {
        title_id = g.title_id;
        selected_game_title = g.title;
      }
      games_json.push_back({
          {"id", g.id},
          {"title", g.title},
          {"subtitle", g.subtitle},
          {"titleId", g.title_id},
          {"available", g.available},
      });
    }
  }
  nlohmann::json j = {
      {"brandName", brand_name},
      {"brandSub", brand_sub},
      {"titleId", title_id},
      {"games", games_json},
      {"selectedGameId", selected_game_id},
      {"selectedGameTitle", selected_game_title},
      {"backend", d.graphics_backend == GraphicsBackend::Metal ? "Metal" : "Vulkan"},
      {"res", ResolutionToStr(d.render_resolution)},
      {"fps", std::to_string(RateToInt(d.frame_rate_mode))},
      {"msaa", MsaaToStr(d.metal_msaa)},
      {"metalAa", MetalAaToStr(d)},
      {"metalFxaa", d.metal_fxaa},
      {"shadowScale", ShadowScaleToStr(d.metal_shadow_scale)},
      {"anisotropy", d.metal_anisotropy},
      {"casSharpness", d.metal_cas_sharpness},
      {"metalfx", d.metal_fx},
      {"metalfxTemporal", d.metal_fx_temporal},
      {"metalHalfResLights", d.metal_half_res_lights},
      {"metalStandalone", d.metal_standalone},
      {"aa", AaToStr(d.antialiasing)},
      {"fullscreen", d.fullscreen},
      {"vsync", d.vsync},
      {"hud", d.metal_hud},
      {"mute", d.audio_mute},
      {"hdTextures", d.hd_textures},
      {"hdTextureDump", d.hd_texture_dump},
      {"hdPackDir", pack_dir.string()},
      {"keyboardMouse", d.keyboard_mouse},
      {"mouseCamera", d.mouse_camera},
      {"mouseSensitivity", d.mouse_sensitivity},
      {"hdInstalledCount", hd.installed_count},
      {"hdReadyToUpscaleCount", hd.ready_count},
      {"hdGenRunning", hd.running},
      {"hdGenDone", hd.done},
      {"hdGenTotal", hd.total},
      {"hdGenMessage", hd.message},
      {"gameRoot", model.GameRoot().string()},
      {"verified", model.Verified()},
      {"busy", model.Busy()},
      {"canPlay", model.CanPlay()},
      {"unsaved", model.UnsavedChanges()},
      {"message", model.Message()},
      {"error", model.Error()},
      {"locked", {
          {"backend", model.Locked(Field::GraphicsBackend)},
          {"res", model.Locked(Field::RenderResolution)},
          {"fps", model.Locked(Field::FrameRateMode)},
          {"msaa", model.Locked(Field::MetalMsaa)},
          {"metalFxaa", model.Locked(Field::MetalFxaa)},
          {"shadowScale", model.Locked(Field::MetalShadowScale)},
          {"anisotropy", model.Locked(Field::MetalAnisotropy)},
          {"casSharpness", model.Locked(Field::MetalCasSharpness)},
          {"metalfx", model.Locked(Field::MetalFx)},
          {"metalfxTemporal", model.Locked(Field::MetalFxTemporal)},
          {"metalHalfResLights", model.Locked(Field::MetalHalfResLights)},
          {"metalStandalone", model.Locked(Field::MetalStandalone)},
          {"aa", model.Locked(Field::Antialiasing)},
          {"fullscreen", model.Locked(Field::Fullscreen)},
          {"vsync", model.Locked(Field::Vsync)},
          {"hud", model.Locked(Field::MetalHud)},
          {"mute", model.Locked(Field::AudioMute)},
          {"hdTextures", model.Locked(Field::HdTextures)},
          {"hdTextureDump", model.Locked(Field::HdTextureDump)},
          {"hdPackDir", model.Locked(Field::HdTexturePackDir)},
          {"keyboardMouse", model.Locked(Field::KeyboardMouse)},
          {"mouseCamera", model.Locked(Field::MouseCamera)},
          {"mouseSensitivity", model.Locked(Field::MouseSensitivity)},
          {"gameRoot", model.Locked(Field::GameDataRoot)},
      }},
  };
  return j.dump();
}

static NSString* const kLauncherHtml = @R"HTML(<!DOCTYPE html>
<html lang="en">
<head>
<meta charset="UTF-8" />
<meta name="viewport" content="width=device-width, initial-scale=1.0" />
<style>
  :root {
    --win-bg: #111312;
    --sidebar-bg: #0c0e0d;
    --card-bg: #161917;
    --card-border: rgba(255, 255, 255, 0.08);
    --divider: rgba(255, 255, 255, 0.07);
    --text: #eef2ef;
    --muted: #8b948d;
    --accent: #2ee636;
    --accent-dim: rgba(46, 230, 54, 0.45);
    --accent-soft: rgba(46, 230, 54, 0.10);
    --warn: #f59e0b;
    --err: #ef4444;
    --radius: 10px;
    --font-ui: -apple-system, BlinkMacSystemFont, "SF Pro Text", sans-serif;
    --font-head: -apple-system, BlinkMacSystemFont, "SF Pro Display", sans-serif;
  }
  * { box-sizing: border-box; margin: 0; padding: 0; user-select: none; -webkit-user-select: none; }
  html, body {
    width: 100%; height: 100%; overflow: hidden;
    font-family: var(--font-ui);
    background: var(--win-bg);
    color: var(--text);
    -webkit-font-smoothing: antialiased;
  }
  button { font: inherit; color: inherit; background: none; border: none; }
  button:focus-visible { outline: 2px solid var(--accent); outline-offset: 2px; }
  .app { display: flex; width: 100%; height: 100%; }

  /* Full-height macOS Sidebar */
  .sidebar {
    width: 224px; flex-shrink: 0; position: relative;
    background: var(--sidebar-bg);
    border-right: 1px solid var(--divider);
    padding: 46px 14px 16px;
    display: flex; flex-direction: column;
  }
  .sidebar-drag {
    position: absolute; top: 0; left: 0; right: 0; height: 40px;
    -webkit-app-region: drag;
  }
  .brand-box {
    display: flex; align-items: center; gap: 11px;
    padding: 4px 6px 18px;
    border-bottom: 1px solid var(--divider);
    margin-bottom: 14px;
  }
  .omni-badge { width: 38px; height: 38px; flex-shrink: 0; }
  .brand-name {
    font-family: var(--font-head);
    font-size: 17px; font-weight: 700; letter-spacing: 0.06em; text-transform: uppercase;
    color: var(--text); line-height: 1.1;
  }
  .brand-sub {
    font-size: 10px; font-weight: 600; letter-spacing: 0.10em; text-transform: uppercase;
    color: var(--accent); margin-top: 3px;
  }

  .nav-list { display: flex; flex-direction: column; gap: 4px; }
  .nav-btn {
    position: relative; width: 100%; text-align: left;
    padding: 9px 11px 9px 14px;
    border-radius: var(--radius);
    font-size: 12px; font-weight: 600; letter-spacing: 0.03em;
    color: var(--muted); cursor: pointer;
    border: 1px solid transparent;
    display: flex; align-items: center; justify-content: space-between;
    transition: background 0.14s, color 0.14s;
  }
  .nav-btn:hover { background: rgba(255,255,255,0.04); color: var(--text); }
  .nav-btn.active {
    background: var(--accent-soft);
    border-color: rgba(46,230,54,0.22);
    color: var(--accent);
  }
  .nav-btn.active::before {
    content: ""; position: absolute; left: 0; top: 8px; bottom: 8px; width: 3px;
    background: var(--accent); border-radius: 0 2px 2px 0;
  }

  .status-card {
    margin-top: auto;
    background: var(--card-bg);
    border: 1px solid var(--card-border);
    border-radius: var(--radius);
    padding: 12px;
  }
  .status-head {
    display: flex; align-items: center; gap: 7px;
    font-size: 11px; font-weight: 600; letter-spacing: 0.06em; text-transform: uppercase;
  }
  .status-led { width: 7px; height: 7px; border-radius: 50%; flex-shrink: 0; }
  .led-ok { background: var(--accent); }
  .led-warn { background: var(--warn); }
  .led-err { background: var(--err); }
  .status-meta { font-size: 11px; color: var(--muted); margin-top: 6px; line-height: 1.5; font-variant-numeric: tabular-nums; }

  /* Right Main Pane */
  .main { flex: 1; display: flex; flex-direction: column; min-width: 0; }
  .main-topbar {
    height: 38px; flex-shrink: 0;
    border-bottom: 1px solid var(--divider);
    display: flex; align-items: center; justify-content: space-between;
    padding: 0 24px;
    -webkit-app-region: drag;
  }
  .tb-title {
    font-size: 11px; font-weight: 600; letter-spacing: 0.08em;
    text-transform: uppercase; color: var(--muted);
  }
  .content { padding: 18px 24px 20px; flex: 1; overflow-y: auto; }
  .pane-header { display: flex; align-items: center; justify-content: space-between; margin-bottom: 9px; }
  .pane-title {
    font-size: 11px; font-weight: 600; letter-spacing: 0.08em; text-transform: uppercase;
    color: var(--muted);
  }

  /* Presets */
  .presets { display: flex; gap: 10px; margin-bottom: 18px; }
  .preset {
    flex: 1; text-align: left;
    background: var(--card-bg);
    border: 1px solid var(--card-border);
    border-radius: var(--radius);
    padding: 11px 13px;
    cursor: pointer;
    transition: border-color 0.14s, background 0.14s;
  }
  .preset:hover { border-color: rgba(255,255,255,0.18); }
  .preset.active {
    background: linear-gradient(180deg, var(--accent-soft), var(--card-bg));
    border-color: var(--accent);
  }
  .preset-name {
    display: inline-flex; align-items: center; gap: 6px;
    font-size: 12px; font-weight: 600; letter-spacing: 0.02em;
    color: var(--text); font-variant-numeric: tabular-nums;
  }
  .preset.active .preset-name { color: var(--accent); }
  .preset-desc { font-size: 11px; color: var(--muted); margin-top: 4px; line-height: 1.35; }

  /* Cards */
  .card {
    background: var(--card-bg);
    border: 1px solid var(--card-border);
    border-radius: var(--radius);
    padding: 10px 16px;
    margin-bottom: 14px;
  }
  .row {
    display: flex; align-items: center; justify-content: space-between;
    padding: 9px 0; border-bottom: 1px solid rgba(255,255,255,0.05); gap: 16px;
  }
  .row:first-child { padding-top: 2px; }
  .row:last-child { border-bottom: none; padding-bottom: 2px; }
  .row-title { font-size: 13px; font-weight: 500; color: var(--text); }
  .row-sub { font-size: 11px; color: var(--muted); margin-top: 2px; }
  .path-text {
    font-size: 12px; color: var(--text); word-break: break-all;
    background: #0d100e; border: 1px solid var(--card-border); border-radius: 7px;
    padding: 8px 10px; margin-top: 8px; font-family: ui-monospace, Menlo, monospace;
    user-select: text; -webkit-user-select: text; cursor: text;
  }

  /* Concentric Segmented Control (outer 8px = inner 5px + padding 3px) */
  .seg {
    display: inline-flex; background: #0c0e0d; padding: 3px;
    border-radius: 8px; border: 1px solid var(--card-border); gap: 2px; flex-shrink: 0;
  }
  .seg-opt {
    padding: 5px 11px; border-radius: 5px; font-size: 11px; font-weight: 600;
    color: var(--muted); cursor: pointer; font-variant-numeric: tabular-nums;
    transition: background 0.12s, color 0.12s;
  }
  .seg-opt:hover { color: var(--text); }
  .seg-opt.active { background: var(--accent); color: #051406; }
  .seg-opt.disabled { opacity: 0.30; pointer-events: none; }
  .seg.disabled { opacity: 0.45; pointer-events: none; }

  /* Switch */
  .switch {
    width: 38px; height: 22px; border-radius: 999px; background: #262b28;
    border: 1px solid rgba(255,255,255,0.10); position: relative; cursor: pointer; flex-shrink: 0;
    transition: background 0.15s, border-color 0.15s;
  }
  .switch.on { background: var(--accent); border-color: var(--accent); }
  .switch::after {
    content: ""; position: absolute; top: 2px; left: 2px; width: 16px; height: 16px;
    border-radius: 50%; background: #f2f5f3; transition: transform 0.15s;
  }
  .switch.on::after { transform: translateX(16px); background: #051406; }
  .switch.disabled { opacity: 0.45; pointer-events: none; }

  /* Footer */
  .footer {
    padding: 13px 24px; flex-shrink: 0;
    background: var(--sidebar-bg);
    border-top: 1px solid var(--divider);
    display: flex; align-items: center; justify-content: space-between; gap: 14px;
  }
  .footer-meta {
    font-size: 11px; color: var(--muted); font-variant-numeric: tabular-nums;
    min-width: 0; overflow: hidden; text-overflow: ellipsis; white-space: nowrap;
  }
  .footer-meta span { color: var(--text); font-weight: 600; }
  .footer-meta.err { color: var(--err); user-select: text; -webkit-user-select: text; cursor: text; }
  .footer-btns { display: flex; gap: 8px; flex-shrink: 0; }
  .btn-sec {
    background: transparent; border: 1px solid var(--card-border); color: var(--muted);
    padding: 8px 13px; border-radius: 7px; font-size: 11px; font-weight: 600;
    letter-spacing: 0.04em; cursor: pointer; transition: color 0.12s, border-color 0.12s;
  }
  .btn-sec:hover:not(:disabled) { color: var(--text); border-color: rgba(255,255,255,0.22); }
  .btn-sec:disabled { opacity: 0.38; cursor: default; }
  .btn-play {
    display: inline-flex; align-items: center; gap: 7px;
    background: var(--accent); color: #051406; border: none;
    padding: 8px 20px; border-radius: 7px; font-family: var(--font-head);
    font-size: 12px; font-weight: 700; letter-spacing: 0.05em; text-transform: uppercase;
    cursor: pointer;
    box-shadow: inset 0 1px 0 rgba(255, 255, 255, 0.35), 0 1px 3px rgba(0, 0, 0, 0.45);
    transition: filter 0.12s;
  }
  .btn-play:hover:not(:disabled) { filter: brightness(1.07); }
  .btn-play:disabled { opacity: 0.38; box-shadow: none; cursor: default; }
  .btn-accent-sec {
    background: var(--accent-soft); border: 1px solid rgba(46, 230, 54, 0.35); color: var(--accent);
    padding: 7px 12px; border-radius: 7px; font-size: 11px; font-weight: 600;
    letter-spacing: 0.03em; cursor: pointer; transition: background 0.12s, border-color 0.12s;
  }
  .btn-accent-sec:hover:not(:disabled) { background: rgba(46, 230, 54, 0.18); border-color: var(--accent); }
  .btn-accent-sec:disabled { opacity: 0.38; cursor: default; }
  .hd-actions { display: flex; flex-wrap: wrap; gap: 8px; align-items: center; margin-top: 8px; }
  .hd-prog-wrap { margin-top: 10px; }
  .hd-prog-bar {
    width: 100%; height: 6px; border-radius: 999px; background: #0c0e0d;
    border: 1px solid var(--card-border); overflow: hidden;
  }
  .hd-prog-fill {
    height: 100%; background: var(--accent); border-radius: 999px;
    transition: width 0.18s ease-out;
  }
  .hd-prog-text {
    font-size: 11px; color: var(--muted); margin-top: 5px; font-variant-numeric: tabular-nums;
    overflow: hidden; text-overflow: ellipsis; white-space: nowrap;
  }
  .slider-wrap { display: flex; align-items: center; gap: 10px; flex-shrink: 0; }
  .slider-wrap.disabled { opacity: 0.45; pointer-events: none; }
  .slider {
    width: 140px; height: 4px; -webkit-appearance: none; appearance: none;
    background: #1d2420; border-radius: 999px; outline: none;
    border: 1px solid var(--card-border); cursor: pointer;
  }
  .slider::-webkit-slider-thumb {
    -webkit-appearance: none; appearance: none; width: 14px; height: 14px;
    border-radius: 50%; background: var(--accent); cursor: pointer;
    border: 1px solid #051406;
  }
  .slider-val {
    min-width: 36px; text-align: right; font-size: 11px; font-weight: 600;
    color: var(--text); font-variant-numeric: tabular-nums;
  }
  .keymap-grid {
    display: grid; grid-template-columns: repeat(2, minmax(0, 1fr));
    gap: 8px 18px; padding: 4px 0;
  }
  .keymap-item {
    display: flex; align-items: center; justify-content: space-between;
    gap: 10px; padding: 5px 0; border-bottom: 1px solid rgba(255,255,255,0.04);
  }
  .keymap-label { font-size: 12px; color: var(--muted); }
  .kbd {
    font-family: ui-monospace, Menlo, monospace; font-size: 11px; font-weight: 600;
    color: var(--text); background: #0c0e0d; border: 1px solid var(--card-border);
    border-radius: 5px; padding: 2px 7px; white-space: nowrap;
  }
  .game-switcher { display: flex; flex-direction: column; gap: 5px; margin-bottom: 14px; }
  .game-switcher-label {
    font-size: 10px; font-weight: 700; letter-spacing: 0.9px; text-transform: uppercase;
    color: var(--muted); padding: 0 4px 2px;
  }
  .game-pill {
    display: flex; flex-direction: column; align-items: flex-start; gap: 2px;
    width: 100%; padding: 8px 10px; border-radius: 9px; text-align: left;
    background: rgba(255,255,255,0.03); border: 1px solid var(--card-border);
    color: var(--text); cursor: pointer; transition: 120ms ease;
  }
  .game-pill:hover { background: rgba(255,255,255,0.06); }
  .game-pill.active {
    background: var(--accent-soft); border-color: var(--accent-dim);
  }
  .game-pill-title { font-size: 12.5px; font-weight: 650; }
  .game-pill.active .game-pill-title { color: var(--accent); }
  .game-pill-sub { font-size: 10.5px; color: var(--muted); }
</style>
</head>
<body>
<div class="app">
  <aside class="sidebar">
    <div class="sidebar-drag" onmousedown="if(event.button===0)send({action:'drag'})"></div>
    <div class="brand-box" onmousedown="if(event.button===0)send({action:'drag'})">
      <div id="brandBadge">
        <svg class="omni-badge" viewBox="0 0 64 64" fill="none">
          <defs>
            <clipPath id="omniDialClip">
              <circle cx="32" cy="32" r="19.2"/>
            </clipPath>
          </defs>
          <circle cx="32" cy="32" r="29.2" fill="#0c0e0d" stroke="var(--accent)" stroke-opacity="0.72" stroke-width="1.5"/>
          <circle cx="32" cy="32" r="23" fill="#0c0e0d" stroke="var(--accent)" stroke-width="2.8"/>
          <g clip-path="url(#omniDialClip)">
            <path d="M 12 10 L 52 10 L 36.2 30.8 Q 35.5 32 36.2 33.2 L 52 54 L 12 54 L 27.8 33.2 Q 28.5 32 27.8 30.8 Z" fill="var(--accent)"/>
          </g>
        </svg>
      </div>
      <div>
        <div class="brand-name" id="brandName">COSMICR</div>
        <div class="brand-sub" id="brandSub">ULTIMATE ALIEN</div>
      </div>
    </div>

    <div id="gameSwitcher"></div>

    <nav class="nav-list">
      <button type="button" class="nav-btn active" id="nav-video" onclick="setTab('video')">
        <span>Video &amp; Metal</span>
        <svg width="12" height="12" viewBox="0 0 16 16" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round"><path d="M6 3.5L10.5 8 6 12.5"/></svg>
      </button>
      <button type="button" class="nav-btn" id="nav-controls" onclick="setTab('controls')">
        <span>Controls</span>
        <svg width="12" height="12" viewBox="0 0 16 16" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round"><path d="M6 3.5L10.5 8 6 12.5"/></svg>
      </button>
      <button type="button" class="nav-btn" id="nav-textures" onclick="setTab('textures')">
        <span>HD Textures</span>
        <svg width="12" height="12" viewBox="0 0 16 16" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round"><path d="M6 3.5L10.5 8 6 12.5"/></svg>
      </button>
      <button type="button" class="nav-btn" id="nav-files" onclick="setTab('files')">
        <span>Game Files</span>
        <svg width="12" height="12" viewBox="0 0 16 16" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round"><path d="M6 3.5L10.5 8 6 12.5"/></svg>
      </button>
    </nav>

    <div class="status-card" id="statusCard"></div>
  </aside>

  <div class="main">
    <div class="main-topbar" onmousedown="if(event.button===0)send({action:'drag'})">
      <span class="tb-title" id="tbTitle">COSMICR · NATIVE METAL</span>
    </div>
    <div class="content" id="content"></div>
    <div class="footer">
      <div class="footer-meta" id="footerMeta"></div>
      <div class="footer-btns">
        <button type="button" class="btn-sec" id="btnReset" onclick="send({action:'reset'})">Reset</button>
        <button type="button" class="btn-sec" id="btnSave" onclick="send({action:'save'})">Save</button>
        <button type="button" class="btn-play" id="btnPlay" onclick="send({action:'play'})">
          <svg width="10" height="10" viewBox="0 0 12 12" fill="currentColor"><path d="M2.5 1.8v8.4l7.5-4.2z"/></svg>
          <span id="btnPlayLabel">Launch Game</span>
        </button>
      </div>
    </div>
  </div>
</div>

<script>
const ICONS = {
  bolt: '<svg width="13" height="13" viewBox="0 0 16 16" fill="none" stroke="currentColor" stroke-width="1.6" stroke-linecap="round" stroke-linejoin="round"><path d="M9 1.5L3.5 9H8l-1 5.5L12.5 7H8l1-5.5z"/></svg>',
  spark: '<svg width="13" height="13" viewBox="0 0 16 16" fill="none" stroke="currentColor" stroke-width="1.5" stroke-linecap="round" stroke-linejoin="round"><path d="M8 1.5l1.6 4.9L14.5 8l-4.9 1.6L8 14.5l-1.6-4.9L1.5 8l4.9-1.6z"/></svg>',
  diamond: '<svg width="13" height="13" viewBox="0 0 16 16" fill="none" stroke="currentColor" stroke-width="1.5" stroke-linejoin="round"><path d="M8 1.5L14 8l-6 6.5L2 8z"/></svg>',
  moon: '<svg width="13" height="13" viewBox="0 0 16 16" fill="none" stroke="currentColor" stroke-width="1.5" stroke-linecap="round" stroke-linejoin="round"><path d="M13.5 9.8A5.5 5.5 0 016.2 2.5a5.5 5.5 0 107.3 7.3z"/></svg>',
  check: '<svg width="12" height="12" viewBox="0 0 16 16" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><path d="M3 8.5l3.2 3.2L13 4.8"/></svg>'
};

let tab = 'video';
let st = {
  backend: 'Metal', res: '1440p', fps: '180', msaa: 'Auto', metalAa: '2x MSAA', metalFxaa: false, shadowScale: 'Auto', anisotropy: 16, casSharpness: 0, metalfx: false, metalfxTemporal: false, metalHalfResLights: true, metalStandalone: true, aa: 'FXAA',
  fullscreen: true, vsync: false, hud: false, mute: false,
  hdTextures: false, hdTextureDump: false, hdPackDir: '',
  keyboardMouse: false, mouseCamera: true, mouseSensitivity: 100,
  hdInstalledCount: 0, hdReadyToUpscaleCount: 0,
  hdGenRunning: false, hdGenDone: 0, hdGenTotal: 0, hdGenMessage: '',
  gameRoot: '', verified: false, busy: false, canPlay: false, unsaved: false,
  message: 'Loading preferences...', error: '', locked: {}
};

function send(msg) {
  if (window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.cosmic) {
    window.webkit.messageHandlers.cosmic.postMessage(msg);
  }
}
function setTab(t) {
  tab = t;
  document.getElementById('nav-video').classList.toggle('active', t === 'video');
  document.getElementById('nav-controls').classList.toggle('active', t === 'controls');
  document.getElementById('nav-textures').classList.toggle('active', t === 'textures');
  document.getElementById('nav-files').classList.toggle('active', t === 'files');
  render();
}
function setField(field, value) { send({ action: 'set', field, value }); }
function seg(field, current, opts, locked, disabledOpts = []) {
  return `<div class="seg ${locked?'disabled':''}">${opts.map(o => {
    const dis = disabledOpts.includes(o);
    return `<button type="button" class="seg-opt ${current===o?'active':''} ${dis?'disabled':''}" ${dis?'disabled':''} onclick="setField('${field}','${o}')">${o}</button>`;
  }).join('')}</div>`;
}
function sw(field, on, locked) {
  return `<button type="button" role="switch" aria-checked="${on}" class="switch ${on?'on':''} ${locked?'disabled':''}" onclick="setField('${field}',${!on})"></button>`;
}
function esc(s) { return String(s||'').replace(/[&<>"']/g, m => ({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;',"'":'&#39;'}[m])); }

function render() {
  const isMetal = st.backend === 'Metal';
  const lk = st.locked || {};
  const brand = st.brandName || 'COSMICR';
  const brandSub = st.brandSub || 'ULTIMATE ALIEN';
  document.getElementById('brandName').textContent = brand;
  document.getElementById('brandSub').textContent = brandSub;
  const gameTag = st.selectedGameTitle ? ` · ${st.selectedGameTitle.toUpperCase()}` : '';
  document.getElementById('tbTitle').textContent = `${brand}${gameTag} · ${isMetal ? 'NATIVE METAL' : 'VULKAN'}`;

  const gs = document.getElementById('gameSwitcher');
  if (Array.isArray(st.games) && st.games.length > 0) {
    const bb = document.getElementById('brandBadge');
    if (bb && !bb.dataset.papaya) {
      bb.dataset.papaya = '1';
      bb.innerHTML = `<svg class="omni-badge" viewBox="0 0 64 64" fill="none">
        <rect x="2" y="2" width="60" height="60" rx="15" fill="#0c110e" stroke="var(--accent)" stroke-opacity="0.55" stroke-width="1.5"/>
        <g transform="translate(33 33) rotate(26)">
          <path d="M0 -21 C9 -20 14 -8 13 4 C12 16 7 22 0 22 C-7 22 -12 16 -13 4 C-14 -8 -9 -20 0 -21 Z" fill="#2ee636"/>
          <path d="M0 -18 C7.5 -17 11.5 -7 10.5 3.5 C9.8 13.5 5.5 18.5 0 18.5 C-5.5 18.5 -9.8 13.5 -10.5 3.5 C-11.5 -7 -7.5 -17 0 -18 Z" fill="#ff8c1a"/>
          <ellipse cx="0" cy="2" rx="5.5" ry="9.5" fill="#5c1709"/>
          <circle cx="-2" cy="-2" r="1.4" fill="#140c0a"/><circle cx="2" cy="-1" r="1.4" fill="#140c0a"/>
          <circle cx="0" cy="2" r="1.5" fill="#140c0a"/><circle cx="-2.2" cy="5.5" r="1.4" fill="#140c0a"/>
          <circle cx="2.2" cy="5.5" r="1.4" fill="#140c0a"/><circle cx="0" cy="8.5" r="1.3" fill="#140c0a"/>
          <path d="M0 -21 C3 -26 9 -27 12 -24 C8 -21 4 -20 0 -21 Z" fill="#34eb49"/>
        </g>
      </svg>`;
    }
    gs.innerHTML = `<div class="game-switcher"><div class="game-switcher-label">Game</div>${st.games.map(g => {
      const act = g.id === st.selectedGameId;
      return `<button type="button" class="game-pill ${act?'active':''}" onclick="send({action:'switchGame',id:'${esc(g.id)}'})">
        <div class="game-pill-title">${esc(g.title)}</div>
        <div class="game-pill-sub">${esc(g.subtitle)}</div>
      </button>`;
    }).join('')}</div>`;
  } else {
    gs.innerHTML = '';
  }

  const ledClass = st.verified ? 'led-ok' : (st.gameRoot ? 'led-warn' : 'led-err');
  const ledColor = st.verified ? 'var(--accent)' : (st.gameRoot ? 'var(--warn)' : 'var(--err)');
  const ledTitle = st.busy ? 'Verifying...' : (st.verified ? 'XEX Verified' : (st.gameRoot ? 'Ready to Verify' : 'No Game Folder'));
  const titleLine = st.verified ? `Title ID: ${esc(st.titleId || '445007F7')}<br/>` : 'Title ID: Unverified<br/>';
  document.getElementById('statusCard').innerHTML = `
    <div class="status-head" style="color:${ledColor}"><span class="status-led ${ledClass}"></span><span>${ledTitle}</span></div>
    <div class="status-meta">
      ${titleLine}
      Apple Silicon · ${esc(st.backend)}<br/>
      ${st.unsaved ? 'Unsaved changes' : 'Preferences synced'}
    </div>`;

  const c = document.getElementById('content');
  const prevScroll = c.scrollTop;
  if (tab === 'controls') {
    const kbmOn = !!st.keyboardMouse;
    const mouseCamOn = !!st.mouseCamera;
    const sensPct = Number(st.mouseSensitivity || 100);
    const sensDisabled = !!lk.mouseSensitivity || !kbmOn || !mouseCamOn;
    c.innerHTML = `
      <div class="pane-header"><div class="pane-title">Keyboard &amp; Mouse</div></div>
      <div class="card">
        <div class="row">
          <div>
            <div class="row-title">Enable Keyboard &amp; Mouse</div>
            <div class="row-sub">Play without a controller using WASD + Mouse (works alongside any gamepad on Player 1)</div>
          </div>
          ${sw('keyboardMouse', kbmOn, lk.keyboardMouse)}
        </div>
        <div class="row">
          <div>
            <div class="row-title">Mouse Camera Look</div>
            <div class="row-sub">Moves camera with the mouse and locks cursor in-game (Cmd+Tab or unfocus to release)</div>
          </div>
          ${sw('mouseCamera', mouseCamOn, lk.mouseCamera || !kbmOn)}
        </div>
        <div class="row">
          <div>
            <div class="row-title">Mouse Sensitivity</div>
            <div class="row-sub">Camera speed multiplier when Mouse Camera Look is enabled</div>
          </div>
          <div class="slider-wrap ${sensDisabled?'disabled':''}"><input type="range" class="slider" min="10" max="300" step="5" value="${sensPct}" ${sensDisabled?'disabled':''} oninput="document.getElementById('sensVal').textContent=this.value+'%'" onchange="setField('mouseSensitivity',Number(this.value))" /><span class="slider-val" id="sensVal">${sensPct}%</span></div>
        </div>
      </div>

      <div class="pane-header"><div class="pane-title">Default Keymap</div></div>
      <div class="card" style="margin-bottom:0">
        <div class="keymap-grid">
          <div class="keymap-item"><span class="keymap-label">Move</span><span class="kbd">W A S D</span></div>
          <div class="keymap-item"><span class="keymap-label">Camera</span><span class="kbd">Mouse / Arrows</span></div>
          <div class="keymap-item"><span class="keymap-label">Jump (A)</span><span class="kbd">Space</span></div>
          <div class="keymap-item"><span class="keymap-label">Grab / Cancel (B)</span><span class="kbd">F / Backspace</span></div>
          <div class="keymap-item"><span class="keymap-label">Light Attack (X)</span><span class="kbd">Left Click</span></div>
          <div class="keymap-item"><span class="keymap-label">Heavy Attack (Y)</span><span class="kbd">Right Click</span></div>
          <div class="keymap-item"><span class="keymap-label">Shoulders (LB / RB)</span><span class="kbd">Q / E</span></div>
          <div class="keymap-item"><span class="keymap-label">Triggers (LT / RT)</span><span class="kbd">R / C · Mouse4</span></div>
          <div class="keymap-item"><span class="keymap-label">Quick-Select (D-Pad)</span><span class="kbd">1 2 3 4</span></div>
          <div class="keymap-item"><span class="keymap-label">Pause / Back</span><span class="kbd">Esc, Enter / Tab</span></div>
        </div>
      </div>`;
  } else if (tab === 'textures') {
    c.innerHTML = `
      <div class="pane-header"><div class="pane-title">HD Texture Pack</div></div>
      <div class="card" style="margin-bottom:0">
        ${!isMetal ? `
        <div class="row">
          <div>
            <div class="row-title">Native Metal Required</div>
            <div class="row-sub">Switch Graphics Backend to Metal in Video &amp; Metal to use 4× BC7 HD textures in-game</div>
          </div>
        </div>` : ''}
        <div class="row">
          <div>
            <div class="row-title">Enable HD Texture Pack (4× BC7)</div>
            <div class="row-sub">${st.hdInstalledCount} installed${st.hdReadyToUpscaleCount > 0 ? ` · ${st.hdReadyToUpscaleCount} ready to upscale` : ''}</div>
          </div>
          ${sw('hdTextures', !!st.hdTextures, lk.hdTextures || !isMetal)}
        </div>
        <div class="row" style="flex-direction:column;align-items:stretch;">
          <div style="display:flex;justify-content:space-between;align-items:center;gap:12px;flex-wrap:wrap;">
            <div>
              <div class="row-title">Texture Pack Folder</div>
              <div class="row-sub">${st.hdPackDir ? esc(st.hdPackDir) : 'Default Application Support folder'}</div>
            </div>
            <div class="hd-actions" style="margin-top:0;">
              <button type="button" class="btn-sec" ${lk.hdPackDir||st.hdGenRunning?'disabled':''} onclick="send({action:'chooseHdFolder'})">Choose Folder…</button>
              <button type="button" class="btn-sec" onclick="send({action:'openHdFolder'})">Open Folder</button>
              ${st.hdGenRunning
                ? `<button type="button" class="btn-sec" onclick="send({action:'cancelHd'})">Cancel</button>`
                : `<button type="button" class="btn-accent-sec" onclick="send({action:'generateHd'})">Generate HD Textures</button>`}
            </div>
          </div>
          ${(st.hdGenRunning || st.hdGenMessage) ? `
          <div class="hd-prog-wrap">
            ${st.hdGenRunning ? `
            <div class="hd-prog-bar">
              <div class="hd-prog-fill" style="width:${st.hdGenTotal > 0 ? Math.min(100, Math.round((st.hdGenDone * 100) / st.hdGenTotal)) : 12}%"></div>
            </div>` : ''}
            <div class="hd-prog-text">${st.hdGenRunning && st.hdGenTotal > 0 ? `${st.hdGenDone}/${st.hdGenTotal} · ` : ''}${esc(st.hdGenMessage)}</div>
          </div>` : ''}
        </div>
      </div>`;
  } else if (tab === 'files') {
    c.innerHTML = `
      <div class="pane-header"><div class="pane-title">Xbox 360 Game Files</div></div>
      <div class="card">
        <div class="row" style="flex-direction:column;align-items:stretch;">
          <div style="display:flex;justify-content:space-between;align-items:center;gap:12px;">
            <div>
              <div class="row-title">Game Folder</div>
              <div class="row-sub">Must contain default.xex and complete Xbox 360 asset folders</div>
            </div>
            <div style="display:flex;gap:8px;">
              <button type="button" class="btn-sec" ${lk.gameRoot||st.busy?'disabled':''} onclick="send({action:'chooseFolder'})">Choose Folder…</button>
              <button type="button" class="btn-sec" ${!st.gameRoot||st.busy?'disabled':''} onclick="send({action:'verify'})">Verify</button>
            </div>
          </div>
          <div class="path-text">${st.gameRoot ? esc(st.gameRoot) : 'No folder selected'}</div>
        </div>
        <div class="row">
          <div><div class="row-title">Verification Status</div><div class="row-sub">${esc(st.error || st.message)}</div></div>
          <span style="display:inline-flex;align-items:center;gap:4px;color:${ledColor};font-size:11px;font-weight:600;letter-spacing:0.04em;">${st.verified ? ICONS.check + ' READY' : (st.gameRoot ? 'PENDING' : 'MISSING')}</span>
        </div>
      </div>`;
  } else {
    const is4k = isMetal && st.res === '4K';
    const is720 = isMetal && st.res === '720p';
    const mfxActive = isMetal && !is720 && !!st.metalfx;
    const p1 = isMetal && st.res==='1440p' && !st.metalfx && st.fps==='180' && st.metalAa==='FXAA';
    const p2 = isMetal && st.res==='1440p' && !!st.metalfx && st.fps==='180';
    const p3 = isMetal && st.res==='4K' && !!st.metalfx && st.fps==='120';
    const p4 = isMetal && st.res==='4K' && !st.metalfx && st.fps==='60';
    const fpsOpts = is4k ? ['30', '60', '120'] : ['30', '60', '120', '180', '240'];
    const fpsDisabled = (is4k && !mfxActive) ? ['120'] : [];
    const fpsSub = (is4k && !mfxActive) ? 'Enable MetalFX for 120 Hz' : '';
    const mfxSub = is720
      ? 'Requires 1080p or higher'
      : (mfxActive ? (is4k ? '1080p → 4K' : `720p → ${st.res}`) : '');
    const anisoLabel = st.anisotropy === 0 ? 'Off' : `${st.anisotropy}x`;
    const lightMode = st.metalHalfResLights ? 'Balanced' : 'Full';
    const lightSub = st.metalHalfResLights
      ? 'Bilinear 720p deferred lights · Best frame rate, smooth edges'
      : 'Full native-res deferred lights · Sharpest micro-detail, higher GPU load';
    const activeMetalAa = st.metalAa || '2x MSAA';
    const aaDisabled = mfxActive ? ['2x MSAA', '4x MSAA'] : [];
    const aaSub = activeMetalAa === 'Off'
      ? (mfxActive ? 'Upscaling handled by MetalFX' : 'No anti-aliasing · Sharpest native pixels')
      : activeMetalAa === 'FXAA'
        ? 'Post-process FXAA 3.11 · Smooths all edges & lighting rims'
        : activeMetalAa === '4x MSAA'
          ? 'Hardware 4× MSAA on 3D geometry · Best hardware edge quality'
          : 'Hardware 2× MSAA on 3D geometry · Full texture sharpness';
    c.innerHTML = `
      <div class="pane-header"><div class="pane-title">Performance Presets</div></div>
      <div class="presets">
        <button type="button" class="preset ${p1?'active':''}" onclick="send({action:'preset',name:'1440p180'})">
          <div class="preset-name">${ICONS.bolt} 1440p · 180 Hz</div>
          <div class="preset-desc">Native 2× · FXAA</div>
        </button>
        <button type="button" class="preset ${p2?'active':''}" onclick="send({action:'preset',name:'1440pMfx'})">
          <div class="preset-name">${ICONS.spark} 1440p · MetalFX</div>
          <div class="preset-desc">Apple Upscaler · 180 Hz</div>
        </button>
        <button type="button" class="preset ${p3?'active':''}" onclick="send({action:'preset',name:'4k120Mfx'})">
          <div class="preset-name">${ICONS.spark} 4K · 120 Hz</div>
          <div class="preset-desc">MetalFX · 2160p Smooth</div>
        </button>
        <button type="button" class="preset ${p4?'active':''}" onclick="send({action:'preset',name:'4k60Native'})">
          <div class="preset-name">${ICONS.diamond} 4K · 60 Hz</div>
          <div class="preset-desc">Native 3× · Ultra Sharp</div>
        </button>
      </div>

      <div class="pane-header"><div class="pane-title">Graphics &amp; Engine</div></div>
      <div class="card">
        <div class="row">
          <div><div class="row-title">Graphics Backend</div>${isMetal ? '<div class="row-sub">Direct Native Metal (No Xenos)</div>' : ''}</div>
          ${seg('backend', st.backend, ['Metal', 'Vulkan'], lk.backend)}
        </div>
        <div class="row">
          <div class="row-title">Resolution</div>
          ${seg('res', st.res, isMetal ? ['720p', '1080p', '1440p', '4K'] : ['720p', '1080p', '1440p', '4K', 'auto'], lk.res)}
        </div>
        ${isMetal ? `
        <div class="row">
          <div><div class="row-title">Apple MetalFX</div>${mfxSub ? `<div class="row-sub">${mfxSub}</div>` : ''}</div>
          ${sw('metalfx', mfxActive, lk.metalfx || is720)}
        </div>` : ''}
        <div class="row">
          <div><div class="row-title">Frame Rate Target</div>${fpsSub ? `<div class="row-sub">${fpsSub}</div>` : ''}</div>
          ${seg('fps', st.fps, fpsOpts, lk.fps, fpsDisabled)}
        </div>
        ${isMetal ? `
        <div class="row">
          <div><div class="row-title">Anti-Aliasing</div><div class="row-sub">${aaSub}</div></div>
          ${seg('metalAa', activeMetalAa, ['Off', 'FXAA', '2x MSAA', '4x MSAA'], lk.msaa || lk.metalFxaa, aaDisabled)}
        </div>
        <div class="row">
          <div class="row-title">Shadow Scale</div>
          ${seg('shadowScale', st.shadowScale, ['Auto', '1x', '2x', '3x'], lk.shadowScale)}
        </div>
        <div class="row">
          <div><div class="row-title">Lighting Quality</div><div class="row-sub">${lightSub}</div></div>
          ${seg('lightingQuality', lightMode, ['Balanced', 'Full'], lk.metalHalfResLights)}
        </div>
        <div class="row">
          <div class="row-title">Anisotropic Filtering</div>
          ${seg('anisotropy', anisoLabel, ['Off', '2x', '4x', '8x', '16x'], lk.anisotropy)}
        </div>
        <div class="row">
          <div><div class="row-title">CAS Sharpening</div><div class="row-sub">Contrast Adaptive Sharpening (0% = Off)</div></div>
          <div class="slider-wrap ${lk.casSharpness?'disabled':''}"><input type="range" class="slider" min="0" max="100" step="5" value="${st.casSharpness}" oninput="document.getElementById('casVal').textContent=this.value==0?'Off':this.value+'%'" onchange="setField('casSharpness',Number(this.value))" /><span class="slider-val" id="casVal">${st.casSharpness===0?'Off':st.casSharpness+'%'}</span></div>
        </div>` : `
        <div class="row">
          <div class="row-title">Antialiasing</div>
          ${seg('aa', st.aa, ['Off', 'FXAA', 'SMAA'], lk.aa)}
        </div>`}
      </div>

      <div class="pane-header"><div class="pane-title">Display &amp; Audio</div></div>
      <div class="card" style="margin-bottom:0">
        <div class="row">
          <div class="row-title">Fullscreen</div>
          ${sw('fullscreen', st.fullscreen, lk.fullscreen)}
        </div>
        <div class="row">
          <div class="row-title">VSync</div>
          ${sw('vsync', st.vsync, lk.vsync)}
        </div>
        <div class="row">
          <div class="row-title">Metal Performance HUD</div>
          ${sw('hud', st.hud, lk.hud)}
        </div>
        <div class="row">
          <div class="row-title">Mute Audio</div>
          ${sw('mute', st.mute, lk.mute)}
        </div>
      </div>`;
  }
  c.scrollTop = prevScroll;

  const fm = document.getElementById('footerMeta');
  if (st.error) {
    fm.className = 'footer-meta err';
    fm.textContent = st.error;
  } else {
    fm.className = 'footer-meta';
    const resTag = isMetal && st.metalfx && st.res !== '720p' ? `${esc(st.res)} MetalFX` : esc(st.res);
    fm.innerHTML = `<span>${esc(st.backend)}</span> · ${resTag} · ${esc(st.fps)} Hz · ${isMetal ? esc(st.metalAa || '2x MSAA') : esc(st.aa)} · HUD ${st.hud?'On':'Off'}`;
  }
  document.getElementById('btnSave').disabled = st.busy || !!st.error || !st.unsaved;
  document.getElementById('btnReset').disabled = st.busy;
  document.getElementById('btnPlay').disabled = !st.canPlay;
  document.getElementById('btnPlayLabel').textContent = st.busy ? 'Checking...' : 'Launch Game';
}

window.__updateState = function(next) {
  st = next;
  render();
};

render();
send({ action: 'ready' });
</script>
</body>
</html>)HTML";

}  // namespace

struct WebViewWindow::Impl {
  NSWindow* host_window = nil;
  NSWindow* panel_window = nil;
  WKWebView* webview = nil;
  NSTimer* tick_timer = nil;
  id delegate = nil;
  std::shared_ptr<Model> model;
  std::function<void()> on_quit;
  std::optional<MultiGameConfig> multi_game;
  std::string last_json;
  bool closing_for_launch = false;
  HdPackGenerator hd_gen;
  HdUiState hd_state;
  bool hd_was_running = false;
  std::chrono::steady_clock::time_point last_hd_scan{};

  void RefreshHdCounts(bool force = false) {
    if (!model) return;
    const auto now = std::chrono::steady_clock::now();
    if (!force && last_hd_scan.time_since_epoch().count() != 0 &&
        (now - last_hd_scan) < std::chrono::seconds(2)) {
      return;
    }
    last_hd_scan = now;
    ScanHdTextureCounts(EffectiveHdPackDir(model->Draft(), multi_game),
                        EffectiveHdDumpDir(multi_game),
                        hd_state.installed_count, hd_state.ready_count);
  }

  void TickHdGen() {
    const auto p = hd_gen.Poll();
    if (p.running || hd_was_running) {
      hd_state.running = p.running;
      hd_state.done = p.done;
      hd_state.total = p.total;
      if (!p.message.empty()) hd_state.message = p.message;
      if (hd_was_running && !p.running && p.finished) {
        hd_was_running = false;
        RefreshHdCounts(true);
        if (p.ok && model && !model->Locked(Field::HdTextures) && hd_state.installed_count > 0) {
          model->Draft().hd_textures = true;
          if (hd_state.message.empty() || hd_state.message.find("Done") != std::string::npos) {
            hd_state.message = "Generated HD textures (" + std::to_string(hd_state.installed_count) +
                               " installed) — HD Texture Pack enabled.";
          }
        }
      }
    }
    RefreshHdCounts(false);
  }

  void PushState(bool force = false) {
    if (!webview || !model) return;
    std::string json = BuildStateJson(*model, hd_state, multi_game);
    if (!force && json == last_json) return;
    last_json = json;
    NSString* js = [NSString stringWithFormat:@"if(window.__updateState){window.__updateState(%s);}", json.c_str()];
    [webview evaluateJavaScript:js completionHandler:nil];
  }

  void HandleMessage(NSDictionary* dict) {
    if (!model || ![dict isKindOfClass:[NSDictionary class]]) return;
    NSString* action = dict[@"action"];
    if (![action isKindOfClass:[NSString class]]) return;

    if ([action isEqualToString:@"ready"]) {
      PushState(true);
      return;
    }
    if ([action isEqualToString:@"switchGame"]) {
      NSString* gid = dict[@"id"];
      if (multi_game && multi_game->on_switch_game && [gid isKindOfClass:[NSString class]]) {
        const std::string next_id = gid.UTF8String;
        if (next_id != multi_game->selected_id && !hd_state.running) {
          if (auto next_model = multi_game->on_switch_game(next_id)) {
            multi_game->selected_id = next_id;
            model = std::move(next_model);
            hd_state.message.clear();
            RefreshHdCounts(true);
            PushState(true);
          }
        }
      }
      return;
    }
    if ([action isEqualToString:@"set"]) {
      NSString* field = dict[@"field"];
      id val = dict[@"value"];
      auto& d = model->Draft();
      auto clamp4kFps = [&]() {
        if (d.graphics_backend == GraphicsBackend::Metal && d.render_resolution == RenderResolution::Native4K) {
          const int max_fps = d.metal_fx ? 120 : 60;
          if (RateToInt(d.frame_rate_mode) > max_fps) {
            d.frame_rate_mode = d.metal_fx ? FrameRateMode::Fps120 : FrameRateMode::Fps60;
          }
        }
      };
      if ([field isEqualToString:@"backend"] && [val isKindOfClass:[NSString class]]) {
        d.graphics_backend = [(NSString*)val isEqualToString:@"Metal"] ? GraphicsBackend::Metal : GraphicsBackend::Diligent;
        if (d.graphics_backend == GraphicsBackend::Metal) {
          d.metal_standalone = true;
          if (d.render_resolution == RenderResolution::Automatic) {
            d.render_resolution = RenderResolution::Native1440;
          }
        }
        clamp4kFps();
      } else if ([field isEqualToString:@"res"] && [val isKindOfClass:[NSString class]]) {
        NSString* s = (NSString*)val;
        if ([s isEqualToString:@"720p"]) {
          d.render_resolution = RenderResolution::Native720;
          d.metal_fx = false;
        } else if ([s isEqualToString:@"1080p"]) {
          d.render_resolution = RenderResolution::Native1080;
        } else if ([s isEqualToString:@"1440p"]) {
          d.render_resolution = RenderResolution::Native1440;
        } else if ([s isEqualToString:@"4K"] || [s isEqualToString:@"4k"]) {
          d.render_resolution = RenderResolution::Native4K;
        } else if ([s isEqualToString:@"auto"]) {
          d.render_resolution = RenderResolution::Automatic;
        }
        clamp4kFps();
      } else if ([field isEqualToString:@"metalfx"] && [val isKindOfClass:[NSNumber class]]) {
        d.metal_fx = [(NSNumber*)val boolValue] && (d.render_resolution != RenderResolution::Native720);
        if (d.metal_fx && (d.metal_msaa == MetalMsaa::Msaa2x || d.metal_msaa == MetalMsaa::Msaa4x)) {
          d.metal_msaa = MetalMsaa::Msaa1x;
        }
        clamp4kFps();
      } else if ([field isEqualToString:@"metalAa"] && [val isKindOfClass:[NSString class]]) {
        NSString* s = (NSString*)val;
        if ([s isEqualToString:@"Off"]) {
          d.metal_msaa = MetalMsaa::Msaa1x;
          d.metal_fxaa = false;
        } else if ([s isEqualToString:@"FXAA"]) {
          d.metal_msaa = MetalMsaa::Msaa1x;
          d.metal_fxaa = true;
        } else if ([s isEqualToString:@"4x MSAA"]) {
          d.metal_msaa = MetalMsaa::Msaa4x;
          d.metal_fxaa = false;
        } else {
          d.metal_msaa = MetalMsaa::Msaa2x;
          d.metal_fxaa = false;
        }
      } else if ([field isEqualToString:@"metalfxTemporal"] && [val isKindOfClass:[NSNumber class]]) {
        d.metal_fx_temporal = [(NSNumber*)val boolValue];
      } else if ([field isEqualToString:@"metalStandalone"] && [val isKindOfClass:[NSNumber class]]) {
        d.metal_standalone = [(NSNumber*)val boolValue];
      } else if ([field isEqualToString:@"fps"] && [val isKindOfClass:[NSString class]]) {
        int r = [(NSString*)val intValue];
        if (r == 30) d.frame_rate_mode = FrameRateMode::Fps30;
        else if (r == 60) d.frame_rate_mode = FrameRateMode::Fps60;
        else if (r == 120) d.frame_rate_mode = FrameRateMode::Fps120;
        else if (r == 180) d.frame_rate_mode = FrameRateMode::Fps180;
        else if (r == 240) d.frame_rate_mode = FrameRateMode::Uncapped240;
        clamp4kFps();
      } else if ([field isEqualToString:@"msaa"] && [val isKindOfClass:[NSString class]]) {
        NSString* s = (NSString*)val;
        if ([s isEqualToString:@"1x"]) {
          d.metal_msaa = MetalMsaa::Msaa1x;
        } else if ([s isEqualToString:@"2x"]) {
          d.metal_msaa = MetalMsaa::Msaa2x;
          d.metal_fxaa = false;
        } else if ([s isEqualToString:@"4x"]) {
          d.metal_msaa = MetalMsaa::Msaa4x;
          d.metal_fxaa = false;
        } else {
          d.metal_msaa = MetalMsaa::Auto;
          d.metal_fxaa = false;
        }
      } else if ([field isEqualToString:@"shadowScale"] && [val isKindOfClass:[NSString class]]) {
        NSString* s = (NSString*)val;
        if ([s isEqualToString:@"1x"]) d.metal_shadow_scale = MetalShadowScale::Scale1x;
        else if ([s isEqualToString:@"2x"]) d.metal_shadow_scale = MetalShadowScale::Scale2x;
        else if ([s isEqualToString:@"3x"]) d.metal_shadow_scale = MetalShadowScale::Scale3x;
        else d.metal_shadow_scale = MetalShadowScale::Auto;
      } else if ([field isEqualToString:@"anisotropy"]) {
        if ([val isKindOfClass:[NSString class]]) {
          NSString* s = (NSString*)val;
          if ([s isEqualToString:@"Off"]) d.metal_anisotropy = 0;
          else if ([s isEqualToString:@"2x"]) d.metal_anisotropy = 2;
          else if ([s isEqualToString:@"4x"]) d.metal_anisotropy = 4;
          else if ([s isEqualToString:@"8x"]) d.metal_anisotropy = 8;
          else if ([s isEqualToString:@"16x"]) d.metal_anisotropy = 16;
        } else if ([val isKindOfClass:[NSNumber class]]) {
          d.metal_anisotropy = std::clamp([(NSNumber*)val intValue], 0, 16);
        }
      } else if ([field isEqualToString:@"casSharpness"] && [val isKindOfClass:[NSNumber class]]) {
        d.metal_cas_sharpness = std::clamp([(NSNumber*)val intValue], 0, 100);
      } else if ([field isEqualToString:@"lightingQuality"] && [val isKindOfClass:[NSString class]]) {
        d.metal_half_res_lights = ![(NSString*)val isEqualToString:@"Full"];
      } else if ([field isEqualToString:@"metalHalfResLights"] && [val isKindOfClass:[NSNumber class]]) {
        d.metal_half_res_lights = [(NSNumber*)val boolValue];
      } else if ([field isEqualToString:@"aa"] && [val isKindOfClass:[NSString class]]) {
        NSString* s = (NSString*)val;
        if ([s isEqualToString:@"Off"]) d.antialiasing = Antialiasing::Off;
        else if ([s isEqualToString:@"SMAA"]) d.antialiasing = Antialiasing::Smaa;
        else d.antialiasing = Antialiasing::Fxaa;
      } else if ([field isEqualToString:@"fullscreen"] && [val isKindOfClass:[NSNumber class]]) {
        d.fullscreen = [(NSNumber*)val boolValue];
      } else if ([field isEqualToString:@"vsync"] && [val isKindOfClass:[NSNumber class]]) {
        d.vsync = [(NSNumber*)val boolValue];
      } else if ([field isEqualToString:@"hud"] && [val isKindOfClass:[NSNumber class]]) {
        d.metal_hud = [(NSNumber*)val boolValue];
      } else if ([field isEqualToString:@"mute"] && [val isKindOfClass:[NSNumber class]]) {
        d.audio_mute = [(NSNumber*)val boolValue];
      } else if ([field isEqualToString:@"hdTextures"] && [val isKindOfClass:[NSNumber class]]) {
        d.hd_textures = [(NSNumber*)val boolValue];
      } else if ([field isEqualToString:@"hdTextureDump"] && [val isKindOfClass:[NSNumber class]]) {
        d.hd_texture_dump = [(NSNumber*)val boolValue];
      } else if ([field isEqualToString:@"keyboardMouse"] && [val isKindOfClass:[NSNumber class]]) {
        d.keyboard_mouse = [(NSNumber*)val boolValue];
      } else if ([field isEqualToString:@"mouseCamera"] && [val isKindOfClass:[NSNumber class]]) {
        d.mouse_camera = [(NSNumber*)val boolValue];
      } else if ([field isEqualToString:@"mouseSensitivity"] && [val isKindOfClass:[NSNumber class]]) {
        d.mouse_sensitivity = std::clamp([(NSNumber*)val intValue], 10, 300);
      }
      PushState();
      return;
    }
    if ([action isEqualToString:@"preset"]) {
      NSString* name = dict[@"name"];
      auto& d = model->Draft();
      if ([name isEqualToString:@"1440p180"]) {
        d.graphics_backend = GraphicsBackend::Metal;
        d.metal_standalone = true;
        d.render_resolution = RenderResolution::Native1440;
        d.metal_fx = false;
        d.frame_rate_mode = FrameRateMode::Fps180;
        d.metal_msaa = MetalMsaa::Msaa1x;
        d.metal_fxaa = true;
        d.vsync = false;
      } else if ([name isEqualToString:@"1440pMfx"]) {
        d.graphics_backend = GraphicsBackend::Metal;
        d.metal_standalone = true;
        d.render_resolution = RenderResolution::Native1440;
        d.metal_fx = true;
        d.frame_rate_mode = FrameRateMode::Fps180;
        d.metal_msaa = MetalMsaa::Msaa1x;
        d.metal_fxaa = false;
        d.vsync = false;
      } else if ([name isEqualToString:@"4k120Mfx"]) {
        d.graphics_backend = GraphicsBackend::Metal;
        d.metal_standalone = true;
        d.render_resolution = RenderResolution::Native4K;
        d.metal_fx = true;
        d.frame_rate_mode = FrameRateMode::Fps120;
        d.metal_msaa = MetalMsaa::Msaa1x;
        d.metal_fxaa = false;
        d.vsync = false;
      } else if ([name isEqualToString:@"4k60Native"]) {
        d.graphics_backend = GraphicsBackend::Metal;
        d.metal_standalone = true;
        d.render_resolution = RenderResolution::Native4K;
        d.metal_fx = false;
        d.frame_rate_mode = FrameRateMode::Fps60;
        d.metal_msaa = MetalMsaa::Msaa2x;
        d.metal_fxaa = false;
      }
      PushState();
      return;
    }
    if ([action isEqualToString:@"reset"]) {
      auto root = model->Draft().game_data_root;
      model->Draft() = Values{};
      model->Draft().game_data_root = root;
      PushState();
      return;
    }
    if ([action isEqualToString:@"save"]) {
      model->Save();
      PushState();
      return;
    }
    if ([action isEqualToString:@"verify"]) {
      model->Verify();
      PushState();
      return;
    }
    if ([action isEqualToString:@"play"]) {
      model->Play();
      PushState();
      return;
    }
    if ([action isEqualToString:@"chooseFolder"]) {
      NSOpenPanel* panel = [NSOpenPanel openPanel];
      [panel setTitle:@"Choose your Cosmic Destruction game folder"];
      [panel setCanChooseDirectories:YES];
      [panel setCanChooseFiles:NO];
      [panel setAllowsMultipleSelection:NO];
      [panel setCanCreateDirectories:NO];
      [panel beginSheetModalForWindow:panel_window completionHandler:^(NSModalResponse resp) {
        if (resp == NSModalResponseOK) {
          const char* p = [[[panel URLs] firstObject] fileSystemRepresentation];
          if (p && *p && model) {
            model->SelectGameFolder(std::filesystem::path(p));
            model->Verify();
            PushState(true);
          }
        }
      }];
      return;
    }
    if ([action isEqualToString:@"chooseHdFolder"]) {
      NSOpenPanel* panel = [NSOpenPanel openPanel];
      [panel setTitle:@"Choose HD Texture Pack folder"];
      [panel setCanChooseDirectories:YES];
      [panel setCanChooseFiles:NO];
      [panel setAllowsMultipleSelection:NO];
      [panel setCanCreateDirectories:YES];
      const auto current = EffectiveHdPackDir(model->Draft());
      if (!current.empty()) {
        std::error_code ec;
        if (std::filesystem::is_directory(current, ec)) {
          [panel setDirectoryURL:[NSURL fileURLWithPath:[NSString stringWithUTF8String:current.c_str()] isDirectory:YES]];
        }
      }
      [panel beginSheetModalForWindow:panel_window completionHandler:^(NSModalResponse resp) {
        if (resp == NSModalResponseOK) {
          const char* p = [[[panel URLs] firstObject] fileSystemRepresentation];
          if (p && *p && model && !model->Locked(Field::HdTexturePackDir)) {
            model->Draft().hd_texture_pack_dir = p;
            RefreshHdCounts(true);
            PushState(true);
          }
        }
      }];
      return;
    }
    if ([action isEqualToString:@"openHdFolder"]) {
      OpenFolderInFinder(EffectiveHdPackDir(model->Draft(), multi_game));
      return;
    }
    if ([action isEqualToString:@"generateHd"]) {
      RefreshHdCounts(true);
      const auto dump_dir = EffectiveHdDumpDir(multi_game);
      const auto pack_dir = EffectiveHdPackDir(model->Draft(), multi_game);
      const auto game_root = model->GameRoot();
      if (hd_state.ready_count == 0 && game_root.empty()) {
        hd_state.message = "Select your game folder first to extract and generate HD textures.";
        PushState(true);
        return;
      }
      std::string err;
      if (hd_gen.Start(dump_dir, pack_dir, game_root, err)) {
        hd_was_running = true;
        hd_state.running = true;
        hd_state.done = 0;
        hd_state.total = hd_state.ready_count;
        hd_state.message = "Extracting & upscaling game textures...";
      } else {
        hd_state.message = err;
      }
      PushState(true);
      return;
    }
    if ([action isEqualToString:@"cancelHd"]) {
      hd_gen.Cancel();
      hd_was_running = false;
      hd_state.running = false;
      hd_state.message = "HD texture generation cancelled.";
      RefreshHdCounts(true);
      PushState(true);
      return;
    }
    if ([action isEqualToString:@"drag"]) {
      NSEvent* ev = [NSApp currentEvent];
      if (panel_window && ev && (ev.type == NSEventTypeLeftMouseDown || ev.type == NSEventTypeLeftMouseDragged)) {
        [panel_window performWindowDragWithEvent:ev];
      }
      return;
    }
    if ([action isEqualToString:@"quit"]) {
      if (model) model->Cancel();
      if (on_quit) on_quit();
    }
  }
};

}  // namespace cosmic::launcher

@interface CosmicLauncherWebDelegate : NSObject <WKScriptMessageHandler, NSWindowDelegate>
@property (nonatomic, assign) cosmic::launcher::WebViewWindow::Impl* impl;
@end

@interface CosmicLauncherDragView : NSView
@end

@implementation CosmicLauncherDragView
- (BOOL)mouseDownCanMoveWindow {
  return YES;
}
- (void)mouseDown:(NSEvent*)event {
  [self.window performWindowDragWithEvent:event];
}
@end

@implementation CosmicLauncherWebDelegate
- (void)userContentController:(WKUserContentController*)userContentController
      didReceiveScriptMessage:(WKScriptMessage*)message {
  (void)userContentController;
  if (self.impl && [message.body isKindOfClass:[NSDictionary class]]) {
    self.impl->HandleMessage((NSDictionary*)message.body);
  }
}
- (void)windowWillClose:(NSNotification*)notification {
  (void)notification;
  if (self.impl && !self.impl->closing_for_launch) {
    if (self.impl->model) self.impl->model->Cancel();
    if (self.impl->on_quit) self.impl->on_quit();
  }
}
@end

namespace cosmic::launcher {

WebViewWindow::WebViewWindow(void* host_native_view, std::shared_ptr<Model> model, std::function<void()> on_quit,
                             std::optional<MultiGameConfig> multi_game)
    : impl_(std::make_unique<Impl>()) {
  impl_->model = std::move(model);
  impl_->on_quit = std::move(on_quit);
  impl_->multi_game = std::move(multi_game);
  if (host_native_view) {
    NSView* view = (__bridge NSView*)host_native_view;
    impl_->host_window = view.window;
  }
}

WebViewWindow::~WebViewWindow() {
  CloseAndRestoreHost(false);
}

void WebViewWindow::Show() {
  @autoreleasepool {
    if (impl_->panel_window) return;
    if (impl_->host_window) [impl_->host_window orderOut:nil];

    CosmicLauncherWebDelegate* del = [[CosmicLauncherWebDelegate alloc] init];
    del.impl = impl_.get();
    impl_->delegate = del;

    WKWebViewConfiguration* cfg = [[WKWebViewConfiguration alloc] init];
    [cfg.userContentController addScriptMessageHandler:del name:@"cosmic"];

    const NSRect frame = NSMakeRect(0, 0, 960, 620);
    const NSWindowStyleMask mask = NSWindowStyleMaskTitled | NSWindowStyleMaskClosable |
                                   NSWindowStyleMaskMiniaturizable | NSWindowStyleMaskFullSizeContentView;
    NSWindow* win = [[NSWindow alloc] initWithContentRect:frame styleMask:mask backing:NSBackingStoreBuffered defer:NO];
    win.title = impl_->multi_game
                    ? [NSString stringWithUTF8String:impl_->multi_game->window_title.c_str()]
                    : @"cosmicR";
    win.titleVisibility = NSWindowTitleHidden;
    win.titlebarAppearsTransparent = YES;
    win.appearance = [NSAppearance appearanceNamed:NSAppearanceNameDarkAqua];
    win.backgroundColor = [NSColor colorWithSRGBRed:0.027 green:0.039 blue:0.031 alpha:1.0];
    win.movableByWindowBackground = YES;
    win.releasedWhenClosed = NO;
    win.delegate = del;
    [win center];

    NSView* container = [[NSView alloc] initWithFrame:frame];
    container.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;

    WKWebView* wv = [[WKWebView alloc] initWithFrame:container.bounds configuration:cfg];
    wv.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    [wv setValue:@NO forKey:@"drawsBackground"];
    [wv loadHTMLString:kLauncherHtml baseURL:nil];
    [container addSubview:wv];

    // Native titlebar drag strip (avoids traffic lights at x < 76) since WKWebView ignores -webkit-app-region.
    constexpr CGFloat kTrafficLightsRight = 76.0;
    constexpr CGFloat kDragHeight = 40.0;
    CosmicLauncherDragView* drag_view = [[CosmicLauncherDragView alloc]
        initWithFrame:NSMakeRect(kTrafficLightsRight, frame.size.height - kDragHeight,
                                 frame.size.width - kTrafficLightsRight, kDragHeight)];
    drag_view.autoresizingMask = NSViewWidthSizable | NSViewMinYMargin;
    [container addSubview:drag_view];

    win.contentView = container;

    impl_->panel_window = win;
    impl_->webview = wv;

    [win makeKeyAndOrderFront:nil];
    [NSApp activateIgnoringOtherApps:YES];

    auto* raw_impl = impl_.get();
    raw_impl->RefreshHdCounts(true);
    impl_->tick_timer = [NSTimer scheduledTimerWithTimeInterval:0.03 repeats:YES block:^(NSTimer*) {
      if (raw_impl->model) {
        raw_impl->model->Tick();
        raw_impl->TickHdGen();
        raw_impl->PushState();
      }
    }];
  }
}

void WebViewWindow::CloseAndRestoreHost(bool restore_host) {
  @autoreleasepool {
    impl_->hd_gen.Cancel();
    if (impl_->tick_timer) {
      [impl_->tick_timer invalidate];
      impl_->tick_timer = nil;
    }
    if (impl_->webview) {
      [impl_->webview.configuration.userContentController removeScriptMessageHandlerForName:@"cosmic"];
      impl_->webview = nil;
    }
    if (impl_->panel_window) {
      impl_->closing_for_launch = true;
      impl_->panel_window.delegate = nil;
      [impl_->panel_window orderOut:nil];
      [impl_->panel_window close];
      impl_->panel_window = nil;
    }
    impl_->delegate = nil;
    if (impl_->host_window) {
      if (restore_host) {
        [impl_->host_window makeKeyAndOrderFront:nil];
      }
      impl_->host_window = nil;
    }
  }
}

}  // namespace cosmic::launcher
