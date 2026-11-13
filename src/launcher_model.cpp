#include "launcher_model.h"
#include <algorithm>
#include <chrono>
#include <stdexcept>

namespace cosmic::launcher {
Model::Model(std::shared_ptr<settings::Store> settings, Validator validator, PrepareLaunch prepare,
             std::map<settings::Field, std::string> overrides, std::optional<std::filesystem::path> root_override)
    : settings_(std::move(settings)), validator_(std::move(validator)), prepare_(std::move(prepare)),
      overrides_(std::move(overrides)), root_override_(std::move(root_override)) {
  if (!settings_ || !validator_ || !prepare_) throw std::invalid_argument("launcher dependencies missing");
  draft_ = settings_->Read().desired;
  if (!GameRoot().empty()) message_ = "Game files will be verified before launch.";
}
std::filesystem::path Model::GameRoot() const { return root_override_ ? *root_override_ : draft_.game_data_root; }
void Model::SelectGameFolder(const std::filesystem::path& root) {
  if (Locked(settings::Field::GameDataRoot) || started_ || cancelled_) return;
  draft_.game_data_root = root;
  validated_ = {};
  message_ = "Folder selected. Press Play to verify and start.";
}
bool Model::Locked(settings::Field field) const {
  const auto locked = settings_->Read().locked;
  return std::find(locked.begin(), locked.end(), field) != locked.end();
}
std::string Model::OverrideLabel(settings::Field field) const {
  if (auto it = overrides_.find(field); it != overrides_.end()) return it->second;
  return "Set by launch profile";
}
bool Model::CanPlay() const { return !cancelled_ && !started_ && !Busy() && !GameRoot().empty() && error_.empty(); }
bool Model::Verified() const { return validated_.ok && validated_.root == GameRoot(); }
void Model::Check(bool play) {
  if (cancelled_ || started_ || Busy()) return;
  const auto root = GameRoot();
  if (root.empty()) { message_ = "Select the folder containing default.xex."; return; }
  play_after_check_ = play;
  message_ = "Checking game files...";
  job_ = std::async(std::launch::async, [verify = validator_, root] { return verify(root); });
}
void Model::Verify() { Check(false); }
void Model::Play() { if (CanPlay()) Check(true); }
settings::Result Model::Save() {
  if (started_ || cancelled_) return {{{{}, "Launcher is no longer accepting edits."}}, {}, false};
  auto result = settings_->Apply(draft_);
  if (result.ok()) result = settings_->Save();
  if (result.ok()) message_ = "Settings saved.";
  else message_ = result.errors.front().message;
  return result;
}
void Model::Tick() {
  if (!Busy() || job_.wait_for(std::chrono::seconds(0)) != std::future_status::ready) return;
  try { validated_ = job_.get(); }
  catch (const std::exception& e) { validated_ = {false, {}, e.what()}; }
  if (cancelled_ || validated_.root != GameRoot()) {
    validated_.ok = false; play_after_check_ = false;
    if (!cancelled_) message_ = "Game folder changed; check it again.";
    return;
  }
  message_ = validated_.message;
  if (!play_after_check_ || !validated_.ok) return;
  play_after_check_ = false;
  if (!Save().ok()) return;
  std::string error;
  started_ = true; // Also protects against a reentrant Play callback.
  try {
    if (prepare_(settings_->BuildLaunchPlan(), GameRoot(), error)) {
      message_ = "Starting game..."; return;
    }
  } catch (const std::exception& e) { error = e.what(); }
  started_ = false;
  message_ = error.empty() ? "Could not apply launch settings. Game has not started." : error;
}
void Model::Cancel() { cancelled_ = true; play_after_check_ = false; }
}  // namespace cosmic::launcher
