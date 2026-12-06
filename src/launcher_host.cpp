#include "launcher_host.h"
#include "launcher_platform.h"
#include "settings_launch_overrides.h"
#include <rex/logging/log_category.h>
#include <rex/setting.h>
#include <rex/settings_registry.h>
#include <algorithm>
#include <cmath>
#include <cstdlib>
#include <map>

namespace cosmic::launcher {
using namespace settings;
namespace {
bool Explicit(const char* key) {
  auto found = REX_SETTINGS().Find(key);
  if (!found) return false;
  const auto layer = (*found)->GetLayer();
  return layer == rex::SettingLayer::kCommandLine || layer == rex::SettingLayer::kEnvironment;
}
std::string GetSettingText(const char* key) {
  auto found = REX_SETTINGS().Find(key);
  return found ? (*found)->GetText() : std::string{};
}
std::string BaselineValue(const char* key) {
  auto found = REX_SETTINGS().Find(key);
  if (!found) return {};
  if (Explicit(key)) return (*found)->GetDefaultText();
  return (*found)->GetText();
}
int Integer(const char* key, int fallback) {
  try { return std::stoi(BaselineValue(key)); } catch (...) { return fallback; }
}
bool Boolean(const char* key, bool fallback) {
  const auto text = BaselineValue(key);
  return text == "true" || text == "1" ? true : text == "false" || text == "0" ? false : fallback;
}
std::filesystem::path ConfigPath(const std::filesystem::path& executable) {
  auto beside_app = executable;
  if (executable.filename() == "MacOS" && executable.parent_path().filename() == "Contents")
    beside_app = executable.parent_path().parent_path().parent_path();
  if (std::filesystem::is_regular_file(beside_app / "portable.txt")) return beside_app / "cosmicR-data/config.toml";
  const char* home = std::getenv("HOME");
  if (!home || !*home) throw std::runtime_error("Could not locate your home folder for preferences.");
  return std::filesystem::path(home) / "Library/Application Support/cosmicR/config.toml";
}
}  // namespace

Host::Host() = default;
Host::~Host() = default;

bool Host::Configure(const std::filesystem::path& executable, std::string& error) {
  try {
    Values baseline;
    auto scale = BaselineValue("nxr.resolution_scale");
    if (scale == "3" || scale == "3.0") baseline.render_resolution = RenderResolution::Native4K;
    else if (scale == "2" || scale == "2.0") baseline.render_resolution = RenderResolution::Native1440;
    else if (scale == "1.5") baseline.render_resolution = RenderResolution::Native1080;
    else if (scale == "0" || scale == "0.0" || scale.empty()) baseline.render_resolution = RenderResolution::Automatic;
    baseline.output_width = std::max(320, Integer("ui.window_width", 1280));
    baseline.output_height = std::max(180, Integer("ui.window_height", 720));
    if (Integer("ui.window_width", 0) == 0) baseline.output_width = 1280;
    if (Integer("ui.window_height", 0) == 0) baseline.output_height = 720;
    baseline.fullscreen = Boolean("ui.fullscreen", true);
    const auto aa_val = BaselineValue("nxr.antialiasing");
    baseline.antialiasing = aa_val == "off" ? Antialiasing::Off : aa_val == "smaa" ? Antialiasing::Smaa : Antialiasing::Fxaa;
    const int rate = Integer("ui.video_mode_refresh_rate", 180);
    baseline.frame_rate_mode = rate == 30 ? FrameRateMode::Fps30 : rate == 60 ? FrameRateMode::Fps60 : rate == 120 ? FrameRateMode::Fps120 : rate == 240 ? FrameRateMode::Uncapped240 : FrameRateMode::Fps180;
    baseline.vsync = BaselineValue("nxr.present_mode") == "vsync";
    const auto backend_val = BaselineValue("cosmic.backend");
    baseline.graphics_backend = (backend_val == "vulkan" || backend_val == "diligent") ? GraphicsBackend::Diligent : GraphicsBackend::Metal;
    const int msaa_val = Integer("native_metal.msaa", 0);
    baseline.metal_msaa = msaa_val == 1 ? MetalMsaa::Msaa1x
                        : msaa_val == 2 ? MetalMsaa::Msaa2x
                        : msaa_val == 4 ? MetalMsaa::Msaa4x
                                        : MetalMsaa::Auto;
    const int shadow_val = Integer("native_metal.shadow_scale", 0);
    baseline.metal_shadow_scale = shadow_val == 1 ? MetalShadowScale::Scale1x
                                : shadow_val == 2 ? MetalShadowScale::Scale2x
                                : shadow_val == 3 ? MetalShadowScale::Scale3x
                                                  : MetalShadowScale::Auto;
    baseline.metal_anisotropy = std::clamp(Integer("native_metal.anisotropy", 16), 0, 16);
    baseline.metal_cas_sharpness = std::clamp(Integer("native_metal.cas_sharpness", 0), 0, 100);
    baseline.metal_fxaa = Boolean("native_metal.fxaa", false);
    baseline.metal_half_res_lights = Boolean("native_metal.half_res_lights", true);
    baseline.metal_fx = Boolean("native_metal.metalfx", false);
    baseline.metal_fx_temporal = Boolean("native_metal.metalfx_temporal", false);
    baseline.metal_standalone = Boolean("native_metal.standalone", true);
    baseline.audio_mute = Boolean("apu.mute", false);
    const auto pack_val = BaselineValue("native_metal.texture_pack_dir");
    if (!pack_val.empty()) {
      baseline.hd_textures = true;
      baseline.hd_texture_pack_dir = pack_val;
    }
    const auto dump_val = BaselineValue("native_metal.texture_dump_dir");
    if (!dump_val.empty()) {
      baseline.hd_texture_dump = true;
    }
    baseline.keyboard_mouse = Boolean("hid.mnk_mode", false);
    baseline.mouse_camera = Explicit("hid.mnk_mouse") ? Boolean("hid.mnk_mouse", true)
                          : (baseline.keyboard_mouse ? Boolean("hid.mnk_mouse", true) : true);
    {
      double sens = 1.0;
      try {
        const auto s = BaselineValue("hid.mnk_sensitivity");
        if (!s.empty()) sens = std::stod(s);
      } catch (...) {
      }
      baseline.mouse_sensitivity = std::clamp(int(std::lround(sens * 100.0)), 10, 300);
    }
    baseline.game_data_root = BaselineValue("title.game_root");
    if (!baseline.game_data_root.empty()) baseline.game_data_root = std::filesystem::absolute(baseline.game_data_root);
    auto locks = ExplicitLaunchLocks();
    setenv("COSMICR_HUD_CONTROL", "launcher", 1);
    settings_ = std::make_shared<Store>(ConfigPath(executable), baseline, Session{{}, locks});
    const auto loaded = settings_->Load();
    std::map<Field, std::string> descriptions;
    const std::pair<Field, const char*> keys[] = {
      {Field::RenderResolution, "nxr.resolution_scale"}, {Field::OutputSize, "ui.window_width"},
      {Field::Fullscreen, "ui.fullscreen"}, {Field::Antialiasing, "nxr.antialiasing"},
      {Field::FrameRateMode, "ui.video_mode_refresh_rate"}, {Field::Vsync, "nxr.present_mode"},
      {Field::GameDataRoot, "title.game_root"}, {Field::GraphicsBackend, "cosmic.backend"},
      {Field::MetalMsaa, "native_metal.msaa"}, {Field::MetalShadowScale, "native_metal.shadow_scale"},
      {Field::MetalAnisotropy, "native_metal.anisotropy"},
      {Field::MetalCasSharpness, "native_metal.cas_sharpness"},
      {Field::MetalFxaa, "native_metal.fxaa"},
      {Field::MetalHalfResLights, "native_metal.half_res_lights"},
      {Field::MetalFx, "native_metal.metalfx"}, {Field::MetalFxTemporal, "native_metal.metalfx_temporal"},
      {Field::MetalStandalone, "native_metal.standalone"},
      {Field::AudioMute, "apu.mute"}, {Field::HdTextures, "native_metal.texture_pack_dir"},
      {Field::HdExtraTextures, "native_metal.texture_extra_pack_dir"},
      {Field::HdTexturePackDir, "native_metal.texture_pack_dir"},
      {Field::HdTextureDump, "native_metal.texture_dump_dir"},
      {Field::KeyboardMouse, "hid.mnk_mode"},
      {Field::MouseCamera, "hid.mnk_mouse"},
      {Field::MouseSensitivity, "hid.mnk_sensitivity"}};
    for (const auto& [field, key] : keys) descriptions[field] = GetSettingText(key);
    descriptions[Field::OutputSize] = GetSettingText("ui.window_width") + " x " + GetSettingText("ui.window_height");
    if (const char* hud = std::getenv("MTL_HUD_ENABLED")) descriptions[Field::MetalHud] = hud;
    std::optional<std::filesystem::path> root_override;
    if (std::find(locks.begin(), locks.end(), Field::GameDataRoot) != locks.end()) {
      const auto root_text = GetSettingText("title.game_root");
      if (!root_text.empty()) root_override = std::filesystem::absolute(root_text);
    }
    model_ = std::make_shared<Model>(settings_, VerifyGameDirectory,
        [this](const LaunchPlan& plan, const auto& root, std::string& err) { return Prepare(plan, root, err); },
        descriptions, root_override);
    if (!loaded.ok()) model_->SetError("Preferences could not be loaded: " + loaded.errors.front().message);
    controls_hud_ = true;
    model_->SetLiveHudAvailable(controls_hud_);
    if (loaded.ok() && settings_->BuildLaunchPlan().metal_hud)
      setenv("MTL_HUD_ENABLED", *settings_->BuildLaunchPlan().metal_hud ? "1" : "0", 1);
    if (!model_->Locked(Field::Fullscreen)) (void)REX_SETTINGS().SetText("ui.fullscreen", "false");
    if (!model_->Locked(Field::OutputSize)) {
      (void)REX_SETTINGS().SetText("ui.window_width", "1280");
      (void)REX_SETTINGS().SetText("ui.window_height", "800");
    }
    return true;
  } catch (const std::exception& e) { error = e.what(); return false; }
}

void Host::ApplyMetalHud() {
  if (!native_view_ || !model_) return;
  const bool enabled = model_->Draft().metal_hud;
  if (applied_hud_ == enabled) return;
  if (SetMetalHudVisible(native_view_, enabled)) {
    applied_hud_ = enabled;
    REXLOG_INFO("[cosmic_launcher] Metal HUD visibility={}", enabled);
  }
}

bool Host::Start(rex::ui::IUISystem& ui, const std::filesystem::path& default_game_root,
                 std::function<void(std::filesystem::path)> on_play,
                 std::function<void()> on_quit) {
  ui_ = &ui;
  on_play_ = std::move(on_play);
  quit_ = std::move(on_quit);
  auto native = ui.GetNativeWindow();
  if (!native || !native->window || !model_) {
    REXLOG_ERROR("[cosmic_launcher] Launcher presentation unavailable; guest was not started.");
    if (quit_) quit_();
    return false;
  }
  native_window_ = native->window;
  native_view_ = ContentViewFromNativeWindow(native_window_);
  if (model_->GameRoot().empty() && !default_game_root.empty()) {
    model_->SelectGameFolder(default_game_root);
  }
  webview_ = std::make_unique<WebViewWindow>(native_view_, model_, quit_);
  webview_->Show();
  if (!model_->GameRoot().empty()) model_->Verify();
  REXLOG_INFO("[cosmic_launcher] Native WKWebView launcher ready; waiting for Play.");
  return true;
}

bool Host::Prepare(const LaunchPlan& plan, const std::filesystem::path& root, std::string& error) {
  if (!on_play_ || !ui_) { error = "Launcher startup is not ready."; return false; }
  auto& reg = REX_SETTINGS();
  for (const auto& item : plan.cvars) {
    if (!reg.Find(item.name)) {
      error = "Required setting is unavailable: " + item.name;
      return false;
    }
  }
  std::vector<CvarValue> previous;
  for (const auto& item : plan.cvars) {
    previous.push_back({item.name, GetSettingText(item.name.c_str())});
    if (!reg.SetText(rex::SettingLayer::kRuntime, item.name, item.value)) {
      for (auto it = previous.rbegin(); it != previous.rend(); ++it) {
        (void)reg.SetText(rex::SettingLayer::kRuntime, it->name, it->value);
      }
      error = "Could not apply " + item.name + ". Game has not started.";
      return false;
    }
  }
  if (!model_->Locked(Field::OutputSize) && native_window_ &&
      !SetWindowLogicalSize(native_window_, model_->Draft().output_width, model_->Draft().output_height)) {
    for (auto it = previous.rbegin(); it != previous.rend(); ++it) {
      (void)reg.SetText(rex::SettingLayer::kRuntime, it->name, it->value);
    }
    error = "Could not apply the requested output size. Choose another size.";
    return false;
  }
  bool needs_relaunch = false;
  bool desired_hud = InitialProcessMetalHud();
  if (plan.metal_hud) {
    desired_hud = *plan.metal_hud;
    if (desired_hud != InitialProcessMetalHud()) {
      REXLOG_INFO("[cosmic_launcher] Desired Metal HUD ({}) differs from process launch state ({}). Relaunching in-place...",
                  desired_hud, InitialProcessMetalHud());
      needs_relaunch = true;
    } else {
      setenv("MTL_HUD_ENABLED", desired_hud ? "1" : "0", 1);
    }
  }
  if (auto rate_setting = reg.Find("ui.video_mode_refresh_rate");
      rate_setting && (*rate_setting)->IsRestartPending()) {
    REXLOG_INFO("[cosmic_launcher] Refresh rate changed to {} Hz (kRestart). Relaunching in-place...",
                (*rate_setting)->GetText());
    needs_relaunch = true;
  }
  {
    const bool cur_no_xenos = (GetSettingText("gpu.driver") == "none");
    const bool want_no_xenos =
        (model_->Draft().graphics_backend == GraphicsBackend::Metal && model_->Draft().metal_standalone);
    if (cur_no_xenos != want_no_xenos) {
      REXLOG_INFO("[cosmic_launcher] Direct Metal (No Xenos) changed ({} -> {}). Relaunching in-place...",
                  cur_no_xenos, want_no_xenos);
      needs_relaunch = true;
    }
  }
  if (needs_relaunch) {
    if (settings_) settings_->Save();
    RelaunchWithMetalHud(desired_hud, true);
    return true;
  }
  std::weak_ptr<Model> weak = model_;
  ui_->PostTask([this, weak, root] {
    auto model = weak.lock();
    if (!model || !model->CanResume()) return;
    if (webview_) {
      webview_->CloseAndRestoreHost();
      webview_.reset();
    }
    on_play_(root);
    applied_hud_.reset();
    ApplyMetalHud();
  });
  return true;
}

void Host::Cancel() { if (model_) model_->Cancel(); }
}  // namespace cosmic::launcher
