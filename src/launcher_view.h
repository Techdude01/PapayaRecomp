#pragma once
#include "launcher_model.h"
struct ImFont;
struct ImFontAtlas;

namespace cosmic::launcher {
enum class Page { Play, Video, GameFiles };
struct Fonts { ImFont* body = nullptr; ImFont* small = nullptr; ImFont* title = nullptr; };
Fonts LoadFonts(ImFontAtlas* atlas);
struct View {
  Page page = Page::Play;
  Fonts fonts;
};
struct Actions { bool browse = false, quit = false; };
// Draws into the caller's current ImGui context; no window, device or guest is
// constructed. Also used by the offline UI smoke test.
Actions Draw(View& view, Model& model);
}  // namespace cosmic::launcher
