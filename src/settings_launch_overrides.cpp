#include "settings_launch_overrides.h"
#include <rex/setting.h>
#include <rex/settings_registry.h>
#include <algorithm>
#include <cstdlib>
#include <string_view>

namespace cosmic::settings {
bool ApplySavedLaunchFlag(std::string_view name, std::string_view value) {
  auto& reg = REX_SETTINGS();
  if (auto found = reg.Find(name); found && (*found)->GetLayer() >= rex::SettingLayer::kEnvironment) {
    return true;
  }
  return static_cast<bool>(reg.SetText(rex::SettingLayer::kFile, name, value));
}

std::vector<Field> ExplicitLaunchLocks() {
  static constexpr std::pair<Field, const char*> bindings[] = {
      {Field::RenderResolution, "nxr.resolution_scale"},
      {Field::OutputSize, "ui.window_width"}, {Field::OutputSize, "ui.window_height"},
      {Field::Fullscreen, "ui.fullscreen"}, {Field::Antialiasing, "nxr.antialiasing"},
      {Field::FrameRateMode, "ui.video_mode_refresh_rate"},
      {Field::Vsync, "nxr.present_mode"}, {Field::GameDataRoot, "title.game_root"},
      {Field::GraphicsBackend, "cosmic.backend"}, {Field::GraphicsBackend, "cosmic.metal_guest"},
      {Field::MetalMsaa, "native_metal.msaa"}, {Field::MetalShadowScale, "native_metal.shadow_scale"},
      {Field::MetalAnisotropy, "native_metal.anisotropy"},
      {Field::MetalAnisotropy, "native_metal_anisotropy"},
      {Field::MetalCasSharpness, "native_metal.cas_sharpness"},
      {Field::MetalCasSharpness, "native_metal_cas_sharpness"},
      {Field::MetalFxaa, "native_metal.fxaa"}, {Field::MetalFxaa, "native_metal_fxaa"},
      {Field::MetalHalfResLights, "native_metal.half_res_lights"},
      {Field::MetalHalfResLights, "native_metal_half_res_lights"},
      {Field::MetalFx, "native_metal.metalfx"}, {Field::MetalFxTemporal, "native_metal.metalfx_temporal"},
      {Field::MetalStandalone, "native_metal.standalone"}, {Field::MetalStandalone, "gpu.driver"},
      {Field::AudioMute, "apu.mute"},
      {Field::HdTextures, "native_metal.texture_pack_dir"},
      {Field::HdExtraTextures, "native_metal.texture_extra_pack_dir"},
      {Field::HdTexturePackDir, "native_metal.texture_pack_dir"},
      {Field::HdTextureDump, "native_metal.texture_dump_dir"},
      {Field::KeyboardMouse, "hid.mnk_mode"}, {Field::KeyboardMouse, "mnk_mode"},
      {Field::MouseCamera, "hid.mnk_mouse"}, {Field::MouseCamera, "mnk_mouse"},
      {Field::MouseSensitivity, "hid.mnk_sensitivity"},
  };
  auto& reg = REX_SETTINGS();
  std::vector<Field> result;
  for (const auto& [field, name] : bindings) {
    auto found = reg.Find(name);
    if (!found) continue;
    const auto layer = (*found)->GetLayer();
    if ((layer == rex::SettingLayer::kCommandLine || layer == rex::SettingLayer::kEnvironment) &&
        std::find(result.begin(), result.end(), field) == result.end()) {
      result.push_back(field);
    }
  }
  const char* hud_owner = std::getenv("COSMICR_HUD_CONTROL");
  const bool launcher_hud = hud_owner && std::string_view(hud_owner) == "launcher";
  if (std::getenv("MTL_HUD_ENABLED") && !launcher_hud) result.push_back(Field::MetalHud);
  return result;
}
}  // namespace cosmic::settings
