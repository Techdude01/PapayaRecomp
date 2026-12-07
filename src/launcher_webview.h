#pragma once

#include "launcher_model.h"
#include <filesystem>
#include <functional>
#include <memory>
#include <optional>
#include <string>
#include <vector>

namespace cosmic::launcher {

struct GameChoice {
  std::string id;
  std::string title;
  std::string subtitle;
  std::string title_id;
  std::string accent_hex = "#34d399";
  bool available = true;
};

struct MultiGameConfig {
  std::string brand_name = "PAPAYA";
  std::string brand_sub = "BEN 10 LAUNCHER";
  std::string window_title = "Papaya";
  std::vector<GameChoice> games;
  std::string selected_id;
  std::function<std::shared_ptr<Model>(const std::string& game_id)> on_switch_game;
  std::function<std::filesystem::path(const std::string& game_id)> default_hd_pack_dir;
  std::function<std::filesystem::path(const std::string& game_id)> default_hd_dump_dir;
};

// Native macOS dark-titlebar NSWindow hosting a WKWebView pre-launch UI.
// Completely destroyed when CloseAndRestoreHost() runs before game start.
class WebViewWindow {
 public:
  WebViewWindow(void* host_native_view, std::shared_ptr<Model> model, std::function<void()> on_quit,
                std::optional<MultiGameConfig> multi_game = std::nullopt);
  ~WebViewWindow();

  WebViewWindow(const WebViewWindow&) = delete;
  WebViewWindow& operator=(const WebViewWindow&) = delete;

  void Show();
  void CloseAndRestoreHost(bool restore_host = true);

  struct Impl;
 private:
  std::unique_ptr<Impl> impl_;
};

}  // namespace cosmic::launcher
