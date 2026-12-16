// Papaya - Multi-game descriptor and optional per-title hooks
//
// Keeps shared Apple Silicon / Native Metal / ReXGlue host infrastructure
// decoupled from game-specific guest addresses (high-FPS fixes, NativeXRenderer
// D3D hooks, save directories, and game data folder names).

#pragma once

#include <native_x_renderer/native_x_renderer.h>

#include <filesystem>
#include <string_view>

namespace papaya {

struct GameHooks {
  void (*set_high_fps_fixes_enabled)(bool enabled) = nullptr;
  void (*set_draw_distance_scale)(float scale) = nullptr;
  void (*print_high_fps_fixes_summary)() = nullptr;

  const native_x_renderer::Profile* (*get_nativex_profile)() = nullptr;
  void (*set_nativex_hooks_active)(bool active) = nullptr;
  bool (*are_nativex_hooks_active)() = nullptr;
  void (*print_nativex_hook_telemetry)() = nullptr;
  void (*start_d3d9_oracle)(const std::filesystem::path&) = nullptr;
  void (*set_direct_d3d9)(bool enabled) = nullptr;
};

struct GameDescriptor {
  std::string_view id;              // ReXGlue title/project id (e.g. "cosmic_destruct")
  std::string_view display_name;    // Human-readable title
  std::string_view window_prefix;   // Window title prefix (e.g. "cosmicR", "Papaya — Vilgax Attacks")
  std::string_view save_dir_name;   // Subdirectory under ~/.local/share/
  std::string_view game_dir_name;   // Default folder name for extracted Xbox 360 disc contents
  bool supports_launcher = true;    // Whether the pre-launch UI is wired for this title yet
  GameHooks hooks{};
};

inline constexpr GameDescriptor kVilgaxAttacksGame{
    .id = "vilgax_attacks",
    .display_name = "Ben 10: Alien Force — Vilgax Attacks",
    .window_prefix = "Papaya (Vilgax Attacks)",
    .save_dir_name = "vilgax_attacks",
    .game_dir_name = "game_vilgax",
    .supports_launcher = false,
    .hooks = {},
};

}  // namespace papaya
