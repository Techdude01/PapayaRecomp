#include "settings_launch_overrides.h"
#include <rex/cvar.h>
#include <algorithm>
#include <cstdlib>
#include <string_view>

namespace cosmic::settings {
bool ApplySavedLaunchFlag(std::string_view name, std::string_view value) {
  if (rex::cvar::GetFlagSource(name) >= rex::cvar::Source::kEnvironment) return true;
  return rex::cvar::SetFlagByName(name, value);
}

std::vector<Field> ExplicitLaunchLocks() {
  static constexpr std::pair<Field, const char*> bindings[] = {
      {Field::RenderResolution, "native_x_renderer_resolution_scale"},
      {Field::OutputSize, "window_width"}, {Field::OutputSize, "window_height"},
      {Field::Fullscreen, "fullscreen"}, {Field::Antialiasing, "native_x_renderer_antialiasing"},
      {Field::FrameRateMode, "video_mode_refresh_rate"},
      {Field::Vsync, "native_x_renderer_present_mode"}, {Field::GameDataRoot, "game_data_root"},
      {Field::GraphicsBackend, "native_x_renderer_backend"}, {Field::GraphicsBackend, "native_metal_guest"},
      {Field::MetalMsaa, "native_metal_msaa"}, {Field::MetalFx, "native_metal_metalfx"},
  };
  std::vector<Field> result;
  for (const auto& [field, name] : bindings) {
    const auto source = rex::cvar::GetFlagSource(name);
    if ((source == rex::cvar::Source::kCommandLine || source == rex::cvar::Source::kEnvironment) &&
        std::find(result.begin(), result.end(), field) == result.end()) result.push_back(field);
  }
  const char* hud_owner = std::getenv("COSMICR_HUD_CONTROL");
  const bool launcher_hud = hud_owner && std::string_view(hud_owner) == "launcher";
  if (std::getenv("MTL_HUD_ENABLED") && !launcher_hud) result.push_back(Field::MetalHud);
  return result;
}
}  // namespace cosmic::settings
