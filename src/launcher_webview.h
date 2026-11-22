#pragma once

#include "launcher_model.h"
#include <functional>
#include <memory>

namespace cosmic::launcher {

// Native macOS dark-titlebar NSWindow hosting a WKWebView pre-launch UI.
// Completely destroyed when CloseAndRestoreHost() runs before game start.
class WebViewWindow {
 public:
  WebViewWindow(void* host_native_view, std::shared_ptr<Model> model, std::function<void()> on_quit);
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
