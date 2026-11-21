#pragma once
#include "launcher_model.h"
#include "launcher_view.h"
#include "launcher_webview.h"
#include <rex/ui/ui_system.h>
#include <filesystem>
#include <functional>
#include <memory>
#include <optional>
#include <string>

namespace cosmic::launcher {
// App lifetime glue; never owns a guest or a second rendering device.
class Host {
 public:
  Host();
  ~Host();
  bool Configure(const std::filesystem::path& executable_folder, std::string& error);
  bool Start(rex::ui::IUISystem& ui, const std::filesystem::path& default_game_root,
             std::function<void(std::filesystem::path)> on_play,
             std::function<void()> on_quit);
  void Cancel();
  void ApplyMetalHud();
 private:
  std::shared_ptr<settings::Store> settings_;
  std::shared_ptr<Model> model_;
  std::unique_ptr<WebViewWindow> webview_;
  std::function<void()> quit_;
  std::function<void(std::filesystem::path)> on_play_;
  rex::ui::IUISystem* ui_ = nullptr;
  void* native_window_ = nullptr;
  void* native_view_ = nullptr;
  bool controls_hud_ = false;
  std::optional<bool> applied_hud_;
  bool Prepare(const settings::LaunchPlan&, const std::filesystem::path&, std::string& error);
};
}  // namespace cosmic::launcher
