#include "save_history.h"

#include <nlohmann/json.hpp>

#include <chrono>
#include <filesystem>
#include <fstream>
#include <iostream>
#include <stdexcept>
#include <string>

namespace fs = std::filesystem;

namespace {

void Check(bool ok, const char* msg) {
  if (!ok) throw std::runtime_error(msg);
}

struct TempDir {
  fs::path path;
  explicit TempDir(const char* name)
      : path(fs::temp_directory_path() /
             (std::string(name) + "-" +
              std::to_string(
                  std::chrono::steady_clock::now().time_since_epoch().count()))) {
    fs::remove_all(path);
    fs::create_directories(path);
  }
  ~TempDir() {
    std::error_code ec;
    fs::remove_all(path, ec);
  }
};

}  // namespace

int main(int argc, char** argv) {
  const fs::path fixture =
      argc > 1 ? fs::path(argv[1])
               : fs::path("out/save-backups/20261111T013426Z-before-120hz-retest");
  Check(fs::is_directory(fixture), "Missing reference save backup fixture");

  // 1. Verify byte-for-byte SHA-256 directory digest matches tools/save-timetravel.py.
  const std::string digest = cosmic::saves::ComputeSaveDirDigest(fixture);
  Check(digest == "f6ef3d759767dca0", "ComputeSaveDirDigest mismatch against Python reference");

  // 2. Verify game.dat and miss.dat metadata decoding.
  const auto meta = cosmic::saves::DecodeSaveMetadata(fixture);
  Check(meta.mission == "china", "Expected mission 'china'");
  Check(meta.mission_hash == 0x60efc224u, "Expected mission_hash 0x60efc224");
  Check(meta.checkpoint.has_value() && *meta.checkpoint == 12u, "Expected checkpoint 12");
  Check(cosmic::saves::FormatAutoLabel(meta) == "auto-china-cp12",
        "Expected auto-china-cp12 label");

  // 3. Verify snapshot creation, deduplication, and manifest round-trip.
  TempDir tmp("cosmicr-save-history-test");
  const fs::path profile_dir = tmp.path / cosmic::saves::kDefaultProfileId;
  fs::copy(fixture, profile_dir, fs::copy_options::recursive);

  const auto snap1 = cosmic::saves::SnapshotSaveIfChanged(tmp.path);
  Check(snap1.has_value(), "Expected first snapshot to be created");
  Check(snap1->find("auto-china-cp12") != std::string::npos,
        "Expected auto-china-cp12 in snapshot id");

  const auto snap_dup = cosmic::saves::SnapshotSaveIfChanged(tmp.path);
  Check(!snap_dup.has_value(), "Expected unchanged save to be deduplicated");

  const fs::path manifest_path = tmp.path / "save-history" / "manifest.json";
  Check(fs::is_regular_file(manifest_path), "Expected manifest.json to exist");
  std::ifstream in(manifest_path);
  const auto manifest = nlohmann::json::parse(in);
  Check(manifest.is_array() && manifest.size() == 1, "Expected 1 manifest entry");
  Check(manifest[0]["digest"] == "f6ef3d759767dca0", "Manifest digest mismatch");
  Check(manifest[0]["mission"] == "china", "Manifest mission mismatch");
  Check(manifest[0]["checkpoint"] == 12, "Manifest checkpoint mismatch");
  Check(fs::is_directory(tmp.path / "save-history" / *snap1),
        "Expected snapshot directory to exist");

  // 4. Verify watcher creates session-start and cleanly stops.
  TempDir watch_tmp("cosmicr-save-watch-test");
  fs::copy(fixture, watch_tmp.path / cosmic::saves::kDefaultProfileId,
           fs::copy_options::recursive);
  {
    cosmic::saves::SaveHistoryWatcher watcher;
    watcher.Start(watch_tmp.path, std::chrono::milliseconds(50));
    std::this_thread::sleep_for(std::chrono::milliseconds(150));
    watcher.Stop();
  }
  const fs::path watch_manifest_path = watch_tmp.path / "save-history" / "manifest.json";
  Check(fs::is_regular_file(watch_manifest_path), "Expected watcher manifest.json");
  std::ifstream win(watch_manifest_path);
  const auto wmanifest = nlohmann::json::parse(win);
  Check(wmanifest.is_array() && wmanifest.size() == 1, "Expected watcher initial snapshot");
  Check(wmanifest[0]["label"] == "session-start", "Expected session-start label");

  std::cout << "save_history_test passed (digest=" << digest
            << ", mission=" << meta.mission << ", cp=" << *meta.checkpoint << ")\n";
  return 0;
}
