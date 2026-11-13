#include "launcher_model.h"
#include "game_manifest.h"
#include <CommonCrypto/CommonDigest.h>
#include <array>
#include <fstream>

namespace cosmic::launcher {
namespace {
template <size_t N> std::string Hex(const std::array<unsigned char, N>& bytes) {
  constexpr char alphabet[] = "0123456789abcdef";
  std::string out;
  for (auto value : bytes) { out += alphabet[value >> 4]; out += alphabet[value & 15]; }
  return out;
}
}
Validation VerifyGameDirectory(const std::filesystem::path& root) {
  try {
    if (!std::filesystem::is_directory(root)) return {false, root, "Select a game folder, not a file."};
    const auto file = root / "default.xex";
    if (!std::filesystem::is_regular_file(file)) return {false, root, "default.xex is missing from this folder."};
    std::ifstream input(file, std::ios::binary);
    if (!input) return {false, root, "default.xex could not be read."};
    CC_SHA1_CTX sha1; CC_SHA256_CTX sha256;
    CC_SHA1_Init(&sha1); CC_SHA256_Init(&sha256);
    std::array<char, 65536> buffer;
    while (input.read(buffer.data(), buffer.size()) || input.gcount()) {
      CC_SHA1_Update(&sha1, buffer.data(), CC_LONG(input.gcount()));
      CC_SHA256_Update(&sha256, buffer.data(), CC_LONG(input.gcount()));
    }
    if (input.bad()) return {false, root, "Reading default.xex failed."};
    std::array<unsigned char, CC_SHA1_DIGEST_LENGTH> one;
    std::array<unsigned char, CC_SHA256_DIGEST_LENGTH> two;
    CC_SHA1_Final(one.data(), &sha1); CC_SHA256_Final(two.data(), &sha256);
    bool supported = false;
    for (const auto& build : manifest::builds)
      supported |= Hex(one) == build.sha1 && Hex(two) == build.sha256;
    if (!supported) return {false, root, "Unsupported default.xex. SHA-256: " + Hex(two)};
    for (const auto& folder : manifest::directories) {
      const auto path = root / folder;
      if (!std::filesystem::is_directory(path) || std::filesystem::is_empty(path))
        return {false, root, "Missing or empty game folder: " + std::string(folder)};
    }
    return {true, root, "Game files verified. Ready to play."};
  } catch (const std::exception& e) { return {false, root, std::string("Game validation failed: ") + e.what()}; }
}
}  // namespace cosmic::launcher
