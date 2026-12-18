#include "launcher_hd_scan.h"

#include <system_error>
#include <unordered_set>

namespace cosmic::launcher {

void ScanHdTextureCounts(const std::filesystem::path& pack_dir,
                         const std::filesystem::path& dump_dir,
                         int& installed_count,
                         int& ready_count) {
  installed_count = 0;
  ready_count = 0;
  std::unordered_set<std::string> installed_stems;
  std::error_code ec;
  if (!pack_dir.empty() && std::filesystem::is_directory(pack_dir, ec)) {
    for (const auto& entry : std::filesystem::directory_iterator(pack_dir, ec)) {
      if (ec) break;
      if (entry.is_regular_file(ec) && entry.path().extension() == ".dds") {
        ++installed_count;
        installed_stems.insert(entry.path().stem().string());
      }
    }
  }
  ec.clear();
  if (!dump_dir.empty() && std::filesystem::is_directory(dump_dir, ec)) {
    for (const auto& entry : std::filesystem::directory_iterator(dump_dir, ec)) {
      if (ec) break;
      if (entry.is_regular_file(ec) && entry.path().extension() == ".png") {
        if (installed_stems.find(entry.path().stem().string()) == installed_stems.end()) {
          ++ready_count;
        }
      }
    }
  }
}

}  // namespace cosmic::launcher
