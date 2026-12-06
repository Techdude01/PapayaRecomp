// Papaya - Generic catalog of Papaya Studio Xbox 360 titles and folder verifier.
#pragma once

#include <CommonCrypto/CommonDigest.h>
#include <array>
#include <filesystem>
#include <fstream>
#include <span>
#include <string>
#include <string_view>
#include <vector>

namespace papaya {

struct CatalogEntry {
  std::string_view id;
  std::string_view title;
  std::string_view subtitle;
  int year = 0;
  std::string_view title_id;
  std::string_view executable_name;
  std::string_view default_game_dir;
  std::string_view expected_xex_sha256;
  std::span<const std::string_view> required_dirs;
  std::string_view accent_hex;
};

inline constexpr std::array<std::string_view, 13> kCosmicRequiredDirs = {
    "fmv", "global", "l_chin", "l_cred", "l_mili", "l_pari", "l_romd",
    "l_romn", "l_rush", "l_titl", "l_tokd", "l_tokn", "$SystemUpdate",
};

inline constexpr std::array<std::string_view, 10> kVilgaxRequiredDirs = {
    "fmv", "global", "l_anur", "l_bell", "l_cred", "l_ence", "l_moro",
    "l_null", "l_terr", "l_titl",
};

#if defined(PAPAYA_ENABLE_BETA_GAMES) && PAPAYA_ENABLE_BETA_GAMES
inline constexpr std::array<CatalogEntry, 2> kCatalog = {{
    {
        .id = "cosmic_destruct",
        .title = "Ben 10: Ultimate Alien",
        .subtitle = "Cosmic Destruction",
        .year = 2010,
        .title_id = "445007F7",
        .executable_name = "cosmic_destruct",
        .default_game_dir = "game",
        .expected_xex_sha256 = "4e8c3b121081ce26fd3ec61f28e935951a755d7015ae42e23a2c7899b730dd89",
        .required_dirs = kCosmicRequiredDirs,
        .accent_hex = "#34d399",
    },
    {
        .id = "vilgax_attacks",
        .title = "Ben 10: Alien Force",
        .subtitle = "Vilgax Attacks (Beta)",
        .year = 2009,
        .title_id = "445007F1",
        .executable_name = "vilgax_attacks",
        .default_game_dir = "game_vilgax",
        .expected_xex_sha256 = "8c86dbc955bbc735152f791c53ccf385cca0cf83c1c938d3f3b76dce3098da06",
        .required_dirs = kVilgaxRequiredDirs,
        .accent_hex = "#38bdf8",
    },
}};
#else
inline constexpr std::array<CatalogEntry, 1> kCatalog = {{
    {
        .id = "cosmic_destruct",
        .title = "Ben 10: Ultimate Alien",
        .subtitle = "Cosmic Destruction",
        .year = 2010,
        .title_id = "445007F7",
        .executable_name = "cosmic_destruct",
        .default_game_dir = "game",
        .expected_xex_sha256 = "4e8c3b121081ce26fd3ec61f28e935951a755d7015ae42e23a2c7899b730dd89",
        .required_dirs = kCosmicRequiredDirs,
        .accent_hex = "#34d399",
    },
}};
#endif

struct VerifyResult {
  bool ok = false;
  std::string message;
  std::string sha256;
};

inline VerifyResult VerifyCatalogGameDir(const CatalogEntry& entry,
                                         const std::filesystem::path& root) {
  try {
    if (root.empty() || !std::filesystem::is_directory(root)) {
      return {false, "Select an extracted Xbox 360 game folder.", ""};
    }
    const auto xex = root / "default.xex";
    if (!std::filesystem::is_regular_file(xex)) {
      return {false, "default.xex is missing from this folder.", ""};
    }
    std::ifstream in(xex, std::ios::binary);
    if (!in) {
      return {false, "Could not read default.xex.", ""};
    }
    CC_SHA256_CTX ctx;
    CC_SHA256_Init(&ctx);
    std::array<char, 65536> buf{};
    while (in.read(buf.data(), buf.size()) || in.gcount()) {
      CC_SHA256_Update(&ctx, buf.data(), static_cast<CC_LONG>(in.gcount()));
    }
    if (in.bad()) {
      return {false, "Error while hashing default.xex.", ""};
    }
    std::array<unsigned char, CC_SHA256_DIGEST_LENGTH> digest{};
    CC_SHA256_Final(digest.data(), &ctx);
    constexpr char kHex[] = "0123456789abcdef";
    std::string sha;
    sha.reserve(digest.size() * 2);
    for (unsigned char b : digest) {
      sha.push_back(kHex[b >> 4]);
      sha.push_back(kHex[b & 0xF]);
    }
    if (!entry.expected_xex_sha256.empty() && sha != entry.expected_xex_sha256) {
      return {false, "Unsupported default.xex hash (" + sha.substr(0, 12) + "...).", sha};
    }
    for (auto dir : entry.required_dirs) {
      const auto p = root / dir;
      if (!std::filesystem::is_directory(p) || std::filesystem::is_empty(p)) {
        return {false, "Missing or empty folder: " + std::string(dir), sha};
      }
    }
    return {true, "Verified Xbox 360 files. Ready to play.", sha};
  } catch (const std::exception& e) {
    return {false, std::string("Verification error: ") + e.what(), ""};
  }
}

}  // namespace papaya
