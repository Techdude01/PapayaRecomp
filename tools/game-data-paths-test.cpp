#include "game_data_paths.h"
#include <filesystem>
#include <fstream>
#include <stdexcept>
#include <cstdio>
#include <cstdlib>
#include <unistd.h>

namespace fs = std::filesystem;
static void Check(bool value, const char* message) {
  if (!value) throw std::runtime_error(message);
}
int main() {
  char pattern[] = "/tmp/cosmic-game-paths-XXXXXX";
  const char* made = mkdtemp(pattern);
  Check(made != nullptr, "temporary fixture failed");
  const fs::path root(made), home = root / "home";
  auto marker = [](const fs::path& directory) {
    fs::create_directories(directory);
    std::ofstream(directory / "default.xex") << "path-selection fixture, not game data";
  };
  const auto checkout = root / "checkout";
  const auto packaged_exe = checkout / "out/build/mac-arm64-release/cosmicR.app/Contents/MacOS";
  marker(checkout / "game");
  Check(cosmic::ResolveGameDataRoot({}, packaged_exe, home) == checkout / "game",
        "Finder app in current out/build layout did not resolve checkout game folder");
  Check(cosmic::ResolveGameDataRoot({}, checkout / "out/build/mac-arm64-release", home) == checkout / "game",
        "bare binary in current out/build layout did not resolve checkout game folder");
  const auto explicit_missing = root / "explicit-missing";
  Check(cosmic::ResolveGameDataRoot(explicit_missing, packaged_exe, home) == explicit_missing,
        "explicit path silently replaced by discovered game folder");
  const auto portable_exe = root / "portable/cosmicR.app/Contents/MacOS";
  marker(root / "portable/game");
  Check(cosmic::ResolveGameDataRoot({}, portable_exe, home) == root / "portable/game",
        "game folder beside portable app not found");
  marker(home / "Library/Application Support/cosmicR/game");
  Check(cosmic::ResolveGameDataRoot({}, root / "elsewhere/cosmicR.app/Contents/MacOS", home) ==
            home / "Library/Application Support/cosmicR/game", "normal user game folder not found");
  Check(cosmic::ResolveGameDataRoot({}, root / "empty", {}).empty(), "missing game folder fabricated");
  fs::remove_all(root);
  std::puts("Finder, bare binary, portable and user game paths passed; explicit paths preserved");
}
