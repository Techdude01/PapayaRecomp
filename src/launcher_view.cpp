#include "launcher_view.h"
#include <imgui.h>
#include <algorithm>
#include <cstdio>
#include <filesystem>

namespace cosmic::launcher {
using namespace settings;

Fonts LoadFonts(ImFontAtlas* atlas) {
  auto load = [&](const char* primary, int primary_face, const char* fallback, int fallback_face, float size) {
    ImFontConfig config;
    config.SizePixels = size;
    config.OversampleH = 2;
    config.OversampleV = 2;
    config.FontNo = primary_face;
    if (primary && std::filesystem::is_regular_file(primary))
      if (auto* font = atlas->AddFontFromFileTTF(primary, size, &config)) return font;
    config.FontNo = fallback_face;
    if (fallback && std::filesystem::is_regular_file(fallback))
      if (auto* font = atlas->AddFontFromFileTTF(fallback, size, &config)) return font;
    config.FontNo = 0;
    return atlas->AddFontDefault(&config);
  };
  // Geometric sci-fi display font (Futura Condensed ExtraBold / DIN Alternate Bold)
  // paired with crisp Retina-oversampled Avenir Next for body UI. Zero bundled assets.
  return {
      load("/System/Library/Fonts/Avenir Next.ttc", 7, "/System/Library/Fonts/HelveticaNeue.ttc", 0, 15.0f),
      load("/System/Library/Fonts/Avenir Next.ttc", 7, "/System/Library/Fonts/HelveticaNeue.ttc", 0, 13.0f),
      load("/System/Library/Fonts/Supplemental/Futura.ttc", 4, "/System/Library/Fonts/Supplemental/DIN Alternate Bold.ttf", 0, 24.0f),
  };
}

namespace {
// Ultimatrix Clean Rounded Palette
constexpr ImVec4 kWinBg       = ImVec4(0.039f, 0.055f, 0.043f, 1.00f);  // #0A0E0B
constexpr ImVec4 kSidebarBg   = ImVec4(0.027f, 0.039f, 0.031f, 1.00f);  // #070A08
constexpr ImVec4 kCardBg      = ImVec4(0.063f, 0.090f, 0.071f, 1.00f);  // #101712
constexpr ImVec4 kBorder      = ImVec4(0.114f, 0.176f, 0.133f, 1.00f);  // #1D2D22
constexpr ImVec4 kText        = ImVec4(0.902f, 0.949f, 0.918f, 1.00f);  // #E6F2EA
constexpr ImVec4 kMuted       = ImVec4(0.463f, 0.561f, 0.494f, 1.00f);  // #768F7E
constexpr ImVec4 kAccent      = ImVec4(0.196f, 0.910f, 0.231f, 1.00f);  // #32E83B (Ultimatrix Green)
constexpr ImVec4 kAccentHover = ImVec4(0.310f, 0.960f, 0.345f, 1.00f);
constexpr ImVec4 kAccentDim   = ImVec4(0.118f, 0.659f, 0.149f, 1.00f);  // #1EA826
constexpr ImVec4 kAccentSoft  = ImVec4(0.196f, 0.910f, 0.231f, 0.14f);
constexpr ImVec4 kDarkOnGreen = ImVec4(0.016f, 0.067f, 0.024f, 1.00f);  // #041106
constexpr ImVec4 kWarn        = ImVec4(0.961f, 0.620f, 0.043f, 1.00f);  // #F59E0B
constexpr ImVec4 kError       = ImVec4(0.950f, 0.380f, 0.340f, 1.00f);

void DrawUltimatrixEmblem(ImDrawList* dl, ImVec2 center, float r) {
  const ImU32 c_accent = ImGui::ColorConvertFloat4ToU32(kAccent);
  const ImU32 c_glow   = ImGui::ColorConvertFloat4ToU32(ImVec4(0.196f, 0.910f, 0.231f, 0.22f));
  const ImU32 c_outer  = ImGui::ColorConvertFloat4ToU32(ImVec4(0.043f, 0.071f, 0.051f, 1.0f));
  const ImU32 c_inner  = ImGui::ColorConvertFloat4ToU32(kSidebarBg);
  const ImU32 c_ring   = ImGui::ColorConvertFloat4ToU32(kBorder);

  dl->AddCircleFilled(center, r + 3.0f, c_glow, 32);
  dl->AddCircleFilled(center, r, c_outer, 32);
  dl->AddCircle(center, r, c_accent, 32, 2.2f);
  dl->AddCircleFilled(center, r * 0.78f, c_inner, 32);
  dl->AddCircle(center, r * 0.78f, c_ring, 32, 1.2f);

  const float h = r * 0.54f;
  dl->AddTriangleFilled(ImVec2(center.x - h, center.y - h), ImVec2(center.x + h, center.y - h), center, c_accent);
  dl->AddTriangleFilled(ImVec2(center.x - h, center.y + h), ImVec2(center.x + h, center.y + h), center, c_accent);
}

void SectionHeader(const View& view, const char* text) {
  ImGui::PushFont(view.fonts.small, 13.0f);
  ImGui::TextColored(kAccent, "%s", text);
  ImGui::PopFont();
  ImGui::Dummy(ImVec2(0, 4));
}

const char* RenderName(RenderResolution resolution) {
  switch (resolution) {
    case RenderResolution::Native720: return "1280 x 720 (1x)";
    case RenderResolution::Native1080: return "1920 x 1080 (1.5x)";
    case RenderResolution::Native1440: return "2560 x 1440 (2x)";
    case RenderResolution::Native4K: return "3840 x 2160 (4K)";
    case RenderResolution::Automatic: return "Automatic";
  }
  return "Unknown";
}

const char* RateName(FrameRateMode rate) {
  switch (rate) {
    case FrameRateMode::Fps30: return "30 FPS";
    case FrameRateMode::Fps60: return "60 FPS";
    case FrameRateMode::Fps120: return "120 FPS";
    case FrameRateMode::Fps180: return "180 FPS";
    case FrameRateMode::Uncapped240: return "240 FPS";
  }
  return "Unknown";
}

const char* MsaaName(MetalMsaa msaa) {
  switch (msaa) {
    case MetalMsaa::Auto: return "Auto";
    case MetalMsaa::Msaa1x: return "1x";
    case MetalMsaa::Msaa2x: return "2x";
    case MetalMsaa::Msaa4x: return "4x";
  }
  return "Auto";
}

const char* MetalAaName(const Values& d) {
  if (d.metal_fxaa) return "FXAA";
  if (d.metal_msaa == MetalMsaa::Msaa1x) return "Off";
  if (d.metal_msaa == MetalMsaa::Msaa4x) return "4x MSAA";
  if (d.metal_msaa == MetalMsaa::Auto && d.metal_fx) return "Off";
  return "2x MSAA";
}

bool Segmented(const char* id, int& value, const char* const* labels, int count) {
  bool changed = false;
  ImGui::PushID(id);
  ImGui::PushStyleVar(ImGuiStyleVar_ItemSpacing, ImVec2(4, 0));
  ImGui::PushStyleVar(ImGuiStyleVar_FrameRounding, 6.0f);
  for (int i = 0; i < count; ++i) {
    if (i > 0) ImGui::SameLine();
    const bool selected = (value == i);
    ImGui::PushStyleColor(ImGuiCol_Button, selected ? kAccent : ImVec4(0.035f, 0.050f, 0.039f, 1.0f));
    ImGui::PushStyleColor(ImGuiCol_ButtonHovered, selected ? kAccentHover : ImVec4(0.10f, 0.16f, 0.12f, 1.0f));
    ImGui::PushStyleColor(ImGuiCol_ButtonActive, selected ? kAccentDim : ImVec4(0.14f, 0.22f, 0.16f, 1.0f));
    ImGui::PushStyleColor(ImGuiCol_Text, selected ? kDarkOnGreen : kMuted);
    if (ImGui::Button(labels[i], ImVec2(0, 28))) {
      value = i;
      changed = true;
    }
    ImGui::PopStyleColor(4);
  }
  ImGui::PopStyleVar(2);
  ImGui::PopID();
  return changed;
}

bool SettingRowStart(const View& view, Model& model, Field field, const char* title, const char* subtitle) {
  ImGui::TableNextRow(0, 44);
  ImGui::TableNextColumn();
  ImGui::TextUnformatted(title);
  if (subtitle && *subtitle) {
    ImGui::PushFont(view.fonts.small, 13.0f);
    ImGui::TextDisabled("%s", subtitle);
    ImGui::PopFont();
  }
  ImGui::TableNextColumn();
  if (!model.Locked(field)) return false;
  ImGui::AlignTextToFramePadding();
  ImGui::TextDisabled("%s (launch override)", model.OverrideLabel(field).c_str());
  return true;
}

void VideoPage(const View& view, Model& model) {
  auto& draft = model.Draft();
  const bool is_metal = draft.graphics_backend == GraphicsBackend::Metal;

  SectionHeader(view, "PERFORMANCE PRESETS");
  const float preset_w = (ImGui::GetContentRegionAvail().x - 16.0f) / 3.0f;
  auto preset_btn = [&](const char* title, const char* sub, bool active, auto apply) {
    ImGui::PushStyleColor(ImGuiCol_Button, active ? kAccentSoft : kCardBg);
    ImGui::PushStyleColor(ImGuiCol_ButtonHovered, ImVec4(0.196f, 0.910f, 0.231f, 0.20f));
    ImGui::PushStyleColor(ImGuiCol_ButtonActive, ImVec4(0.196f, 0.910f, 0.231f, 0.28f));
    ImGui::PushStyleColor(ImGuiCol_Border, active ? kAccent : kBorder);
    ImGui::PushStyleVar(ImGuiStyleVar_FrameBorderSize, 1.0f);
    ImGui::PushStyleVar(ImGuiStyleVar_FrameRounding, 8.0f);
    char buf[128];
    std::snprintf(buf, sizeof(buf), "%s\n%s", title, sub);
    if (ImGui::Button(buf, ImVec2(preset_w, 50))) apply();
    ImGui::PopStyleVar(2);
    ImGui::PopStyleColor(4);
  };
  const bool p1 = is_metal && draft.render_resolution == RenderResolution::Native1440 && draft.frame_rate_mode == FrameRateMode::Fps180 && draft.metal_msaa == MetalMsaa::Auto;
  const bool p2 = is_metal && draft.render_resolution == RenderResolution::Native1440 && draft.frame_rate_mode == FrameRateMode::Fps120 && draft.metal_msaa == MetalMsaa::Msaa2x;
  const bool p3 = is_metal && draft.render_resolution == RenderResolution::Native720 && draft.frame_rate_mode == FrameRateMode::Fps60;
  preset_btn("1440P  180 HZ", "Recommended Metal", p1, [&] {
    draft.graphics_backend = GraphicsBackend::Metal;
    draft.render_resolution = RenderResolution::Native1440;
    draft.frame_rate_mode = FrameRateMode::Fps180;
    draft.metal_msaa = MetalMsaa::Auto;
    draft.vsync = false;
  });
  ImGui::SameLine(0, 8);
  preset_btn("1440P  2X MSAA", "High Quality · 120 Hz", p2, [&] {
    draft.graphics_backend = GraphicsBackend::Metal;
    draft.render_resolution = RenderResolution::Native1440;
    draft.frame_rate_mode = FrameRateMode::Fps120;
    draft.metal_msaa = MetalMsaa::Msaa2x;
  });
  ImGui::SameLine(0, 8);
  preset_btn("720P  QUIET", "Low Power · 60 Hz", p3, [&] {
    draft.graphics_backend = GraphicsBackend::Metal;
    draft.render_resolution = RenderResolution::Native720;
    draft.frame_rate_mode = FrameRateMode::Fps60;
    draft.metal_msaa = MetalMsaa::Msaa2x;
  });

  ImGui::Dummy(ImVec2(0, 10));
  SectionHeader(view, "GRAPHICS & ENGINE");
  ImGui::PushStyleColor(ImGuiCol_ChildBg, kCardBg);
  ImGui::BeginChild("graphics-card", ImVec2(0, is_metal ? 356.0f : 272.0f), ImGuiChildFlags_Borders);
  if (ImGui::BeginTable("video-settings", 2)) {
    ImGui::TableSetupColumn("Setting", ImGuiTableColumnFlags_WidthStretch, 0.48f);
    ImGui::TableSetupColumn("Value", ImGuiTableColumnFlags_WidthStretch, 0.52f);

    if (!SettingRowStart(view, model, Field::GraphicsBackend, "Graphics Backend", "Native Apple Silicon Metal or Vulkan fallback")) {
      int b = draft.graphics_backend == GraphicsBackend::Metal ? 0 : 1;
      const char* opts[] = {"Native Metal", "Vulkan"};
      if (Segmented("backend", b, opts, 2)) {
        draft.graphics_backend = (b == 0) ? GraphicsBackend::Metal : GraphicsBackend::Diligent;
        if (draft.graphics_backend == GraphicsBackend::Metal && draft.render_resolution == RenderResolution::Native1080)
          draft.render_resolution = RenderResolution::Native1440;
      }
    }

    if (!SettingRowStart(view, model, Field::RenderResolution, "Internal Resolution", is_metal ? "Native 1x (720p) or 2x (1440p) scale" : "Internal rendering scale")) {
      if (is_metal) {
        int r = (draft.render_resolution == RenderResolution::Native720) ? 0 : 1;
        const char* opts[] = {"720p (1x)", "1440p (2x)"};
        if (Segmented("res_metal", r, opts, 2))
          draft.render_resolution = (r == 0) ? RenderResolution::Native720 : RenderResolution::Native1440;
      } else {
        int r = int(draft.render_resolution);
        const char* opts[] = {"720p", "1080p", "1440p", "Auto"};
        if (Segmented("res_vk", r, opts, 4)) draft.render_resolution = RenderResolution(r);
      }
    }

    if (!SettingRowStart(view, model, Field::FrameRateMode, "Frame Rate Target", "Guest presentation refresh cadence")) {
      int rate = int(draft.frame_rate_mode);
      const char* opts[] = {"30", "60", "120", "180", "240"};
      if (Segmented("fps", rate, opts, 5)) draft.frame_rate_mode = FrameRateMode(rate);
    }

    if (is_metal) {
      if (model.Locked(Field::MetalMsaa) || model.Locked(Field::MetalFxaa)) {
        ImGui::TableNextRow(0, 44);
        ImGui::TableNextColumn();
        ImGui::TextUnformatted("Anti-Aliasing");
        ImGui::PushFont(view.fonts.small, 13.0f);
        ImGui::TextDisabled("%s", "Mutually exclusive FXAA or hardware MSAA");
        ImGui::PopFont();
        ImGui::TableNextColumn();
        ImGui::AlignTextToFramePadding();
        const std::string label = model.Locked(Field::MetalFxaa)
                                      ? model.OverrideLabel(Field::MetalFxaa)
                                      : model.OverrideLabel(Field::MetalMsaa);
        ImGui::TextDisabled("%s (launch override)", label.c_str());
      } else {
        ImGui::TableNextRow(0, 44);
        ImGui::TableNextColumn();
        ImGui::TextUnformatted("Anti-Aliasing");
        ImGui::PushFont(view.fonts.small, 13.0f);
        ImGui::TextDisabled("%s", "Mutually exclusive FXAA or hardware MSAA");
        ImGui::PopFont();
        ImGui::TableNextColumn();
        int aa_idx = draft.metal_fxaa ? 1
                   : draft.metal_msaa == MetalMsaa::Msaa1x ? 0
                   : draft.metal_msaa == MetalMsaa::Msaa4x ? 3
                   : 2;
        const char* opts[] = {"Off", "FXAA", "2x MSAA", "4x MSAA"};
        if (Segmented("metal_aa", aa_idx, opts, 4)) {
          if (aa_idx == 0) {
            draft.metal_msaa = MetalMsaa::Msaa1x;
            draft.metal_fxaa = false;
          } else if (aa_idx == 1) {
            draft.metal_msaa = MetalMsaa::Msaa1x;
            draft.metal_fxaa = true;
          } else if (aa_idx == 2) {
            draft.metal_msaa = MetalMsaa::Msaa2x;
            draft.metal_fxaa = false;
          } else {
            draft.metal_msaa = MetalMsaa::Msaa4x;
            draft.metal_fxaa = false;
          }
        }
      }
      if (!SettingRowStart(view, model, Field::MetalAnisotropy, "Anisotropic Filtering", "Texture sampling clarity on angled surfaces")) {
        int a = draft.metal_anisotropy == 0 ? 0
              : draft.metal_anisotropy <= 2 ? 1
              : draft.metal_anisotropy <= 4 ? 2
              : draft.metal_anisotropy <= 8 ? 3
                                            : 4;
        const int levels[] = {0, 2, 4, 8, 16};
        const char* opts[] = {"Off", "2x", "4x", "8x", "16x"};
        if (Segmented("aniso", a, opts, 5)) draft.metal_anisotropy = levels[a];
      }
      if (!SettingRowStart(view, model, Field::MetalCasSharpness, "CAS Sharpening", "Contrast Adaptive Sharpening (0% = Off)")) {
        ImGui::SetNextItemWidth(180);
        ImGui::SliderInt("##cas", &draft.metal_cas_sharpness, 0, 100,
                         draft.metal_cas_sharpness == 0 ? "Off" : "%d%%");
      }
      if (!SettingRowStart(view, model, Field::MetalHalfResLights, "Lighting Quality", "Balanced uses bilinear 720p lights (+FPS); Full shades at native res")) {
        int light_idx = draft.metal_half_res_lights ? 0 : 1;
        const char* opts[] = {"Balanced", "Full"};
        if (Segmented("lighting_quality", light_idx, opts, 2)) draft.metal_half_res_lights = (light_idx == 0);
      }
    } else {
      if (!SettingRowStart(view, model, Field::Antialiasing, "Antialiasing", "Vulkan post-process antialiasing")) {
        int aa = int(draft.antialiasing);
        const char* opts[] = {"Off", "FXAA", "SMAA"};
        if (Segmented("aa", aa, opts, 3)) draft.antialiasing = Antialiasing(aa);
      }
      if (!SettingRowStart(view, model, Field::OutputSize, "Window Size", "Windowed output resolution")) {
        const int sizes[][2] = {{1280, 720}, {1920, 1080}, {2560, 1440}};
        char preview[48];
        std::snprintf(preview, sizeof(preview), "%d x %d", draft.output_width, draft.output_height);
        ImGui::SetNextItemWidth(160);
        if (ImGui::BeginCombo("##output", preview)) {
          for (const auto& s : sizes) {
            char name[48];
            std::snprintf(name, sizeof(name), "%d x %d", s[0], s[1]);
            if (ImGui::Selectable(name, draft.output_width == s[0] && draft.output_height == s[1])) {
              draft.output_width = s[0];
              draft.output_height = s[1];
            }
          }
          ImGui::EndCombo();
        }
      }
    }
    ImGui::EndTable();
  }
  ImGui::EndChild();
  ImGui::PopStyleColor();

  ImGui::Dummy(ImVec2(0, 8));
  SectionHeader(view, "DISPLAY & AUDIO");
  ImGui::PushStyleColor(ImGuiCol_ChildBg, kCardBg);
  ImGui::BeginChild("toggles-card", ImVec2(0, is_metal ? 182.0f : 144.0f), ImGuiChildFlags_Borders);
  if (ImGui::BeginTable("toggles", 2)) {
    ImGui::TableSetupColumn("Left", ImGuiTableColumnFlags_WidthStretch);
    ImGui::TableSetupColumn("Right", ImGuiTableColumnFlags_WidthStretch);
    ImGui::TableNextRow(0, 38);
    ImGui::TableNextColumn();
    if (!model.Locked(Field::Fullscreen)) ImGui::Checkbox("Fullscreen", &draft.fullscreen);
    else ImGui::TextDisabled("Fullscreen: %s", model.OverrideLabel(Field::Fullscreen).c_str());
    ImGui::TableNextColumn();
    if (!model.Locked(Field::MetalHud)) ImGui::Checkbox("Metal Performance HUD", &draft.metal_hud);
    else ImGui::TextDisabled("Metal HUD: %s", model.OverrideLabel(Field::MetalHud).c_str());

    ImGui::TableNextRow(0, 38);
    ImGui::TableNextColumn();
    if (!model.Locked(Field::Vsync)) ImGui::Checkbox("VSync", &draft.vsync);
    else ImGui::TextDisabled("VSync: %s", model.OverrideLabel(Field::Vsync).c_str());
    ImGui::TableNextColumn();
    if (!model.Locked(Field::AudioMute)) ImGui::Checkbox("Mute Audio", &draft.audio_mute);
    else ImGui::TextDisabled("Mute Audio: %s", model.OverrideLabel(Field::AudioMute).c_str());

    if (is_metal) {
      ImGui::TableNextRow(0, 38);
      ImGui::TableNextColumn();
      if (!model.Locked(Field::HdTextures)) ImGui::Checkbox("HD Texture Pack (4x BC7)", &draft.hd_textures);
      else ImGui::TextDisabled("HD Textures: %s", model.OverrideLabel(Field::HdTextures).c_str());
      ImGui::TableNextColumn();
      if (!model.Locked(Field::HdTextureDump)) ImGui::Checkbox("Dump New Textures", &draft.hd_texture_dump);
      else ImGui::TextDisabled("Dump Textures: %s", model.OverrideLabel(Field::HdTextureDump).c_str());
    }
    ImGui::TableNextRow(0, 38);
    ImGui::TableNextColumn();
    if (!model.Locked(Field::KeyboardMouse)) ImGui::Checkbox("Keyboard & Mouse", &draft.keyboard_mouse);
    else ImGui::TextDisabled("Keyboard & Mouse: %s", model.OverrideLabel(Field::KeyboardMouse).c_str());
    ImGui::TableNextColumn();
    ImGui::BeginDisabled(!draft.keyboard_mouse);
    if (!model.Locked(Field::MouseCamera)) ImGui::Checkbox("Mouse Camera Look", &draft.mouse_camera);
    else ImGui::TextDisabled("Mouse Camera: %s", model.OverrideLabel(Field::MouseCamera).c_str());
    ImGui::EndDisabled();
    ImGui::EndTable();
  }
  ImGui::EndChild();
  ImGui::PopStyleColor();
}

void GameFilesPage(const View& view, Model& model, Actions& actions) {
  SectionHeader(view, "XBOX 360 GAME FILES");
  ImGui::PushStyleColor(ImGuiCol_ChildBg, kCardBg);
  ImGui::BeginChild("files-card", ImVec2(0, 190.0f), ImGuiChildFlags_Borders);
  ImGui::TextWrapped("Select your verified Xbox 360 game folder containing default.xex and the complete asset directories.");
  ImGui::Dummy(ImVec2(0, 8));
  ImGui::PushFont(view.fonts.small, 13.0f);
  ImGui::TextDisabled("ACTIVE PATH");
  ImGui::PopFont();
  ImGui::TextColored(model.GameRoot().empty() ? kWarn : kText, "%s",
                     model.GameRoot().empty() ? "No folder selected" : model.GameRoot().string().c_str());
  ImGui::Dummy(ImVec2(0, 10));
  ImGui::BeginDisabled(model.Locked(Field::GameDataRoot));
  if (ImGui::Button("Choose Folder...", ImVec2(145, 32))) actions.browse = true;
  ImGui::EndDisabled();
  ImGui::SameLine();
  if (ImGui::Button("Verify Files", ImVec2(125, 32))) model.Verify();
  ImGui::Dummy(ImVec2(0, 6));
  ImGui::PushFont(view.fonts.small, 13.0f);
  ImGui::TextDisabled("Your original game files and saves are never modified.");
  ImGui::PopFont();
  ImGui::EndChild();
  ImGui::PopStyleColor();
}

void OverviewPage(const View& view, Model& model) {
  const auto& d = model.Draft();
  ImGui::PushFont(view.fonts.title, 24.0f);
  ImGui::TextUnformatted("BEN 10: COSMIC DESTRUCTION");
  ImGui::PopFont();
  ImGui::PushFont(view.fonts.small, 13.0f);
  ImGui::TextColored(kAccent, "ULTIMATE ALIEN  ·  APPLE SILICON NATIVE PORT");
  ImGui::PopFont();
  ImGui::Dummy(ImVec2(0, 12));

  SectionHeader(view, "ACTIVE CONFIGURATION");
  ImGui::PushStyleColor(ImGuiCol_ChildBg, kCardBg);
  ImGui::BeginChild("overview-card", ImVec2(0, 215.0f), ImGuiChildFlags_Borders);
  auto val = [&](Field field, const char* fallback) {
    return model.Locked(field) ? model.OverrideLabel(field) : std::string(fallback);
  };
  if (ImGui::BeginTable("summary", 2)) {
    ImGui::TableSetupColumn("Setting", ImGuiTableColumnFlags_WidthFixed, 190);
    ImGui::TableSetupColumn("Value");
    auto row = [&](const char* name, const std::string& v) {
      ImGui::TableNextRow(0, 30);
      ImGui::TableNextColumn();
      ImGui::TextDisabled("%s", name);
      ImGui::TableNextColumn();
      ImGui::TextUnformatted(v.c_str());
    };
    row("Graphics Backend", val(Field::GraphicsBackend, d.graphics_backend == GraphicsBackend::Metal ? "Native Metal" : "Vulkan"));
    row("Internal Resolution", val(Field::RenderResolution, RenderName(d.render_resolution)));
    row("Frame Rate Target", val(Field::FrameRateMode, RateName(d.frame_rate_mode)));
    row("Anti-Aliasing", val(Field::MetalMsaa, MetalAaName(d)));
    row("Metal Performance HUD", val(Field::MetalHud, d.metal_hud ? "Enabled" : "Off"));
    row("Audio", val(Field::AudioMute, d.audio_mute ? "Muted" : "Active"));
    ImGui::EndTable();
  }
  ImGui::EndChild();
  ImGui::PopStyleColor();

  ImGui::Dummy(ImVec2(0, 10));
  SectionHeader(view, "GAME FOLDER");
  ImGui::PushStyleColor(ImGuiCol_ChildBg, kCardBg);
  ImGui::BeginChild("overview-folder", ImVec2(0, 74.0f), ImGuiChildFlags_Borders);
  ImGui::TextWrapped("%s", model.GameRoot().empty() ? "No game folder selected — open Game Files to choose one." : model.GameRoot().string().c_str());
  ImGui::EndChild();
  ImGui::PopStyleColor();
}
}  // namespace

Actions Draw(View& view, Model& model) {
  Actions actions;
  if (model.Started()) return actions;
  auto& io = ImGui::GetIO();
  const ImVec2 size = io.DisplaySize;
  ImGui::SetNextWindowPos(ImVec2(0, 0), ImGuiCond_Always);
  ImGui::SetNextWindowSize(size, ImGuiCond_Always);

  ImGui::PushStyleVar(ImGuiStyleVar_WindowPadding, ImVec2(0, 0));
  ImGui::PushStyleVar(ImGuiStyleVar_WindowRounding, 0.0f);
  ImGui::PushStyleVar(ImGuiStyleVar_ChildRounding, 8.0f);
  ImGui::PushStyleVar(ImGuiStyleVar_FrameRounding, 6.0f);
  ImGui::PushStyleVar(ImGuiStyleVar_PopupRounding, 8.0f);
  ImGui::PushStyleVar(ImGuiStyleVar_FramePadding, ImVec2(10, 6));
  ImGui::PushStyleVar(ImGuiStyleVar_ItemSpacing, ImVec2(10, 8));
  ImGui::PushStyleVar(ImGuiStyleVar_WindowBorderSize, 0.0f);

  ImGui::PushStyleColor(ImGuiCol_WindowBg, kWinBg);
  ImGui::PushStyleColor(ImGuiCol_ChildBg, ImVec4(0, 0, 0, 0));
  ImGui::PushStyleColor(ImGuiCol_PopupBg, kCardBg);
  ImGui::PushStyleColor(ImGuiCol_Border, kBorder);
  ImGui::PushStyleColor(ImGuiCol_Text, kText);
  ImGui::PushStyleColor(ImGuiCol_TextDisabled, kMuted);
  ImGui::PushStyleColor(ImGuiCol_Button, ImVec4(0.08f, 0.12f, 0.09f, 1.0f));
  ImGui::PushStyleColor(ImGuiCol_ButtonHovered, ImVec4(0.12f, 0.19f, 0.14f, 1.0f));
  ImGui::PushStyleColor(ImGuiCol_ButtonActive, ImVec4(0.16f, 0.26f, 0.18f, 1.0f));
  ImGui::PushStyleColor(ImGuiCol_FrameBg, ImVec4(0.035f, 0.055f, 0.041f, 1.0f));
  ImGui::PushStyleColor(ImGuiCol_FrameBgHovered, ImVec4(0.08f, 0.14f, 0.10f, 1.0f));
  ImGui::PushStyleColor(ImGuiCol_FrameBgActive, ImVec4(0.11f, 0.20f, 0.13f, 1.0f));
  ImGui::PushStyleColor(ImGuiCol_CheckMark, kAccent);
  ImGui::PushStyleColor(ImGuiCol_Header, kAccentSoft);
  ImGui::PushStyleColor(ImGuiCol_HeaderHovered, ImVec4(0.196f, 0.910f, 0.231f, 0.22f));
  ImGui::PushStyleColor(ImGuiCol_HeaderActive, ImVec4(0.196f, 0.910f, 0.231f, 0.30f));
  ImGui::PushStyleColor(ImGuiCol_Separator, kBorder);
  ImGui::PushStyleColor(ImGuiCol_ScrollbarBg, kSidebarBg);
  ImGui::PushStyleColor(ImGuiCol_ScrollbarGrab, kBorder);
  ImGui::PushStyleColor(ImGuiCol_ScrollbarGrabHovered, kAccentDim);
  ImGui::PushStyleColor(ImGuiCol_ScrollbarGrabActive, kAccent);

  ImGui::PushFont(view.fonts.body, 15.0f);
  ImGui::Begin("cosmicR launcher", nullptr,
               ImGuiWindowFlags_NoTitleBar | ImGuiWindowFlags_NoResize | ImGuiWindowFlags_NoMove |
                   ImGuiWindowFlags_NoCollapse | ImGuiWindowFlags_NoSavedSettings | ImGuiWindowFlags_NoScrollbar);

  const float sidebar_w = 230.0f;
  const float footer_h = 74.0f;

  // Left Sidebar (Ultimatrix Chassis)
  ImGui::PushStyleColor(ImGuiCol_ChildBg, kSidebarBg);
  ImGui::PushStyleVar(ImGuiStyleVar_WindowPadding, ImVec2(16, 20));
  ImGui::BeginChild("sidebar", ImVec2(sidebar_w, size.y), ImGuiChildFlags_AlwaysUseWindowPadding);
  {
    const ImVec2 p0 = ImGui::GetCursorScreenPos();
    DrawUltimatrixEmblem(ImGui::GetWindowDrawList(), ImVec2(p0.x + 22.0f, p0.y + 22.0f), 19.0f);
    ImGui::SetCursorPosX(ImGui::GetCursorPosX() + 52.0f);
    ImGui::BeginGroup();
    ImGui::PushFont(view.fonts.title, 22.0f);
    ImGui::TextUnformatted("COSMICR");
    ImGui::PopFont();
    ImGui::PushFont(view.fonts.small, 12.0f);
    ImGui::TextColored(kAccent, "ULTIMATE ALIEN");
    ImGui::PopFont();
    ImGui::EndGroup();

    ImGui::Dummy(ImVec2(0, 14));
    ImGui::Separator();
    ImGui::Dummy(ImVec2(0, 12));

    auto nav = [&](const char* label, Page page) {
      const bool active = (view.page == page);
      ImGui::PushStyleColor(ImGuiCol_Button, active ? kAccentSoft : ImVec4(0, 0, 0, 0));
      ImGui::PushStyleColor(ImGuiCol_ButtonHovered, ImVec4(0.196f, 0.910f, 0.231f, 0.10f));
      ImGui::PushStyleColor(ImGuiCol_ButtonActive, ImVec4(0.196f, 0.910f, 0.231f, 0.20f));
      ImGui::PushStyleColor(ImGuiCol_Text, active ? kAccent : kMuted);
      ImGui::PushStyleVar(ImGuiStyleVar_ButtonTextAlign, ImVec2(0.08f, 0.5f));
      const ImVec2 bp = ImGui::GetCursorScreenPos();
      if (ImGui::Button(label, ImVec2(sidebar_w - 32.0f, 38.0f))) view.page = page;
      if (active) {
        ImGui::GetWindowDrawList()->AddRectFilled(
            ImVec2(bp.x, bp.y + 7.0f), ImVec2(bp.x + 3.5f, bp.y + 31.0f),
            ImGui::ColorConvertFloat4ToU32(kAccent), 2.0f);
      }
      ImGui::PopStyleVar();
      ImGui::PopStyleColor(4);
    };
    nav("OVERVIEW", Page::Play);
    nav("VIDEO & METAL", Page::Video);
    nav("GAME FILES", Page::GameFiles);

    // Bottom XEX Verification Status Card
    const float card_h = 84.0f;
    ImGui::SetCursorPosY(std::max(ImGui::GetCursorPosY() + 16.0f, size.y - card_h - 20.0f));
    ImGui::PushStyleColor(ImGuiCol_ChildBg, kCardBg);
    ImGui::BeginChild("xex-status", ImVec2(sidebar_w - 32.0f, card_h), ImGuiChildFlags_Borders);
    const bool ready = model.Verified();
    const bool has_root = !model.GameRoot().empty();
    const ImVec4 led_col = ready ? kAccent : (has_root ? kWarn : kError);
    const ImVec2 lp = ImGui::GetCursorScreenPos();
    ImGui::GetWindowDrawList()->AddCircleFilled(ImVec2(lp.x + 5.0f, lp.y + 8.0f), 4.0f, ImGui::ColorConvertFloat4ToU32(led_col));
    ImGui::SetCursorPosX(ImGui::GetCursorPosX() + 15.0f);
    ImGui::PushFont(view.fonts.small, 12.0f);
    ImGui::TextColored(led_col, "%s", ready ? "XEX VERIFIED" : (has_root ? "READY TO CHECK" : "NO GAME FOLDER"));
    ImGui::Dummy(ImVec2(0, 3));
    ImGui::TextDisabled("Apple Silicon · Metal\n%s", model.UnsavedChanges() ? "Unsaved changes" : "Preferences synced");
    ImGui::PopFont();
    ImGui::EndChild();
    ImGui::PopStyleColor();
  }
  ImGui::EndChild();
  ImGui::PopStyleVar();
  ImGui::PopStyleColor();

  // Vertical divider
  ImGui::GetWindowDrawList()->AddLine(ImVec2(sidebar_w, 0), ImVec2(sidebar_w, size.y), ImGui::ColorConvertFloat4ToU32(kBorder), 1.0f);

  // Right Main Pane (Content + Sticky Footer)
  ImGui::SetCursorPos(ImVec2(sidebar_w + 1.0f, 0));
  ImGui::BeginGroup();
  {
    ImGui::PushStyleVar(ImGuiStyleVar_WindowPadding, ImVec2(26, 22));
    ImGui::BeginChild("main-content", ImVec2(size.x - sidebar_w - 1.0f, size.y - footer_h), ImGuiChildFlags_AlwaysUseWindowPadding);
    ImGui::BeginDisabled(model.Busy());
    if (view.page == Page::Video) VideoPage(view, model);
    else if (view.page == Page::GameFiles) GameFilesPage(view, model, actions);
    else OverviewPage(view, model);
    ImGui::EndDisabled();
    ImGui::EndChild();
    ImGui::PopStyleVar();

    // Footer Bar
    ImGui::PushStyleColor(ImGuiCol_ChildBg, kSidebarBg);
    ImGui::PushStyleVar(ImGuiStyleVar_WindowPadding, ImVec2(24, 14));
    ImGui::BeginChild("footer-bar", ImVec2(size.x - sidebar_w - 1.0f, footer_h), ImGuiChildFlags_AlwaysUseWindowPadding, ImGuiWindowFlags_NoScrollbar);
    ImGui::GetWindowDrawList()->AddLine(
        ImGui::GetWindowPos(), ImVec2(ImGui::GetWindowPos().x + size.x - sidebar_w, ImGui::GetWindowPos().y),
        ImGui::ColorConvertFloat4ToU32(kBorder), 1.0f);

    // Status message on left
    const float avail_w = ImGui::GetContentRegionAvail().x;
    const float btns_w = 408.0f;
    ImGui::BeginChild("status-msg", ImVec2(std::max(120.0f, avail_w - btns_w - 12.0f), 42.0f), 0, ImGuiWindowFlags_NoScrollbar);
    ImGui::PushFont(view.fonts.small, 13.0f);
    if (!model.Error().empty()) ImGui::TextColored(kError, "%s", model.Error().c_str());
    else ImGui::TextWrapped("%s", model.Message().c_str());
    ImGui::PopFont();
    ImGui::EndChild();

    ImGui::SameLine(avail_w - btns_w + 24.0f);
    if (ImGui::Button("Quit", ImVec2(72, 38))) actions.quit = true;
    ImGui::SameLine(0, 8);
    if (ImGui::Button("Reset", ImVec2(72, 38))) {
      auto root = model.Draft().game_data_root;
      model.Draft() = Values{};
      model.Draft().game_data_root = root;
    }
    ImGui::SameLine(0, 8);
    ImGui::BeginDisabled(model.Busy() || !model.Error().empty() || !model.UnsavedChanges());
    if (ImGui::Button("Save", ImVec2(80, 38))) model.Save();
    ImGui::EndDisabled();
    ImGui::SameLine(0, 10);

    ImGui::PushStyleColor(ImGuiCol_Button, kAccent);
    ImGui::PushStyleColor(ImGuiCol_ButtonHovered, kAccentHover);
    ImGui::PushStyleColor(ImGuiCol_ButtonActive, kAccentDim);
    ImGui::PushStyleColor(ImGuiCol_Text, kDarkOnGreen);
    ImGui::BeginDisabled(!model.CanPlay());
    if (ImGui::Button(model.Busy() ? "CHECKING..." : "LAUNCH GAME", ImVec2(158, 38))) model.Play();
    ImGui::EndDisabled();
    ImGui::PopStyleColor(4);

    ImGui::EndChild();
    ImGui::PopStyleVar();
    ImGui::PopStyleColor();
  }
  ImGui::EndGroup();

  ImGui::End();
  ImGui::PopFont();
  ImGui::PopStyleColor(21);
  ImGui::PopStyleVar(8);
  return actions;
}
}  // namespace cosmic::launcher
