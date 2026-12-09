#pragma once
#include "product_settings.h"
#include <atomic>
#include <future>
#include <map>
#include <memory>

namespace cosmic::launcher {
struct Validation {
  bool ok = false;
  std::filesystem::path root;
  std::string message;
};
Validation VerifyGameDirectory(const std::filesystem::path& root);
using Validator = std::function<Validation(const std::filesystem::path&)>;
using PrepareLaunch = std::function<bool(const settings::LaunchPlan&, const std::filesystem::path&, std::string&)>;

// No UI/GPU/guest dependency. The async verifier is read-only; only Tick on the
// control thread may commit results or invoke the single-use launch callback.
class Model {
 public:
  Model(std::shared_ptr<settings::Store> settings, Validator validator, PrepareLaunch prepare,
        std::map<settings::Field, std::string> overrides = {},
        std::optional<std::filesystem::path> root_override = {});
  settings::Values& Draft() { return draft_; }
  settings::Snapshot Settings() const { return settings_->Read(); }
  std::filesystem::path GameRoot() const;
  void SelectGameFolder(const std::filesystem::path& root);
  bool Locked(settings::Field field) const;
  std::string OverrideLabel(settings::Field field) const;
  bool Busy() const { return job_.valid(); }
  bool WarmingCache() const { return warming_cache_.load(std::memory_order_relaxed); }
  void SetWarmingCache(bool warming) { warming_cache_.store(warming, std::memory_order_relaxed); }
  bool Started() const { return started_; }
  bool CanResume() const { return started_ && !cancelled_; }
  bool CanPlay() const;
  const std::string& Message() const { return message_; }
  bool Verified() const;
  bool UnsavedChanges() const { return draft_ != settings_->Read().saved; }
  bool LiveHudAvailable() const { return live_hud_; }
  void SetLiveHudAvailable(bool available) { live_hud_ = available; }
  void Verify();
  void Play();
  void Tick();
  settings::Result Save();
  void Cancel();
  void ResetStarted() { started_ = false; }
  void SetError(std::string error) { error_ = std::move(error); }
  const std::string& Error() const { return error_; }
 private:
  void Check(bool play);
  std::shared_ptr<settings::Store> settings_;
  Validator validator_;
  PrepareLaunch prepare_;
  settings::Values draft_;
  std::map<settings::Field, std::string> overrides_;
  std::optional<std::filesystem::path> root_override_;
  std::future<Validation> job_;
  Validation validated_;
  bool play_after_check_ = false, started_ = false, cancelled_ = false;
  bool live_hud_ = false;
  std::atomic<bool> warming_cache_{false};
  std::string message_ = "Choose your game folder to get started.", error_;
};
}  // namespace cosmic::launcher
