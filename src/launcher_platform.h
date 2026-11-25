#pragma once
#include <cstdint>
#include <filesystem>
#include <memory>
#include <optional>
#include <string>
namespace cosmic::launcher {
std::optional<std::filesystem::path> ChooseGameFolder();
bool OpenFolderInFinder(const std::filesystem::path& dir);

struct HdGenProgress {
  bool running = false;
  bool finished = false;
  bool ok = false;
  int done = 0;
  int total = 0;
  std::string message;
};

class HdPackGenerator {
 public:
  HdPackGenerator();
  ~HdPackGenerator();
  HdPackGenerator(const HdPackGenerator&) = delete;
  HdPackGenerator& operator=(const HdPackGenerator&) = delete;

  bool Start(const std::filesystem::path& input_dir,
             const std::filesystem::path& output_dir,
             const std::filesystem::path& game_root,
             std::string& error);
  void Cancel();
  HdGenProgress Poll();

 private:
  struct Impl;
  std::unique_ptr<Impl> impl_;
};

// UI-thread helpers. Neither creates a window, device or command queue.
bool SetMetalHudVisible(void* native_view, bool enabled);
bool ConfigureMetalHudLayer(void* metal_layer, bool enabled, bool primary);
bool InitialProcessMetalHud();
void SaveMetalHudPreference(bool enable);
void RestartApplication();
void RelaunchWithMetalHud(bool enable_metal_hud, bool skip_launcher);
// Cocoa NativeWindow (NSWindow*) helpers for ReXGlue v0.11.0.
void* ContentViewFromNativeWindow(void* ns_window);
void GetWindowSizes(void* ns_window, uint32_t& phys_w, uint32_t& phys_h,
                    uint32_t& log_w, uint32_t& log_h);
bool SetWindowLogicalSize(void* ns_window, uint32_t w, uint32_t h);
void SetWindowTitle(void* ns_window, const char* title);
void ShowHostWindow(void* ns_window, bool fullscreen = false);
}
