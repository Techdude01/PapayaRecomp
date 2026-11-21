#pragma once
#include "launcher_model.h"
#include "launcher_view.h"
#include "launcher_webview.h"
#include <rex/rex_app.h>

namespace cosmic::launcher {
// App lifetime glue; never owns a guest or a second rendering device.
class Host {
 public:
  Host();
  ~Host();
  bool Configure(const std::filesystem::path& executable_folder, std::string& error);
  void CreateDialog(rex::ui::ImGuiDrawer* drawer, std::function<void()> quit);
  std::optional<rex::PathConfig> Finalize(const rex::PathConfig& defaults,
      std::function<void(rex::PathConfig)> resume, rex::ui::Window* window,
      std::function<void(std::function<void()>)> defer);
  void Cancel();
  void ConfigureFonts(ImFontAtlas* atlas);
  void ApplyMetalHud();
 private:
  class Dialog;
  std::shared_ptr<settings::Store> settings_;
  std::shared_ptr<Model> model_;
  std::unique_ptr<Dialog> dialog_;
  std::unique_ptr<WebViewWindow> webview_;
  std::function<void()> quit_;
  rex::PathConfig paths_;
  std::function<void(rex::PathConfig)> resume_;
  std::function<void(std::function<void()>)> defer_;
  rex::ui::Window* window_ = nullptr;
  Fonts fonts_;
  bool controls_hud_ = false;
  std::optional<bool> applied_hud_;
  bool Prepare(const settings::LaunchPlan&, const std::filesystem::path&, std::string& error);
};
}  // namespace cosmic::launcher
