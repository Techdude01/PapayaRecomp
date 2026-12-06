// Offline Vicious Engine (.xbx / vaps / streaming *_s.xbx) texture extractor for Ben 10: Cosmic Destruction.
// Extracts all HD-eligible (>=min-dim DXT1/DXT5/RGBA8) textures from game/.xbx archives
// using the exact Xbox 360 untiling, endian swap, BC1/BC3 decode, and FNV-1a content hash
// used by Native Metal at runtime (src/native_metal_draw.mm).

#import <CoreGraphics/CoreGraphics.h>
#import <Foundation/Foundation.h>
#import <ImageIO/ImageIO.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>

#include <algorithm>
#include <atomic>
#include <cstdint>
#include <cstdio>
#include <cstring>
#include <filesystem>
#include <fstream>
#include <mutex>
#include <string>
#include <thread>
#include <unordered_set>
#include <vector>

namespace {

inline uint32_t ReadBe32(const uint8_t* p) {
  return (uint32_t(p[0]) << 24) | (uint32_t(p[1]) << 16) | (uint32_t(p[2]) << 8) | uint32_t(p[3]);
}

inline int32_t GetTiledOffset2D(int32_t x, int32_t y, uint32_t pitch, uint32_t bpb_log2) {
  pitch = (pitch + 31u) & ~31u;
  const int32_t macro = ((x >> 5) + (y >> 5) * static_cast<int32_t>(pitch >> 5)) << (bpb_log2 + 7);
  const int32_t micro = ((x & 7) + ((y & 0xE) << 2)) << bpb_log2;
  const int32_t offset = macro + ((micro & ~0xF) << 1) + (micro & 0xF) + ((y & 1) << 4);
  return ((offset & ~0x1FF) << 3) + ((y & 16) << 7) + ((offset & 0x1C0) << 2) +
         (((((y & 8) >> 2) + (x >> 3)) & 3) << 6) + (offset & 0x3F);
}

inline uint64_t HashGuestTextureContentFnv1a(uint32_t width, uint32_t height, uint32_t format,
                                             const uint8_t* mip0_bytes, size_t mip0_size) {
  uint64_t h = 14695981039346656037ULL;
  auto feed = [&h](const uint8_t* data, size_t n) {
    for (size_t i = 0; i < n; ++i) {
      h ^= uint64_t(data[i]);
      h *= 1099511628211ULL;
    }
  };
  const uint32_t header[3] = {width, height, format};
  feed(reinterpret_cast<const uint8_t*>(header), sizeof(header));
  feed(mip0_bytes, mip0_size);
  return h;
}

inline std::string FormatHash16(uint64_t hash) {
  char buf[17];
  std::snprintf(buf, sizeof(buf), "%016llx", static_cast<unsigned long long>(hash));
  return std::string(buf, 16);
}

inline void DecodeRgb565(uint16_t c, uint8_t& r, uint8_t& g, uint8_t& b) {
  const uint8_t r5 = (c >> 11) & 31u;
  const uint8_t g6 = (c >> 5) & 63u;
  const uint8_t b5 = c & 31u;
  r = uint8_t((r5 << 3) | (r5 >> 2));
  g = uint8_t((g6 << 2) | (g6 >> 4));
  b = uint8_t((b5 << 3) | (b5 >> 2));
}

void DecodeBc1Block(const uint8_t* blk, bool opaque_only, uint8_t out_rgba[16][4]) {
  const uint16_t c0 = uint16_t(blk[0]) | (uint16_t(blk[1]) << 8);
  const uint16_t c1 = uint16_t(blk[2]) | (uint16_t(blk[3]) << 8);
  uint8_t pal[4][4]{};
  DecodeRgb565(c0, pal[0][0], pal[0][1], pal[0][2]);
  pal[0][3] = 255;
  DecodeRgb565(c1, pal[1][0], pal[1][1], pal[1][2]);
  pal[1][3] = 255;
  if (opaque_only || c0 > c1) {
    for (int ch = 0; ch < 3; ++ch) {
      pal[2][ch] = uint8_t((2 * int(pal[0][ch]) + int(pal[1][ch]) + 1) / 3);
      pal[3][ch] = uint8_t((int(pal[0][ch]) + 2 * int(pal[1][ch]) + 1) / 3);
    }
    pal[2][3] = 255;
    pal[3][3] = 255;
  } else {
    for (int ch = 0; ch < 3; ++ch) {
      pal[2][ch] = uint8_t((int(pal[0][ch]) + int(pal[1][ch])) / 2);
      pal[3][ch] = 0;
    }
    pal[2][3] = 255;
    pal[3][3] = 0;
  }
  const uint32_t bits = uint32_t(blk[4]) | (uint32_t(blk[5]) << 8) |
                        (uint32_t(blk[6]) << 16) | (uint32_t(blk[7]) << 24);
  for (int i = 0; i < 16; ++i) {
    const uint32_t idx = (bits >> (2 * i)) & 3u;
    std::memcpy(out_rgba[i], pal[idx], 4);
  }
}

void DecodeBc3AlphaBlock(const uint8_t* blk, uint8_t out_rgba[16][4]) {
  uint8_t apal[8]{};
  apal[0] = blk[0];
  apal[1] = blk[1];
  if (apal[0] > apal[1]) {
    for (int i = 1; i <= 6; ++i) {
      apal[i + 1] = uint8_t(((7 - i) * int(apal[0]) + i * int(apal[1]) + 3) / 7);
    }
  } else {
    for (int i = 1; i <= 4; ++i) {
      apal[i + 1] = uint8_t(((5 - i) * int(apal[0]) + i * int(apal[1]) + 2) / 5);
    }
    apal[6] = 0;
    apal[7] = 255;
  }
  uint64_t abits = 0;
  for (int i = 0; i < 6; ++i) {
    abits |= uint64_t(blk[2 + i]) << (8 * i);
  }
  for (int i = 0; i < 16; ++i) {
    out_rgba[i][3] = apal[(abits >> (3 * i)) & 7u];
  }
}

std::vector<uint8_t> DecodeMip0ToRgba8(const std::vector<uint8_t>& linear, uint32_t w, uint32_t h,
                                       bool is_dxt1, bool is_dxt4_5) {
  if (!is_dxt1 && !is_dxt4_5) return linear;
  std::vector<uint8_t> rgba(size_t(w) * h * 4, 0);
  const uint32_t bx = (w + 3u) / 4u;
  const uint32_t by = (h + 3u) / 4u;
  const size_t stride = is_dxt1 ? 8u : 16u;
  uint8_t block_px[16][4];
  for (uint32_t yb = 0; yb < by; ++yb) {
    for (uint32_t xb = 0; xb < bx; ++xb) {
      const uint8_t* blk = linear.data() + (size_t(yb) * bx + xb) * stride;
      if (is_dxt1) {
        DecodeBc1Block(blk, false, block_px);
      } else {
        DecodeBc1Block(blk + 8, true, block_px);
        DecodeBc3AlphaBlock(blk, block_px);
      }
      for (uint32_t py = 0; py < 4; ++py) {
        const uint32_t y = yb * 4 + py;
        if (y >= h) continue;
        for (uint32_t px = 0; px < 4; ++px) {
          const uint32_t x = xb * 4 + px;
          if (x >= w) continue;
          std::memcpy(rgba.data() + (size_t(y) * w + x) * 4, block_px[py * 4 + px], 4);
        }
      }
    }
  }
  return rgba;
}

bool WriteRgba8Png(const std::filesystem::path& path, const uint8_t* rgba, uint32_t w, uint32_t h) {
  @autoreleasepool {
    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
    if (!cs) return false;
    CGDataProviderRef provider =
        CGDataProviderCreateWithData(nullptr, rgba, size_t(w) * h * 4, nullptr);
    if (!provider) {
      CGColorSpaceRelease(cs);
      return false;
    }
    CGImageRef img = CGImageCreate(w, h, 8, 32, size_t(w) * 4, cs,
                                   static_cast<CGBitmapInfo>(kCGBitmapByteOrderDefault) |
                                       static_cast<CGBitmapInfo>(kCGImageAlphaLast),
                                   provider, nullptr, false, kCGRenderingIntentDefault);
    CGDataProviderRelease(provider);
    CGColorSpaceRelease(cs);
    if (!img) return false;

    NSString* ns_path = [NSString stringWithUTF8String:path.c_str()];
    NSURL* url = [NSURL fileURLWithPath:ns_path];
    CGImageDestinationRef dest =
        CGImageDestinationCreateWithURL((__bridge CFURLRef)url,
                                        (__bridge CFStringRef)UTTypePNG.identifier, 1, nullptr);
    if (!dest) {
      CGImageRelease(img);
      return false;
    }
    CGImageDestinationAddImage(dest, img, nullptr);
    const bool ok = CGImageDestinationFinalize(dest);
    CFRelease(dest);
    CGImageRelease(img);
    return ok;
  }
}

struct ExtractedTex {
  uint64_t hash = 0;
  uint32_t w = 0;
  uint32_t h = 0;
  uint32_t fmt = 0;
  std::vector<uint8_t> linear;
};

inline uint32_t CeilLog2(uint32_t v) {
  uint32_t k = 0;
  while ((1u << k) < v) ++k;
  return k;
}

inline bool HasPapayaV8ZeroPad(const uint8_t* p) {
  if (ReadBe32(p + 0x0C) != 0) return false;
  for (size_t i = 0x10; i < 0x2C; i += 4) {
    if (ReadBe32(p + i) != 0) return false;
  }
  for (size_t i = 0x30; i < 0x80; i += 4) {
    if (ReadBe32(p + i) != 0) return false;
  }
  return true;
}

bool ExtractTextureAtOffset(const uint8_t* buf, size_t len, size_t pos, uint32_t min_dim,
                            bool require_log2_match,
                            std::unordered_set<uint64_t>& seen_hashes,
                            const std::unordered_set<std::string>& existing_hashes,
                            std::vector<ExtractedTex>& out_list) {
  if (pos + 0x80 > len) return false;
  const uint32_t w0 = ReadBe32(buf + pos);
  uint32_t fmt_id = 0, bw = 0, kblock = 0, klog2 = 0;
  bool swap32 = false;
  bool papaya_v8 = false;
  if (w0 == 0x90434000u || w0 == 0x00000001u) {
    if (w0 == 0x00000001u) {
      if (!HasPapayaV8ZeroPad(buf + pos)) return false;
      papaya_v8 = true;
    }
    fmt_id = 18;  // k_DXT1
    bw = 4;
    kblock = 8;
    klog2 = 3;
  } else if (w0 == 0xA0848000u || w0 == 0x00000002u) {
    if (w0 == 0x00000002u) {
      if (!HasPapayaV8ZeroPad(buf + pos)) return false;
      papaya_v8 = true;
    }
    fmt_id = 20;  // k_DXT4_5
    bw = 4;
    kblock = 16;
    klog2 = 4;
  } else if (w0 == 0x52048888u) {
    fmt_id = 6;  // k_8_8_8_8
    bw = 1;
    kblock = 4;
    klog2 = 2;
    swap32 = true;
  } else {
    return false;
  }

  const uint32_t w1 = ReadBe32(buf + pos + 4);
  const uint32_t w2 = ReadBe32(buf + pos + 8);
  const uint32_t w = w1 & 0xFFFFu;
  const uint32_t h = (w2 >> 16) & 0xFFFFu;
  if (w < min_dim || h < min_dim || w > 4096 || h > 4096) return false;
  if (require_log2_match || papaya_v8) {
    const uint32_t lw = (w2 >> 8) & 0xFFu;
    const uint32_t lh = w2 & 0xFFu;
    if (lw != CeilLog2(w) || lh != CeilLog2(h)) return false;
  }

  const uint32_t bx = (w + bw - 1u) / bw;
  const uint32_t by = (h + bw - 1u) / bw;
  const uint32_t pitch_blocks = std::max<uint32_t>(bx, 32u);
  const uint8_t* src = buf + pos + 0x80;
  const size_t avail = len - (pos + 0x80);

  std::vector<uint8_t> linear(size_t(bx) * by * kblock);
  for (uint32_t y = 0; y < by; ++y) {
    for (uint32_t x = 0; x < bx; ++x) {
      const uint32_t tiled_off =
          static_cast<uint32_t>(GetTiledOffset2D(int32_t(x), int32_t(y), pitch_blocks, klog2));
      if (size_t(tiled_off) + kblock > avail) return false;
      const uint8_t* s = src + tiled_off;
      uint8_t* d = linear.data() + (size_t(y) * bx + x) * kblock;
      if (swap32) {
        d[0] = s[3];
        d[1] = s[2];
        d[2] = s[1];
        d[3] = s[0];
      } else {
        for (uint32_t b = 0; b < kblock; b += 2) {
          d[b] = s[b + 1];
          d[b + 1] = s[b];
        }
      }
    }
  }

  const uint64_t hash = HashGuestTextureContentFnv1a(w, h, fmt_id, linear.data(), linear.size());
  if (!seen_hashes.insert(hash).second) return true;
  if (existing_hashes.count(FormatHash16(hash))) return true;
  out_list.push_back({hash, w, h, fmt_id, std::move(linear)});
  return true;
}

void ScanVapsBuffer(const uint8_t* buf, size_t len, int depth, uint32_t min_dim,
                    std::unordered_set<uint64_t>& seen_hashes,
                    const std::unordered_set<std::string>& existing_hashes,
                    std::vector<ExtractedTex>& out_list) {
  if (len < 0x40 || depth > 4 || std::memcmp(buf, "vaps", 4) != 0) return;
  const uint32_t count = ReadBe32(buf + 8);
  const uint32_t data_off = ReadBe32(buf + 0x1C);
  const uint32_t hdr_extra = ReadBe32(buf + 0x2C);
  const size_t tbl_off = size_t(0x20) + hdr_extra;
  if (tbl_off + size_t(count) * 12 > len) return;

  for (uint32_t i = 0; i < count; ++i) {
    const uint8_t* ent = buf + tbl_off + size_t(i) * 12;
    const uint32_t sz_flags = ReadBe32(ent + 4);
    const uint32_t off = ReadBe32(ent + 8);
    const uint32_t sz = sz_flags & 0xFFFFFFu;
    const size_t pos = size_t(data_off) + off;
    if (pos + 16 > len) continue;
    const uint32_t w0 = ReadBe32(buf + pos);
    if (w0 == 0x76617073u) {
      const size_t sub_len = std::min<size_t>(sz, len - pos);
      ScanVapsBuffer(buf + pos, sub_len, depth + 1, min_dim, seen_hashes, existing_hashes, out_list);
      continue;
    }
    ExtractTextureAtOffset(buf, len, pos, min_dim, /*require_log2_match=*/false,
                           seen_hashes, existing_hashes, out_list);
  }
}

void ScanStreamingBuffer(const uint8_t* buf, size_t len, uint32_t min_dim,
                         std::unordered_set<uint64_t>& seen_hashes,
                         const std::unordered_set<std::string>& existing_hashes,
                         std::vector<ExtractedTex>& out_list) {
  if (len < 0x80) return;
  for (size_t pos = 0; pos + 0x80 <= len; pos += 4) {
    const uint32_t w0 = ReadBe32(buf + pos);
    if (w0 != 0x90434000u && w0 != 0xA0848000u && w0 != 0x52048888u &&
        w0 != 0x00000001u && w0 != 0x00000002u) continue;
    if (ExtractTextureAtOffset(buf, len, pos, min_dim, /*require_log2_match=*/true,
                               seen_hashes, existing_hashes, out_list)) {
      pos += 0x7C;  // loop adds +4 -> +0x80 past this header
    }
  }
}

}  // namespace

int main(int argc, char** argv) {
  std::filesystem::path game_root;
  std::filesystem::path output_dir;
  std::vector<std::filesystem::path> pack_dirs;
  uint32_t min_dim = 8;

  for (int i = 1; i < argc; ++i) {
    const std::string arg = argv[i];
    if ((arg == "--game-root" || arg == "-g") && i + 1 < argc) {
      game_root = argv[++i];
    } else if ((arg == "--output" || arg == "-o") && i + 1 < argc) {
      output_dir = argv[++i];
    } else if ((arg == "--pack-dir" || arg == "-p") && i + 1 < argc) {
      pack_dirs.emplace_back(argv[++i]);
    } else if (arg == "--min-dim" && i + 1 < argc) {
      min_dim = static_cast<uint32_t>(std::max(1, std::atoi(argv[++i])));
    }
  }
  if (game_root.empty() || output_dir.empty()) {
    std::fprintf(stderr,
                 "Usage: %s --game-root <game_dir> --output <dump_dir> [--pack-dir <dds_dir>...] [--min-dim <n>]\n",
                 argv[0]);
    return 1;
  }

  std::error_code ec;
  std::filesystem::create_directories(output_dir, ec);

  // Collect already-extracted PNGs and already-packed DDSs so re-runs are instant.
  std::unordered_set<std::string> existing_hashes;
  auto collect_stems = [&](const std::filesystem::path& dir, const char* ext) {
    if (dir.empty() || !std::filesystem::is_directory(dir, ec)) return;
    for (const auto& e : std::filesystem::directory_iterator(dir, ec)) {
      if (e.is_regular_file() && e.path().extension() == ext) {
        existing_hashes.insert(e.path().stem().string());
      }
    }
  };
  collect_stems(output_dir, ".png");
  for (const auto& pack_dir : pack_dirs) {
    collect_stems(pack_dir, ".dds");
  }

  std::vector<std::filesystem::path> xbx_files;
  for (const auto& entry : std::filesystem::recursive_directory_iterator(game_root, ec)) {
    if (entry.is_regular_file() && entry.path().extension() == ".xbx") {
      xbx_files.push_back(entry.path());
    }
  }
  std::sort(xbx_files.begin(), xbx_files.end());

  std::printf("PROGRESS 0 %zu Scanning %zu game archives for textures...\n", xbx_files.size(), xbx_files.size());
  std::fflush(stdout);

  std::unordered_set<uint64_t> seen_hashes;
  std::vector<ExtractedTex> todo;
  for (const auto& path : xbx_files) {
    std::ifstream in(path, std::ios::binary | std::ios::ate);
    if (!in) continue;
    const auto sz = in.tellg();
    if (sz < 0x40) continue;
    in.seekg(0, std::ios::beg);
    std::vector<uint8_t> buf(static_cast<size_t>(sz));
    if (!in.read(reinterpret_cast<char*>(buf.data()), sz)) continue;
    if (buf.size() >= 4 && std::memcmp(buf.data(), "vaps", 4) == 0) {
      ScanVapsBuffer(buf.data(), buf.size(), 0, min_dim, seen_hashes, existing_hashes, todo);
    }
    ScanStreamingBuffer(buf.data(), buf.size(), min_dim, seen_hashes, existing_hashes, todo);
  }

  const size_t total = todo.size();
  if (total == 0) {
    std::printf("PROGRESS 0 0 All %zu game textures already extracted.\n", seen_hashes.size());
    std::fflush(stdout);
    return 0;
  }

  std::printf("PROGRESS 0 %zu Extracting %zu new textures (%zu total in game)...\n",
              total, total, seen_hashes.size());
  std::fflush(stdout);

  const unsigned nthreads = std::max(1u, std::min(8u, std::thread::hardware_concurrency()));
  std::atomic<size_t> next_idx{0};
  std::atomic<size_t> done_count{0};
  std::atomic<size_t> fail_count{0};
  std::mutex print_mutex;

  std::vector<std::thread> workers;
  workers.reserve(nthreads);
  for (unsigned t = 0; t < nthreads; ++t) {
    workers.emplace_back([&]() {
      while (true) {
        const size_t i = next_idx.fetch_add(1, std::memory_order_relaxed);
        if (i >= total) break;
        const auto& tex = todo[i];
        const bool is_dxt1 = tex.fmt == 18;
        const bool is_dxt4_5 = tex.fmt == 20;
        const auto rgba = DecodeMip0ToRgba8(tex.linear, tex.w, tex.h, is_dxt1, is_dxt4_5);
        const auto out_path = output_dir / (FormatHash16(tex.hash) + ".png");
        if (!WriteRgba8Png(out_path, rgba.data(), tex.w, tex.h)) {
          fail_count.fetch_add(1, std::memory_order_relaxed);
        }
        const size_t done = done_count.fetch_add(1, std::memory_order_relaxed) + 1;
        if (done == total || (done % 100) == 0) {
          std::lock_guard<std::mutex> lock(print_mutex);
          std::printf("PROGRESS %zu %zu Extracted %zu/%zu game textures...\n", done, total, done, total);
          std::fflush(stdout);
        }
      }
    });
  }
  for (auto& w : workers) w.join();

  std::printf("PROGRESS %zu %zu Extracted %zu new textures (%zu failed).\n",
              total, total, total - fail_count.load(), fail_count.load());
  std::fflush(stdout);
  return fail_count.load() == 0 ? 0 : 1;
}
