#pragma once

#include <array>
#include <filesystem>
#include <functional>
#include <optional>
#include <string>
#include <vector>

namespace cosmic::settings {

enum class RenderResolution { Native720, Native1080, Native1440, Native4K, Automatic };
enum class Antialiasing { Off, Fxaa, Smaa };
enum class FrameRateMode { Fps30, Fps60, Fps120, Fps180, Uncapped240, Uncapped };
enum class GraphicsBackend { Diligent, Metal };
enum class MetalMsaa { Auto = 0, Msaa1x = 1, Msaa2x = 2, Msaa4x = 4 };
enum class MetalShadowScale { Auto = 0, Scale1x = 1, Scale2x = 2, Scale3x = 3 };
enum class Field { RenderResolution, OutputSize, Fullscreen, Antialiasing,
                   FrameRateMode, Vsync, MetalHud, GameDataRoot, GraphicsBackend,
                   MetalMsaa, MetalShadowScale, MetalAnisotropy, MetalCasSharpness,
                   MetalFxaa, MetalFx, MetalFxTemporal, MetalHalfResLights,
                   MetalStandalone, AudioMute,
                   HdTextures, HdExtraTextures, HdTextureDump, HdTexturePackDir,
                   KeyboardMouse, MouseCamera, MouseSensitivity };
enum class ApplyPolicy { RestartGame, RestartApplication, LiveCapable };

struct Definition {
  Field field;
  const char* key;
  const char* label;
  ApplyPolicy policy;
};
const std::array<Definition, 26>& Definitions();

std::filesystem::path DefaultHdTexturePackDir();
std::filesystem::path DefaultHdExtraTexturePackDir();
std::filesystem::path DefaultHdTextureDumpDir();

// These value initializers are not applied to the app. Construction requires the
// caller's baseline; integration must preserve the existing configured defaults.
struct Values {
  RenderResolution render_resolution = RenderResolution::Native1440;
  int output_width = 1280, output_height = 720;
  bool fullscreen = true;
  Antialiasing antialiasing = Antialiasing::Fxaa;
  FrameRateMode frame_rate_mode = FrameRateMode::Fps180;
  bool vsync = false, metal_hud = false;
  std::filesystem::path game_data_root;
  GraphicsBackend graphics_backend = GraphicsBackend::Metal;
  MetalMsaa metal_msaa = MetalMsaa::Auto;
  MetalShadowScale metal_shadow_scale = MetalShadowScale::Auto;
  int metal_anisotropy = 16;
  int metal_cas_sharpness = 0;
  bool metal_fxaa = false;
  bool metal_fx = false;
  bool metal_fx_temporal = false;
  bool metal_half_res_lights = true;
  bool metal_standalone = true;
  bool audio_mute = false;
  bool hd_textures = false;
  bool hd_extra_textures = true;
  bool hd_texture_dump = false;
  std::string hd_texture_pack_dir;
  bool keyboard_mouse = false;
  bool mouse_camera = true;
  int mouse_sensitivity = 100;
  bool operator==(const Values&) const = default;
};

struct Issue { std::optional<Field> field; std::string message; };
struct Result {
  std::vector<Issue> errors;
  std::vector<std::string> warnings;
  bool missing = false;
  bool ok() const { return errors.empty(); }
};
Result Validate(const Values& values);

struct Session {
  // No effective values before a runtime has actually consumed its configuration.
  std::optional<Values> effective;
  // Explicit CLI/environment/managed-run overrides. Their values are never
  // imported into saved preferences. Unsupported legacy overrides can stay in
  // the caller's raw runtime snapshot instead of being silently coerced here.
  std::vector<Field> locked;
};
struct Snapshot {
  Values saved, desired;
  std::optional<Values> effective;
  std::vector<Field> locked, pending_restart;
  bool dirty = false;
};
struct CvarValue { std::string name, value; };
struct LaunchPlan {
  std::vector<CvarValue> cvars;
  // MTL_HUD_ENABLED is a launch environment variable, not a cvar.
  std::optional<bool> metal_hud;
};

// Call from one serialized control thread. The optional live adapter must run
// at the verified owning-thread seam and leave the runtime unchanged on failure.
// No adapter is installed by this module; otherwise VSync is next-start too.
using LiveVsync = std::function<bool(bool enabled, std::string& error)>;
class Store {
 public:
  Store(std::filesystem::path file, Values baseline, Session session = {}, LiveVsync live_vsync = {});
  Snapshot Read() const;
  Result Load();
  Result Apply(const Values& requested);
  Result Save();
  LaunchPlan BuildLaunchPlan() const;

 private:
  std::filesystem::path file_;
  Values baseline_, saved_, desired_;
  Session session_;
  LiveVsync live_vsync_;
  std::optional<std::string> disk_revision_;
};

}  // namespace cosmic::settings
