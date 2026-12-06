#pragma once
#include <filesystem>
#include <string_view>
#include <vector>

namespace cosmic {
inline std::filesystem::path ResolveGameDataRoot(const std::filesystem::path& configured,
                                                const std::filesystem::path& executable_folder,
                                                const std::filesystem::path& home,
                                                std::string_view game_subdir = "game") {
  if (!configured.empty()) return configured;
  const auto executable = executable_folder.lexically_normal();
  const bool packaged = executable.filename() == "MacOS" &&
                        executable.parent_path().filename() == "Contents" &&
                        executable.parent_path().parent_path().extension() == ".app";
  const auto beside_app = packaged ? executable.parent_path().parent_path().parent_path() : executable;
  std::vector<std::filesystem::path> candidates{executable / game_subdir};
  if (packaged) candidates.push_back(beside_app / game_subdir);
  // Current source checkout: <root>/out/build/<preset>/[cosmicR.app/Contents/MacOS].
  // Detect that layout explicitly rather than searching arbitrary ancestors.
  if (beside_app.parent_path().filename() == "build" &&
      beside_app.parent_path().parent_path().filename() == "out")
    candidates.push_back(beside_app.parent_path().parent_path().parent_path() / game_subdir);
  // Older bare-binary and drop-in layouts remain supported.
  candidates.push_back(executable / "../.." / game_subdir);
  candidates.push_back(executable / "../../.." / game_subdir);
  if (!home.empty()) candidates.push_back(home / "Library/Application Support/cosmicR" / game_subdir);
  for (const auto& candidate : candidates)
    if (std::filesystem::is_regular_file(candidate / "default.xex")) return candidate.lexically_normal();
  return {};
}
}  // namespace cosmic
