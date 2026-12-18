#include "launcher_webview.h"
#include "launcher_platform.h"
#include "launcher_hd_scan.h"
#import <AppKit/AppKit.h>
#import <WebKit/WebKit.h>
#include <nlohmann/json.hpp>
#include <algorithm>
#include <chrono>

namespace cosmic::launcher {
using namespace settings;

namespace {

std::string ResolutionToStr(RenderResolution r) {
  switch (r) {
    case RenderResolution::Native720: return "720p";
    case RenderResolution::Native1080: return "1080p";
    case RenderResolution::Native1440: return "1440p";
    case RenderResolution::Native4K: return "4K";
    case RenderResolution::Automatic: return "auto";
  }
  return "1440p";
}

int RateToInt(FrameRateMode m) {
  switch (m) {
    case FrameRateMode::Fps30: return 30;
    case FrameRateMode::Fps60: return 60;
    case FrameRateMode::Fps120: return 120;
    case FrameRateMode::Fps180: return 180;
    case FrameRateMode::Uncapped240: return 240;
    case FrameRateMode::Uncapped: return 0;
  }
  return 180;
}

std::string RateToStr(FrameRateMode m) {
  return m == FrameRateMode::Uncapped ? "Uncapped" : std::to_string(RateToInt(m));
}

std::string MsaaToStr(MetalMsaa m) {
  switch (m) {
    case MetalMsaa::Auto: return "Auto";
    case MetalMsaa::Msaa1x: return "1x";
    case MetalMsaa::Msaa2x: return "2x";
    case MetalMsaa::Msaa4x: return "4x";
  }
  return "Auto";
}

std::string MetalAaToStr(const Values& d) {
  if (d.metal_fxaa) return "FXAA";
  if (d.metal_msaa == MetalMsaa::Msaa1x) return "Off";
  if (d.metal_msaa == MetalMsaa::Msaa4x) return "4x MSAA";
  if (d.metal_msaa == MetalMsaa::Auto && d.metal_fx) return "Off";
  return "2x MSAA";
}

std::string ShadowScaleToStr(MetalShadowScale s) {
  switch (s) {
    case MetalShadowScale::Auto: return "Auto";
    case MetalShadowScale::Scale1x: return "1x";
    case MetalShadowScale::Scale2x: return "2x";
    case MetalShadowScale::Scale3x: return "3x";
  }
  return "Auto";
}

std::string AaToStr(Antialiasing a) {
  switch (a) {
    case Antialiasing::Off: return "Off";
    case Antialiasing::Fxaa: return "FXAA";
    case Antialiasing::Smaa: return "SMAA";
  }
  return "FXAA";
}

std::filesystem::path EffectiveHdPackDir(const Values& d,
                                         const std::optional<MultiGameConfig>& mg = std::nullopt) {
  if (!d.hd_texture_pack_dir.empty()) return std::filesystem::path(d.hd_texture_pack_dir);
  if (mg && mg->default_hd_pack_dir) return mg->default_hd_pack_dir(mg->selected_id);
  return DefaultHdTexturePackDir();
}

std::filesystem::path EffectiveHdDumpDir(const std::optional<MultiGameConfig>& mg = std::nullopt) {
  if (mg && mg->default_hd_dump_dir) return mg->default_hd_dump_dir(mg->selected_id);
  return DefaultHdTextureDumpDir();
}

std::string BuildStateJson(Model& model, const HdUiState& hd,
                           const std::optional<MultiGameConfig>& mg = std::nullopt) {
  const auto& d = model.Draft();
  const auto pack_dir = EffectiveHdPackDir(d, mg);
  nlohmann::json games_json = nlohmann::json::array();
  std::string brand_name = "PAPAYA";
  std::string brand_sub;
  std::string title_id = "445007F7";
  std::string selected_game_id;
  std::string selected_game_title;
  std::string selected_accent = "#34d399";
  if (mg) {
    brand_name = mg->brand_name;
    brand_sub = mg->brand_sub;
    selected_game_id = mg->selected_id;
    for (const auto& g : mg->games) {
      if (g.id == mg->selected_id) {
        title_id = g.title_id;
        selected_game_title = g.title;
        if (!g.accent_hex.empty()) selected_accent = g.accent_hex;
      }
      games_json.push_back({
          {"id", g.id},
          {"title", g.title},
          {"subtitle", g.subtitle},
          {"titleId", g.title_id},
          {"accentHex", g.accent_hex},
          {"available", g.available},
      });
    }
  }
  nlohmann::json j = {
      {"brandName", brand_name},
      {"brandSub", brand_sub},
      {"titleId", title_id},
      {"selectedAccent", selected_accent},
      {"games", games_json},
      {"selectedGameId", selected_game_id},
      {"selectedGameTitle", selected_game_title},
      {"backend", "Metal"},
      {"res", ResolutionToStr(d.render_resolution)},
      {"fps", RateToStr(d.frame_rate_mode)},
      {"msaa", MsaaToStr(d.metal_msaa)},
      {"metalAa", MetalAaToStr(d)},
      {"metalFxaa", d.metal_fxaa},
      {"shadowScale", ShadowScaleToStr(d.metal_shadow_scale)},
      {"anisotropy", d.metal_anisotropy},
      {"casSharpness", d.metal_cas_sharpness},
      {"metalfx", d.metal_fx},
      {"metalfxTemporal", d.metal_fx_temporal},
      {"metalHalfResLights", d.metal_half_res_lights},
      {"metalStandalone", d.metal_standalone},
      {"aa", AaToStr(d.antialiasing)},
      {"fullscreen", d.fullscreen},
      {"vsync", d.vsync},
      {"hud", d.metal_hud},
      {"mute", d.audio_mute},
      {"hdTextures", d.hd_textures},
      {"hdTextureDump", d.hd_texture_dump},
      {"hdPackDir", pack_dir.string()},
      {"keyboardMouse", d.keyboard_mouse},
      {"mouseCamera", d.mouse_camera},
      {"mouseSensitivity", d.mouse_sensitivity},
      {"hdInstalledCount", hd.installed_count},
      {"hdReadyToUpscaleCount", hd.ready_count},
      {"hdGenRunning", hd.running},
      {"hdGenDone", hd.done},
      {"hdGenTotal", hd.total},
      {"hdGenMessage", hd.message},
      {"gameRoot", model.GameRoot().string()},
      {"verified", model.Verified()},
      {"busy", model.Busy()},
      {"warmingCache", model.WarmingCache()},
      {"canPlay", model.CanPlay()},
      {"unsaved", model.UnsavedChanges()},
      {"message", model.Message()},
      {"error", model.Error()},
      {"locked", {
          {"backend", model.Locked(Field::GraphicsBackend)},
          {"res", model.Locked(Field::RenderResolution)},
          {"fps", model.Locked(Field::FrameRateMode)},
          {"msaa", model.Locked(Field::MetalMsaa)},
          {"metalFxaa", model.Locked(Field::MetalFxaa)},
          {"shadowScale", model.Locked(Field::MetalShadowScale)},
          {"anisotropy", model.Locked(Field::MetalAnisotropy)},
          {"casSharpness", model.Locked(Field::MetalCasSharpness)},
          {"metalfx", model.Locked(Field::MetalFx)},
          {"metalfxTemporal", model.Locked(Field::MetalFxTemporal)},
          {"metalHalfResLights", model.Locked(Field::MetalHalfResLights)},
          {"metalStandalone", model.Locked(Field::MetalStandalone)},
          {"aa", model.Locked(Field::Antialiasing)},
          {"fullscreen", model.Locked(Field::Fullscreen)},
          {"vsync", model.Locked(Field::Vsync)},
          {"hud", model.Locked(Field::MetalHud)},
          {"mute", model.Locked(Field::AudioMute)},
          {"hdTextures", model.Locked(Field::HdTextures)},
          {"hdTextureDump", model.Locked(Field::HdTextureDump)},
          {"hdPackDir", model.Locked(Field::HdTexturePackDir)},
          {"keyboardMouse", model.Locked(Field::KeyboardMouse)},
          {"mouseCamera", model.Locked(Field::MouseCamera)},
          {"mouseSensitivity", model.Locked(Field::MouseSensitivity)},
          {"gameRoot", model.Locked(Field::GameDataRoot)},
      }},
  };
  return j.dump();
}

static NSString* const kLauncherHtml =
#include "launcher_html.inc"
;

}  // namespace

struct WebViewWindow::Impl {
  NSWindow* host_window = nil;
  NSWindow* panel_window = nil;
  WKWebView* webview = nil;
  NSTimer* tick_timer = nil;
  id delegate = nil;
  std::shared_ptr<Model> model;
  std::function<void()> on_quit;
  std::optional<MultiGameConfig> multi_game;
  std::string last_json;
  bool closing_for_launch = false;
  HdPackGenerator hd_gen;
  HdUiState hd_state;
  bool hd_was_running = false;
  std::chrono::steady_clock::time_point last_hd_scan{};

  void RefreshHdCounts(bool force = false) {
    if (!model) return;
    const auto now = std::chrono::steady_clock::now();
    if (!force && last_hd_scan.time_since_epoch().count() != 0 &&
        (now - last_hd_scan) < std::chrono::seconds(2)) {
      return;
    }
    last_hd_scan = now;
    ScanHdTextureCounts(EffectiveHdPackDir(model->Draft(), multi_game),
                        EffectiveHdDumpDir(multi_game),
                        hd_state.installed_count, hd_state.ready_count);
  }

  void TickHdGen() {
    const auto p = hd_gen.Poll();
    if (p.running || hd_was_running) {
      hd_state.running = p.running;
      hd_state.done = p.done;
      hd_state.total = p.total;
      if (!p.message.empty()) hd_state.message = p.message;
      if (hd_was_running && !p.running && p.finished) {
        hd_was_running = false;
        RefreshHdCounts(true);
        if (p.ok && model && !model->Locked(Field::HdTextures) && hd_state.installed_count > 0) {
          model->Draft().hd_textures = true;
          if (hd_state.message.empty() || hd_state.message.find("Done") != std::string::npos) {
            hd_state.message = "Generated HD textures (" + std::to_string(hd_state.installed_count) +
                               " installed) — HD Texture Pack enabled.";
          }
        }
      }
    }
    RefreshHdCounts(false);
  }

  void PushState(bool force = false) {
    if (!webview || !model) return;
    std::string json = BuildStateJson(*model, hd_state, multi_game);
    if (!force && json == last_json) return;
    last_json = json;
    NSString* js = [NSString stringWithFormat:@"if(window.__updateState){window.__updateState(%s);}", json.c_str()];
    [webview evaluateJavaScript:js completionHandler:nil];
  }

  void HandleMessage(NSDictionary* dict) {
    if (!model || ![dict isKindOfClass:[NSDictionary class]]) return;
    NSString* action = dict[@"action"];
    if (![action isKindOfClass:[NSString class]]) return;

    if ([action isEqualToString:@"ready"]) {
      PushState(true);
      return;
    }
    if ([action isEqualToString:@"switchGame"]) {
      NSString* gid = dict[@"id"];
      if (multi_game && multi_game->on_switch_game && [gid isKindOfClass:[NSString class]]) {
        const std::string next_id = gid.UTF8String;
        if (next_id != multi_game->selected_id && !hd_state.running) {
          if (auto next_model = multi_game->on_switch_game(next_id)) {
            multi_game->selected_id = next_id;
            model = std::move(next_model);
            hd_state.message.clear();
            RefreshHdCounts(true);
            PushState(true);
          }
        }
      }
      return;
    }
    if ([action isEqualToString:@"set"]) {
      NSString* field = dict[@"field"];
      id val = dict[@"value"];
      auto& d = model->Draft();
      auto clamp4kFps = [&]() {
        if (d.graphics_backend == GraphicsBackend::Metal && d.render_resolution == RenderResolution::Native4K) {
          const int max_fps = d.metal_fx ? 120 : 60;
          if (RateToInt(d.frame_rate_mode) > max_fps) {
            d.frame_rate_mode = d.metal_fx ? FrameRateMode::Fps120 : FrameRateMode::Fps60;
          }
        }
      };
      if ([field isEqualToString:@"backend"] && [val isKindOfClass:[NSString class]]) {
        d.graphics_backend = [(NSString*)val isEqualToString:@"Metal"] ? GraphicsBackend::Metal : GraphicsBackend::Diligent;
        if (d.graphics_backend == GraphicsBackend::Metal) {
          d.metal_standalone = true;
          if (d.render_resolution == RenderResolution::Automatic) {
            d.render_resolution = RenderResolution::Native1440;
          }
        }
        clamp4kFps();
      } else if ([field isEqualToString:@"res"] && [val isKindOfClass:[NSString class]]) {
        NSString* s = (NSString*)val;
        if ([s isEqualToString:@"720p"]) {
          d.render_resolution = RenderResolution::Native720;
          d.metal_fx = false;
        } else if ([s isEqualToString:@"1080p"]) {
          d.render_resolution = RenderResolution::Native1080;
        } else if ([s isEqualToString:@"1440p"]) {
          d.render_resolution = RenderResolution::Native1440;
        } else if ([s isEqualToString:@"4K"] || [s isEqualToString:@"4k"]) {
          d.render_resolution = RenderResolution::Native4K;
        } else if ([s isEqualToString:@"auto"]) {
          d.render_resolution = RenderResolution::Automatic;
        }
        clamp4kFps();
      } else if ([field isEqualToString:@"metalfx"] && [val isKindOfClass:[NSNumber class]]) {
        d.metal_fx = [(NSNumber*)val boolValue] && (d.render_resolution != RenderResolution::Native720);
        if (d.metal_fx && (d.metal_msaa == MetalMsaa::Msaa2x || d.metal_msaa == MetalMsaa::Msaa4x)) {
          d.metal_msaa = MetalMsaa::Msaa1x;
        }
        clamp4kFps();
      } else if ([field isEqualToString:@"metalAa"] && [val isKindOfClass:[NSString class]]) {
        NSString* s = (NSString*)val;
        if ([s isEqualToString:@"Off"]) {
          d.metal_msaa = MetalMsaa::Msaa1x;
          d.metal_fxaa = false;
        } else if ([s isEqualToString:@"FXAA"]) {
          d.metal_msaa = MetalMsaa::Msaa1x;
          d.metal_fxaa = true;
        } else if ([s isEqualToString:@"4x MSAA"]) {
          d.metal_msaa = MetalMsaa::Msaa4x;
          d.metal_fxaa = false;
        } else {
          d.metal_msaa = MetalMsaa::Msaa2x;
          d.metal_fxaa = false;
        }
      } else if ([field isEqualToString:@"metalfxTemporal"] && [val isKindOfClass:[NSNumber class]]) {
        d.metal_fx_temporal = [(NSNumber*)val boolValue];
      } else if ([field isEqualToString:@"metalStandalone"] && [val isKindOfClass:[NSNumber class]]) {
        d.metal_standalone = [(NSNumber*)val boolValue];
      } else if ([field isEqualToString:@"fps"] && [val isKindOfClass:[NSString class]]) {
        NSString* s = (NSString*)val;
        if ([s isEqualToString:@"Uncapped"]) {
          d.frame_rate_mode = FrameRateMode::Uncapped;
          d.vsync = false;
        } else {
          int r = [s intValue];
          if (r == 30) d.frame_rate_mode = FrameRateMode::Fps30;
          else if (r == 60) d.frame_rate_mode = FrameRateMode::Fps60;
          else if (r == 120) d.frame_rate_mode = FrameRateMode::Fps120;
          else if (r == 180) d.frame_rate_mode = FrameRateMode::Fps180;
          else if (r == 240) d.frame_rate_mode = FrameRateMode::Uncapped240;
        }
      } else if ([field isEqualToString:@"msaa"] && [val isKindOfClass:[NSString class]]) {
        NSString* s = (NSString*)val;
        if ([s isEqualToString:@"1x"]) {
          d.metal_msaa = MetalMsaa::Msaa1x;
        } else if ([s isEqualToString:@"2x"]) {
          d.metal_msaa = MetalMsaa::Msaa2x;
          d.metal_fxaa = false;
        } else if ([s isEqualToString:@"4x"]) {
          d.metal_msaa = MetalMsaa::Msaa4x;
          d.metal_fxaa = false;
        } else {
          d.metal_msaa = MetalMsaa::Auto;
          d.metal_fxaa = false;
        }
      } else if ([field isEqualToString:@"shadowScale"] && [val isKindOfClass:[NSString class]]) {
        NSString* s = (NSString*)val;
        if ([s isEqualToString:@"1x"]) d.metal_shadow_scale = MetalShadowScale::Scale1x;
        else if ([s isEqualToString:@"2x"]) d.metal_shadow_scale = MetalShadowScale::Scale2x;
        else if ([s isEqualToString:@"3x"]) d.metal_shadow_scale = MetalShadowScale::Scale3x;
        else d.metal_shadow_scale = MetalShadowScale::Auto;
      } else if ([field isEqualToString:@"anisotropy"]) {
        if ([val isKindOfClass:[NSString class]]) {
          NSString* s = (NSString*)val;
          if ([s isEqualToString:@"Off"]) d.metal_anisotropy = 0;
          else if ([s isEqualToString:@"2x"]) d.metal_anisotropy = 2;
          else if ([s isEqualToString:@"4x"]) d.metal_anisotropy = 4;
          else if ([s isEqualToString:@"8x"]) d.metal_anisotropy = 8;
          else if ([s isEqualToString:@"16x"]) d.metal_anisotropy = 16;
        } else if ([val isKindOfClass:[NSNumber class]]) {
          d.metal_anisotropy = std::clamp([(NSNumber*)val intValue], 0, 16);
        }
      } else if ([field isEqualToString:@"casSharpness"] && [val isKindOfClass:[NSNumber class]]) {
        d.metal_cas_sharpness = std::clamp([(NSNumber*)val intValue], 0, 100);
      } else if ([field isEqualToString:@"lightingQuality"] && [val isKindOfClass:[NSString class]]) {
        d.metal_half_res_lights = ![(NSString*)val isEqualToString:@"Full"];
      } else if ([field isEqualToString:@"metalHalfResLights"] && [val isKindOfClass:[NSNumber class]]) {
        d.metal_half_res_lights = [(NSNumber*)val boolValue];
      } else if ([field isEqualToString:@"aa"] && [val isKindOfClass:[NSString class]]) {
        NSString* s = (NSString*)val;
        if ([s isEqualToString:@"Off"]) d.antialiasing = Antialiasing::Off;
        else if ([s isEqualToString:@"SMAA"]) d.antialiasing = Antialiasing::Smaa;
        else d.antialiasing = Antialiasing::Fxaa;
      } else if ([field isEqualToString:@"fullscreen"] && [val isKindOfClass:[NSNumber class]]) {
        d.fullscreen = [(NSNumber*)val boolValue];
      } else if ([field isEqualToString:@"vsync"] && [val isKindOfClass:[NSNumber class]]) {
        d.vsync = [(NSNumber*)val boolValue];
      } else if ([field isEqualToString:@"hud"] && [val isKindOfClass:[NSNumber class]]) {
        d.metal_hud = [(NSNumber*)val boolValue];
      } else if ([field isEqualToString:@"mute"] && [val isKindOfClass:[NSNumber class]]) {
        d.audio_mute = [(NSNumber*)val boolValue];
      } else if ([field isEqualToString:@"hdTextures"] && [val isKindOfClass:[NSNumber class]]) {
        d.hd_textures = [(NSNumber*)val boolValue];
      } else if ([field isEqualToString:@"hdTextureDump"] && [val isKindOfClass:[NSNumber class]]) {
        d.hd_texture_dump = [(NSNumber*)val boolValue];
      } else if ([field isEqualToString:@"keyboardMouse"] && [val isKindOfClass:[NSNumber class]]) {
        d.keyboard_mouse = [(NSNumber*)val boolValue];
      } else if ([field isEqualToString:@"mouseCamera"] && [val isKindOfClass:[NSNumber class]]) {
        d.mouse_camera = [(NSNumber*)val boolValue];
      } else if ([field isEqualToString:@"mouseSensitivity"] && [val isKindOfClass:[NSNumber class]]) {
        d.mouse_sensitivity = std::clamp([(NSNumber*)val intValue], 10, 300);
      }
      model->Save();
      PushState();
      return;
    }
    if ([action isEqualToString:@"preset"]) {
      NSString* name = dict[@"name"];
      auto& d = model->Draft();
      if ([name isEqualToString:@"720pUncapped"]) {
        d.graphics_backend = GraphicsBackend::Metal;
        d.metal_standalone = true;
        d.render_resolution = RenderResolution::Native720;
        d.metal_fx = false;
        d.frame_rate_mode = FrameRateMode::Uncapped;
        d.metal_msaa = MetalMsaa::Msaa1x;
        d.metal_fxaa = true;
        d.vsync = false;
      } else if ([name isEqualToString:@"1080p180"]) {
        d.graphics_backend = GraphicsBackend::Metal;
        d.metal_standalone = true;
        d.render_resolution = RenderResolution::Native1080;
        d.metal_fx = false;
        d.frame_rate_mode = FrameRateMode::Fps180;
        d.metal_msaa = MetalMsaa::Msaa1x;
        d.metal_fxaa = true;
        d.vsync = false;
      } else if ([name isEqualToString:@"1440p120"]) {
        d.graphics_backend = GraphicsBackend::Metal;
        d.metal_standalone = true;
        d.render_resolution = RenderResolution::Native1440;
        d.metal_fx = false;
        d.frame_rate_mode = FrameRateMode::Fps120;
        d.metal_msaa = MetalMsaa::Msaa1x;
        d.metal_fxaa = true;
        d.vsync = false;
      } else if ([name isEqualToString:@"4k60Native"]) {
        d.graphics_backend = GraphicsBackend::Metal;
        d.metal_standalone = true;
        d.render_resolution = RenderResolution::Native4K;
        d.metal_fx = false;
        d.frame_rate_mode = FrameRateMode::Fps60;
        d.metal_msaa = MetalMsaa::Msaa1x;
        d.metal_fxaa = true;
      }
      model->Save();
      PushState();
      return;
    }
    if ([action isEqualToString:@"reset"]) {
      auto root = model->Draft().game_data_root;
      model->Draft() = Values{};
      model->Draft().game_data_root = root;
      model->Save();
      PushState();
      return;
    }
    if ([action isEqualToString:@"save"]) {
      model->Save();
      PushState();
      return;
    }
    if ([action isEqualToString:@"verify"]) {
      model->Verify();
      PushState();
      return;
    }
    if ([action isEqualToString:@"play"]) {
      model->Play();
      PushState();
      return;
    }
    if ([action isEqualToString:@"chooseFolder"]) {
      NSOpenPanel* panel = [NSOpenPanel openPanel];
      [panel setTitle:@"Choose your Xbox 360 game folder"];
      [panel setCanChooseDirectories:YES];
      [panel setCanChooseFiles:NO];
      [panel setAllowsMultipleSelection:NO];
      [panel setCanCreateDirectories:NO];
      [panel beginSheetModalForWindow:panel_window completionHandler:^(NSModalResponse resp) {
        if (resp == NSModalResponseOK) {
          const char* p = [[[panel URLs] firstObject] fileSystemRepresentation];
          if (p && *p && model) {
            model->SelectGameFolder(std::filesystem::path(p));
            model->Verify();
            model->Save();
            PushState(true);
          }
        }
      }];
      return;
    }
    if ([action isEqualToString:@"chooseHdFolder"]) {
      NSOpenPanel* panel = [NSOpenPanel openPanel];
      [panel setTitle:@"Choose HD Texture Pack folder"];
      [panel setCanChooseDirectories:YES];
      [panel setCanChooseFiles:NO];
      [panel setAllowsMultipleSelection:NO];
      [panel setCanCreateDirectories:YES];
      const auto current = EffectiveHdPackDir(model->Draft());
      if (!current.empty()) {
        std::error_code ec;
        if (std::filesystem::is_directory(current, ec)) {
          [panel setDirectoryURL:[NSURL fileURLWithPath:[NSString stringWithUTF8String:current.c_str()] isDirectory:YES]];
        }
      }
      [panel beginSheetModalForWindow:panel_window completionHandler:^(NSModalResponse resp) {
        if (resp == NSModalResponseOK) {
          const char* p = [[[panel URLs] firstObject] fileSystemRepresentation];
          if (p && *p && model && !model->Locked(Field::HdTexturePackDir)) {
            model->Draft().hd_texture_pack_dir = p;
            RefreshHdCounts(true);
            PushState(true);
          }
        }
      }];
      return;
    }
    if ([action isEqualToString:@"openHdFolder"]) {
      OpenFolderInFinder(EffectiveHdPackDir(model->Draft(), multi_game));
      return;
    }
    if ([action isEqualToString:@"generateHd"]) {
      RefreshHdCounts(true);
      const auto dump_dir = EffectiveHdDumpDir(multi_game);
      const auto pack_dir = EffectiveHdPackDir(model->Draft(), multi_game);
      const auto game_root = model->GameRoot();
      if (hd_state.ready_count == 0 && game_root.empty()) {
        hd_state.message = "Select your game folder first to extract and generate HD textures.";
        PushState(true);
        return;
      }
      std::string err;
      if (hd_gen.Start(dump_dir, pack_dir, game_root, err)) {
        hd_was_running = true;
        hd_state.running = true;
        hd_state.done = 0;
        hd_state.total = hd_state.ready_count;
        hd_state.message = "Extracting & upscaling game textures...";
      } else {
        hd_state.message = err;
      }
      PushState(true);
      return;
    }
    if ([action isEqualToString:@"cancelHd"]) {
      hd_gen.Cancel();
      hd_was_running = false;
      hd_state.running = false;
      hd_state.message = "HD texture generation cancelled.";
      RefreshHdCounts(true);
      PushState(true);
      return;
    }
    if ([action isEqualToString:@"drag"]) {
      NSEvent* ev = [NSApp currentEvent];
      if (panel_window && ev && (ev.type == NSEventTypeLeftMouseDown || ev.type == NSEventTypeLeftMouseDragged)) {
        [panel_window performWindowDragWithEvent:ev];
      }
      return;
    }
    if ([action isEqualToString:@"quit"]) {
      if (model) model->Cancel();
      if (on_quit) on_quit();
    }
  }
};

}  // namespace cosmic::launcher

@interface CosmicLauncherWebDelegate : NSObject <WKScriptMessageHandler, NSWindowDelegate>
@property (nonatomic, assign) cosmic::launcher::WebViewWindow::Impl* impl;
@end

@interface CosmicLauncherDragView : NSView
@end

@implementation CosmicLauncherDragView
- (BOOL)mouseDownCanMoveWindow {
  return YES;
}
- (void)mouseDown:(NSEvent*)event {
  [self.window performWindowDragWithEvent:event];
}
@end

@implementation CosmicLauncherWebDelegate
- (void)userContentController:(WKUserContentController*)userContentController
      didReceiveScriptMessage:(WKScriptMessage*)message {
  (void)userContentController;
  if (self.impl && [message.body isKindOfClass:[NSDictionary class]]) {
    self.impl->HandleMessage((NSDictionary*)message.body);
  }
}
- (void)windowWillClose:(NSNotification*)notification {
  (void)notification;
  if (self.impl && !self.impl->closing_for_launch) {
    if (self.impl->model) self.impl->model->Cancel();
    if (self.impl->on_quit) self.impl->on_quit();
  }
}
@end

namespace cosmic::launcher {

WebViewWindow::WebViewWindow(void* host_native_view, std::shared_ptr<Model> model, std::function<void()> on_quit,
                             std::optional<MultiGameConfig> multi_game)
    : impl_(std::make_unique<Impl>()) {
  impl_->model = std::move(model);
  impl_->on_quit = std::move(on_quit);
  impl_->multi_game = std::move(multi_game);
  if (host_native_view) {
    NSView* view = (__bridge NSView*)host_native_view;
    impl_->host_window = view.window;
  }
}

WebViewWindow::~WebViewWindow() {
  CloseAndRestoreHost(false);
}

void WebViewWindow::Show() {
  @autoreleasepool {
    if (impl_->panel_window) return;
    if (impl_->host_window) [impl_->host_window orderOut:nil];

    CosmicLauncherWebDelegate* del = [[CosmicLauncherWebDelegate alloc] init];
    del.impl = impl_.get();
    impl_->delegate = del;

    WKWebViewConfiguration* cfg = [[WKWebViewConfiguration alloc] init];
    [cfg.userContentController addScriptMessageHandler:del name:@"cosmic"];

    const NSRect frame = NSMakeRect(0, 0, 960, 620);
    const NSWindowStyleMask mask = NSWindowStyleMaskTitled | NSWindowStyleMaskClosable |
                                   NSWindowStyleMaskMiniaturizable | NSWindowStyleMaskFullSizeContentView;
    NSWindow* win = [[NSWindow alloc] initWithContentRect:frame styleMask:mask backing:NSBackingStoreBuffered defer:NO];
    win.title = impl_->multi_game
                    ? [NSString stringWithUTF8String:impl_->multi_game->window_title.c_str()]
                    : @"Papaya";
    win.titleVisibility = NSWindowTitleHidden;
    win.titlebarAppearsTransparent = YES;
    win.appearance = [NSAppearance appearanceNamed:NSAppearanceNameDarkAqua];
    win.backgroundColor = [NSColor colorWithSRGBRed:0.027 green:0.039 blue:0.031 alpha:1.0];
    win.movableByWindowBackground = YES;
    win.releasedWhenClosed = NO;
    win.delegate = del;
    [win center];

    NSView* container = [[NSView alloc] initWithFrame:frame];
    container.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;

    WKWebView* wv = [[WKWebView alloc] initWithFrame:container.bounds configuration:cfg];
    wv.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    [wv setValue:@NO forKey:@"drawsBackground"];
    [wv loadHTMLString:kLauncherHtml baseURL:nil];
    [container addSubview:wv];

    // Native titlebar drag strip (avoids traffic lights at x < 76) since WKWebView ignores -webkit-app-region.
    constexpr CGFloat kTrafficLightsRight = 76.0;
    constexpr CGFloat kDragHeight = 40.0;
    CosmicLauncherDragView* drag_view = [[CosmicLauncherDragView alloc]
        initWithFrame:NSMakeRect(kTrafficLightsRight, frame.size.height - kDragHeight,
                                 frame.size.width - kTrafficLightsRight, kDragHeight)];
    drag_view.autoresizingMask = NSViewWidthSizable | NSViewMinYMargin;
    [container addSubview:drag_view];

    win.contentView = container;

    impl_->panel_window = win;
    impl_->webview = wv;

    [win makeKeyAndOrderFront:nil];
    [NSApp activateIgnoringOtherApps:YES];

    auto* raw_impl = impl_.get();
    raw_impl->RefreshHdCounts(true);
    impl_->tick_timer = [NSTimer scheduledTimerWithTimeInterval:0.03 repeats:YES block:^(NSTimer*) {
      if (raw_impl->model) {
        raw_impl->model->Tick();
        raw_impl->TickHdGen();
        raw_impl->PushState();
      }
    }];
  }
}

void WebViewWindow::CloseAndRestoreHost(bool restore_host) {
  @autoreleasepool {
    impl_->hd_gen.Cancel();
    if (impl_->tick_timer) {
      [impl_->tick_timer invalidate];
      impl_->tick_timer = nil;
    }
    if (impl_->webview) {
      [impl_->webview.configuration.userContentController removeScriptMessageHandlerForName:@"cosmic"];
      impl_->webview = nil;
    }
    if (impl_->panel_window) {
      impl_->closing_for_launch = true;
      impl_->panel_window.delegate = nil;
      [impl_->panel_window orderOut:nil];
      [impl_->panel_window close];
      impl_->panel_window = nil;
    }
    impl_->delegate = nil;
    if (impl_->host_window) {
      if (restore_host) {
        [impl_->host_window makeKeyAndOrderFront:nil];
      }
      impl_->host_window = nil;
    }
  }
}

}  // namespace cosmic::launcher
