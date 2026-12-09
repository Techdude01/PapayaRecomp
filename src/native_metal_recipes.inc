// Built with native_metal_shader.cpp so both the app and Metal tests share one store.
#include "native_metal_recipes.h"

#include <array>
#include <cstdlib>
#include <cstring>
#include <dispatch/dispatch.h>
#include <filesystem>
#include <fcntl.h>
#include <memory>
#include <set>
#include <tuple>
#include <type_traits>
#include <sys/file.h>
#include <sys/stat.h>
#include <unistd.h>
#include <xxhash.h>

namespace cosmic::metal::recipes {
namespace {

using Bytes = std::vector<uint8_t>;
constexpr std::array<uint32_t, 2> kHeader{0x52595050, 1};  // PPYR, little-endian
constexpr size_t kMaxPayload = 1 << 20;
constexpr off_t kMaxFile = 64 << 20;

enum class Kind : uint32_t { blob = 1, pair, pipeline };

struct Prefix {
  Kind kind;
  uint32_t length;
  uint64_t checksum;
};
static_assert(sizeof(Prefix) == 16);

template <typename T>
auto Fields(T& record) {
  if constexpr (std::is_same_v<std::remove_const_t<T>, Pair>) {
    return std::tie(record.vh, record.ph, record.vmod, record.pmod,
                    record.has_ps, record.render_scale);
  } else {
    return std::tie(record.vh, record.vmod, record.ph, record.pmod,
                    record.color_fmt, record.write_mask, record.blend_val,
                    record.depth_fmt, record.sample_count, record.render_scale,
                    record.flags);
  }
}

void Append(Bytes& bytes, const void* data, size_t size) {
  auto begin = static_cast<const uint8_t*>(data);
  bytes.insert(bytes.end(), begin, begin + size);
}

template <typename T>
bool Consume(std::span<const uint8_t>& bytes, T& field) {
  if (bytes.size() < sizeof(field)) return false;
  std::memcpy(&field, bytes.data(), sizeof(field));
  bytes = bytes.subspan(sizeof(field));
  return true;
}

template <typename T>
Bytes Encode(const T& record) {
  Bytes bytes;
  std::apply([&](const auto&... f) { (Append(bytes, &f, sizeof(f)), ...); },
             Fields(record));
  return bytes;
}

template <typename T>
bool Decode(std::span<const uint8_t> bytes, T& record) {
  return std::apply([&](auto&... f) { return (Consume(bytes, f) && ...); },
                    Fields(record)) && bytes.empty();
}

struct Store {
  int fd = -1;
  off_t end = 0;
  std::map<uint64_t, std::vector<uint32_t>> blobs;
  std::set<Pair> pairs;
  std::set<Pipeline> pipelines;

  // This constructor and every operation on the descriptor run on the I/O queue.
  Store() {
    const char* home = std::getenv("HOME");
    if (!home || !*home) return;
    auto dir = std::filesystem::path(home) / "Library/Caches/Papaya";
    std::error_code ec;
    std::filesystem::create_directories(dir, ec);
    if (ec) return;
    fd = open((dir / "shader_recipes.bin").c_str(), O_RDWR | O_CREAT | O_CLOEXEC, 0600);
    if (fd < 0) return;
    struct stat st{};
    if (flock(fd, LOCK_EX | LOCK_NB) != 0 || fstat(fd, &st) != 0) {
      Disable();
      return;
    }
    std::array<uint32_t, 2> header{};
    if (st.st_size > kMaxFile || pread(fd, header.data(), sizeof(header), 0) != sizeof(header) ||
        header != kHeader) {
      if (ftruncate(fd, 0) || pwrite(fd, kHeader.data(), sizeof(header), 0) != sizeof(header))
        Disable();
      end = sizeof(header);
      return;
    }

    end = sizeof(header);
    while (st.st_size - end >= static_cast<off_t>(sizeof(Prefix))) {
      Prefix p{};
      if (pread(fd, &p, sizeof(p), end) != sizeof(p) || !p.length ||
          p.length > kMaxPayload || p.length > st.st_size - end - sizeof(p))
        break;
      Bytes bytes(p.length);
      if (pread(fd, bytes.data(), bytes.size(), end + sizeof(p)) != p.length ||
          XXH3_64bits_withSeed(bytes.data(), bytes.size(), uint32_t(p.kind)) != p.checksum ||
          !Import(p.kind, bytes))
        break;
      end += sizeof(p) + p.length;
    }
    // Keep the valid prefix after a torn write or malformed record.
    if (end != st.st_size && ftruncate(fd, end)) Disable();
  }

  void Disable() {
    close(fd);
    fd = -1;
  }

  bool Import(Kind kind, std::span<const uint8_t> bytes) {
    switch (kind) {
      case Kind::blob: {
        uint64_t hash;
        uint32_t count;
        if (!Consume(bytes, hash) || !Consume(bytes, count) || count == 0 ||
            bytes.size() != size_t(count) * 4 ||
            XXH3_64bits(bytes.data(), bytes.size()) != hash) return false;
        std::vector<uint32_t> words(count);
        std::memcpy(words.data(), bytes.data(), bytes.size());
        blobs.try_emplace(hash, std::move(words));
        return true;
      }
      case Kind::pair: {
        Pair pair{};
        if (!Decode(bytes, pair) || pair.has_ps > 1 || !pair.render_scale) return false;
        pairs.insert(pair);
        return true;
      }
      case Kind::pipeline: {
        Pipeline pipeline{};
        if (!Decode(bytes, pipeline) || !pipeline.render_scale) return false;
        pipelines.insert(pipeline);
        return true;
      }
    }
    return false;
  }

  bool Write(Kind kind, const Bytes& bytes) {
    if (fd < 0 || end + static_cast<off_t>(sizeof(Prefix) + bytes.size()) > kMaxFile)
      return false;
    Prefix p{kind, static_cast<uint32_t>(bytes.size()),
             XXH3_64bits_withSeed(bytes.data(), bytes.size(), uint32_t(kind))};
    if (pwrite(fd, &p, sizeof(p), end) != sizeof(p) ||
        pwrite(fd, bytes.data(), bytes.size(), end + sizeof(p)) != ssize_t(bytes.size())) {
      if (ftruncate(fd, end)) Disable();
      return false;
    }
    end += sizeof(p) + bytes.size();
    return true;
  }
};

Store& GetStore() {
  static Store* store = new Store;
  return *store;
}

dispatch_queue_t Queue() {
  static auto q = dispatch_queue_create("com.papaya.metal.shader_recipes",
      dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_UTILITY, 0));
  return q;
}

template <typename Work>
void Enqueue(Work work) {
  dispatch_async_f(Queue(), new Work(std::move(work)), [](void* context) {
    std::unique_ptr<Work> task(static_cast<Work*>(context));
    (*task)(GetStore());
  });
}

}  // namespace

Snapshot Load() {
  Snapshot snapshot;
  dispatch_sync_f(Queue(), &snapshot, [](void* context) {
    auto& out = *static_cast<Snapshot*>(context);
    auto& store = GetStore();
    out.blobs = store.blobs;
    out.pairs.assign(store.pairs.begin(), store.pairs.end());
    out.pipelines.assign(store.pipelines.begin(), store.pipelines.end());
  });
  return snapshot;
}

Snapshot LoadSeed(const std::filesystem::path& path) {
  Snapshot out;
  int sfd = open(path.c_str(), O_RDONLY | O_CLOEXEC);
  if (sfd < 0) return out;
  struct stat st{};
  if (fstat(sfd, &st) != 0 || st.st_size < static_cast<off_t>(sizeof(kHeader)) ||
      st.st_size > kMaxFile) {
    close(sfd);
    return out;
  }
  std::array<uint32_t, 2> header{};
  if (pread(sfd, header.data(), sizeof(header), 0) != sizeof(header) || header != kHeader) {
    close(sfd);
    return out;
  }
  off_t pos = sizeof(header);
  while (st.st_size - pos >= static_cast<off_t>(sizeof(Prefix))) {
    Prefix p{};
    if (pread(sfd, &p, sizeof(p), pos) != sizeof(p) || !p.length ||
        p.length > kMaxPayload || p.length > st.st_size - pos - static_cast<off_t>(sizeof(p)))
      break;
    Bytes bytes(p.length);
    if (pread(sfd, bytes.data(), bytes.size(), pos + sizeof(p)) != static_cast<ssize_t>(p.length) ||
        XXH3_64bits_withSeed(bytes.data(), bytes.size(), uint32_t(p.kind)) != p.checksum)
      break;
    if (p.kind == Kind::pair) {
      Pair pair{};
      if (Decode(bytes, pair)) out.pairs.push_back(pair);
    } else if (p.kind == Kind::pipeline) {
      Pipeline pipe{};
      if (Decode(bytes, pipe)) out.pipelines.push_back(pipe);
    }
    pos += sizeof(p) + p.length;
  }
  close(sfd);
  return out;
}

void RecordBlob(uint64_t hash, std::span<const uint32_t> words) {
  if (words.empty() || words.size() > (kMaxPayload - 12) / 4) return;
  Enqueue([hash, copy = std::vector<uint32_t>(words.begin(), words.end())](Store& s) mutable {
    if (s.fd < 0 || s.blobs.contains(hash)) return;
    Bytes bytes;
    auto count = static_cast<uint32_t>(copy.size());
    Append(bytes, &hash, sizeof(hash));
    Append(bytes, &count, sizeof(count));
    Append(bytes, copy.data(), copy.size() * sizeof(uint32_t));
    if (s.Write(Kind::blob, bytes)) s.blobs.emplace(hash, std::move(copy));
  });
}

void RecordPair(Pair pair) {
  Enqueue([pair](Store& s) {
    if (s.fd >= 0 && !s.pairs.contains(pair) && s.Write(Kind::pair, Encode(pair)))
      s.pairs.insert(pair);
  });
}

void RecordPipeline(Pipeline pipeline) {
  Enqueue([pipeline](Store& s) {
    if (s.fd >= 0 && !s.pipelines.contains(pipeline) &&
        s.Write(Kind::pipeline, Encode(pipeline))) s.pipelines.insert(pipeline);
  });
}

void Flush() {
  dispatch_sync_f(Queue(), nullptr, [](void*) {});
}

}  // namespace cosmic::metal::recipes
