#pragma once

#include <cstddef>
#include <cstdint>
#include <filesystem>
#include <string>
#include <vector>

#if defined(__OBJC__)
#import <Metal/Metal.h>
#endif

namespace cosmic::metal {

uint64_t HashGuestTextureContentFnv1a(uint32_t width, uint32_t height, uint32_t format,
                                      const uint8_t* mip0_bytes, size_t mip0_size);
std::string FormatHash16(uint64_t hash);

void DecodeRgb565(uint16_t c, uint8_t& r, uint8_t& g, uint8_t& b);
void DecodeBc1Block(const uint8_t* blk, bool opaque_only, uint8_t out_rgba[16][4]);
void DecodeBc3AlphaBlock(const uint8_t* blk, uint8_t out_rgba[16][4]);
std::vector<uint8_t> DecodeMip0ToRgba8(const std::vector<uint8_t>& linear, uint32_t w, uint32_t h,
                                       bool is_dxt1, bool is_dxt4_5);

bool WriteRgba8Png(const std::filesystem::path& path, const uint8_t* rgba, uint32_t w, uint32_t h);

#if defined(__OBJC__)
id<MTLTexture> LoadReplacementBc7Dds(id<MTLDevice> d, const std::filesystem::path& dds_path,
                                     uint32_t& out_levels);

struct ReadyHdTexture {
  id<MTLTexture> texture = nil;
  uint32_t levels = 1;
  bool is_srgb = false;
  bool from_extra = false;
  id<MTLDevice> device = nil;
};

class HdPackAsyncLoader {
 public:
  HdPackAsyncLoader();
  ~HdPackAsyncLoader();

  HdPackAsyncLoader(const HdPackAsyncLoader&) = delete;
  HdPackAsyncLoader& operator=(const HdPackAsyncLoader&) = delete;

  using ReadyCallback = void (*)();
  void SetOnReadyCallback(ReadyCallback cb);

  bool HasReady() const noexcept;
  void SetPackDirs(const std::string& pack_dir, const std::string& extra_pack_dir);
  bool TryPopReady(uint64_t hash64, id<MTLDevice> device, ReadyHdTexture& out);
  bool TryLoadSync(uint64_t hash64, const std::filesystem::path& dds_path,
                   const std::filesystem::path& extra_dds_path,
                   id<MTLDevice> device, ReadyHdTexture& out);
  bool IsKnownMissing(uint64_t hash64) const;
  void EnqueueIfNeeded(uint64_t hash64, const std::filesystem::path& dds_path,
                       const std::filesystem::path& extra_dds_path,
                       id<MTLDevice> device, bool want_srgb);
  void Shutdown();

  static HdPackAsyncLoader& GetInstance();

 private:
  struct Impl;
  Impl* impl_;
};

HdPackAsyncLoader& GetHdPackAsyncLoader();
#endif

}  // namespace cosmic::metal
