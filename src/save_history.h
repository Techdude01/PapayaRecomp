#pragma once

#include <chrono>
#include <condition_variable>
#include <cstdint>
#include <filesystem>
#include <mutex>
#include <optional>
#include <string>
#include <string_view>
#include <thread>

namespace cosmic::saves {

inline constexpr const char* kDefaultProfileId = "B13EBABEBABEBABE";
inline constexpr const char* kSaveTitleId = "445007F7";
inline constexpr const char* kSaveSlotId = "00000001";

struct SaveMetadata {
  std::string mission;
  uint32_t mission_hash = 0;
  std::optional<uint32_t> checkpoint;
};

/// Computes the 16-hex-char SHA-256 directory digest matching tools/save-timetravel.py.
std::string ComputeSaveDirDigest(const std::filesystem::path& profile_dir);

/// Decodes active mission and checkpoint index from game.dat and miss.dat under profile_dir.
SaveMetadata DecodeSaveMetadata(const std::filesystem::path& profile_dir);

/// Formats a snapshot label like "auto-china-cp12" from decoded metadata.
std::string FormatAutoLabel(const SaveMetadata& meta);

/// Snapshots <user_root>/B13EBABEBABEBABE into <user_root>/save-history if changed (or forced).
/// Returns the created snapshot id, or std::nullopt if unchanged / missing / failed.
std::optional<std::string> SnapshotSaveIfChanged(const std::filesystem::path& user_root,
                                                 std::string_view label_override = "",
                                                 bool force = false);

/// Polls the active profile directory on a background thread and archives every checkpoint write.
class SaveHistoryWatcher {
 public:
  SaveHistoryWatcher() = default;
  ~SaveHistoryWatcher();

  SaveHistoryWatcher(const SaveHistoryWatcher&) = delete;
  SaveHistoryWatcher& operator=(const SaveHistoryWatcher&) = delete;

  void Start(const std::filesystem::path& user_root,
             std::chrono::milliseconds poll_interval = std::chrono::milliseconds(1000));
  void Stop();

 private:
  void RunLoop(std::filesystem::path user_root, std::chrono::milliseconds poll_interval);

  std::mutex mutex_;
  std::condition_variable cv_;
  bool running_ = false;
  bool stop_requested_ = false;
  std::filesystem::path user_root_;
  std::thread thread_;
};

}  // namespace cosmic::saves
