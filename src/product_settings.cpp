#include "product_settings.h"

#include <toml++/toml.hpp>

#include <algorithm>
#include <atomic>
#include <cerrno>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <fcntl.h>
#include <fstream>
#include <iterator>
#include <sstream>
#include <stdexcept>
#include <sys/file.h>
#include <type_traits>
#include <unistd.h>

namespace cosmic::settings {
namespace {
constexpr std::array<Definition, 26> kDefinitions{{
    {Field::RenderResolution, "render_resolution", "Internal resolution", ApplyPolicy::RestartGame},
    {Field::OutputSize, "output_size", "Output size", ApplyPolicy::RestartGame},
    {Field::Fullscreen, "fullscreen", "Fullscreen", ApplyPolicy::RestartGame},
    {Field::Antialiasing, "antialiasing", "Antialiasing", ApplyPolicy::RestartGame},
    {Field::FrameRateMode, "frame_rate_mode", "Frame-rate mode", ApplyPolicy::RestartGame},
    {Field::Vsync, "vsync", "VSync", ApplyPolicy::LiveCapable},
    {Field::MetalHud, "metal_hud", "Performance display", ApplyPolicy::RestartApplication},
    {Field::GameDataRoot, "game_data_root", "Game files", ApplyPolicy::RestartApplication},
    {Field::GraphicsBackend, "graphics_backend", "Graphics backend", ApplyPolicy::RestartGame},
    {Field::MetalMsaa, "metal_msaa", "Native Metal MSAA", ApplyPolicy::RestartGame},
    {Field::MetalShadowScale, "metal_shadow_scale", "Shadow Scale", ApplyPolicy::RestartGame},
    {Field::MetalAnisotropy, "metal_anisotropy", "Anisotropic Filtering", ApplyPolicy::RestartGame},
    {Field::MetalCasSharpness, "metal_cas_sharpness", "CAS Sharpening", ApplyPolicy::RestartGame},
    {Field::MetalFxaa, "metal_fxaa", "Native Metal FXAA", ApplyPolicy::RestartGame},
    {Field::MetalFx, "metal_fx", "Apple MetalFX Spatial", ApplyPolicy::RestartGame},
    {Field::MetalFxTemporal, "metal_fx_temporal", "MetalFX Temporal", ApplyPolicy::RestartGame},
    {Field::MetalHalfResLights, "metal_half_res_lights", "Lighting Quality", ApplyPolicy::RestartGame},
    {Field::MetalStandalone, "metal_standalone", "Direct Metal (No Xenos)", ApplyPolicy::RestartApplication},
    {Field::AudioMute, "audio_mute", "Mute audio", ApplyPolicy::RestartGame},
    {Field::HdTextures, "hd_textures", "HD Texture Pack", ApplyPolicy::RestartGame},
    {Field::HdExtraTextures, "hd_extra_textures", "Extra HD Textures", ApplyPolicy::RestartGame},
    {Field::HdTextureDump, "hd_texture_dump", "Dump new textures", ApplyPolicy::RestartGame},
    {Field::HdTexturePackDir, "hd_texture_pack_dir", "HD Texture Pack folder", ApplyPolicy::RestartGame},
    {Field::KeyboardMouse, "keyboard_mouse", "Keyboard & Mouse", ApplyPolicy::RestartGame},
    {Field::MouseCamera, "mouse_camera", "Mouse Camera", ApplyPolicy::RestartGame},
    {Field::MouseSensitivity, "mouse_sensitivity", "Mouse Sensitivity", ApplyPolicy::RestartGame},
}};

bool Equal(Field field, const Values& a, const Values& b) {
  switch (field) {
    case Field::RenderResolution: return a.render_resolution == b.render_resolution;
    case Field::OutputSize: return a.output_width == b.output_width && a.output_height == b.output_height;
    case Field::Fullscreen: return a.fullscreen == b.fullscreen;
    case Field::Antialiasing: return a.antialiasing == b.antialiasing;
    case Field::FrameRateMode: return a.frame_rate_mode == b.frame_rate_mode;
    case Field::Vsync: return a.vsync == b.vsync;
    case Field::MetalHud: return a.metal_hud == b.metal_hud;
    case Field::GameDataRoot: return a.game_data_root == b.game_data_root;
    case Field::GraphicsBackend: return a.graphics_backend == b.graphics_backend;
    case Field::MetalMsaa: return a.metal_msaa == b.metal_msaa;
    case Field::MetalShadowScale: return a.metal_shadow_scale == b.metal_shadow_scale;
    case Field::MetalAnisotropy: return a.metal_anisotropy == b.metal_anisotropy;
    case Field::MetalCasSharpness: return a.metal_cas_sharpness == b.metal_cas_sharpness;
    case Field::MetalFxaa: return a.metal_fxaa == b.metal_fxaa;
    case Field::MetalFx: return a.metal_fx == b.metal_fx;
    case Field::MetalFxTemporal: return a.metal_fx_temporal == b.metal_fx_temporal;
    case Field::MetalHalfResLights: return a.metal_half_res_lights == b.metal_half_res_lights;
    case Field::MetalStandalone: return a.metal_standalone == b.metal_standalone;
    case Field::AudioMute: return a.audio_mute == b.audio_mute;
    case Field::HdTextures: return a.hd_textures == b.hd_textures;
    case Field::HdExtraTextures: return a.hd_extra_textures == b.hd_extra_textures;
    case Field::HdTextureDump: return a.hd_texture_dump == b.hd_texture_dump;
    case Field::HdTexturePackDir: return a.hd_texture_pack_dir == b.hd_texture_pack_dir;
    case Field::KeyboardMouse: return a.keyboard_mouse == b.keyboard_mouse;
    case Field::MouseCamera: return a.mouse_camera == b.mouse_camera;
    case Field::MouseSensitivity: return a.mouse_sensitivity == b.mouse_sensitivity;
  }
  return false;
}
bool Locked(const Session& session, Field field) {
  return std::find(session.locked.begin(), session.locked.end(), field) != session.locked.end();
}
Result Error(std::string message) { return {{{std::nullopt, std::move(message)}}, {}, false}; }

int Rate(FrameRateMode mode) {
  switch (mode) {
    case FrameRateMode::Fps30: return 30;
    case FrameRateMode::Fps60: return 60;
    case FrameRateMode::Fps120: return 120;
    case FrameRateMode::Fps180: return 180;
    case FrameRateMode::Uncapped240: return 240;
    case FrameRateMode::Uncapped: return 0;
  }
  throw std::invalid_argument("unsupported frame-rate mode");
}
const char* Resolution(RenderResolution resolution) {
  switch (resolution) {
    case RenderResolution::Automatic: return "auto";
    case RenderResolution::Native720: return "720p";
    case RenderResolution::Native1080: return "1080p";
    case RenderResolution::Native1440: return "1440p";
    case RenderResolution::Native4K: return "4k";
  }
  throw std::invalid_argument("unsupported render resolution");
}
const char* BackendName(GraphicsBackend backend) {
  switch (backend) {
    case GraphicsBackend::Diligent: return "diligent";
    case GraphicsBackend::Metal: return "metal";
  }
  throw std::invalid_argument("unsupported graphics backend");
}

std::string ReadFile(const std::filesystem::path& file) {
  // User settings are small. Refuse accidental assets/logs instead of loading
  // unbounded files or following a configuration symlink during replacement.
  if (!std::filesystem::is_regular_file(std::filesystem::symlink_status(file)))
    throw std::runtime_error("configuration must be a regular file");
  if (std::filesystem::file_size(file) > 1024 * 1024)
    throw std::runtime_error("configuration exceeds 1 MiB");
  std::ifstream stream(file, std::ios::binary);
  if (!stream) throw std::runtime_error("could not read configuration");
  std::string data{std::istreambuf_iterator<char>(stream), {}};
  if (stream.bad()) throw std::runtime_error("configuration read failed");
  return data;
}

// Serialize writers using this module before checking the disk revision. The
// lock remains a harmless sibling file; deleting it would race another writer.
class SaveLock {
 public:
  explicit SaveLock(const std::filesystem::path& file) {
    if (!file.parent_path().empty()) std::filesystem::create_directories(file.parent_path());
    const auto lock_file = file.string() + ".lock";
    fd_ = open(lock_file.c_str(), O_RDWR | O_CREAT | O_NOFOLLOW, 0600);
    if (fd_ < 0) throw std::runtime_error("could not open settings writer lock");
    if (flock(fd_, LOCK_EX | LOCK_NB)) {
      close(fd_); fd_ = -1;
      throw std::runtime_error("settings are being saved by another writer; retry later");
    }
  }
  ~SaveLock() { if (fd_ >= 0) { flock(fd_, LOCK_UN); close(fd_); } }
  SaveLock(const SaveLock&) = delete;
  SaveLock& operator=(const SaveLock&) = delete;
 private:
  int fd_ = -1;
};

// Same-directory exclusive temporary file + fsync + atomic rename. Until rename
// succeeds, the old file is untouched. No game/save/cache path is ever written.
void AtomicWrite(const std::filesystem::path& file, const std::string& data) {
  auto parent = file.parent_path();
  if (parent.empty()) parent = ".";
  std::filesystem::create_directories(parent);
  const auto status = std::filesystem::symlink_status(file);
  if (std::filesystem::exists(status) && !std::filesystem::is_regular_file(status))
    throw std::runtime_error("refusing to replace a non-regular configuration file");
  static std::atomic<unsigned> sequence{0};
  std::filesystem::path temporary;
  int fd = -1;
  for (int attempt = 0; attempt < 16; ++attempt) {
    temporary = file.string() + ".tmp-" + std::to_string(getpid()) + "-" + std::to_string(sequence++);
    fd = open(temporary.c_str(), O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0600);
    if (fd >= 0 || errno != EEXIST) break;
  }
  if (fd < 0) throw std::runtime_error("could not create temporary configuration: " + std::string(std::strerror(errno)));
  try {
    size_t offset = 0;
    while (offset < data.size()) {
      auto written = write(fd, data.data() + offset, data.size() - offset);
      if (written < 0 && errno == EINTR) continue;
      if (written <= 0) throw std::runtime_error("could not write temporary configuration");
      offset += size_t(written);
    }
    if (fsync(fd)) throw std::runtime_error("could not sync temporary configuration");
    const int closed = close(fd);
    fd = -1;
    if (closed) throw std::runtime_error("could not close temporary configuration");
    if (rename(temporary.c_str(), file.c_str()))
      throw std::runtime_error("could not replace configuration: " + std::string(std::strerror(errno)));
  } catch (...) {
    if (fd >= 0) close(fd);
    std::error_code ignored;
    std::filesystem::remove(temporary, ignored);
    throw;
  }
}

std::string Serialize(const Values& v) {
  toml::table video{{"render_resolution", Resolution(v.render_resolution)},
                   {"output_width", v.output_width}, {"output_height", v.output_height},
                   {"fullscreen", v.fullscreen},
                   {"antialiasing", v.antialiasing == Antialiasing::Smaa ? "smaa" : v.antialiasing == Antialiasing::Fxaa ? "fxaa" : "off"},
                   {"frame_rate_mode", Rate(v.frame_rate_mode)}, {"vsync", v.vsync},
                   {"metal_hud", v.metal_hud},
                   {"graphics_backend", BackendName(v.graphics_backend)},
                   {"metal_msaa", int(v.metal_msaa)},
                   {"metal_shadow_scale", int(v.metal_shadow_scale)},
                   {"metal_anisotropy", v.metal_anisotropy},
                   {"metal_cas_sharpness", v.metal_cas_sharpness},
                   {"metal_fxaa", v.metal_fxaa},
                   {"metal_fx", v.metal_fx},
                   {"metal_fx_temporal", v.metal_fx_temporal},
                   {"metal_half_res_lights", v.metal_half_res_lights},
                   {"metal_standalone", v.metal_standalone},
                   {"audio_mute", v.audio_mute},
                   {"hd_textures", v.hd_textures},
                   {"hd_extra_textures", v.hd_extra_textures},
                   {"hd_texture_dump", v.hd_texture_dump},
                   {"hd_texture_pack_dir", v.hd_texture_pack_dir}};
  toml::table controls{{"keyboard_mouse", v.keyboard_mouse},
                       {"mouse_camera", v.mouse_camera},
                       {"mouse_sensitivity", v.mouse_sensitivity}};
  toml::table root{{"schema_version", 1}, {"video", std::move(video)},
                   {"controls", std::move(controls)},
                   {"game", toml::table{{"game_data_root", v.game_data_root.string()}}}};
  std::ostringstream text;
  text << toml::toml_formatter{root} << '\n';
  return text.str();
}

// Parse into a temporary candidate; never mutate a partially loaded preference.
Result Parse(const std::string& text, const Values& baseline, Values& output) {
  Result result;
  auto root = toml::parse(text);
  auto version = root["schema_version"].value<int64_t>();
  if (!root["schema_version"].is_integer() || !version || *version != 1)
    return Error("unsupported or missing settings schema_version; file left unchanged");
  Values candidate = baseline;
  auto section = [&](const char* name) -> const toml::table* {
    auto* node = root.get(name);
    if (!node) return nullptr;
    if (!node->is_table()) result.errors.push_back({{}, std::string(name) + " must be a table"});
    return node->as_table();
  };
  const auto* video = section("video");
  const auto* controls = section("controls");
  const auto* game = section("game");
  auto get = [&]<typename T>(const toml::table* table, const char* key, T& value, Field field) {
    if (!table || !table->contains(key)) return;
    auto parsed = (*table)[key].value<T>();
    // TOML booleans/strings/integers have distinct types; no stringly coercion.
    const auto* node = table->get(key);
    bool correct_type = false;
    if constexpr (std::is_same_v<T, bool>) correct_type = node->is_boolean();
    else if constexpr (std::is_integral_v<T>) correct_type = node->is_integer();
    else correct_type = node->is_string();
    if (!parsed || !correct_type) result.errors.push_back({field, std::string(key) + " has the wrong value type"});
    else value = *parsed;
  };
  std::string resolution = Resolution(candidate.render_resolution);
  get(video, "render_resolution", resolution, Field::RenderResolution);
  if (resolution == "auto") candidate.render_resolution = RenderResolution::Automatic;
  else if (resolution == "720p") candidate.render_resolution = RenderResolution::Native720;
  else if (resolution == "1080p") candidate.render_resolution = RenderResolution::Native1080;
  else if (resolution == "1440p") candidate.render_resolution = RenderResolution::Native1440;
  else if (resolution == "4k" || resolution == "4K" || resolution == "2160p") candidate.render_resolution = RenderResolution::Native4K;
  else result.errors.push_back({Field::RenderResolution, "render_resolution must be auto, 720p, 1080p, 1440p or 4k"});
  get(video, "output_width", candidate.output_width, Field::OutputSize);
  get(video, "output_height", candidate.output_height, Field::OutputSize);
  get(video, "fullscreen", candidate.fullscreen, Field::Fullscreen);
  std::string aa = candidate.antialiasing == Antialiasing::Smaa ? "smaa" : candidate.antialiasing == Antialiasing::Fxaa ? "fxaa" : "off";
  get(video, "antialiasing", aa, Field::Antialiasing);
  if (aa == "off") candidate.antialiasing = Antialiasing::Off;
  else if (aa == "fxaa") candidate.antialiasing = Antialiasing::Fxaa;
  else if (aa == "smaa") candidate.antialiasing = Antialiasing::Smaa;
  else result.errors.push_back({Field::Antialiasing, "antialiasing must be off, fxaa or smaa"});
  int rate = Rate(candidate.frame_rate_mode);
  get(video, "frame_rate_mode", rate, Field::FrameRateMode);
  if (rate == 30) candidate.frame_rate_mode = FrameRateMode::Fps30;
  else if (rate == 60) candidate.frame_rate_mode = FrameRateMode::Fps60;
  else if (rate == 120) candidate.frame_rate_mode = FrameRateMode::Fps120;
  else if (rate == 180) candidate.frame_rate_mode = FrameRateMode::Fps180;
  else if (rate == 240) candidate.frame_rate_mode = FrameRateMode::Uncapped240;
  else if (rate == 0) candidate.frame_rate_mode = FrameRateMode::Uncapped;
  else result.errors.push_back({Field::FrameRateMode, "frame_rate_mode must be 0, 30, 60, 120, 180 or 240"});
  get(video, "vsync", candidate.vsync, Field::Vsync);
  get(video, "metal_hud", candidate.metal_hud, Field::MetalHud);
  std::string backend_str = BackendName(candidate.graphics_backend);
  get(video, "graphics_backend", backend_str, Field::GraphicsBackend);
  if (backend_str == "metal") candidate.graphics_backend = GraphicsBackend::Metal;
  else if (backend_str == "diligent" || backend_str == "vulkan") candidate.graphics_backend = GraphicsBackend::Diligent;
  else result.errors.push_back({Field::GraphicsBackend, "graphics_backend must be diligent or metal"});
  int msaa_val = int(candidate.metal_msaa);
  get(video, "metal_msaa", msaa_val, Field::MetalMsaa);
  if (msaa_val == 0) candidate.metal_msaa = MetalMsaa::Auto;
  else if (msaa_val == 1) candidate.metal_msaa = MetalMsaa::Msaa1x;
  else if (msaa_val == 2) candidate.metal_msaa = MetalMsaa::Msaa2x;
  else if (msaa_val == 4) candidate.metal_msaa = MetalMsaa::Msaa4x;
  else result.errors.push_back({Field::MetalMsaa, "metal_msaa must be 0 (auto), 1, 2 or 4"});
  int shadow_val = int(candidate.metal_shadow_scale);
  get(video, "metal_shadow_scale", shadow_val, Field::MetalShadowScale);
  if (shadow_val == 0) candidate.metal_shadow_scale = MetalShadowScale::Auto;
  else if (shadow_val == 1) candidate.metal_shadow_scale = MetalShadowScale::Scale1x;
  else if (shadow_val == 2) candidate.metal_shadow_scale = MetalShadowScale::Scale2x;
  else if (shadow_val == 3) candidate.metal_shadow_scale = MetalShadowScale::Scale3x;
  else result.errors.push_back({Field::MetalShadowScale, "metal_shadow_scale must be 0 (auto), 1, 2 or 3"});
  get(video, "metal_anisotropy", candidate.metal_anisotropy, Field::MetalAnisotropy);
  get(video, "metal_cas_sharpness", candidate.metal_cas_sharpness, Field::MetalCasSharpness);
  get(video, "metal_fxaa", candidate.metal_fxaa, Field::MetalFxaa);
  get(video, "metal_fx", candidate.metal_fx, Field::MetalFx);
  get(video, "metal_fx_temporal", candidate.metal_fx_temporal, Field::MetalFxTemporal);
  get(video, "metal_half_res_lights", candidate.metal_half_res_lights, Field::MetalHalfResLights);
  get(video, "metal_standalone", candidate.metal_standalone, Field::MetalStandalone);
  get(video, "audio_mute", candidate.audio_mute, Field::AudioMute);
  get(video, "hd_textures", candidate.hd_textures, Field::HdTextures);
  get(video, "hd_extra_textures", candidate.hd_extra_textures, Field::HdExtraTextures);
  get(video, "hd_texture_dump", candidate.hd_texture_dump, Field::HdTextureDump);
  get(video, "hd_texture_pack_dir", candidate.hd_texture_pack_dir, Field::HdTexturePackDir);
  get(controls, "keyboard_mouse", candidate.keyboard_mouse, Field::KeyboardMouse);
  get(controls, "mouse_camera", candidate.mouse_camera, Field::MouseCamera);
  get(controls, "mouse_sensitivity", candidate.mouse_sensitivity, Field::MouseSensitivity);
  std::string path = candidate.game_data_root.string();
  get(game, "game_data_root", path, Field::GameDataRoot);
  candidate.game_data_root = path;
  const auto validated = Validate(candidate);
  result.errors.insert(result.errors.end(), validated.errors.begin(), validated.errors.end());
  for (const auto& [key, value] : root) {
    if (key != "schema_version" && key != "video" && key != "controls" && key != "game")
      result.warnings.push_back("Ignoring unknown section/key: " + std::string(key.str()));
  }
  const std::vector<std::string_view> video_keys{"render_resolution", "output_width", "output_height",
      "fullscreen", "antialiasing", "frame_rate_mode", "vsync", "metal_hud", "graphics_backend",
      "metal_msaa", "metal_shadow_scale", "metal_anisotropy", "metal_cas_sharpness",
      "metal_fxaa", "metal_fx", "metal_fx_temporal", "metal_half_res_lights", "metal_standalone", "audio_mute", "hd_textures", "hd_extra_textures", "hd_texture_dump", "hd_texture_pack_dir"};
  if (video) for (const auto& [key, value] : *video)
    if (std::find(video_keys.begin(), video_keys.end(), key.str()) == video_keys.end())
      result.warnings.push_back("Ignoring unknown video key: " + std::string(key.str()));
  const std::vector<std::string_view> controls_keys{"keyboard_mouse", "mouse_camera", "mouse_sensitivity"};
  if (controls) for (const auto& [key, value] : *controls)
    if (std::find(controls_keys.begin(), controls_keys.end(), key.str()) == controls_keys.end())
      result.warnings.push_back("Ignoring unknown controls key: " + std::string(key.str()));
  if (game) for (const auto& [key, value] : *game)
    if (key != "game_data_root") result.warnings.push_back("Ignoring unknown game key: " + std::string(key.str()));
  if (result.ok()) output = std::move(candidate);
  return result;
}
}  // namespace

const std::array<Definition, 26>& Definitions() { return kDefinitions; }

std::filesystem::path DefaultHdTexturePackDir() {
  const char* home = std::getenv("HOME");
  if (!home || !*home) return {};
  return std::filesystem::path(home) / "Library/Application Support/cosmicR/textures";
}

std::filesystem::path DefaultHdExtraTexturePackDir() {
  const char* home = std::getenv("HOME");
  if (!home || !*home) return {};
  return std::filesystem::path(home) / "Library/Application Support/cosmicR/textures-extra";
}

std::filesystem::path DefaultHdTextureDumpDir() {
  const char* home = std::getenv("HOME");
  if (!home || !*home) return {};
  return std::filesystem::path(home) / "Library/Application Support/cosmicR/textures-dump";
}

Result Validate(const Values& v) {
  Result r;
  auto invalid = [&](Field f, const char* message) { r.errors.push_back({f, message}); };
  if (v.render_resolution != RenderResolution::Automatic && v.render_resolution != RenderResolution::Native720 && v.render_resolution != RenderResolution::Native1080 &&
      v.render_resolution != RenderResolution::Native1440 && v.render_resolution != RenderResolution::Native4K) invalid(Field::RenderResolution, "unsupported render resolution");
  if (v.output_width < 320 || v.output_height < 180 || v.output_width > 8192 || v.output_height > 8192)
    invalid(Field::OutputSize, "output dimensions outside supported bounds");
  if (v.antialiasing != Antialiasing::Off && v.antialiasing != Antialiasing::Fxaa && v.antialiasing != Antialiasing::Smaa)
    invalid(Field::Antialiasing, "unsupported antialiasing mode");
  if (v.frame_rate_mode != FrameRateMode::Fps30 && v.frame_rate_mode != FrameRateMode::Fps60 &&
      v.frame_rate_mode != FrameRateMode::Fps120 && v.frame_rate_mode != FrameRateMode::Fps180 &&
      v.frame_rate_mode != FrameRateMode::Uncapped240 && v.frame_rate_mode != FrameRateMode::Uncapped) invalid(Field::FrameRateMode, "unsupported frame-rate mode");
  if (v.graphics_backend != GraphicsBackend::Diligent && v.graphics_backend != GraphicsBackend::Metal)
    invalid(Field::GraphicsBackend, "unsupported graphics backend");
  if (v.metal_msaa != MetalMsaa::Auto && v.metal_msaa != MetalMsaa::Msaa1x &&
      v.metal_msaa != MetalMsaa::Msaa2x && v.metal_msaa != MetalMsaa::Msaa4x)
    invalid(Field::MetalMsaa, "unsupported Native Metal MSAA mode");
  if (v.metal_shadow_scale != MetalShadowScale::Auto && v.metal_shadow_scale != MetalShadowScale::Scale1x &&
      v.metal_shadow_scale != MetalShadowScale::Scale2x && v.metal_shadow_scale != MetalShadowScale::Scale3x)
    invalid(Field::MetalShadowScale, "unsupported Shadow Scale mode");
  if (v.metal_anisotropy < 0 || v.metal_anisotropy > 16)
    invalid(Field::MetalAnisotropy, "anisotropic filtering level must be between 0 and 16");
  if (v.metal_cas_sharpness < 0 || v.metal_cas_sharpness > 100)
    invalid(Field::MetalCasSharpness, "CAS sharpness must be between 0 and 100");
  if ((!v.game_data_root.empty() && !v.game_data_root.is_absolute()) ||
      v.game_data_root.string().find('\0') != std::string::npos)
    invalid(Field::GameDataRoot, "game data path must be empty or an absolute path without NUL characters");
  if ((!v.hd_texture_pack_dir.empty() && !std::filesystem::path(v.hd_texture_pack_dir).is_absolute()) ||
      v.hd_texture_pack_dir.find('\0') != std::string::npos)
    invalid(Field::HdTexturePackDir, "HD texture pack path must be empty or an absolute path without NUL characters");
  if (v.mouse_sensitivity < 10 || v.mouse_sensitivity > 300)
    invalid(Field::MouseSensitivity, "mouse sensitivity must be between 10 and 300");
  return r;
}

Store::Store(std::filesystem::path file, Values baseline, Session session, LiveVsync live_vsync)
    : file_(std::move(file)), baseline_(baseline), saved_(baseline), desired_(std::move(baseline)),
      session_(std::move(session)), live_vsync_(std::move(live_vsync)) {
  if (file_.empty() || !Validate(baseline_).ok() || (session_.effective && !Validate(*session_.effective).ok()))
    throw std::invalid_argument("invalid settings baseline, effective state or configuration path");
}

Snapshot Store::Read() const {
  Snapshot snapshot{saved_, desired_, session_.effective, session_.locked, {}, desired_ != saved_};
  if (session_.effective) for (const auto& definition : kDefinitions)
    if (!Locked(session_, definition.field) && !Equal(definition.field, desired_, *session_.effective))
      snapshot.pending_restart.push_back(definition.field);
  return snapshot;
}

Result Store::Load() {
  try {
    if (!std::filesystem::exists(std::filesystem::symlink_status(file_))) {
      disk_revision_.reset();
      Result missing; missing.missing = true; return missing;
    }
    Values loaded;
    const auto text = ReadFile(file_);
    auto result = Parse(text, baseline_, loaded);
    if (result.ok()) {
      saved_ = desired_ = std::move(loaded);
      disk_revision_ = text;
    }
    return result;
  } catch (const std::exception& e) { return Error(e.what()); }
}

Result Store::Apply(const Values& requested) {
  auto result = Validate(requested);
  for (const auto& definition : kDefinitions)
    if (Locked(session_, definition.field) && !Equal(definition.field, requested, desired_))
      result.errors.push_back({definition.field, "setting is locked by an explicit launch override"});
  if (!result.ok()) return result;
  if (session_.effective && live_vsync_ && !Locked(session_, Field::Vsync) &&
      requested.vsync != session_.effective->vsync) {
    std::string error;
    try {
      if (!live_vsync_(requested.vsync, error))
        return {{{Field::Vsync, error.empty() ? "runtime rejected VSync; preferences unchanged" : error}}, {}, false};
    } catch (const std::exception& e) {
      return {{{Field::Vsync, e.what()}}, {}, false};
    }
    session_.effective->vsync = requested.vsync;
  }
  desired_ = requested;
  return result;
}

Result Store::Save() {
  try {
    SaveLock writer(file_);
    if (std::filesystem::exists(std::filesystem::symlink_status(file_))) {
      const auto previous = ReadFile(file_);
      Values ignored;
      if (!Parse(previous, baseline_, ignored).ok())
        return Error("existing configuration is invalid or newer; refusing to overwrite it");
      if (!disk_revision_ || *disk_revision_ != previous)
        return Error("configuration changed externally; reload before saving");
      AtomicWrite(file_.string() + ".bak", previous);
    } else if (disk_revision_) return Error("configuration was removed externally; reload before saving");
    const auto text = Serialize(desired_);
    AtomicWrite(file_, text);
    disk_revision_ = text;
    saved_ = desired_;
    return {};
  } catch (const std::exception& e) { return Error(e.what()); }
}

LaunchPlan Store::BuildLaunchPlan() const {
  LaunchPlan plan;
  auto add = [&](Field field, std::string name, std::string value) {
    if (!Locked(session_, field)) plan.cvars.push_back({std::move(name), std::move(value)});
  };
  const auto& v = desired_;
  const char* scale = v.render_resolution == RenderResolution::Automatic ? "0" :
      v.render_resolution == RenderResolution::Native720 ? "1" :
      v.render_resolution == RenderResolution::Native1080 ? "1.5" :
      v.render_resolution == RenderResolution::Native4K ? "3" : "2";
  add(Field::RenderResolution, "nxr.resolution_scale", scale);
  add(Field::OutputSize, "ui.window_width", std::to_string(v.output_width));
  add(Field::OutputSize, "ui.window_height", std::to_string(v.output_height));
  add(Field::Fullscreen, "ui.fullscreen", v.fullscreen ? "true" : "false");
  add(Field::Antialiasing, "nxr.antialiasing", v.antialiasing == Antialiasing::Smaa ? "smaa" : v.antialiasing == Antialiasing::Fxaa ? "fxaa" : "off");
  const bool uncapped = (v.frame_rate_mode == FrameRateMode::Uncapped);
  add(Field::FrameRateMode, "ui.video_mode_refresh_rate",
      uncapped ? "240" : std::to_string(Rate(v.frame_rate_mode)));
  const bool effective_vsync = uncapped ? false : v.vsync;
  add(Field::Vsync, "nxr.present_mode", effective_vsync ? "vsync" : "mailbox");
  add(Field::Vsync, "gpu.vsync", effective_vsync ? "true" : "false");
  if (v.graphics_backend == GraphicsBackend::Metal) {
    add(Field::GraphicsBackend, "nxr.enabled", "true");
    add(Field::GraphicsBackend, "cosmic.backend", "metal");
    add(Field::GraphicsBackend, "cosmic.metal_guest", "true");
    add(Field::GraphicsBackend, "cosmic.metal_perf_profile", "full");
    const bool enable_mfx =
        v.metal_fx && v.render_resolution != RenderResolution::Native720;
    add(Field::MetalFx, "native_metal.metalfx", enable_mfx ? "true" : "false");
    add(Field::MetalFxTemporal, "native_metal.metalfx_temporal",
        (enable_mfx && v.metal_fx_temporal) ? "true" : "false");
    add(Field::MetalStandalone, "native_metal.standalone", v.metal_standalone ? "true" : "false");
    add(Field::GraphicsBackend, "nxr.specialize_texture_constants", "false");
    add(Field::MetalMsaa, "native_metal.msaa", std::to_string(int(v.metal_msaa)));
    add(Field::MetalShadowScale, "native_metal.shadow_scale", std::to_string(int(v.metal_shadow_scale)));
    add(Field::MetalAnisotropy, "native_metal.anisotropy", std::to_string(v.metal_anisotropy));
    add(Field::MetalCasSharpness, "native_metal.cas_sharpness", std::to_string(v.metal_cas_sharpness));
    add(Field::MetalFxaa, "native_metal.fxaa", v.metal_fxaa ? "true" : "false");
    add(Field::MetalHalfResLights, "native_metal.half_res_lights",
        v.metal_half_res_lights ? "true" : "false");
    if (v.hd_textures) {
      const std::filesystem::path dir = v.hd_texture_pack_dir.empty()
                                            ? DefaultHdTexturePackDir()
                                            : std::filesystem::path(v.hd_texture_pack_dir);
      std::error_code ec;
      if (!dir.empty() && std::filesystem::exists(dir, ec)) {
        add(Field::HdTextures, "native_metal.texture_pack_dir", dir.string());
      } else {
        add(Field::HdTextures, "native_metal.texture_pack_dir", "");
      }
      if (v.hd_extra_textures) {
        const auto extra_dir = DefaultHdExtraTexturePackDir();
        if (!extra_dir.empty() && std::filesystem::exists(extra_dir, ec)) {
          add(Field::HdExtraTextures, "native_metal.texture_extra_pack_dir", extra_dir.string());
        } else {
          add(Field::HdExtraTextures, "native_metal.texture_extra_pack_dir", "");
        }
      } else {
        add(Field::HdExtraTextures, "native_metal.texture_extra_pack_dir", "");
      }
    } else {
      add(Field::HdTextures, "native_metal.texture_pack_dir", "");
      add(Field::HdExtraTextures, "native_metal.texture_extra_pack_dir", "");
    }
    if (v.hd_texture_dump) {
      const auto dump_dir = DefaultHdTextureDumpDir();
      add(Field::HdTextureDump, "native_metal.texture_dump_dir", dump_dir.string());
    } else {
      add(Field::HdTextureDump, "native_metal.texture_dump_dir", "");
    }
  } else {
    add(Field::GraphicsBackend, "nxr.enabled", "true");
    add(Field::GraphicsBackend, "cosmic.backend", "vulkan");
    add(Field::GraphicsBackend, "cosmic.metal_guest", "false");
  }
  add(Field::AudioMute, "apu.mute", v.audio_mute ? "true" : "false");
  add(Field::KeyboardMouse, "hid.mnk_mode", v.keyboard_mouse ? "true" : "false");
  add(Field::MouseCamera, "hid.mnk_mouse",
      ((v.keyboard_mouse || Locked(session_, Field::KeyboardMouse)) && v.mouse_camera) ? "true" : "false");
  {
    char sens_buf[16];
    std::snprintf(sens_buf, sizeof(sens_buf), "%.2f", v.mouse_sensitivity / 100.0);
    add(Field::MouseSensitivity, "hid.mnk_sensitivity", sens_buf);
  }
  if (!v.game_data_root.empty()) add(Field::GameDataRoot, "title.game_root", v.game_data_root.string());
  if (!Locked(session_, Field::MetalHud)) plan.metal_hud = v.metal_hud;
  return plan;
}
}  // namespace cosmic::settings
