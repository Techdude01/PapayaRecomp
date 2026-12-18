#include "native_metal_hd_pack.h"

#import <CoreGraphics/CoreGraphics.h>
#import <Foundation/Foundation.h>
#import <ImageIO/ImageIO.h>
#import <Metal/Metal.h>

#include <algorithm>
#include <atomic>
#include <condition_variable>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <deque>
#include <fstream>
#include <mutex>
#include <thread>
#include <unordered_map>
#include <unordered_set>
#include <utility>

namespace cosmic::metal {

uint64_t HashGuestTextureContentFnv1a(uint32_t width, uint32_t height, uint32_t format,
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

std::string FormatHash16(uint64_t hash) {
  char buf[17];
  std::snprintf(buf, sizeof(buf), "%016llx", (unsigned long long)hash);
  return std::string(buf, 16);
}

void DecodeRgb565(uint16_t c, uint8_t& r, uint8_t& g, uint8_t& b) {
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
  if (!is_dxt1 && !is_dxt4_5) {
    return linear;
  }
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
  std::error_code ec;
  std::filesystem::create_directories(path.parent_path(), ec);
  CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
  if (!cs) return false;
  CGDataProviderRef provider = CGDataProviderCreateWithData(nullptr, rgba, size_t(w) * h * 4, nullptr);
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
  CGImageDestinationRef dest = CGImageDestinationCreateWithURL((__bridge CFURLRef)url, CFSTR("public.png"), 1, nullptr);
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

id<MTLTexture> LoadReplacementBc7Dds(id<MTLDevice> d, const std::filesystem::path& dds_path,
                                     uint32_t& out_levels) {
  if (!d.supportsBCTextureCompression) return nil;
  std::ifstream file(dds_path, std::ios::binary | std::ios::ate);
  if (!file) return nil;
  const std::streamsize file_size = file.tellg();
  if (file_size <= 148) return nil;
  std::vector<uint8_t> bytes(static_cast<size_t>(file_size));
  file.seekg(0, std::ios::beg);
  if (!file.read(reinterpret_cast<char*>(bytes.data()), file_size)) return nil;

  auto rd32 = [&](size_t off) -> uint32_t {
    uint32_t v = 0;
    std::memcpy(&v, bytes.data() + off, sizeof(v));
    return v;
  };
  if (rd32(0) != 0x20534444u) return nil;   // "DDS "
  if (rd32(4) != 124u) return nil;          // DDS_HEADER::dwSize
  const uint32_t dds_h = rd32(12);
  const uint32_t dds_w = rd32(16);
  const uint32_t dds_mips = std::max(1u, rd32(28));
  if (rd32(84) != 0x30315844u) return nil;  // "DX10"
  const uint32_t dxgi_fmt = rd32(128);
  const uint32_t res_dim = rd32(132);
  if (res_dim != 3u || dds_w == 0 || dds_h == 0) return nil;  // TEXTURE2D
  if (dxgi_fmt != 98u && dxgi_fmt != 99u) return nil;         // BC7_UNORM / BC7_UNORM_SRGB

  size_t needed = 148;
  for (uint32_t level = 0; level < dds_mips; ++level) {
    const uint32_t lw = std::max(1u, dds_w >> level);
    const uint32_t lh = std::max(1u, dds_h >> level);
    const size_t bx = (lw + 3u) / 4u;
    const size_t by = (lh + 3u) / 4u;
    needed += bx * by * 16u;
  }
  if (bytes.size() < needed) return nil;

  const MTLPixelFormat fmt = (dxgi_fmt == 99u) ? MTLPixelFormatBC7_RGBAUnorm_sRGB
                                               : MTLPixelFormatBC7_RGBAUnorm;
  auto td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:fmt
                                                               width:dds_w
                                                              height:dds_h
                                                           mipmapped:dds_mips > 1];
  td.mipmapLevelCount = dds_mips;
  td.storageMode = MTLStorageModeShared;
  td.usage = MTLTextureUsageShaderRead | MTLTextureUsagePixelFormatView;
  id<MTLTexture> tex = [d newTextureWithDescriptor:td];
  if (!tex) return nil;

  size_t offset = 148;
  for (uint32_t level = 0; level < dds_mips; ++level) {
    const uint32_t lw = std::max(1u, dds_w >> level);
    const uint32_t lh = std::max(1u, dds_h >> level);
    const size_t bx = (lw + 3u) / 4u;
    const size_t by = (lh + 3u) / 4u;
    const size_t row_bytes = bx * 16u;
    [tex replaceRegion:MTLRegionMake2D(0, 0, lw, lh)
           mipmapLevel:level
             withBytes:bytes.data() + offset
           bytesPerRow:row_bytes];
    offset += row_bytes * by;
  }
  out_levels = dds_mips;
  return tex;
}

struct HdPackAsyncLoader::Impl {
  struct Job {
    uint64_t hash64 = 0;
    std::filesystem::path dds_path;
    std::filesystem::path extra_dds_path;
    id<MTLDevice> device = nil;
    bool want_srgb = false;
    uint64_t generation = 0;
  };

  void EnsureWorkerStartedLocked() {
    if (worker_started) return;
    worker_started = true;
    worker = std::thread([this]() { WorkerLoop(); });
    std::atexit([]() { HdPackAsyncLoader::GetInstance().Shutdown(); });
  }

  void WorkerLoop() {
    for (;;) {
      Job job;
      {
        std::unique_lock<std::mutex> lock(mutex);
        cv.wait(lock, [this]() { return stopping || !queue.empty(); });
        if (stopping) return;
        job = std::move(queue.front());
        queue.pop_front();
      }
      @autoreleasepool {
        uint32_t levels = 1;
        bool from_extra = false;
        id<MTLTexture> tex = nil;
        std::error_code ec;
        if (!job.dds_path.empty() && std::filesystem::exists(job.dds_path, ec)) {
          tex = LoadReplacementBc7Dds(job.device, job.dds_path, levels);
        } else if (!job.extra_dds_path.empty() && std::filesystem::exists(job.extra_dds_path, ec)) {
          tex = LoadReplacementBc7Dds(job.device, job.extra_dds_path, levels);
          from_extra = (tex != nil);
        }
        bool became_ready = false;
        {
          std::lock_guard<std::mutex> lock(mutex);
          if (stopping || job.generation != generation) {
            continue;
          }
          pending_hashes.erase(job.hash64);
          if (tex) {
            const bool is_srgb = (tex.pixelFormat == MTLPixelFormatBC7_RGBAUnorm_sRGB);
            ready_textures[job.hash64] = ReadyHdTexture{tex, levels, is_srgb, from_extra, job.device};
            ready_count.store(ready_textures.size(), std::memory_order_relaxed);
            became_ready = true;
          } else {
            missing_hashes.insert(job.hash64);
          }
        }
        if (became_ready) {
          if (ReadyCallback cb = on_ready_cb.load(std::memory_order_relaxed)) {
            cb();
          }
        }
      }
    }
  }

  mutable std::mutex mutex;
  std::condition_variable cv;
  std::thread worker;
  bool worker_started = false;
  bool stopping = false;
  std::string pack_dir;
  std::string extra_pack_dir;
  uint64_t generation = 1;
  std::deque<Job> queue;
  std::unordered_set<uint64_t> pending_hashes;
  std::unordered_map<uint64_t, ReadyHdTexture> ready_textures;
  std::unordered_set<uint64_t> missing_hashes;
  std::atomic<size_t> ready_count{0};
  std::atomic<ReadyCallback> on_ready_cb{nullptr};
};

HdPackAsyncLoader::HdPackAsyncLoader() : impl_(new Impl()) {}

HdPackAsyncLoader::~HdPackAsyncLoader() {
  Shutdown();
  delete impl_;
}

void HdPackAsyncLoader::SetOnReadyCallback(ReadyCallback cb) {
  impl_->on_ready_cb.store(cb, std::memory_order_relaxed);
}

bool HdPackAsyncLoader::HasReady() const noexcept {
  return impl_->ready_count.load(std::memory_order_relaxed) > 0;
}

void HdPackAsyncLoader::SetPackDirs(const std::string& pack_dir, const std::string& extra_pack_dir) {
  std::lock_guard<std::mutex> lock(impl_->mutex);
  if (pack_dir == impl_->pack_dir && extra_pack_dir == impl_->extra_pack_dir) return;
  impl_->pack_dir = pack_dir;
  impl_->extra_pack_dir = extra_pack_dir;
  ++impl_->generation;
  impl_->queue.clear();
  impl_->pending_hashes.clear();
  impl_->ready_textures.clear();
  impl_->missing_hashes.clear();
  impl_->ready_count.store(0, std::memory_order_relaxed);
}

bool HdPackAsyncLoader::TryPopReady(uint64_t hash64, id<MTLDevice> device, ReadyHdTexture& out) {
  if (!HasReady()) return false;
  std::lock_guard<std::mutex> lock(impl_->mutex);
  auto it = impl_->ready_textures.find(hash64);
  if (it == impl_->ready_textures.end()) return false;
  if ((__bridge void*)it->second.device != (__bridge void*)device) return false;
  out = std::move(it->second);
  impl_->ready_textures.erase(it);
  impl_->ready_count.store(impl_->ready_textures.size(), std::memory_order_relaxed);
  return true;
}

bool HdPackAsyncLoader::TryLoadSync(uint64_t hash64, const std::filesystem::path& dds_path,
                                    const std::filesystem::path& extra_dds_path,
                                    id<MTLDevice> device, ReadyHdTexture& out) {
  {
    std::lock_guard<std::mutex> lock(impl_->mutex);
    if (impl_->missing_hashes.count(hash64) > 0) return false;
    auto it = impl_->ready_textures.find(hash64);
    if (it != impl_->ready_textures.end() && (__bridge void*)it->second.device == (__bridge void*)device) {
      out = std::move(it->second);
      impl_->ready_textures.erase(it);
      impl_->ready_count.store(impl_->ready_textures.size(), std::memory_order_relaxed);
      return true;
    }
  }
  uint32_t levels = 1;
  bool from_extra = false;
  id<MTLTexture> tex = nil;
  std::error_code ec;
  if (!dds_path.empty() && std::filesystem::exists(dds_path, ec)) {
    tex = LoadReplacementBc7Dds(device, dds_path, levels);
  } else if (!extra_dds_path.empty() && std::filesystem::exists(extra_dds_path, ec)) {
    tex = LoadReplacementBc7Dds(device, extra_dds_path, levels);
    from_extra = (tex != nil);
  }
  if (tex) {
    out = ReadyHdTexture{tex, levels, (tex.pixelFormat == MTLPixelFormatBC7_RGBAUnorm_sRGB), from_extra, device};
    return true;
  }
  std::lock_guard<std::mutex> lock(impl_->mutex);
  impl_->missing_hashes.insert(hash64);
  return false;
}

bool HdPackAsyncLoader::IsKnownMissing(uint64_t hash64) const {
  std::lock_guard<std::mutex> lock(impl_->mutex);
  return impl_->missing_hashes.count(hash64) > 0;
}

void HdPackAsyncLoader::EnqueueIfNeeded(uint64_t hash64, const std::filesystem::path& dds_path,
                                        const std::filesystem::path& extra_dds_path,
                                        id<MTLDevice> device, bool want_srgb) {
  std::lock_guard<std::mutex> lock(impl_->mutex);
  if (impl_->stopping) return;
  if (impl_->missing_hashes.count(hash64) > 0) return;
  if (impl_->pending_hashes.count(hash64) > 0) return;
  if (impl_->ready_textures.count(hash64) > 0) return;
  impl_->EnsureWorkerStartedLocked();
  impl_->pending_hashes.insert(hash64);
  impl_->queue.push_back(Impl::Job{hash64, dds_path, extra_dds_path, device, want_srgb, impl_->generation});
  impl_->cv.notify_one();
}

void HdPackAsyncLoader::Shutdown() {
  {
    std::lock_guard<std::mutex> lock(impl_->mutex);
    if (impl_->stopping) return;
    impl_->stopping = true;
    impl_->queue.clear();
  }
  impl_->cv.notify_all();
  if (impl_->worker.joinable()) {
    impl_->worker.join();
  }
  std::lock_guard<std::mutex> lock(impl_->mutex);
  impl_->pending_hashes.clear();
  impl_->ready_textures.clear();
  impl_->ready_count.store(0, std::memory_order_relaxed);
}

HdPackAsyncLoader& HdPackAsyncLoader::GetInstance() {
  static HdPackAsyncLoader instance;
  return instance;
}

HdPackAsyncLoader& GetHdPackAsyncLoader() {
  return HdPackAsyncLoader::GetInstance();
}

}  // namespace cosmic::metal
