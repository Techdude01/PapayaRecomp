#include "launcher_host.h"
#include "launcher_platform.h"
#include "launcher_view.h"
#include "settings_launch_overrides.h"
#include <rex/cvar.h>
#include <rex/logging.h>
#include <rex/ui/imgui_dialog.h>
#include <algorithm>
#include <cstdlib>
#include <map>

REXCVAR_DEFINE_BOOL(cosmic_launcher, true, "cosmicR", "Open the pre-launch settings screen before starting the game");

namespace cosmic::launcher {
using namespace settings;
namespace {
bool Explicit(const char* key) {
  auto source = rex::cvar::GetFlagSource(key);
  return source == rex::cvar::Source::kCommandLine || source == rex::cvar::Source::kEnvironment;
}
std::string BaselineValue(const char* key) {
  if (Explicit(key)) {
    if (auto* info = rex::cvar::GetFlagInfo(key)) return info->default_value;
  }
  return rex::cvar::GetFlagByName(key);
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
}

class Host::Dialog final : public rex::ui::ImGuiDialog {
 public:
  Dialog(rex::ui::ImGuiDrawer* drawer, std::shared_ptr<Model> model, std::function<void()> quit, Host& host)
      : ImGuiDialog(drawer), model_(std::move(model)), quit_(std::move(quit)), host_(host) { view_.fonts = host.fonts_; }
  bool NeedsPaint() const override { return !model_->Started(); }
 protected:
  void OnDraw(ImGuiIO&) override {
    model_->Tick();
    auto actions = launcher::Draw(view_, *model_);
    host_.ApplyMetalHud();
    if (actions.browse) if (auto path = ChooseGameFolder()) model_->SelectGameFolder(*path);
    if (actions.quit) { model_->Cancel(); quit_(); }
  }
 private:
  std::shared_ptr<Model> model_;
  std::function<void()> quit_;
  View view_;
  Host& host_;
};
Host::Host() = default;
Host::~Host() = default;

bool Host::Configure(const std::filesystem::path& executable, std::string& error) {
  try {
    Values baseline;
    auto scale = BaselineValue("native_x_renderer_resolution_scale");
    if (scale == "3" || scale == "3.0") baseline.render_resolution = RenderResolution::Native4K;
    else if (scale == "2" || scale == "2.0") baseline.render_resolution = RenderResolution::Native1440;
    else if (scale == "1.5") baseline.render_resolution = RenderResolution::Native1080;
    else if (scale == "0" || scale == "0.0" || scale.empty()) baseline.render_resolution = RenderResolution::Automatic;
    baseline.output_width = std::max(320, Integer("window_width", 1280));
    baseline.output_height = std::max(180, Integer("window_height", 720));
    // Zero means the SDK app default; it is not a 320x180 preference.
    if (Integer("window_width", 0) == 0) baseline.output_width = 1280;
    if (Integer("window_height", 0) == 0) baseline.output_height = 720;
    baseline.fullscreen = Boolean("fullscreen", true);
    const auto aa_val = BaselineValue("native_x_renderer_antialiasing");
    baseline.antialiasing = aa_val == "off" ? Antialiasing::Off : aa_val == "smaa" ? Antialiasing::Smaa : Antialiasing::Fxaa;
    const int rate = Integer("video_mode_refresh_rate", 180);
    baseline.frame_rate_mode = rate == 30 ? FrameRateMode::Fps30 : rate == 60 ? FrameRateMode::Fps60 : rate == 120 ? FrameRateMode::Fps120 : rate == 240 ? FrameRateMode::Uncapped240 : FrameRateMode::Fps180;
    baseline.vsync = BaselineValue("native_x_renderer_present_mode") == "vsync";
    const auto backend_val = BaselineValue("native_x_renderer_backend");
    baseline.graphics_backend = (backend_val == "vulkan" || backend_val == "diligent") ? GraphicsBackend::Diligent : GraphicsBackend::Metal;
    const int msaa_val = Integer("native_metal_msaa", 0);
    baseline.metal_msaa = msaa_val == 1 ? MetalMsaa::Msaa1x : msaa_val == 2 ? MetalMsaa::Msaa2x : MetalMsaa::Auto;
    baseline.metal_fx = Boolean("native_metal_metalfx", false);
    baseline.audio_mute = Boolean("audio_mute", false);
    baseline.game_data_root = BaselineValue("game_data_root");
    if (!baseline.game_data_root.empty()) baseline.game_data_root = std::filesystem::absolute(baseline.game_data_root);
    auto locks = ExplicitLaunchLocks();
    setenv("COSMICR_HUD_CONTROL", "launcher", 1);
    settings_ = std::make_shared<Store>(ConfigPath(executable), baseline, Session{{}, locks});
    const auto loaded = settings_->Load();
    std::map<Field, std::string> descriptions;
    const std::pair<Field, const char*> keys[] = {
      {Field::RenderResolution,"native_x_renderer_resolution_scale"}, {Field::OutputSize,"window_width"},
      {Field::Fullscreen,"fullscreen"}, {Field::Antialiasing,"native_x_renderer_antialiasing"},
      {Field::FrameRateMode,"video_mode_refresh_rate"}, {Field::Vsync,"native_x_renderer_present_mode"},
      {Field::GameDataRoot,"game_data_root"}, {Field::GraphicsBackend,"native_x_renderer_backend"},
      {Field::MetalMsaa,"native_metal_msaa"}, {Field::MetalFx,"native_metal_metalfx"}, {Field::AudioMute,"audio_mute"}};
    for (const auto& [field,key] : keys) descriptions[field] = rex::cvar::GetFlagByName(key);
    descriptions[Field::OutputSize] = rex::cvar::GetFlagByName("window_width") + " x " + rex::cvar::GetFlagByName("window_height");
    if (const char* hud = std::getenv("MTL_HUD_ENABLED")) descriptions[Field::MetalHud] = hud;
    std::optional<std::filesystem::path> root_override;
    if (std::find(locks.begin(), locks.end(), Field::GameDataRoot) != locks.end())
      root_override = std::filesystem::absolute(rex::cvar::GetFlagByName("game_data_root"));
    model_ = std::make_shared<Model>(settings_, VerifyGameDirectory,
        [this](const LaunchPlan& plan, const auto& root, std::string& error) { return Prepare(plan, root, error); },
        descriptions, root_override);
    if (!loaded.ok()) model_->SetError("Preferences could not be loaded: " + loaded.errors.front().message);
    const char* owner = std::getenv("COSMICR_HUD_CONTROL");
    controls_hud_ = true;
    model_->SetLiveHudAvailable(controls_hud_);
    // Managed launcher enables HUD capability before Metal initialization.
    // Visibility is controlled on the actual presentation layer, including
    // the replacement layer created when NativeX takes over.
    if (loaded.ok() && settings_->BuildLaunchPlan().metal_hud)
      setenv("MTL_HUD_ENABLED", *settings_->BuildLaunchPlan().metal_hud ? "1" : "0", 1);
    // Launcher window geometry is temporary UI state. The store still holds
    // the user's game fullscreen/output choices, reapplied before NativeX init.
    if (!model_->Locked(Field::Fullscreen)) rex::cvar::SetFlagByName("fullscreen", "false");
    if (!model_->Locked(Field::OutputSize)) {
      rex::cvar::SetFlagByName("window_width", "1280");
      rex::cvar::SetFlagByName("window_height", "800");
    }
    return true;
  } catch (const std::exception& e) { error = e.what(); return false; }
}
void Host::CreateDialog(rex::ui::ImGuiDrawer* drawer, std::function<void()> quit) {
  quit_ = std::move(quit);
  if (drawer && model_) dialog_ = std::make_unique<Dialog>(drawer, model_, quit_, *this);
}
void Host::ConfigureFonts(ImFontAtlas* atlas) { fonts_ = LoadFonts(atlas); }
void Host::ApplyMetalHud() {
  if (!window_ || !model_) return;
  const bool enabled = model_->Draft().metal_hud;
  if (applied_hud_ == enabled) return;
  if (SetMetalHudVisible(window_->GetNativeWindowHandle(), enabled)) {
    applied_hud_ = enabled;
    REXLOG_INFO("[cosmic_launcher] Metal HUD visibility={}", enabled);
  }
}
std::optional<rex::PathConfig> Host::Finalize(const rex::PathConfig& defaults,
    std::function<void(rex::PathConfig)> resume, rex::ui::Window* window,
    std::function<void(std::function<void()>)> defer) {
  paths_ = defaults; resume_ = std::move(resume); window_ = window; defer_ = std::move(defer);
  if (!dialog_ || !model_) {
    REXLOG_ERROR("[cosmic_launcher] Launcher presentation unavailable; guest was not started.");
    if (window_) window_->RequestClose();
    return std::nullopt;
  }
  // Adopt an auto-discovered root only when neither saved intent nor an explicit
  // override selected one. Saves/user-data paths remain the SDK's resolved paths.
  if (model_->GameRoot().empty() && !defaults.game_data_root.empty()) model_->SelectGameFolder(defaults.game_data_root);
  // Present the native macOS dark-titlebar WKWebView launcher and tear down
  // the ImGui fallback dialog while waiting for Play.
  dialog_.reset();
  webview_ = std::make_unique<WebViewWindow>(window_->GetNativeWindowHandle(), model_, quit_);
  webview_->Show();
  if (!model_->GameRoot().empty()) model_->Verify();
  REXLOG_INFO("[cosmic_launcher] Native WKWebView launcher ready; waiting for Play.");
  return std::nullopt;
}
bool Host::Prepare(const LaunchPlan& plan, const std::filesystem::path& root, std::string& error) {
  if (!resume_ || !window_ || !defer_) { error = "Launcher startup is not ready."; return false; }
  for (const auto& item : plan.cvars) if (!rex::cvar::GetFlagInfo(item.name)) {
    error = "Required setting is unavailable: " + item.name; return false;
  }
  std::vector<CvarValue> previous;
  for (const auto& item : plan.cvars) {
    previous.push_back({item.name, rex::cvar::GetFlagByName(item.name)});
    if (!rex::cvar::SetFlagByName(item.name, item.value)) {
      for (auto it = previous.rbegin(); it != previous.rend(); ++it) rex::cvar::SetFlagByName(it->name, it->value);
      error = "Could not apply " + item.name + ". Game has not started."; return false;
    }
  }
  if (!model_->Locked(Field::OutputSize) &&
      !window_->SetLogicalSize(model_->Draft().output_width, model_->Draft().output_height)) {
    for (auto it = previous.rbegin(); it != previous.rend(); ++it) rex::cvar::SetFlagByName(it->name, it->value);
    error = "Could not apply the requested output size. Choose another size."; return false;
  }
  if (plan.metal_hud) {
    bool desired_hud = *plan.metal_hud;
    if (desired_hud != InitialProcessMetalHud()) {
      REXLOG_INFO("[cosmic_launcher] Desired Metal HUD ({}) differs from process launch state ({}). Relaunching in-place...",
                  desired_hud, InitialProcessMetalHud());
      if (settings_) settings_->Save();
      RelaunchWithMetalHud(desired_hud, true);
      return true;
    }
    setenv("MTL_HUD_ENABLED", desired_hud ? "1" : "0", 1);
  }
  auto paths = paths_; paths.game_data_root = root;
  std::weak_ptr<Model> weak = model_;
  defer_([this, weak, paths] {
    auto model = weak.lock();
    if (!model || !model->CanResume()) return;
    dialog_.reset(); // After the UI frame, before NativeX replaces presentation.
    if (webview_) {
      webview_->CloseAndRestoreHost();
      webview_.reset();
    }
    resume_(paths);
    // NativeX may replace the SDK's CAMetalLayer during resume.
    applied_hud_.reset();
    ApplyMetalHud();
  });
  return true;
}
void Host::Cancel() { if (model_) model_->Cancel(); }
}  // namespace cosmic::launcher
