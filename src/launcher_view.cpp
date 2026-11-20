#include "launcher_view.h"
#include <imgui.h>
#include <algorithm>
#include <cstdio>
#include <filesystem>

namespace cosmic::launcher {
using namespace settings;
Fonts LoadFonts(ImFontAtlas* atlas) {
  auto load = [&](const char* path, float size, int face) {
    ImFontConfig config; config.SizePixels = size; config.FontNo = face;
    if (std::filesystem::is_regular_file(path))
      if (auto* font = atlas->AddFontFromFileTTF(path, size, &config)) return font;
    config.FontNo = 0;
    return atlas->AddFontDefault(&config);
  };
  // Read system fonts in place; no system font assets are packaged.
  // The installed collections use face 7 for Regular and face 2 for Demi Bold.
  return {load("/System/Library/Fonts/Avenir Next.ttc", 16, 7),
          load("/System/Library/Fonts/Avenir Next.ttc", 14, 7),
          load("/System/Library/Fonts/Avenir Next Condensed.ttc", 26, 2)};
}
namespace {
void Heading(const View& view, const char* text) {
  ImGui::PushFont(view.fonts.title,26); ImGui::TextUnformatted(text); ImGui::PopFont();
  ImGui::Dummy(ImVec2(0,8));
}
const char* RenderName(RenderResolution resolution) {
  switch (resolution) {
    case RenderResolution::Native720: return "1280 x 720";
    case RenderResolution::Native1080: return "1920 x 1080";
    case RenderResolution::Native1440: return "2560 x 1440";
    case RenderResolution::Automatic: return "Automatic";
  }
  return "Unknown";
}
const char* RateName(FrameRateMode rate) {
  switch (rate) {
    case FrameRateMode::Fps30: return "30";
    case FrameRateMode::Fps60: return "60";
    case FrameRateMode::Fps120: return "120";
    case FrameRateMode::Uncapped240: return "240 (Uncapped)";
  }
  return "Unknown";
}
bool Override(Model& model, Field field, const char* label) {
  ImGui::TableNextRow(0,34); ImGui::TableNextColumn();
  ImGui::AlignTextToFramePadding(); ImGui::TextUnformatted(label);
  ImGui::TableNextColumn(); ImGui::SetNextItemWidth(-1);
  if (!model.Locked(field)) return false;
  ImGui::AlignTextToFramePadding();
  ImGui::TextDisabled("%s (launch override)", model.OverrideLabel(field).c_str());
  return true;
}
void Video(const View& view, Model& model) {
  auto& draft = model.Draft();
  Heading(view,"Video");
  if (!ImGui::BeginTable("video-settings",2)) return;
  ImGui::TableSetupColumn("Setting",ImGuiTableColumnFlags_WidthFixed,180);
  ImGui::TableSetupColumn("Value");
  if (!Override(model, Field::GraphicsBackend, "Graphics backend")) {
    int backend = int(draft.graphics_backend);
    const char* names[] = {"Diligent (Normal)", "Metal (Native / High FPS)"};
    if (ImGui::Combo("##backend", &backend, names, 2)) draft.graphics_backend = GraphicsBackend(backend);
    ImGui::PushFont(view.fonts.small, 14);
    ImGui::TextWrapped("Metal delivers native Apple Silicon rendering with 120+ FPS capability.");
    ImGui::PopFont();
  }
  if (!Override(model, Field::RenderResolution, "Internal resolution")) {
    int selected = int(draft.render_resolution);
    const char* names[] = {"1280 x 720", "1920 x 1080", "2560 x 1440", "Automatic (fit display)"};
    if (ImGui::Combo("##resolution", &selected, names, 4)) draft.render_resolution = RenderResolution(selected);
  }
  if (!Override(model, Field::OutputSize, "Window size")) {
    const int sizes[][2] = {{1280,720},{1920,1080},{2560,1440}};
    char preview[64]; std::snprintf(preview, sizeof(preview), "%d x %d", draft.output_width, draft.output_height);
    if (ImGui::BeginCombo("##output", preview)) {
      for (const auto& size : sizes) {
        char name[64]; std::snprintf(name, sizeof(name), "%d x %d", size[0], size[1]);
        if (ImGui::Selectable(name, draft.output_width == size[0] && draft.output_height == size[1])) {
          draft.output_width = size[0]; draft.output_height = size[1];
        }
      }
      ImGui::EndCombo();
    }
  }
  if (!Override(model, Field::Fullscreen, "Fullscreen")) ImGui::Checkbox("##fullscreen", &draft.fullscreen);
  if (!Override(model, Field::Antialiasing, "Antialiasing")) {
    int aa = int(draft.antialiasing);
    const char* names[] = {"Off", "FXAA (Fast)", "SMAA (Quality)"};
    if (ImGui::Combo("##aa", &aa, names, 3)) draft.antialiasing = Antialiasing(aa);
  }
  if (!Override(model, Field::FrameRateMode, "Frame-rate mode")) {
    int rate = int(draft.frame_rate_mode);
    const char* names[] = {"30 FPS", "60 FPS", "120 FPS", "240 FPS (Uncapped)"};
    if (ImGui::Combo("##rate", &rate, names, 4)) draft.frame_rate_mode = FrameRateMode(rate);
    ImGui::PushFont(view.fonts.small,14);
    ImGui::TextWrapped("Higher modes may affect scripted sequences.");
    ImGui::PopFont();
  }
  if (!Override(model, Field::Vsync, "VSync")) ImGui::Checkbox("##vsync", &draft.vsync);
  if (!Override(model, Field::MetalHud, "Metal performance HUD")) {
    ImGui::Checkbox("##hud", &draft.metal_hud);
    ImGui::PushFont(view.fonts.small,14);
    ImGui::TextWrapped("%s", model.LiveHudAvailable() ? "Show performance metrics over the game." : "Applies the next time cosmicR opens.");
    ImGui::PopFont();
  }
  ImGui::EndTable();
}
}

Actions Draw(View& view, Model& model) {
  Actions actions;
  if (model.Started()) return actions;
  auto& io = ImGui::GetIO();
  const ImVec2 size = io.DisplaySize;
  ImGui::SetNextWindowPos(ImVec2(io.DisplaySize.x / 2, io.DisplaySize.y / 2), ImGuiCond_Always, ImVec2(.5f,.5f));
  ImGui::SetNextWindowSize(size, ImGuiCond_Always);
  ImGui::PushStyleVar(ImGuiStyleVar_WindowPadding, ImVec2(28,24));
  ImGui::PushStyleVar(ImGuiStyleVar_WindowRounding, 0);
  ImGui::PushStyleVar(ImGuiStyleVar_FramePadding, ImVec2(12,5));
  ImGui::PushStyleVar(ImGuiStyleVar_ItemSpacing, ImVec2(12,8));
  ImGui::PushStyleVar(ImGuiStyleVar_FrameRounding, 3);
  ImGui::PushStyleVar(ImGuiStyleVar_CellPadding, ImVec2(0,3));
  ImGui::PushStyleVar(ImGuiStyleVar_SelectableTextAlign, ImVec2(0,.5f));
  ImGui::PushStyleColor(ImGuiCol_WindowBg, ImVec4(.055f,.065f,.06f,1));
  ImGui::PushStyleColor(ImGuiCol_Text, ImVec4(.91f,.94f,.90f,1));
  ImGui::PushStyleColor(ImGuiCol_TextDisabled, ImVec4(.59f,.67f,.61f,1));
  ImGui::PushStyleColor(ImGuiCol_Button, ImVec4(.14f,.17f,.14f,1));
  ImGui::PushStyleColor(ImGuiCol_ButtonHovered, ImVec4(.22f,.28f,.20f,1));
  ImGui::PushStyleColor(ImGuiCol_ButtonActive, ImVec4(.28f,.35f,.23f,1));
  ImGui::PushStyleColor(ImGuiCol_FrameBg, ImVec4(.07f,.12f,.10f,1));
  ImGui::PushStyleColor(ImGuiCol_FrameBgHovered, ImVec4(.11f,.22f,.15f,1));
  ImGui::PushStyleColor(ImGuiCol_FrameBgActive, ImVec4(.13f,.29f,.18f,1));
  ImGui::PushStyleColor(ImGuiCol_Header, ImVec4(.12f,.30f,.17f,1));
  ImGui::PushStyleColor(ImGuiCol_CheckMark, ImVec4(.59f,.92f,.35f,1));
  ImGui::PushStyleColor(ImGuiCol_HeaderHovered,ImVec4(.18f,.30f,.18f,1));
  ImGui::PushStyleColor(ImGuiCol_HeaderActive,ImVec4(.23f,.36f,.20f,1));
  ImGui::PushStyleColor(ImGuiCol_Separator,ImVec4(.19f,.23f,.18f,1));
  ImGui::PushFont(view.fonts.body,16);
  ImGui::Begin("cosmicR launcher", nullptr, ImGuiWindowFlags_NoTitleBar | ImGuiWindowFlags_NoResize | ImGuiWindowFlags_NoMove |
               ImGuiWindowFlags_NoCollapse | ImGuiWindowFlags_NoSavedSettings);
  ImGui::PushFont(view.fonts.title,26); ImGui::TextUnformatted("cosmicR"); ImGui::PopFont();
  ImGui::SameLine(180); ImGui::AlignTextToFramePadding();
  ImGui::PushFont(view.fonts.small,14); ImGui::TextDisabled("BEN 10 / COSMIC DESTRUCTION"); ImGui::PopFont();
  ImGui::Dummy(ImVec2(0,10)); ImGui::Separator(); ImGui::Dummy(ImVec2(0,14));
  const float footer = 106;
  ImGui::BeginChild("navigation", ImVec2(150, -footer));
  auto nav = [&](const char* label, Page page) {
    if (ImGui::Selectable(label, view.page == page, 0, ImVec2(0,36))) view.page = page;
  };
  nav("Overview", Page::Play); nav("Video", Page::Video); nav("Game Files", Page::GameFiles);
  ImGui::EndChild(); ImGui::SameLine(0,28);
  ImGui::BeginChild("content", ImVec2(std::min(720.f,ImGui::GetContentRegionAvail().x),-footer));
  ImGui::BeginDisabled(model.Busy());
  if (view.page == Page::Video) Video(view,model);
  else if (view.page == Page::GameFiles) {
    Heading(view,"Game Files");
    ImGui::TextWrapped("Select your extracted game folder. It must contain default.xex and the complete disc contents.");
    ImGui::Spacing();
    ImGui::TextWrapped("%s", model.GameRoot().empty() ? "No folder selected" : model.GameRoot().string().c_str());
    ImGui::BeginDisabled(model.Locked(Field::GameDataRoot));
    if (ImGui::Button("Choose folder...")) actions.browse = true;
    ImGui::EndDisabled();
    ImGui::SameLine();
    if (ImGui::Button("Verify files")) model.Verify();
    ImGui::Spacing();
    ImGui::TextDisabled("Your original files and saves are not modified.");
  } else {
    Heading(view,"Cosmic Destruction");
    ImGui::TextDisabled("Ben 10: Ultimate Alien"); ImGui::Dummy(ImVec2(0,18));
    auto label = [&](Field field, const char* fallback) { return model.Locked(field) ? model.OverrideLabel(field) : std::string(fallback); };
    if (ImGui::BeginTable("summary",2)) {
      ImGui::TableSetupColumn("Setting",ImGuiTableColumnFlags_WidthFixed,180);
      ImGui::TableSetupColumn("Value");
      auto row = [&](const char* name, const std::string& value) {
        ImGui::TableNextRow(0,32); ImGui::TableNextColumn(); ImGui::TextDisabled("%s",name);
        ImGui::TableNextColumn(); ImGui::TextUnformatted(value.c_str());
      };
      row("Graphics backend",label(Field::GraphicsBackend,model.Draft().graphics_backend == GraphicsBackend::Metal ? "Metal (Native / High FPS)" : "Diligent (Normal)"));
      row("Render resolution",label(Field::RenderResolution,RenderName(model.Draft().render_resolution)));
      row("Frame-rate mode",label(Field::FrameRateMode,RateName(model.Draft().frame_rate_mode)));
      row("VSync",label(Field::Vsync,model.Draft().vsync ? "On" : "Off"));
      ImGui::EndTable();
    }
    ImGui::Dummy(ImVec2(0,24)); ImGui::TextDisabled("GAME FOLDER");
    ImGui::TextWrapped("%s", model.GameRoot().empty() ? "Choose your game folder in Game Files." : model.GameRoot().string().c_str());
    if (ImGui::Button("Game Files")) view.page = Page::GameFiles;
  }
  ImGui::EndDisabled();
  ImGui::EndChild();
  ImGui::Separator();
  ImGui::PushFont(view.fonts.small,14);
  if (!model.Error().empty()) ImGui::TextColored(ImVec4(1,.55f,.45f,1), "%s", model.Error().c_str());
  else ImGui::TextWrapped("%s", model.Message().c_str());
  ImGui::PopFont();
  ImGui::SetCursorPosY(ImGui::GetWindowHeight()-62);
  if (ImGui::Button("Quit", ImVec2(80,36))) actions.quit = true;
  ImGui::SameLine(); ImGui::SetCursorPosX(std::max(120.f,ImGui::GetWindowWidth()-332));
  ImGui::BeginDisabled(model.Busy() || !model.Error().empty() || !model.UnsavedChanges());
  if (ImGui::Button("Save settings", ImVec2(145,36))) model.Save();
  ImGui::EndDisabled(); ImGui::SameLine();
  ImGui::PushStyleColor(ImGuiCol_Button,ImVec4(.64f,.88f,.25f,1));
  ImGui::PushStyleColor(ImGuiCol_ButtonHovered,ImVec4(.74f,.96f,.37f,1));
  ImGui::PushStyleColor(ImGuiCol_ButtonActive,ImVec4(.54f,.76f,.18f,1));
  ImGui::PushStyleColor(ImGuiCol_Text,ImVec4(.07f,.10f,.04f,1));
  ImGui::BeginDisabled(!model.CanPlay());
  if (ImGui::Button(model.Busy() ? "Checking..." : "Play", ImVec2(145,36))) model.Play();
  ImGui::EndDisabled(); ImGui::PopStyleColor(4);
  ImGui::End(); ImGui::PopFont(); ImGui::PopStyleColor(14); ImGui::PopStyleVar(7);
  return actions;
}
}  // namespace cosmic::launcher
