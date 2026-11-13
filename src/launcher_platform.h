#pragma once
#include <filesystem>
#include <optional>
namespace cosmic::launcher {
std::optional<std::filesystem::path> ChooseGameFolder();
// UI-thread helpers. Neither creates a window, device or command queue.
bool SetMetalHudVisible(void* native_view, bool enabled);
bool ConfigureMetalHudLayer(void* metal_layer, bool enabled, bool primary);
bool InitialProcessMetalHud();
void SaveMetalHudPreference(bool enable);
void RestartApplication();
void RelaunchWithMetalHud(bool enable_metal_hud, bool skip_launcher);
}
