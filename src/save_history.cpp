#include "save_history.h"

#include <rex/logging/log_category.h>
#include <nlohmann/json.hpp>

#include <algorithm>
#include <array>
#include <cctype>
#include <cstdio>
#include <cstring>
#include <ctime>
#include <fstream>
#include <vector>

namespace cosmic::saves {

namespace {

constexpr uint32_t kMissionKeyCrc32 = 0x9067f23cu;
constexpr size_t kTlvStartOffset = 0x28;

class Sha256 {
 public:
  void Update(const uint8_t* data, size_t len) {
    for (size_t i = 0; i < len; ++i) {
      buf_[buf_len_++] = data[i];
      if (buf_len_ == 64) {
        Compress(buf_.data());
        bit_len_ += 512;
        buf_len_ = 0;
      }
    }
  }

  void Update(std::string_view sv) {
    Update(reinterpret_cast<const uint8_t*>(sv.data()), sv.size());
  }

  std::string FinalHex16() {
    bit_len_ += static_cast<uint64_t>(buf_len_) * 8;
    buf_[buf_len_++] = 0x80;
    if (buf_len_ > 56) {
      while (buf_len_ < 64) buf_[buf_len_++] = 0;
      Compress(buf_.data());
      buf_len_ = 0;
    }
    while (buf_len_ < 56) buf_[buf_len_++] = 0;
    for (int i = 7; i >= 0; --i) {
      buf_[buf_len_++] = static_cast<uint8_t>((bit_len_ >> (i * 8)) & 0xffu);
    }
    Compress(buf_.data());

    static constexpr char kHex[] = "0123456789abcdef";
    std::string out;
    out.reserve(16);
    for (size_t i = 0; i < 2; ++i) {
      const uint32_t word = state_[i];
      for (int shift = 28; shift >= 0; shift -= 4) {
        out.push_back(kHex[(word >> shift) & 0xfu]);
      }
    }
    return out;
  }

 private:
  static constexpr uint32_t RotR(uint32_t x, uint32_t n) {
    return (x >> n) | (x << (32u - n));
  }

  void Compress(const uint8_t* block) {
    static constexpr std::array<uint32_t, 64> kK = {
        0x428a2f98u, 0x71374491u, 0xb5c0fbcfu, 0xe9b5dba5u, 0x3956c25bu, 0x59f111f1u,
        0x923f82a4u, 0xab1c5ed5u, 0xd807aa98u, 0x12835b01u, 0x243185beu, 0x550c7dc3u,
        0x72be5d74u, 0x80deb1feu, 0x9bdc06a7u, 0xc19bf174u, 0xe49b69c1u, 0xefbe4786u,
        0x0fc19dc6u, 0x240ca1ccu, 0x2de92c6fu, 0x4a7484aau, 0x5cb0a9dcu, 0x76f988dau,
        0x983e5152u, 0xa831c66du, 0xb00327c8u, 0xbf597fc7u, 0xc6e00bf3u, 0xd5a79147u,
        0x06ca6351u, 0x14292967u, 0x27b70a85u, 0x2e1b2138u, 0x4d2c6dfcu, 0x53380d13u,
        0x650a7354u, 0x766a0abbu, 0x81c2c92eu, 0x92722c85u, 0xa2bfe8a1u, 0xa81a664bu,
        0xc24b8b70u, 0xc76c51a3u, 0xd192e819u, 0xd6990624u, 0xf40e3585u, 0x106aa070u,
        0x19a4c116u, 0x1e376c08u, 0x2748774cu, 0x34b0bcb5u, 0x391c0cb3u, 0x4ed8aa4au,
        0x5b9cca4fu, 0x682e6ff3u, 0x748f82eeu, 0x78a5636fu, 0x84c87814u, 0x8cc70208u,
        0x90befffau, 0xa4506cebu, 0xbef9a3f7u, 0xc67178f2u};

    uint32_t w[64]{};
    for (int i = 0; i < 16; ++i) {
      w[i] = (uint32_t(block[i * 4]) << 24) | (uint32_t(block[i * 4 + 1]) << 16) |
             (uint32_t(block[i * 4 + 2]) << 8) | uint32_t(block[i * 4 + 3]);
    }
    for (int i = 16; i < 64; ++i) {
      const uint32_t s0 = RotR(w[i - 15], 7) ^ RotR(w[i - 15], 18) ^ (w[i - 15] >> 3);
      const uint32_t s1 = RotR(w[i - 2], 17) ^ RotR(w[i - 2], 19) ^ (w[i - 2] >> 10);
      w[i] = w[i - 16] + s0 + w[i - 7] + s1;
    }

    uint32_t a = state_[0], b = state_[1], c = state_[2], d = state_[3];
    uint32_t e = state_[4], f = state_[5], g = state_[6], h = state_[7];
    for (int i = 0; i < 64; ++i) {
      const uint32_t s1 = RotR(e, 6) ^ RotR(e, 11) ^ RotR(e, 25);
      const uint32_t ch = (e & f) ^ ((~e) & g);
      const uint32_t temp1 = h + s1 + ch + kK[i] + w[i];
      const uint32_t s0 = RotR(a, 2) ^ RotR(a, 13) ^ RotR(a, 22);
      const uint32_t maj = (a & b) ^ (a & c) ^ (b & c);
      const uint32_t temp2 = s0 + maj;
      h = g;
      g = f;
      f = e;
      e = d + temp1;
      d = c;
      c = b;
      b = a;
      a = temp1 + temp2;
    }
    state_[0] += a;
    state_[1] += b;
    state_[2] += c;
    state_[3] += d;
    state_[4] += e;
    state_[5] += f;
    state_[6] += g;
    state_[7] += h;
  }

  std::array<uint32_t, 8> state_ = {0x6a09e667u, 0xbb67ae85u, 0x3c6ef372u, 0xa54ff53au,
                                    0x510e527fu, 0x9b05688cu, 0x1f83d9abu, 0x5be0cd19u};
  std::array<uint8_t, 64> buf_{};
  size_t buf_len_ = 0;
  uint64_t bit_len_ = 0;
};

bool ReadFileBytes(const std::filesystem::path& path, std::vector<uint8_t>& out) {
  std::ifstream in(path, std::ios::binary | std::ios::ate);
  if (!in) return false;
  const auto end_pos = in.tellg();
  if (end_pos < 0) return false;
  out.resize(static_cast<size_t>(end_pos));
  in.seekg(0, std::ios::beg);
  if (!out.empty() &&
      !in.read(reinterpret_cast<char*>(out.data()), static_cast<std::streamsize>(out.size()))) {
    return false;
  }
  return true;
}

uint32_t ReadBe32(const uint8_t* ptr) {
  return (uint32_t(ptr[0]) << 24) | (uint32_t(ptr[1]) << 16) | (uint32_t(ptr[2]) << 8) |
         uint32_t(ptr[3]);
}

bool FindTlvPayload(const std::vector<uint8_t>& data, uint32_t target_key,
                    std::vector<uint8_t>& payload_out) {
  if (data.size() < kTlvStartOffset + 8) return false;
  size_t off = kTlvStartOffset;
  while (off + 8 <= data.size()) {
    const uint32_t key = ReadBe32(data.data() + off);
    const uint32_t size = ReadBe32(data.data() + off + 4);
    if (key == 0 && size == 0) break;
    if (size > data.size() - (off + 8)) break;
    if (key == target_key) {
      payload_out.assign(data.begin() + static_cast<std::ptrdiff_t>(off + 8),
                         data.begin() + static_cast<std::ptrdiff_t>(off + 8 + size));
      return true;
    }
    off += 8 + size;
  }
  return false;
}

std::string LookupMissionName(uint32_t hash) {
  struct Entry {
    uint32_t hash;
    const char* name;
  };
  static constexpr std::array<Entry, 36> kKnownMissions = {{
      {0x60efc224u, "china"},       {0x962ccbe2u, "paris"},        {0x4e72bb2bu, "rome"},
      {0x9a9e7e47u, "rome-day"},    {0x2aace726u, "rome-night"},   {0x6882e7bcu, "rome-day"},
      {0x543706acu, "rome-night"},  {0xce47ccf0u, "tokyo"},        {0x75fc7f9cu, "tokyo-day"},
      {0x3f672406u, "tokyo-night"}, {0xdf9316ffu, "tokyo-day"},    {0x45d96ff1u, "tokyo-night"},
      {0x426efd18u, "military"},    {0x390b57eeu, "military"},     {0x8ba90707u, "military"},
      {0xbbe5d88bu, "rushmore"},    {0x7c49c674u, "rushmore"},     {0xb41b728du, "rushmore"},
      {0xf1da6ea3u, "rushmore"},    {0x2fbe5092u, "rushmore"},     {0x477aaa59u, "area51"},
      {0xb000f7bfu, "area51"},      {0x7ffaf59bu, "l_pari"},       {0x6c866239u, "l_romd"},
      {0x8c538b27u, "l_romn"},      {0x05d5685cu, "l_chin"},       {0x07db14beu, "l_mili"},
      {0xa0c0376bu, "l_rush"},      {0x1fb79a63u, "l_tokd"},       {0xff62737du, "l_tokn"},
      {0x2736ba35u, "catacombs"},   {0xd7378c36u, "colosseum"},    {0xa36f5285u, "great-wall"},
      {0x14bba776u, "great-wall"},  {0x734087aau, "eiffel"},       {0x70b78cf1u, "tokyo-tower"},
  }};
  for (const auto& entry : kKnownMissions) {
    if (entry.hash == hash) return entry.name;
  }
  char buf[16];
  std::snprintf(buf, sizeof(buf), "m%08x", hash);
  return buf;
}

std::string SanitizeLabel(std::string_view label) {
  std::string out;
  out.reserve(label.size());
  for (unsigned char ch : label) {
    if (std::isalnum(ch) || ch == '-' || ch == '_') {
      out.push_back(static_cast<char>(ch));
    } else {
      out.push_back('-');
    }
  }
  while (!out.empty() && out.front() == '-') out.erase(out.begin());
  while (!out.empty() && out.back() == '-') out.pop_back();
  return out;
}

std::string UtcTimestampNow() {
  const std::time_t now = std::time(nullptr);
  std::tm utc{};
  gmtime_r(&now, &utc);
  char buf[32];
  std::strftime(buf, sizeof(buf), "%Y%m%dT%H%M%SZ", &utc);
  return buf;
}

nlohmann::json LoadManifest(const std::filesystem::path& manifest_path) {
  std::error_code ec;
  if (!std::filesystem::is_regular_file(manifest_path, ec)) {
    return nlohmann::json::array();
  }
  std::ifstream in(manifest_path);
  if (!in) return nlohmann::json::array();
  try {
    auto parsed = nlohmann::json::parse(in);
    return parsed.is_array() ? parsed : nlohmann::json::array();
  } catch (...) {
    return nlohmann::json::array();
  }
}

bool WriteManifestAtomic(const std::filesystem::path& manifest_path,
                         const nlohmann::json& entries) {
  std::error_code ec;
  std::filesystem::create_directories(manifest_path.parent_path(), ec);
  if (ec) return false;
  auto tmp = manifest_path;
  tmp += ".tmp";
  {
    std::ofstream out(tmp, std::ios::trunc);
    if (!out) return false;
    out << entries.dump(2) << '\n';
    out.flush();
    if (!out) return false;
  }
  std::filesystem::rename(tmp, manifest_path, ec);
  return !ec;
}

}  // namespace

std::string ComputeSaveDirDigest(const std::filesystem::path& profile_dir) {
  std::error_code ec;
  if (!std::filesystem::is_directory(profile_dir, ec)) return {};

  struct FileEntry {
    std::string rel_posix;
    std::filesystem::path abs_path;
  };
  std::vector<FileEntry> files;
  for (std::filesystem::recursive_directory_iterator it(profile_dir, ec), end; it != end && !ec;
       it.increment(ec)) {
    if (it->is_regular_file(ec)) {
      const auto rel = it->path().lexically_relative(profile_dir).generic_string();
      files.push_back({rel, it->path()});
    }
  }
  if (ec) return {};

  std::sort(files.begin(), files.end(),
            [](const FileEntry& a, const FileEntry& b) { return a.rel_posix < b.rel_posix; });

  Sha256 hasher;
  std::vector<uint8_t> bytes;
  const uint8_t nul = 0;
  for (const auto& f : files) {
    if (!ReadFileBytes(f.abs_path, bytes)) return {};
    hasher.Update(f.rel_posix);
    hasher.Update(&nul, 1);
    if (!bytes.empty()) hasher.Update(bytes.data(), bytes.size());
    hasher.Update(&nul, 1);
  }
  return hasher.FinalHex16();
}

SaveMetadata DecodeSaveMetadata(const std::filesystem::path& profile_dir) {
  SaveMetadata meta;
  const auto slot_dir = profile_dir / kSaveTitleId / kSaveSlotId;

  std::vector<uint8_t> bytes;
  std::vector<uint8_t> payload;
  if (ReadFileBytes(slot_dir / "game.dat" / "game.dat", bytes) &&
      FindTlvPayload(bytes, kMissionKeyCrc32, payload) && payload.size() == 4) {
    meta.mission_hash = ReadBe32(payload.data());
    meta.mission = LookupMissionName(meta.mission_hash);
  }
  if (ReadFileBytes(slot_dir / "miss.dat" / "miss.dat", bytes) &&
      FindTlvPayload(bytes, kMissionKeyCrc32, payload) && payload.size() >= 4) {
    meta.checkpoint = ReadBe32(payload.data());
  }
  return meta;
}

std::string FormatAutoLabel(const SaveMetadata& meta) {
  std::string out = "auto";
  if (!meta.mission.empty()) {
    out += "-";
    out += meta.mission;
  }
  if (meta.checkpoint.has_value()) {
    out += "-cp";
    out += std::to_string(*meta.checkpoint);
  }
  return out;
}

std::optional<std::string> SnapshotSaveIfChanged(const std::filesystem::path& user_root,
                                                 std::string_view label_override, bool force) {
  if (user_root.empty()) return std::nullopt;
  const auto profile_dir = user_root / kDefaultProfileId;
  const auto digest = ComputeSaveDirDigest(profile_dir);
  if (digest.empty()) return std::nullopt;

  const auto history_root = user_root / "save-history";
  const auto manifest_path = history_root / "manifest.json";
  nlohmann::json entries = LoadManifest(manifest_path);

  const auto meta = DecodeSaveMetadata(profile_dir);
  const std::string label =
      label_override.empty() ? FormatAutoLabel(meta) : std::string(label_override);

  if (!force && !entries.empty() && entries.back().is_object() &&
      entries.back().value("digest", "") == digest) {
    if (!label.empty() && entries.back().value("label", "").empty()) {
      entries.back()["label"] = label;
      (void)WriteManifestAtomic(manifest_path, entries);
    }
    return std::nullopt;
  }

  std::error_code ec;
  std::filesystem::create_directories(history_root, ec);
  if (ec) {
    REXLOG_WARN("[SAVE_HISTORY] Failed to create {}: {}", history_root.string(), ec.message());
    return std::nullopt;
  }

  const std::string ts = UtcTimestampNow();
  const std::string sanitized = SanitizeLabel(label);
  const std::string slug = sanitized.empty() ? ts : (ts + "-" + sanitized);
  std::string snap_id = slug;
  int suffix = 2;
  while (std::filesystem::exists(history_root / snap_id, ec)) {
    snap_id = slug + "-" + std::to_string(suffix++);
  }

  const auto dest_dir = history_root / snap_id;
  std::filesystem::copy(profile_dir, dest_dir, std::filesystem::copy_options::recursive, ec);
  if (ec) {
    REXLOG_WARN("[SAVE_HISTORY] Failed to copy save to {}: {}", dest_dir.string(), ec.message());
    std::filesystem::remove_all(dest_dir, ec);
    return std::nullopt;
  }

  nlohmann::json entry = {
      {"id", snap_id},
      {"timestamp", ts},
      {"label", label},
      {"digest", digest},
      {"source", profile_dir.string()},
  };
  if (!meta.mission.empty()) entry["mission"] = meta.mission;
  if (meta.checkpoint.has_value()) entry["checkpoint"] = *meta.checkpoint;
  entries.push_back(std::move(entry));

  if (!WriteManifestAtomic(manifest_path, entries)) {
    REXLOG_WARN("[SAVE_HISTORY] Failed to write {}", manifest_path.string());
    return std::nullopt;
  }

  REXLOG_INFO("[SAVE_HISTORY] Archived checkpoint snapshot {} (sha={})", snap_id, digest);
  return snap_id;
}

SaveHistoryWatcher::~SaveHistoryWatcher() {
  Stop();
}

void SaveHistoryWatcher::Start(const std::filesystem::path& user_root,
                                 std::chrono::milliseconds poll_interval) {
  Stop();
  if (user_root.empty()) return;
  std::lock_guard<std::mutex> lock(mutex_);
  user_root_ = user_root;
  stop_requested_ = false;
  running_ = true;
  thread_ = std::thread([this, user_root, poll_interval]() { RunLoop(user_root, poll_interval); });
}

void SaveHistoryWatcher::Stop() {
  std::thread to_join;
  std::filesystem::path root;
  {
    std::lock_guard<std::mutex> lock(mutex_);
    if (!running_) return;
    stop_requested_ = true;
    root = user_root_;
    to_join = std::move(thread_);
    running_ = false;
  }
  cv_.notify_all();
  if (to_join.joinable()) to_join.join();
  if (!root.empty()) {
    try {
      (void)SnapshotSaveIfChanged(root);
    } catch (const std::exception& e) {
      REXLOG_WARN("[SAVE_HISTORY] Final flush failed: {}", e.what());
    }
  }
}

void SaveHistoryWatcher::RunLoop(std::filesystem::path user_root,
                                   std::chrono::milliseconds poll_interval) {
  const auto profile_dir = user_root / kDefaultProfileId;
  std::string last_digest;
  try {
    last_digest = ComputeSaveDirDigest(profile_dir);
    if (!last_digest.empty()) {
      (void)SnapshotSaveIfChanged(user_root, "session-start");
    }
  } catch (const std::exception& e) {
    REXLOG_WARN("[SAVE_HISTORY] Startup snapshot check failed: {}", e.what());
  }

  for (;;) {
    {
      std::unique_lock<std::mutex> lock(mutex_);
      if (cv_.wait_for(lock, poll_interval, [this] { return stop_requested_; })) {
        break;
      }
    }
    try {
      const std::string cur = ComputeSaveDirDigest(profile_dir);
      if (cur.empty() || cur == last_digest) continue;

      // Debounce multi-file Xbox 360 save flushes across the 6 .dat/.header files.
      {
        std::unique_lock<std::mutex> lock(mutex_);
        if (cv_.wait_for(lock, std::chrono::milliseconds(400), [this] { return stop_requested_; })) {
          break;
        }
      }
      const std::string settled = ComputeSaveDirDigest(profile_dir);
      if (!settled.empty()) {
        (void)SnapshotSaveIfChanged(user_root);
        last_digest = settled;
      }
    } catch (const std::exception& e) {
      REXLOG_WARN("[SAVE_HISTORY] Watcher poll failed: {}", e.what());
    }
  }
}

}  // namespace cosmic::saves
