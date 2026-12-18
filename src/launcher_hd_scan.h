#pragma once

#include <filesystem>
#include <string>

namespace cosmic::launcher {

struct HdUiState {
  int installed_count = 0;
  int ready_count = 0;
  bool running = false;
  int done = 0;
  int total = 0;
  std::string message;
};

void ScanHdTextureCounts(const std::filesystem::path& pack_dir,
                         const std::filesystem::path& dump_dir,
                         int& installed_count,
                         int& ready_count);

}  // namespace cosmic::launcher
