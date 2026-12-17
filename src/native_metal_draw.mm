#include "native_metal_draw.h"
#include "native_metal_vertex_compare.h"
#include "native_metal_msl_translator.h"
#include "native_metal_recipes.h"
#include "native_metal_scale.h"
#include "native_metal_timing.h"
#include "native_metal_submission.h"
#include "native_metal_depth_resolve.h"
#include "native_metal_census.h"
#include "native_metal_deferred_clear.h"
#include "native_metal_settings.h"
#import <Metal/Metal.h>
#import <CoreGraphics/CoreGraphics.h>
#import <ImageIO/ImageIO.h>
#include <rex/bit.h>
#include <rex/xenos/register.h>
#include <rex/xenos/texture.h>
#include <rex/xenos/format.h>
#include <rex/xenos/fetch.h>
#include <rex/xenos/state.h>
#include "gpu/xenos/draw_state.h"
#include "gpu/xenos/pipeline/texture/cache.h"
#define XXH_STATIC_LINKING_ONLY
#include <xxhash.h>
#include <algorithm>
#include <array>
#include <atomic>
#include <bit>
#include <condition_variable>
#include <cstdio>
#include <cstdlib>
#include <deque>
#include <fstream>
#include <cstring>
#include <mutex>
#include <optional>
#include <set>
#include <thread>
#include <type_traits>
#include <unordered_map>
#include <unordered_set>
#include <utility>
#include <nlohmann/json.hpp>

namespace cosmic::metal {
namespace rg=rex::gpu;namespace reg=rex::xenos::reg;namespace x=rex::xenos;
namespace {
struct TupleHash {
  template<typename... Fields>
  size_t operator()(const std::tuple<Fields...>& fields) const noexcept {
    size_t hash = 0;
    std::apply([&hash](const auto&... field) {
      ((hash ^= std::hash<std::remove_cvref_t<decltype(field)>>{}(field) +
                0x9e3779b97f4a7c15ULL + (hash << 6) + (hash >> 2)), ...);
    }, fields);
    return hash;
  }
};

id<MTLFunction> FunctionFromMsl(id<MTLDevice> device, const std::string& source,
                                MTLFunctionType stage, std::string& error) {
  using Key = std::tuple<void*, uint64_t, uint32_t>;
  struct Entry {
    std::mutex mutex;
    id<MTLFunction> function = nil;
  };
  static std::mutex mutex;
  static std::unordered_map<Key, Entry, TupleHash> functions;
  const Key key{(__bridge void*)device, XXH3_64bits(source.data(), source.size()), uint32_t(stage)};
  Entry* entry;
  {
    std::lock_guard lock(mutex);
    entry = &functions[key];
  }
  std::lock_guard lock(entry->mutex);
  if (entry->function) return entry->function;

  NSString* ns_src = [[NSString alloc] initWithBytes:source.data()
                                              length:source.size()
                                            encoding:NSUTF8StringEncoding];
  auto opt = [MTLCompileOptions new];
  if (@available(macOS 15.0, *)) {
    opt.mathMode = MTLMathModeFast;
  } else {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    opt.fastMathEnabled = YES;
#pragma clang diagnostic pop
  }
  NSError* err = nil;
  id<MTLLibrary> library = [device newLibraryWithSource:ns_src options:opt error:&err];
  if (!library) {
    error = std::string("Direct MSL compile error: ") +
            (err.localizedDescription.UTF8String ?: "unknown");
    return nil;
  }
  NSString* fn_name = (stage == MTLFunctionTypeVertex) ? @"xe_vs" : @"xe_ps";
  id<MTLFunction> found = [library newFunctionWithName:fn_name];
  if (!found) {
    error = std::string("Direct MSL library missing entry point ") + fn_name.UTF8String;
    return nil;
  }
  entry->function = found;
  return found;
}
struct PsoBinaryArchiveCache {
  std::mutex init_mutex;
  std::atomic<bool> initialized{false};
  bool loaded_archive = false;
  std::set<recipes::Pipeline> recorded;  // Accessed only on io_queue.
  id<MTLDevice> device = nil;
  id<MTLBinaryArchive> archive = nil;
  std::filesystem::path cache_path;
  uint32_t pending_adds = 0;
  uint32_t total_adds = 0;
  dispatch_queue_t io_queue = nil;

  PsoBinaryArchiveCache() {
    dispatch_queue_attr_t attr =
        dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_UTILITY, 0);
    io_queue = dispatch_queue_create("com.papaya.metal.pso_archive_msl", attr);
  }

  static PsoBinaryArchiveCache& Instance(bool /*msl*/ = true) {
    static PsoBinaryArchiveCache msl_instance;
    return msl_instance;
  }

  dispatch_queue_t Queue() const { return io_queue; }

  void Flush() {
    if (!archive || pending_adds == 0 || cache_path.empty()) return;
    @autoreleasepool {
      std::error_code ec;
      std::filesystem::create_directories(cache_path.parent_path(), ec);
      const auto tmp = cache_path.string() + ".tmp";
      NSURL* tmp_url = [NSURL fileURLWithPath:[NSString stringWithUTF8String:tmp.c_str()]];
      NSError* err = nil;
      if ([archive serializeToURL:tmp_url error:&err]) {
        std::filesystem::rename(tmp, cache_path, ec);
        if (!ec) pending_adds = 0;
      } else {
        std::filesystem::remove(tmp, ec);
      }
    }
  }

  static void AtExitFlush() {
    auto& inst = Instance();
    if (!inst.io_queue || !inst.initialized.load(std::memory_order_acquire)) return;
    dispatch_sync(inst.io_queue, ^{
      inst.Flush();
    });
  }

  id<MTLBinaryArchive> EnsureArchive(id<MTLDevice> d) {
    if (initialized.load(std::memory_order_acquire)) return device == d ? archive : nil;
    std::lock_guard lock(init_mutex);
    if (initialized.load(std::memory_order_relaxed)) return device == d ? archive : nil;
    if (!d) return nil;
    const char* home = std::getenv("HOME");
    if (!home || !*home) return nil;
    const std::string filename =
        "pso_cache_msl_v" + std::to_string(kMslTranslatorVersion) + ".metallib";
    cache_path = std::filesystem::path(home) / "Library/Caches/Papaya" / filename;
    auto desc = [MTLBinaryArchiveDescriptor new];
    std::error_code ec;
    if (std::filesystem::is_regular_file(cache_path, ec)) {
      desc.url = [NSURL fileURLWithPath:[NSString stringWithUTF8String:cache_path.c_str()]];
    }
    NSError* err = nil;
    archive = [d newBinaryArchiveWithDescriptor:desc error:&err];
    loaded_archive = archive && desc.url;
    if (!archive && desc.url != nil) {
      desc.url = nil;
      err = nil;
      archive = [d newBinaryArchiveWithDescriptor:desc error:&err];
    }
    device = d;
    std::atexit(&AtExitFlush);
    initialized.store(true, std::memory_order_release);
    return archive;
  }

  id<MTLRenderPipelineState> CreatePipeline(id<MTLDevice> d, MTLRenderPipelineDescriptor* pd,
                                            recipes::Pipeline key, NSError** error) {
    if (auto binary = EnsureArchive(d)) {
      pd.binaryArchives = @[ binary ];
      if (loaded_archive) {
        auto hit = [d newRenderPipelineStateWithDescriptor:pd
                                                   options:MTLPipelineOptionFailOnBinaryArchiveMiss
                                                reflection:nullptr
                                                     error:nullptr];
        if (hit) return hit;
      }
    }
    auto pipeline = [d newRenderPipelineStateWithDescriptor:pd error:error];
    if (pipeline && pd.binaryArchives.count) RecordPipeline(pd, key);
    return pipeline;
  }

  void RecordPipeline(MTLRenderPipelineDescriptor* pd, recipes::Pipeline key) {
    MTLRenderPipelineDescriptor* pd_copy = [pd copy];
    if (!pd_copy) return;
    dispatch_async(io_queue, ^{
      if (recorded.contains(key)) return;
      NSError* err = nil;
      if ([archive addRenderPipelineFunctionsWithDescriptor:pd_copy error:&err]) {
        recorded.insert(key);
        ++pending_adds;
        ++total_adds;
        if (total_adds <= 4 || pending_adds >= 16) {
          Flush();
        }
      }
    });
  }
};
MTLBlendFactor Factor(x::BlendFactor f,bool is_alpha,std::string& e){
 switch(uint32_t(f)){case 0:return MTLBlendFactorZero;case 1:return MTLBlendFactorOne;
 case 4:return is_alpha?MTLBlendFactorSourceAlpha:MTLBlendFactorSourceColor;case 5:return is_alpha?MTLBlendFactorOneMinusSourceAlpha:MTLBlendFactorOneMinusSourceColor;
 case 6:return MTLBlendFactorSourceAlpha;case 7:return MTLBlendFactorOneMinusSourceAlpha;
 case 8:return is_alpha?MTLBlendFactorDestinationAlpha:MTLBlendFactorDestinationColor;case 9:return is_alpha?MTLBlendFactorOneMinusDestinationAlpha:MTLBlendFactorOneMinusDestinationColor;
 case 10:return MTLBlendFactorDestinationAlpha;case 11:return MTLBlendFactorOneMinusDestinationAlpha;
 case 12:return is_alpha?MTLBlendFactorBlendAlpha:MTLBlendFactorBlendColor;case 13:return is_alpha?MTLBlendFactorOneMinusBlendAlpha:MTLBlendFactorOneMinusBlendColor;
 case 14:return MTLBlendFactorBlendAlpha;case 15:return MTLBlendFactorOneMinusBlendAlpha;
 case 16:return MTLBlendFactorSourceAlphaSaturated;
 default:e="blend factor "+std::to_string(uint32_t(f))+" unsupported";return MTLBlendFactorZero;}
}
// Guest-memory (CPU-loaded) texture: DXT1, DXT4_5, and RGBA8 (k_8_8_8_8).
// Following pinned SDK texture cache: GetSubresourcesFromFetchConstant,
// GetGuestTextureLayout, GetPackedMipOffset, GetTiledOffset2D, and CopySwapBlock.
// Loaded synchronously from the same guest-physical memory as the draw snapshot.

struct CachedGuestTex {
  id<MTLTexture> texture;
  uint32_t levels = 1;
  uint64_t mem_hash = 0;
  uint64_t last_verified_batch = UINT64_MAX;
  uint64_t session = 0;
  uint64_t last_use = 0;
  uint32_t base_address = 0;
  uint32_t base_extent = 0;
  uint32_t mip_address = 0;
  uint32_t mip_extent = 0;
  bool watch_covers_writes = false;
  uint64_t hd_hash = 0;
  bool hd_replaced = false;
  bool hd_from_extra = false;
  bool is_dxt = false;
};

struct TexKey {
  void* device = nullptr;
  const uint8_t* memory = nullptr;
  uint32_t base_address = 0;
  uint32_t mip_address = 0;
  uint32_t width = 0;
  uint32_t height = 0;
  uint32_t pitch = 0;
  uint32_t format = 0;
  uint32_t endianness = 0;
  uint32_t dimension = 0;
  uint8_t tiled = 0;
  uint8_t packed_mips = 0;
  uint8_t mip_min_level = 0;
  uint8_t mip_max_level = 0;
  bool private_storage = false;
  bool r8_upscale = false;

  bool operator==(const TexKey&) const = default;

  size_t Hash() const noexcept {
    return TupleHash{}(std::tie(device, memory, base_address, mip_address, width, height, pitch,
                               format, endianness, dimension, tiled, packed_mips,
                               mip_min_level, mip_max_level, private_storage, r8_upscale));
  }
};
struct TexKeyHash {
  size_t operator()(const TexKey& key) const noexcept { return key.Hash(); }
};
static std::unordered_map<TexKey, CachedGuestTex, TexKeyHash> s_tex_cache;
using ViewKey = std::tuple<void*, uint32_t, uint32_t, uint32_t>;
struct TextureViewSlot {
  ViewKey key{};
  id<MTLTexture> view = nil;
};
static std::array<TextureViewSlot, 4096> s_texture_views;
using PlanarTexKey = std::tuple<void*, uint32_t, uint32_t, uint32_t, uint32_t>;
static std::array<std::unordered_map<PlanarTexKey, id<MTLTexture>, TupleHash>, SubmissionBatch::kFrames> s_planar_texture_banks;
static uint64_t s_texture_access = 0;
static std::mutex s_tex_cache_mutex;

static void RemoveTextureViews(id<MTLTexture> texture) {
  for (auto& slot : s_texture_views) {
    if (std::get<0>(slot.key) == (__bridge void*)texture) slot = {};
  }
}

static uint64_t HashGuestTextureFootprint(const uint8_t* memory, uint64_t base_page, uint64_t mip_page,
                                         uint32_t mip_max, const x::GuestTextureLayout& layout,
                                         uint64_t& out_total_hashed_bytes) {
  XXH3_state_t state;
  XXH3_64bits_reset(&state);
  out_total_hashed_bytes = 0;

  const uint64_t base_origin = base_page << 12;
  const uint64_t base_extent = layout.base.level_data_extent_bytes;
  if (base_origin + base_extent <= (512ull << 20)) {
    XXH3_64bits_update(&state, memory + base_origin, base_extent);
    out_total_hashed_bytes += base_extent;
  }

  if (mip_max > 0 && mip_page != 0) {
    const uint32_t first_stored = layout.packed_level == 0 ? 0 : 1;
    const uint32_t max_stored = std::min(mip_max, layout.packed_level);
    for (uint32_t stored = first_stored; stored <= max_stored; ++stored) {
      const uint64_t mip_origin = (mip_page << 12) + layout.mip_offsets_bytes[stored];
      const uint64_t mip_extent = layout.mips[stored].level_data_extent_bytes;
      if (mip_origin + mip_extent <= (512ull << 20)) {
        XXH3_64bits_update(&state, memory + mip_origin, mip_extent);
        out_total_hashed_bytes += mip_extent;
      }
    }
  }
  return XXH3_64bits_digest(&state);
}

struct MemoryRange {
  uint32_t start = 0;
  uint32_t end = 0;
};
static std::vector<MemoryRange> s_initialized_ranges;
static std::mutex s_provenance_mutex;

}

float DepthUnorm24ToFloat(uint32_t z24) {
  return float(z24 + (z24 >> 23u)) * (1.0f / 16777216.0f);
}

float DepthFloat24ToFloat(uint32_t f24) {
  uint32_t mantissa = f24 & 0xFFFFFu;
  uint32_t exponent = f24 >> 20u;
  if (f24 == 0) return 0.0f;
  if (exponent == 0) {
    uint32_t lz = __builtin_clz(mantissa) - 11;
    exponent = 1 - lz;
    mantissa = (mantissa << lz) & 0xFFFFFu;
  }
  uint32_t f32_bits = ((exponent + 112u) << 23u) | (mantissa << 3u);
  float result;
  std::memcpy(&result, &f32_bits, sizeof(float));
  return result;
}

void RegisterGuestMemoryRange(uint32_t address, uint32_t size) {
  if (size == 0 || address >= (512u << 20)) return;
  std::lock_guard<std::mutex> lock(s_provenance_mutex);
  uint64_t end64 = uint64_t(address) + size;
  if (end64 > (512ull << 20)) end64 = (512ull << 20);
  uint32_t end = uint32_t(end64);

  auto it = std::lower_bound(
      s_initialized_ranges.begin(), s_initialized_ranges.end(), address,
      [](const MemoryRange& r, uint32_t addr) { return r.start < addr; });
  if (it != s_initialized_ranges.begin() && std::prev(it)->end >= end) {
    timing::RecordOwnership(s_initialized_ranges.size());
    return;
  }
  if (it != s_initialized_ranges.end() && it->start == address && it->end >= end) {
    timing::RecordOwnership(s_initialized_ranges.size());
    return;
  }

  std::vector<MemoryRange> next;
  next.reserve(s_initialized_ranges.size() + 1);
  MemoryRange new_range{address, end};
  bool inserted = false;
  for (const auto& r : s_initialized_ranges) {
    if (r.end < new_range.start) {
      next.push_back(r);
    } else if (r.start > new_range.end) {
      if (!inserted) {
        next.push_back(new_range);
        inserted = true;
      }
      next.push_back(r);
    } else {
      new_range.start = std::min(new_range.start, r.start);
      new_range.end = std::max(new_range.end, r.end);
    }
  }
  if (!inserted) {
    next.push_back(new_range);
  }
  s_initialized_ranges = std::move(next);
  timing::RecordOwnership(s_initialized_ranges.size());
}

void UnregisterGuestMemoryRange(uint32_t address, uint32_t size) {
  if (size == 0 || address >= (512u << 20)) return;
  std::lock_guard<std::mutex> lock(s_provenance_mutex);
  uint64_t end64 = uint64_t(address) + size;
  if (end64 > (512ull << 20)) end64 = (512ull << 20);
  uint32_t end = uint32_t(end64);

  if (GetNativeMetalSettings().memory_optimizations.Get()) {
    auto& ranges = s_initialized_ranges;
    auto first = std::lower_bound(ranges.begin(), ranges.end(), address,
        [](const MemoryRange& r, uint32_t addr) { return r.end <= addr; });
    if (first != ranges.end() && first->start < end) {
      if (first->start < address) {
        const uint32_t old_end = first->end;
        first->end = address;
        ++first;
        if (old_end > end) {
          ranges.insert(first, {end, old_end});
          timing::RecordOwnership(ranges.size());
          return;
        }
      }
      auto last = first;
      while (last != ranges.end() && last->end <= end) ++last;
      if (last != ranges.end() && last->start < end) last->start = end;
      ranges.erase(first, last);
    }
    timing::RecordOwnership(ranges.size());
    return;
  }

  std::vector<MemoryRange> next;
  next.reserve(s_initialized_ranges.size() + 2);
  for (const auto& r : s_initialized_ranges) {
    if (r.end <= address || r.start >= end) {
      next.push_back(r);
    } else {
      if (r.start < address) {
        next.push_back({r.start, address});
      }
      if (r.end > end) {
        next.push_back({end, r.end});
      }
    }
  }
  s_initialized_ranges = std::move(next);
  timing::RecordOwnership(s_initialized_ranges.size());
}

bool HasGuestMemoryOwnership(uint32_t address, uint32_t size) {
  if (size == 0) return true;
  std::lock_guard<std::mutex> lock(s_provenance_mutex);
  uint64_t end64 = uint64_t(address) + size;
  if (end64 > (512ull << 20)) return false;
  uint32_t end = uint32_t(end64);
  if (GetNativeMetalSettings().memory_optimizations.Get()) {
    auto it = std::upper_bound(s_initialized_ranges.begin(), s_initialized_ranges.end(), address,
        [](uint32_t addr, const MemoryRange& r) { return addr < r.start; });
    return it != s_initialized_ranges.begin() && std::prev(it)->end >= end;
  }
  for (const auto& r : s_initialized_ranges) {
    if (r.start <= address && r.end >= end) return true;
    if (r.start > address) break;
  }
  return false;
}

void ClearGuestMemoryOwnership() {
  std::lock_guard<std::mutex> lock(s_provenance_mutex);
  s_initialized_ranges.clear();
}

static std::atomic<uint64_t> s_tex_cache_epoch{1};
static std::atomic<uint64_t> s_dxt_cache_epoch{1};
// 64 KiB page bitmap covering the 512 MiB guest physical address space (8192 pages = 1 KiB).
// Lets InvalidateTextureCacheRange reject non-overlapping EDRAM resolves in O(1) without
// locking s_tex_cache_mutex, scanning s_tex_cache, or bumping s_tex_cache_epoch.
static std::array<std::atomic<uint64_t>, 128> s_tex_page_bitmap{};

static void MarkTexCachePages(uint32_t addr, uint32_t extent) {
  if (extent == 0 || addr >= (512u << 20)) return;
  uint64_t end = std::min<uint64_t>(uint64_t(addr) + extent, 512ull << 20);
  uint32_t first_page = addr >> 16;
  uint32_t last_page = uint32_t((end - 1) >> 16);
  for (uint32_t p = first_page; p <= last_page; ++p) {
    s_tex_page_bitmap[p >> 6].fetch_or(1ull << (p & 63), std::memory_order_release);
  }
}

static bool AnyTexCachePageSet(uint32_t addr, uint32_t size) {
  if (size == 0 || addr >= (512u << 20)) return false;
  uint64_t end = std::min<uint64_t>(uint64_t(addr) + size, 512ull << 20);
  uint32_t first_page = addr >> 16;
  uint32_t last_page = uint32_t((end - 1) >> 16);
  uint32_t w0 = first_page >> 6;
  uint32_t w1 = last_page >> 6;
  for (uint32_t w = w0; w <= w1; ++w) {
    uint64_t mask = ~0ull;
    if (w == w0) mask &= (~0ull << (first_page & 63));
    if (w == w1 && (last_page & 63) < 63) mask &= ((1ull << ((last_page & 63) + 1)) - 1ull);
    if (s_tex_page_bitmap[w].load(std::memory_order_acquire) & mask) return true;
  }
  return false;
}

void InvalidateTextureCacheRange(uint32_t address, uint32_t size) {
  if (size == 0) return;
  if (!AnyTexCachePageSet(address, size)) return;
  bool any_overlapped = false;
  bool any_dxt_overlapped = false;
  {
    std::lock_guard<std::mutex> lock(s_tex_cache_mutex);
    uint64_t write_start = address;
    uint64_t write_end = uint64_t(address) + size;
    for (auto& [key, entry] : s_tex_cache) {
      bool overlaps_base = (write_start < uint64_t(entry.base_address) + entry.base_extent && write_end > entry.base_address);
      bool overlaps_mip = (entry.mip_address != 0 && write_start < uint64_t(entry.mip_address) + entry.mip_extent && write_end > entry.mip_address);
      if (overlaps_base || overlaps_mip) {
        entry.last_verified_batch = UINT64_MAX;
        entry.watch_covers_writes = false;
        any_overlapped = true;
        if (entry.is_dxt) any_dxt_overlapped = true;
      }
    }
  }
  if (any_overlapped) {
    s_tex_cache_epoch.fetch_add(1, std::memory_order_relaxed);
  }
  if (any_dxt_overlapped) {
    s_dxt_cache_epoch.fetch_add(1, std::memory_order_relaxed);
  }
}

void ClearTextureCache() {
  s_tex_cache_epoch.fetch_add(1, std::memory_order_relaxed);
  s_dxt_cache_epoch.fetch_add(1, std::memory_order_relaxed);
  std::lock_guard<std::mutex> lock(s_tex_cache_mutex);
  s_tex_cache.clear();
  s_texture_views.fill({});
  for (auto& bank : s_planar_texture_banks) bank.clear();
  for (auto& w : s_tex_page_bitmap) w.store(0, std::memory_order_relaxed);
}

void WarmupPsoBinaryArchive(void* device_ptr) {
  if (!device_ptr) return;
  id<MTLDevice> d = (__bridge id<MTLDevice>)device_ptr;
  dispatch_queue_t q = PsoBinaryArchiveCache::Instance().Queue();
  if (!q) return;
  dispatch_async(q, ^{
    (void)PsoBinaryArchiveCache::Instance().EnsureArchive(d);
  });
}

void FlushPsoBinaryArchive() {
  auto& inst = PsoBinaryArchiveCache::Instance();
  if (!inst.io_queue || !inst.initialized.load(std::memory_order_acquire)) return;
  dispatch_sync(inst.io_queue, ^{
    inst.Flush();
  });
}

namespace {

std::atomic<uint64_t> s_hd_textures_dumped{0};
std::atomic<uint64_t> s_hd_textures_replaced{0};
std::once_flag s_hd_summary_once;
std::mutex s_hd_hook_mutex;
std::unordered_set<uint64_t> s_hd_dumped_hashes;

struct UpscaleAuditState {
  static constexpr size_t kMaxUniqueSamplers = 256;
  static constexpr size_t kMaxUniqueMissedHashes = 512;

  struct TargetRecord {
    std::string kind;
    uint32_t guest_addr = 0;
    uint32_t guest_w = 0;
    uint32_t guest_h = 0;
    uint32_t host_w = 0;
    uint32_t host_h = 0;
    uint32_t scale = 1;
    uint32_t sample_count = 1;
    std::string pixel_format;
    std::string note;
    auto operator<=>(const TargetRecord&) const = default;
  };

  struct PresentRecord {
    uint32_t src_w = 0;
    uint32_t src_h = 0;
    uint32_t sample_w = 0;
    uint32_t sample_h = 0;
    uint32_t out_w = 0;
    uint32_t out_h = 0;
    std::string upscaler;
    bool nearest = false;
    auto operator<=>(const PresentRecord&) const = default;
  };

  struct ViewportScissorRecord {
    double vp_w = 0.0;
    double vp_h = 0.0;
    uint32_t sc_x = 0;
    uint32_t sc_y = 0;
    uint32_t sc_w = 0;
    uint32_t sc_h = 0;
    uint32_t bound_w = 0;
    uint32_t bound_h = 0;
    auto operator<=>(const ViewportScissorRecord&) const = default;
  };

  struct SamplerRecord {
    uint32_t mip_min_level = 0;
    uint32_t mip_max_level = 0;
    float lod_bias = 0.0f;
    uint32_t max_aniso = 1;
    bool base_map = false;
    bool hd_replaced = false;
    bool operator<(const SamplerRecord& o) const {
      return std::tie(mip_min_level, mip_max_level, lod_bias, max_aniso, base_map, hd_replaced) <
             std::tie(o.mip_min_level, o.mip_max_level, o.lod_bias, o.max_aniso, o.base_map, o.hd_replaced);
    }
  };

  struct HashTextureInfo {
    uint32_t w = 0;
    uint32_t h = 0;
    uint32_t format = 0;
    uint32_t host_w = 0;
    uint32_t host_h = 0;
    uint32_t mips = 1;
  };

  std::mutex mutex;
  std::set<TargetRecord> targets;
  std::set<PresentRecord> presents;
  PresentRecord latest_present{};
  bool has_latest_present = false;
  std::set<ViewportScissorRecord> viewports;
  std::set<SamplerRecord> samplers;
  std::map<std::string, HashTextureInfo> extra_hits_info;
  std::map<std::string, HashTextureInfo> missed_hashes_info;

  std::atomic<uint64_t> hd_primary_hits{0};
  std::atomic<uint64_t> hd_extra_hits{0};
  std::atomic<uint64_t> hd_async_pending{0};
  std::atomic<uint64_t> hd_hash_misses{0};
  std::atomic<uint64_t> r8_upscaled_hits{0};
  std::atomic<uint64_t> r8_skipped_hits{0};
  std::atomic<uint64_t> resolved_samples_scaled{0};
  std::atomic<uint64_t> resolved_samples_1x{0};
  std::atomic<uint64_t> hd_sampled_draws{0};
  std::atomic<uint64_t> hd_mip0_allowed_draws{0};
  std::atomic<uint64_t> hd_lod_min_nonzero_draws{0};
  double min_lod_bias = 0.0;
  double max_lod_bias = 0.0;
  bool has_lod_bias = false;

  static UpscaleAuditState& Get() {
    static UpscaleAuditState s_state;
    return s_state;
  }

  static bool Enabled() {
    return !GetNativeMetalSettings().upscale_audit_path.Get().empty();
  }
};

void RegisterHdTextureSummaryOnce() {
  std::call_once(s_hd_summary_once, []() {
    std::atexit([]() {
      const uint64_t dumped = s_hd_textures_dumped.load(std::memory_order_relaxed);
      const uint64_t replaced = s_hd_textures_replaced.load(std::memory_order_relaxed);
      if (dumped > 0 || replaced > 0) {
        std::fprintf(stderr, "[native_metal] texture hook summary: dumped=%llu replaced=%llu\n",
                     (unsigned long long)dumped, (unsigned long long)replaced);
      }
      FlushUpscaleAuditIfConfigured();
    });
  });
}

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

struct ReadyHdTexture {
  id<MTLTexture> texture = nil;
  uint32_t levels = 1;
  bool is_srgb = false;
  bool from_extra = false;
  id<MTLDevice> device = nil;
};

class HdPackAsyncLoader {
 public:
  HdPackAsyncLoader() = default;
  ~HdPackAsyncLoader() { Shutdown(); }

  HdPackAsyncLoader(const HdPackAsyncLoader&) = delete;
  HdPackAsyncLoader& operator=(const HdPackAsyncLoader&) = delete;

  bool HasReady() const noexcept {
    return ready_count_.load(std::memory_order_relaxed) > 0;
  }

  void SetPackDirs(const std::string& pack_dir, const std::string& extra_pack_dir) {
    std::lock_guard<std::mutex> lock(mutex_);
    if (pack_dir == pack_dir_ && extra_pack_dir == extra_pack_dir_) return;
    pack_dir_ = pack_dir;
    extra_pack_dir_ = extra_pack_dir;
    ++generation_;
    queue_.clear();
    pending_hashes_.clear();
    ready_textures_.clear();
    missing_hashes_.clear();
    ready_count_.store(0, std::memory_order_relaxed);
  }

  bool TryPopReady(uint64_t hash64, id<MTLDevice> device, ReadyHdTexture& out) {
    if (!HasReady()) return false;
    std::lock_guard<std::mutex> lock(mutex_);
    auto it = ready_textures_.find(hash64);
    if (it == ready_textures_.end()) return false;
    if ((__bridge void*)it->second.device != (__bridge void*)device) return false;
    out = std::move(it->second);
    ready_textures_.erase(it);
    ready_count_.store(ready_textures_.size(), std::memory_order_relaxed);
    return true;
  }

  bool TryLoadSync(uint64_t hash64, const std::filesystem::path& dds_path,
                   const std::filesystem::path& extra_dds_path,
                   id<MTLDevice> device, ReadyHdTexture& out) {
    {
      std::lock_guard<std::mutex> lock(mutex_);
      if (missing_hashes_.count(hash64) > 0) return false;
      auto it = ready_textures_.find(hash64);
      if (it != ready_textures_.end() && (__bridge void*)it->second.device == (__bridge void*)device) {
        out = std::move(it->second);
        ready_textures_.erase(it);
        ready_count_.store(ready_textures_.size(), std::memory_order_relaxed);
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
    std::lock_guard<std::mutex> lock(mutex_);
    missing_hashes_.insert(hash64);
    return false;
  }

  bool IsKnownMissing(uint64_t hash64) const {
    std::lock_guard<std::mutex> lock(mutex_);
    return missing_hashes_.count(hash64) > 0;
  }

  void EnqueueIfNeeded(uint64_t hash64, const std::filesystem::path& dds_path,
                       const std::filesystem::path& extra_dds_path,
                       id<MTLDevice> device, bool want_srgb) {
    std::lock_guard<std::mutex> lock(mutex_);
    if (stopping_) return;
    if (missing_hashes_.count(hash64) > 0) return;
    if (pending_hashes_.count(hash64) > 0) return;
    if (ready_textures_.count(hash64) > 0) return;
    EnsureWorkerStartedLocked();
    pending_hashes_.insert(hash64);
    queue_.push_back(Job{hash64, dds_path, extra_dds_path, device, want_srgb, generation_});
    cv_.notify_one();
  }

  void Shutdown() {
    {
      std::lock_guard<std::mutex> lock(mutex_);
      if (stopping_) return;
      stopping_ = true;
      queue_.clear();
    }
    cv_.notify_all();
    if (worker_.joinable()) {
      worker_.join();
    }
    std::lock_guard<std::mutex> lock(mutex_);
    pending_hashes_.clear();
    ready_textures_.clear();
    ready_count_.store(0, std::memory_order_relaxed);
  }

 private:
  struct Job {
    uint64_t hash64 = 0;
    std::filesystem::path dds_path;
    std::filesystem::path extra_dds_path;
    id<MTLDevice> device = nil;
    bool want_srgb = false;
    uint64_t generation = 0;
  };

  void EnsureWorkerStartedLocked() {
    if (worker_started_) return;
    worker_started_ = true;
    worker_ = std::thread([this]() { WorkerLoop(); });
    std::atexit([]() { GetInstance().Shutdown(); });
  }

  void WorkerLoop() {
    for (;;) {
      Job job;
      {
        std::unique_lock<std::mutex> lock(mutex_);
        cv_.wait(lock, [this]() { return stopping_ || !queue_.empty(); });
        if (stopping_) return;
        job = std::move(queue_.front());
        queue_.pop_front();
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
          std::lock_guard<std::mutex> lock(mutex_);
          if (stopping_ || job.generation != generation_) {
            continue;
          }
          pending_hashes_.erase(job.hash64);
          if (tex) {
            const bool is_srgb = (tex.pixelFormat == MTLPixelFormatBC7_RGBAUnorm_sRGB);
            ready_textures_[job.hash64] = ReadyHdTexture{tex, levels, is_srgb, from_extra, job.device};
            ready_count_.store(ready_textures_.size(), std::memory_order_relaxed);
            became_ready = true;
          } else {
            missing_hashes_.insert(job.hash64);
          }
        }
        if (became_ready) {
          // Wake DXT fast-path cache so cached non-HD entries upgrade on next draw.
          s_tex_cache_epoch.fetch_add(1, std::memory_order_relaxed);
          s_dxt_cache_epoch.fetch_add(1, std::memory_order_relaxed);
        }
      }
    }
  }

 public:
  static HdPackAsyncLoader& GetInstance();

 private:
  mutable std::mutex mutex_;
  std::condition_variable cv_;
  std::thread worker_;
  bool worker_started_ = false;
  bool stopping_ = false;
  std::string pack_dir_;
  std::string extra_pack_dir_;
  uint64_t generation_ = 1;
  std::deque<Job> queue_;
  std::unordered_set<uint64_t> pending_hashes_;
  std::unordered_map<uint64_t, ReadyHdTexture> ready_textures_;
  std::unordered_set<uint64_t> missing_hashes_;
  std::atomic<size_t> ready_count_{0};
};

HdPackAsyncLoader& HdPackAsyncLoader::GetInstance() {
  static HdPackAsyncLoader instance;
  return instance;
}

HdPackAsyncLoader& GetHdPackAsyncLoader() {
  static HdPackAsyncLoader& ref = []() -> HdPackAsyncLoader& {
    return HdPackAsyncLoader::GetInstance();
  }();
  return ref;
}

id<MTLTexture> UploadTextureToPrivate(id<MTLDevice> d, id<MTLCommandQueue> upload_queue,
                                      id<MTLTexture> shared_tex, uint32_t levels, std::string& e) {
  timing::Scope upload_scope(timing::TextureUpload);
  auto td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:shared_tex.pixelFormat
                                                               width:shared_tex.width
                                                              height:shared_tex.height
                                                           mipmapped:levels > 1];
  td.mipmapLevelCount = levels;
  td.storageMode = MTLStorageModePrivate;
  td.usage = MTLTextureUsageShaderRead | MTLTextureUsagePixelFormatView;
  id<MTLTexture> private_texture = [d newTextureWithDescriptor:td];
  if (!private_texture) {
    e = "private guest texture allocation failed";
    return nil;
  }
  if (active_submission) {
    id<MTLBlitCommandEncoder> pre_blit = active_submission->EnsurePrePassUploadBlit(upload_queue);
    if (pre_blit) {
      [pre_blit copyFromTexture:shared_tex sourceSlice:0 sourceLevel:0
                      toTexture:private_texture destinationSlice:0 destinationLevel:0
                     sliceCount:1 levelCount:levels];
      timing::CountAllocation();
      if (timing::active) ++timing::active->counters.guest_texture_private_uploads;
      return private_texture;
    }
  }
  auto command = BatchCommand(upload_queue);
  auto blit = [command blitCommandEncoder];
  if (!blit) {
    e = "private guest texture upload allocation failed";
    return nil;
  }
  blit.label = @"GuestTexture.UploadPrivate";
  [blit copyFromTexture:shared_tex sourceSlice:0 sourceLevel:0
              toTexture:private_texture destinationSlice:0 destinationLevel:0
              sliceCount:1 levelCount:levels];
  [blit endEncoding];
  timing::CountAllocation();
  if (timing::active) ++timing::active->counters.guest_texture_private_uploads;
  return private_texture;
}

id<MTLTexture> UpscaleR8UiTexture4x(id<MTLDevice> d, id<MTLCommandQueue> q,
                                     id<MTLTexture> src_tex, uint32_t levels,
                                     bool private_dst, std::string& e) {
  static std::mutex s_pso_mutex;
  static std::map<void*, id<MTLComputePipelineState>> s_pso_cache;
  id<MTLComputePipelineState> pso = nil;
  {
    std::lock_guard<std::mutex> lock(s_pso_mutex);
    auto it = s_pso_cache.find((__bridge void*)d);
    if (it != s_pso_cache.end()) {
      pso = it->second;
    } else {
      static NSString* const kUpscaleR8Source =
          @"#include <metal_stdlib>\n"
           "using namespace metal;\n"
           "inline float cr_weight(float t) {\n"
           "  const float a = -0.5f;\n"
           "  const float x = abs(t);\n"
           "  if (x < 1.0f) return ((a + 2.0f) * x - (a + 3.0f)) * x * x + 1.0f;\n"
           "  if (x < 2.0f) return ((a * x - 5.0f * a) * x + 8.0f * a) * x - 4.0f * a;\n"
           "  return 0.0f;\n"
           "}\n"
           "inline float sample_clamped(texture2d<float, access::read> tex, int2 coord, int2 dims) {\n"
           "  coord = clamp(coord, int2(0), dims - 1);\n"
           "  return tex.read(uint2(coord), 0).r;\n"
           "}\n"
           "kernel void upscale_r8_4x(\n"
           "    texture2d<float, access::read> src [[texture(0)]],\n"
           "    texture2d<float, access::write> dst [[texture(1)]],\n"
           "    uint2 gid [[thread_position_in_grid]]) {\n"
           "  const int2 dst_dims(int(dst.get_width()), int(dst.get_height()));\n"
           "  if (int(gid.x) >= dst_dims.x || int(gid.y) >= dst_dims.y) return;\n"
           "  const int2 src_dims(int(src.get_width()), int(src.get_height()));\n"
           "  const float2 p = (float2(gid) + 0.5f) * 0.25f - 0.5f;\n"
           "  const int2 base_i = int2(floor(p));\n"
           "  const float2 f = p - float2(base_i);\n"
           "  float c = 0.0f;\n"
           "  for (int dy = -1; dy <= 2; ++dy) {\n"
           "    const float wy = cr_weight(f.y - float(dy));\n"
           "    for (int dx = -1; dx <= 2; ++dx) {\n"
           "      const float wx = cr_weight(f.x - float(dx));\n"
           "      c += sample_clamped(src, base_i + int2(dx, dy), src_dims) * (wx * wy);\n"
           "    }\n"
           "  }\n"
           "  const float s00 = sample_clamped(src, base_i + int2(0, 0), src_dims);\n"
           "  const float s10 = sample_clamped(src, base_i + int2(1, 0), src_dims);\n"
           "  const float s01 = sample_clamped(src, base_i + int2(0, 1), src_dims);\n"
           "  const float s11 = sample_clamped(src, base_i + int2(1, 1), src_dims);\n"
           "  const float min2 = min(min(s00, s10), min(s01, s11));\n"
           "  const float max2 = max(max(s00, s10), max(s01, s11));\n"
           "  c = clamp(c, min2, max2);\n"
           "  const float span = max2 - min2;\n"
           "  if (span > 0.08f) {\n"
           "    const float u = clamp((c - min2) / span, 0.0f, 1.0f);\n"
           "    const float sharp_u = clamp((u - 0.5f) * 1.85f + 0.5f, 0.0f, 1.0f);\n"
           "    const float weight = 0.78f * smoothstep(0.08f, 0.30f, span);\n"
           "    c = min2 + mix(u, sharp_u, weight) * span;\n"
           "  }\n"
           "  dst.write(float4(c, 0.0f, 0.0f, 1.0f), gid);\n"
           "}\n";
      NSError* err = nil;
      id<MTLLibrary> lib = [d newLibraryWithSource:kUpscaleR8Source options:nil error:&err];
      id<MTLFunction> fn = lib ? [lib newFunctionWithName:@"upscale_r8_4x"] : nil;
      pso = fn ? [d newComputePipelineStateWithFunction:fn error:&err] : nil;
      if (!pso) {
        e = err && err.localizedDescription
                ? std::string("R8 upscale shader failed: ") + err.localizedDescription.UTF8String
                : "R8 upscale shader compilation failed";
        return nil;
      }
      s_pso_cache[(__bridge void*)d] = pso;
    }
  }
  const uint32_t dst_w = uint32_t(src_tex.width) * 4u;
  const uint32_t dst_h = uint32_t(src_tex.height) * 4u;
  auto td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR8Unorm
                                                               width:dst_w
                                                              height:dst_h
                                                           mipmapped:levels > 1];
  td.mipmapLevelCount = levels;
  td.storageMode = private_dst ? MTLStorageModePrivate : MTLStorageModeShared;
  td.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite | MTLTextureUsagePixelFormatView;
  id<MTLTexture> dst = [d newTextureWithDescriptor:td];
  if (!dst) {
    e = "R8 4x upscale texture allocation failed";
    return nil;
  }
  auto cmd = BatchCommand(q);
  auto comp = cmd ? [cmd computeCommandEncoder] : nil;
  if (!comp) {
    e = "R8 4x upscale compute encoder failed";
    return nil;
  }
  comp.label = @"GuestTexture.UpscaleR8_4x";
  [comp setComputePipelineState:pso];
  [comp setTexture:src_tex atIndex:0];
  [comp setTexture:dst atIndex:1];
  [comp dispatchThreadgroups:MTLSizeMake((dst_w + 15u) / 16u, (dst_h + 15u) / 16u, 1)
       threadsPerThreadgroup:MTLSizeMake(16u, 16u, 1)];
  [comp endEncoding];
  if (levels > 1) {
    auto blit = [cmd blitCommandEncoder];
    if (!blit) {
      e = "R8 4x upscale mipmap blit encoder failed";
      return nil;
    }
    blit.label = @"GuestTexture.UpscaleR8_Mips";
    [blit generateMipmapsForTexture:dst];
    [blit endEncoding];
  }
  if (!FinishBatchCommand(cmd, e, active_submission != nullptr)) {
    return nil;
  }
  return dst;
}

bool TryUpgradeCachedEntryToHd(id<MTLDevice> d, id<MTLCommandQueue> upload_queue,
                               CachedGuestTex& entry, std::string& e) {
  ReadyHdTexture ready;
  if (!GetHdPackAsyncLoader().TryPopReady(entry.hd_hash, d, ready)) {
    return true;
  }
  id<MTLTexture> upgraded = ready.texture;
  timing::CountAllocation();
  if (upload_queue) {
    upgraded = UploadTextureToPrivate(d, upload_queue, ready.texture, ready.levels, e);
    if (!upgraded) return false;
  }
  RemoveTextureViews(entry.texture);
  entry.texture = upgraded;
  entry.levels = ready.levels;
  entry.hd_replaced = true;
  entry.hd_from_extra = ready.from_extra;
  s_tex_cache_epoch.fetch_add(1, std::memory_order_relaxed);
  if (entry.is_dxt) {
    s_dxt_cache_epoch.fetch_add(1, std::memory_order_relaxed);
  }
  if (UpscaleAuditState::Enabled()) {
    auto& audit = UpscaleAuditState::Get();
    if (ready.from_extra) {
      audit.hd_extra_hits.fetch_add(1, std::memory_order_relaxed);
      std::lock_guard<std::mutex> alock(audit.mutex);
      audit.extra_hits_info[FormatHash16(entry.hd_hash)] = {
          0, 0, 0, uint32_t(upgraded.width), uint32_t(upgraded.height), ready.levels};
    } else {
      audit.hd_primary_hits.fetch_add(1, std::memory_order_relaxed);
    }
  }
  RegisterHdTextureSummaryOnce();
  const uint64_t count = s_hd_textures_replaced.fetch_add(1, std::memory_order_relaxed) + 1;
  if (count == 1) {
    const std::string& pack_dir = GetNativeMetalSettings().texture_pack_dir.Get();
    const std::string& extra_pack_dir = GetNativeMetalSettings().texture_extra_pack_dir.Get();
    std::fprintf(stderr, "[native_metal] HD texture pack active: %s%s%s\n",
                 pack_dir.empty() ? "(none)" : pack_dir.c_str(),
                 extra_pack_dir.empty() ? "" : " + extra: ",
                 extra_pack_dir.empty() ? "" : extra_pack_dir.c_str());
  }
  return true;
}

}  // namespace

bool GuestTexture(id<MTLDevice> d,const uint8_t* memory,const x::TextureFetch& fetch,
    const std::vector<ResolvedTexture>& /*resolved*/,const std::filesystem::path& dir,__strong id<MTLTexture>& out,
    uint32_t& levels,nlohmann::json& evidence,std::string& e,bool debug_evidence,
    id<MTLCommandQueue> upload_queue = nil,id<MTLCommandQueue> compute_queue = nil,
    bool upscale_r8 = false,bool* out_hd_replaced = nullptr){
 namespace tu=x;
 const bool dxt1=fetch.format==x::TextureFormat::k_DXT1;
 const bool dxt4_5=fetch.format==x::TextureFormat::k_DXT4_5;
 const bool rgba8=fetch.format==x::TextureFormat::k_8_8_8_8;
 const bool d24s8=fetch.format==x::TextureFormat::k_24_8;
 const bool d24fs8=fetch.format==x::TextureFormat::k_24_8_FLOAT;
 const bool r8=fetch.format==x::TextureFormat::k_8;
 if(!dxt1&&!dxt4_5&&!rgba8&&!d24s8&&!d24fs8&&!r8){e="guest texture format unsupported";return false;}
 if((dxt1||dxt4_5)&&!d.supportsBCTextureCompression){e="device lacks BC texture compression for guest DXT";return false;}

 const MTLPixelFormat host=r8?MTLPixelFormatR8Unorm:((d24s8||d24fs8)?MTLPixelFormatR32Float:(rgba8?MTLPixelFormatRGBA8Unorm:(dxt1?MTLPixelFormatBC1_RGBA:MTLPixelFormatBC3_RGBA)));
 auto* fmt=x::FormatInfo::Get(fetch.format);
 if(!fmt){e="Format info missing";return false;}
 const uint32_t kBlock=fmt->GetBytesPerBlock();
 const uint32_t kLog2=r8?0:((d24s8||d24fs8)?2:(rgba8?2:(dxt1?3:4)));
 if(dxt1&&kBlock!=8u){e="SDK DXT block size mismatch";return false;}
 if(dxt4_5&&kBlock!=16u){e="SDK DXT block size mismatch";return false;}
 if((rgba8||d24s8||d24fs8)&&kBlock!=4u){e="32-bit block size mismatch";return false;}
 if(r8&&kBlock!=1u){e="8-bit block size mismatch";return false;}

 uint32_t wm1,hm1,dm1,base_page,mip_page,mip_min,mip_max;
 tu::GetSubresourcesFromFetchConstant(fetch,&wm1,&hm1,&dm1,&base_page,&mip_page,&mip_min,&mip_max);
 const uint32_t w=wm1+1,h=hm1+1;
 if(dm1||!base_page||mip_min!=0){e="guest texture without base level / array unsupported";return false;}
 auto layout=tu::GetGuestTextureLayout(fetch.dimension,fetch.pitch,w,h,1,fetch.tiled,fetch.format,fetch.packed_mips,true,mip_max);
 levels=mip_max+1;

 const uint64_t base_origin=uint64_t(base_page)<<12;
 const uint32_t base_extent = layout.base.level_data_extent_bytes;
 const uint64_t mip_origin = uint64_t(mip_page) << 12;
 const uint32_t mip_extent = layout.mips_total_extent_bytes;
 if(!layout.base.row_pitch_bytes||base_origin+layout.base.level_data_extent_bytes>(512ull<<20)){
   e="guest texture base level outside guest physical memory";return false;
 }
 if (mip_max && (!mip_page || !mip_extent || mip_origin + mip_extent > (512ull << 20))) {
   e="guest texture mip levels outside guest physical memory";return false;
 }
 if(active_submission){
   if(!active_submission->EnsureGuestMemoryReady(base_origin,base_extent,e))return false;
   if(mip_extent && !active_submission->EnsureGuestMemoryReady(mip_origin,mip_extent,e))return false;
 }

  if (!r8 && !HasGuestMemoryOwnership(uint32_t(base_origin), layout.base.level_data_extent_bytes)) {
    bool has_nonzero = false;
    const uint64_t* words = reinterpret_cast<const uint64_t*>(memory + base_origin);
    const size_t word_count = layout.base.level_data_extent_bytes / 8;
    for (size_t i = 0; i < word_count; ++i) {
      if (words[i] != 0) { has_nonzero = true; break; }
    }
    if (!has_nonzero) {
      const uint8_t* tail = memory + base_origin + word_count * 8;
      for (size_t i = 0; i < (layout.base.level_data_extent_bytes % 8); ++i) {
        if (tail[i] != 0) { has_nonzero = true; break; }
      }
    }
    if (has_nonzero || !debug_evidence) {
      RegisterGuestMemoryRange(uint32_t(base_origin), layout.base.level_data_extent_bytes);
    } else {
      char addrbuf[16]; std::snprintf(addrbuf, sizeof(addrbuf), "0x%08x", uint32_t(base_origin));
      e = std::string("unresolved texture: address ") + addrbuf + " has unknown ownership (no matching resolve or verified guest initialization)";
      return false;
    }
  } else if (r8) {
    RegisterGuestMemoryRange(uint32_t(base_origin), layout.base.level_data_extent_bytes);
  }

 const uint64_t session = active_submission ? active_submission->texture_cache_session : 0;
 const uint64_t current_batch = active_submission ? active_submission->batch_id : 0;
 TexKey tkey{(__bridge void*)d, memory, fetch.base_address, fetch.mip_address, fetch.size_2d.width, fetch.size_2d.height,
             uint32_t(fetch.pitch), uint32_t(fetch.format), uint32_t(fetch.endianness),
             uint32_t(fetch.dimension), uint8_t(fetch.tiled), uint8_t(fetch.packed_mips),
             uint8_t(fetch.mip_min_level), uint8_t(fetch.mip_max_level), upload_queue != nil,
             (r8 && upscale_r8 && GetNativeMetalSettings().r8_upscale.Get() && !debug_evidence)};

 std::unique_lock<std::mutex> lock(s_tex_cache_mutex);
 auto it = s_tex_cache.find(tkey);
 if (it != s_tex_cache.end() && !debug_evidence && session && it->second.session == session) {
   if (it->second.watch_covers_writes || it->second.last_verified_batch == current_batch) {
     if (!it->second.hd_replaced && it->second.hd_hash != 0 &&
         GetHdPackAsyncLoader().HasReady()) {
       if (!TryUpgradeCachedEntryToHd(d, upload_queue, it->second, e)) {
         return false;
       }
     }
     it->second.last_use = ++s_texture_access;
     timing::CountTextureVerificationHit();
     timing::CountTextureHit();
     timing::RecordTextureIdentity(uint32_t(fetch.base_address << 12), uint32_t(fetch.format), w, h);
     if (out_hd_replaced) *out_hd_replaced = it->second.hd_replaced;
     out = it->second.texture;
     levels = it->second.levels;
     return true;
   }
 }

 bool watch_covers_writes = false;
 const auto* arm_watch = active_submission ? active_submission->texture_write_watch : nullptr;
 const bool needs_watch = it == s_tex_cache.end() || it->second.session != session ||
                          it->second.last_verified_batch == UINT64_MAX;
 if (!debug_evidence && needs_watch && arm_watch && *arm_watch) {
   lock.unlock();
   (*arm_watch)(uint32_t(base_origin), base_extent);
   if (mip_extent) (*arm_watch)(uint32_t(mip_origin), mip_extent);
   const bool is_dxt = (fetch.format == x::TextureFormat::k_DXT1 || fetch.format == x::TextureFormat::k_DXT4_5);
   const auto& coverage = active_submission->texture_write_coverage;
   watch_covers_writes = (is_dxt && GetNativeMetalSettings().trust_dxt_write_watch.Get()) ||
                         (coverage && coverage(uint32_t(base_origin), base_extent) &&
                          (!mip_extent || coverage(uint32_t(mip_origin), mip_extent)));
   lock.lock();
   it = s_tex_cache.find(tkey);
 }

 // Memory hash over all audited mip levels using streaming XXH3
 uint64_t total_hashed_bytes = 0;
 uint64_t mem_hash = 0;
 {
   timing::Scope hash_scope(timing::TextureHash);
   mem_hash = HashGuestTextureFootprint(memory, base_page, mip_page, mip_max, layout, total_hashed_bytes);
   timing::CountTextureHash(total_hashed_bytes);
 }

 if (it != s_tex_cache.end() && it->second.mem_hash == mem_hash && !debug_evidence &&
     (!upload_queue || it->second.session == session)) {
   if (!it->second.hd_replaced && it->second.hd_hash != 0 &&
       GetHdPackAsyncLoader().HasReady()) {
     if (!TryUpgradeCachedEntryToHd(d, upload_queue, it->second, e)) {
       return false;
     }
   }
   it->second.last_verified_batch = current_batch;
   it->second.session = session;
   it->second.last_use = ++s_texture_access;
   it->second.watch_covers_writes = watch_covers_writes;
   timing::CountTextureHit();
   timing::RecordTextureIdentity(uint32_t(fetch.base_address << 12), uint32_t(fetch.format), w, h);
   if (out_hd_replaced) *out_hd_replaced = it->second.hd_replaced;
   out = it->second.texture;
   levels = it->second.levels;
   return true;
 }

 timing::TextureResourceStat conversion{};
 conversion.address=uint32_t(base_origin);conversion.mip_address=mip_page<<12;
 conversion.format=uint32_t(fetch.format);conversion.width=w;conversion.height=h;
 conversion.pitch=uint32_t(fetch.pitch)<<5;conversion.endian=uint32_t(fetch.endianness);conversion.tiled=fetch.tiled;
 conversion.hash_changed=it==s_tex_cache.end() || it->second.mem_hash!=mem_hash;
 conversion.calls=1;conversion.hashed_bytes=total_hashed_bytes;
 timing::RecordTextureIdentity(uint32_t(fetch.base_address << 12), uint32_t(fetch.format), w, h);
 // Already encoded draws can still read the old texture.
 const std::string& dump_dir = GetNativeMetalSettings().texture_dump_dir.Get();
 const std::string& pack_dir = GetNativeMetalSettings().texture_pack_dir.Get();
 const std::string& extra_pack_dir = GetNativeMetalSettings().texture_extra_pack_dir.Get();
 const bool min_size_ok =
     (w >= 32 && h >= 32) ||
     (w >= 8 && h >= 8 && (!extra_pack_dir.empty() || !dump_dir.empty()));
 const bool hd_eligible = !debug_evidence &&
                          (!dump_dir.empty() || !pack_dir.empty() || !extra_pack_dir.empty()) &&
                          (dxt1 || dxt4_5 || rgba8) &&
                          fetch.dimension == x::DataDimension::k2DOrStacked &&
                          !fetch.stacked &&
                          min_size_ok;
 auto td=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:host width:w height:h mipmapped:levels>1];
 td.mipmapLevelCount=levels;td.storageMode=MTLStorageModeShared;td.usage=MTLTextureUsageShaderRead|MTLTextureUsagePixelFormatView;
 out=nil;
 uint64_t hd_content_hash = 0;
 bool hd_replaced = false;
 bool hd_from_extra = false;

 const uint32_t bw=fmt->block_width;
 const uint32_t bh=fmt->block_height;
 nlohmann::json level_json;std::vector<uint8_t> all;
 for(uint32_t level=0;level<levels;++level){
  const bool in_tail=level>=layout.packed_level;const uint32_t stored=in_tail?layout.packed_level:level;
  const bool from_base=level==0;
  const auto& L=from_base?layout.base:layout.mips[stored];
  const uint64_t origin=(uint64_t(from_base?base_page:mip_page)<<12)+(from_base?0:layout.mip_offsets_bytes[stored]);
  uint32_t ox=0,oy=0,oz=0;if(in_tail)tu::GetPackedMipOffset(w,h,1,fetch.format,level,ox,oy,oz);
  const uint32_t lw=std::max(w>>level,1u),lh=std::max(h>>level,1u);
  const uint32_t bx=(lw+bw-1)/bw,by=(lh+bh-1)/bh;
  const uint32_t pitch_blocks=L.row_pitch_bytes/kBlock;
  const bool depth_only = (d24s8 || d24fs8) && GetNativeMetalSettings().memory_optimizations.Get();
  std::vector<uint8_t> linear(depth_only ? 0 : size_t(bx)*by*kBlock);
  std::vector<float> linear_floats((d24s8||d24fs8)?size_t(bx)*by:0);
  uint32_t zero_blocks=0;
  {
    timing::Scope decode_scope(timing::TextureDecode);
    for(uint32_t y=0;y<by;++y)for(uint32_t xb=0;xb<bx;++xb){
     uint64_t off=fetch.tiled?uint64_t(uint32_t(tu::GetTiledOffset2D(int32_t(xb+ox),int32_t(y+oy),pitch_blocks,kLog2))):uint64_t(y+oy)*L.row_pitch_bytes+uint64_t(xb+ox)*kBlock;
     if(off+kBlock>L.level_data_extent_bytes||uint64_t(origin)+off+kBlock>(512ull<<20)){e="guest texture block outside its level extent";return false;}
     if (d24s8 || d24fs8) {
       uint32_t val = 0;
       x::CopySwapBlock(fetch.endianness, &val, memory + origin + off, 4);
       uint32_t z24 = val >> 8;
       float z = d24s8 ? DepthUnorm24ToFloat(z24) : DepthFloat24ToFloat(z24);
       linear_floats[size_t(y)*bx+xb] = z;
       if (debug_evidence && val == 0) ++zero_blocks;
     } else {
       uint8_t* dst=linear.data()+(size_t(y)*bx+xb)*kBlock;
       x::CopySwapBlock(fetch.endianness,dst,memory+origin+off,kBlock);
       if (debug_evidence) {
         bool zero=true;for(uint32_t i=0;i<kBlock;++i)zero&=dst[i]==0;zero_blocks+=zero;
       }
     }
    }
    const uint64_t bytes=(d24s8 || d24fs8)?linear_floats.size()*sizeof(float):linear.size();
    conversion.decoded_bytes+=bytes;conversion.uploaded_bytes+=bytes;
    timing::CountTextureDecode(bytes);
  }
  if (level == 0 && hd_eligible) {
    const uint64_t content_hash =
        HashGuestTextureContentFnv1a(w, h, uint32_t(fetch.format), linear.data(), linear.size());
    hd_content_hash = content_hash;
    const std::string hash_hex = FormatHash16(content_hash);
    if (!dump_dir.empty()) {
      bool should_dump = false;
      {
        std::lock_guard<std::mutex> hlock(s_hd_hook_mutex);
        should_dump = s_hd_dumped_hashes.insert(content_hash).second;
      }
      if (should_dump) {
        const std::filesystem::path png_path = std::filesystem::path(dump_dir) / (hash_hex + ".png");
        std::error_code ec;
        if (!std::filesystem::exists(png_path, ec)) {
          auto rgba = DecodeMip0ToRgba8(linear, w, h, dxt1, dxt4_5);
          if (WriteRgba8Png(png_path, rgba.data(), w, h)) {
            RegisterHdTextureSummaryOnce();
            const uint64_t count = s_hd_textures_dumped.fetch_add(1, std::memory_order_relaxed) + 1;
            if (count == 1) {
              std::fprintf(stderr, "[native_metal] texture dump active: %s\n", dump_dir.c_str());
            }
          }
        }
      }
    }
    if (!pack_dir.empty() || !extra_pack_dir.empty()) {
      auto& loader = GetHdPackAsyncLoader();
      loader.SetPackDirs(pack_dir, extra_pack_dir);
      const std::filesystem::path dds_path =
          pack_dir.empty() ? std::filesystem::path{} : std::filesystem::path(pack_dir) / (hash_hex + ".dds");
      const std::filesystem::path extra_dds_path =
          extra_pack_dir.empty() ? std::filesystem::path{}
                                 : std::filesystem::path(extra_pack_dir) / (hash_hex + ".dds");
      ReadyHdTexture ready;
      const bool got_hd = GetNativeMetalSettings().hd_pack_sync.Get()
                              ? loader.TryLoadSync(content_hash, dds_path, extra_dds_path, d, ready)
                              : loader.TryPopReady(content_hash, d, ready);
      if (got_hd) {
        out = ready.texture;
        levels = ready.levels;
        hd_replaced = true;
        hd_from_extra = ready.from_extra;
        timing::CountAllocation();
        if (UpscaleAuditState::Enabled()) {
          auto& audit = UpscaleAuditState::Get();
          if (ready.from_extra) {
            audit.hd_extra_hits.fetch_add(1, std::memory_order_relaxed);
            std::lock_guard<std::mutex> alock(audit.mutex);
            audit.extra_hits_info[hash_hex] = {
                w, h, uint32_t(fetch.format), uint32_t(out.width), uint32_t(out.height), levels};
          } else {
            audit.hd_primary_hits.fetch_add(1, std::memory_order_relaxed);
          }
        }
        RegisterHdTextureSummaryOnce();
        const uint64_t count = s_hd_textures_replaced.fetch_add(1, std::memory_order_relaxed) + 1;
        if (count == 1) {
          std::fprintf(stderr, "[native_metal] HD texture pack active: %s%s%s\n",
                       pack_dir.empty() ? "(none)" : pack_dir.c_str(),
                       extra_pack_dir.empty() ? "" : " + extra: ",
                       extra_pack_dir.empty() ? "" : extra_pack_dir.c_str());
        }
        break;
      }
      if (!GetNativeMetalSettings().hd_pack_sync.Get()) {
        loader.EnqueueIfNeeded(content_hash, dds_path, extra_dds_path, d, /*want_srgb=*/false);
      }
      if (UpscaleAuditState::Enabled()) {
        auto& audit = UpscaleAuditState::Get();
        if (GetNativeMetalSettings().hd_pack_sync.Get() || loader.IsKnownMissing(content_hash)) {
          audit.hd_hash_misses.fetch_add(1, std::memory_order_relaxed);
          std::lock_guard<std::mutex> alock(audit.mutex);
          if (audit.missed_hashes_info.size() < UpscaleAuditState::kMaxUniqueMissedHashes) {
            audit.missed_hashes_info.emplace(hash_hex, UpscaleAuditState::HashTextureInfo{
                                                           w, h, uint32_t(fetch.format), w, h, levels});
          }
        } else {
          audit.hd_async_pending.fetch_add(1, std::memory_order_relaxed);
        }
      }
    }
    if (!out && !debug_evidence && hd_eligible && GetNativeMetalSettings().debug_unreplaced_magenta.Get()) {
      auto mtd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                                                   width:w
                                                                  height:h
                                                               mipmapped:(levels > 1)];
      mtd.mipmapLevelCount = levels;
      mtd.storageMode = MTLStorageModeShared;
      mtd.usage = MTLTextureUsageShaderRead | MTLTextureUsagePixelFormatView;
      out = [d newTextureWithDescriptor:mtd];
      if (!out) { e = "debug magenta texture allocation failed"; return false; }
      timing::CountAllocation();
      for (uint32_t m = 0; m < levels; ++m) {
        const uint32_t lw = std::max(w >> m, 1u);
        const uint32_t lh = std::max(h >> m, 1u);
        std::vector<uint32_t> mag(size_t(lw) * lh, 0xFFFF00FFu);
        [out replaceRegion:MTLRegionMake2D(0, 0, lw, lh)
               mipmapLevel:m
                 withBytes:mag.data()
               bytesPerRow:lw * 4u];
      }
      break;
    }
  }
  if (!out) {
    out = [d newTextureWithDescriptor:td];
    if (!out) { e = "guest texture allocation failed"; return false; }
    timing::CountAllocation();
  }
  if(debug_evidence){std::ofstream raw(dir/("guest-texture-raw-level"+std::to_string(level)+".bin"),std::ios::binary);
  raw.write(reinterpret_cast<const char*>(memory+origin),L.level_data_extent_bytes);raw.close();
  if(!raw){e="guest texture raw evidence write failed";return false;}}
  {
    timing::Scope upload_scope(timing::TextureUpload);
    if (d24s8 || d24fs8) {
      [out replaceRegion:MTLRegionMake2D(0,0,lw,lh) mipmapLevel:level withBytes:linear_floats.data() bytesPerRow:bx*sizeof(float)];
    } else {
      [out replaceRegion:MTLRegionMake2D(0,0,lw,lh) mipmapLevel:level withBytes:linear.data() bytesPerRow:bx*kBlock];
    }
    if (r8) {
      timing::CountR8(linear.size(), linear.size());
    } else {
      timing::CountTextureUpload((d24s8 || d24fs8) ? linear_floats.size() * sizeof(float) : linear.size());
    }
  }
  if(debug_evidence){
    if (!d24s8 && !d24fs8) all.insert(all.end(),linear.begin(),linear.end());
    level_json.push_back({{"level",level},{"width",lw},{"height",lh},{"guest_origin",origin},{"packed_tail",in_tail},{"packed_offset_blocks",{ox,oy}},{"row_pitch_blocks",pitch_blocks},{"blocks",bx*by},{"all_zero_blocks",zero_blocks}});}
 }
 const std::string file_name=r8?"guest-texture.r8":((d24s8||d24fs8)?"guest-texture.r32f":(rgba8?"guest-texture.rgba8":(dxt1?"guest-texture.bc1":"guest-texture.bc3")));
 if(debug_evidence&&!d24s8&&!d24fs8){std::ofstream linear_file(dir/file_name,std::ios::binary);
 linear_file.write(reinterpret_cast<const char*>(all.data()),all.size());linear_file.close();
 if(!linear_file){e="guest texture linear evidence write failed";return false;}}
 if(debug_evidence)evidence={{"source","guest physical memory; CPU write provenance unverified"},
  {"guest_format",r8?"k_8":((d24s8||d24fs8)?(d24s8?"k_24_8":"k_24_8_FLOAT"):(rgba8?"k_8_8_8_8":(dxt1?"k_DXT1":"k_DXT4_5")))},
  {"host_format",r8?"R8_UNORM":((d24s8||d24fs8)?"R32_FLOAT":(rgba8?"RGBA8_UNORM":(dxt1?"BC1_RGBA":"BC3_RGBA")))},
  {"endian",uint32_t(fetch.endianness)},{"tiled",bool(fetch.tiled)},{"base_page",base_page},{"mip_page",mip_page},{"packed_mips",bool(fetch.packed_mips)},
  {"packed_level",layout.packed_level},{"mip_max_level",mip_max},{"levels",level_json},{"file",file_name},
  {"cpu_write_provenance_verified",true}};
 const bool should_upscale_r8 = !debug_evidence && r8 && upscale_r8 &&
                                GetNativeMetalSettings().r8_upscale.Get() &&
                                compute_queue != nil &&
                                w >= 8 && h >= 8 && w <= 2048 && h <= 2048;
 if (should_upscale_r8) {
   id<MTLTexture> upscaled = UpscaleR8UiTexture4x(
       d, compute_queue, out, levels, /*private_dst=*/(upload_queue != nil), e);
   if (!upscaled) return false;
   out = upscaled;
   timing::CountAllocation();
   if (UpscaleAuditState::Enabled()) {
     UpscaleAuditState::Get().r8_upscaled_hits.fetch_add(1, std::memory_order_relaxed);
   }
 } else {
   if (r8 && UpscaleAuditState::Enabled()) {
     UpscaleAuditState::Get().r8_skipped_hits.fetch_add(1, std::memory_order_relaxed);
   }
   if (upload_queue) {
     id<MTLTexture> private_texture = UploadTextureToPrivate(d, upload_queue, out, levels, e);
     if (!private_texture) return false;
     out = private_texture;
   }
 }
  const bool is_dxt = (fetch.format == x::TextureFormat::k_DXT1 ||
                       fetch.format == x::TextureFormat::k_DXT4_5);
  if (it != s_tex_cache.end()) {
    RemoveTextureViews(it->second.texture);
    s_tex_cache_epoch.fetch_add(1, std::memory_order_relaxed);
    if (is_dxt || it->second.is_dxt) {
      s_dxt_cache_epoch.fetch_add(1, std::memory_order_relaxed);
    }
  } else if (s_tex_cache.size() >= 4096) {
    const auto oldest = std::min_element(s_tex_cache.begin(), s_tex_cache.end(),
        [](const auto& a, const auto& b) { return a.second.last_use < b.second.last_use; });
    RemoveTextureViews(oldest->second.texture);
    const bool oldest_was_dxt = oldest->second.is_dxt;
    s_tex_cache.erase(oldest);
    s_tex_cache_epoch.fetch_add(1, std::memory_order_relaxed);
    if (is_dxt || oldest_was_dxt) {
      s_dxt_cache_epoch.fetch_add(1, std::memory_order_relaxed);
    }
  }
  s_tex_cache.insert_or_assign(tkey, CachedGuestTex{
      out, levels, mem_hash, current_batch, session, ++s_texture_access,
      uint32_t(base_origin), base_extent, uint32_t(mip_origin), mip_extent,
      watch_covers_writes, hd_content_hash, hd_replaced, hd_from_extra, is_dxt});
  if (out_hd_replaced) *out_hd_replaced = hd_replaced;
  MarkTexCachePages(uint32_t(base_origin), base_extent);
  if (mip_extent) MarkTexCachePages(uint32_t(mip_origin), mip_extent);
 timing::RecordTextureResourceEvent(conversion);
 return true;
}
bool Op(x::BlendOp o,MTLBlendOperation& out,std::string& e){switch(o){case x::BlendOp::kAdd:out=MTLBlendOperationAdd;return true;case x::BlendOp::kSubtract:out=MTLBlendOperationSubtract;return true;case x::BlendOp::kMin:out=MTLBlendOperationMin;return true;case x::BlendOp::kMax:out=MTLBlendOperationMax;return true;case x::BlendOp::kRevSubtract:out=MTLBlendOperationReverseSubtract;return true;default:e="blend op unsupported";return false;}}
namespace {
struct PipelineKey {
  void* device;
  uint64_t vh, vmod, ph, pmod;
  uint32_t color_fmt, write_mask, blend_val, depth_fmt, sample_count, render_scale;
  uint32_t flags;
  uint32_t padding = 0;
  recipes::Pipeline Recipe() const {
    return {vh,        vmod,      ph,           pmod,         color_fmt, write_mask,
            blend_val, depth_fmt, sample_count, render_scale, flags & ~(1u << 16)};
  }
  bool operator==(const PipelineKey& o) const noexcept {
    return std::memcmp(this, &o, sizeof(PipelineKey)) == 0;
  }
};
static_assert(std::has_unique_object_representations_v<PipelineKey>);
struct PipelineKeyHash {
  size_t operator()(const PipelineKey& k) const noexcept {
    static_assert(sizeof(PipelineKey) % sizeof(uint64_t) == 0);
    const uint64_t* w = reinterpret_cast<const uint64_t*>(&k);
    uint64_t h = 0xcbf29ce484222325ULL;
    for (size_t i = 0; i < sizeof(PipelineKey) / sizeof(uint64_t); ++i) {
      h ^= w[i] + 0x9e3779b97f4a7c15ULL;
      h *= 0x100000001b3ULL;
    }
    return static_cast<size_t>(h);
  }
};
static std::unordered_map<PipelineKey, id<MTLRenderPipelineState>, PipelineKeyHash> s_pipeline_cache;
static std::mutex s_pso_mutex;

// Returned states are owned by the process-lifetime cache.
const void* GetGuestPipeline(id<MTLDevice> d, const PipelineKey& pso_key,
                                            const TranslatedPair& shaders, std::string& e) {
  struct LocalPsoSlot {
    size_t hash = 0;
    PipelineKey key{};
    void* ptr = nullptr;
  };
  static thread_local std::array<LocalPsoSlot, 256> s_tls_pso{};
  static thread_local std::array<size_t, 4> s_recent{{0, 0, 0, 0}};
  static thread_local size_t s_recent_next = 0;
  for (const size_t slot : s_recent) {
    const auto& recent = s_tls_pso[slot & 255];
    if (recent.ptr && recent.key == pso_key) return recent.ptr;
  }
  const size_t pso_hash = PipelineKeyHash{}(pso_key);
  auto& tls_slot = s_tls_pso[pso_hash & 255];
  if (tls_slot.ptr && tls_slot.hash == pso_hash && tls_slot.key == pso_key) {
    s_recent[s_recent_next & 3] = pso_hash & 255;
    ++s_recent_next;
    return tls_slot.ptr;
  } else {
    std::lock_guard<std::mutex> lock(s_pso_mutex);
    auto it = s_pipeline_cache.find(pso_key);
    if (it != s_pipeline_cache.end()) {
      tls_slot = {pso_hash, pso_key, (__bridge void*)it->second};
      s_recent[s_recent_next & 3] = pso_hash & 255;
      ++s_recent_next;
      return tls_slot.ptr;
    }
  }
  auto vf = FunctionFromMsl(d, shaders.vertex_msl, MTLFunctionTypeVertex, e);
  if (!vf) return nullptr;
  id<MTLFunction> pf = nil;
  if (pso_key.flags & 1) {
    pf = FunctionFromMsl(d, shaders.pixel_msl, MTLFunctionTypeFragment, e);
    if (!pf) return nullptr;
  }
  if (pso_key.flags & 8) {
    NSError* error = nil;
    auto lib = [d newLibraryWithSource:@"#include <metal_stdlib>\nusing namespace metal; fragment "
                                       @"float4 coverage_pixel(){return float4(1);}"
                               options:nil
                                 error:&error];
    if (!lib) {
      e = "coverage fragment compilation failed";
      return nullptr;
    }
    pf = [lib newFunctionWithName:@"coverage_pixel"];
  }
  auto pd = [MTLRenderPipelineDescriptor new];
  pd.vertexFunction = vf;
  if (GetNativeMetalSettings().capture_gameplay_frame.Get())
    pd.label = [NSString stringWithFormat:@"Guest VS %016llx PS %016llx",
                                          static_cast<unsigned long long>(pso_key.vh),
                                          static_cast<unsigned long long>(pso_key.ph)];
  if (pf) pd.fragmentFunction = pf;
  if (pso_key.color_fmt) {
    pd.colorAttachments[0].pixelFormat = MTLPixelFormat(pso_key.color_fmt);
    pd.colorAttachments[0].writeMask = MTLColorWriteMask(pso_key.write_mask);
    if (pso_key.flags & 2) {
      reg::RB_BLENDCONTROL blend{};
      blend.value = pso_key.blend_val;
      auto c = pd.colorAttachments[0];
      c.blendingEnabled = YES;
      c.sourceRGBBlendFactor = Factor(blend.color_srcblend, false, e);
      c.destinationRGBBlendFactor = Factor(blend.color_destblend, false, e);
      c.sourceAlphaBlendFactor = Factor(blend.alpha_srcblend, true, e);
      c.destinationAlphaBlendFactor = Factor(blend.alpha_destblend, true, e);
      MTLBlendOperation o;
      if (!Op(blend.color_comb_fcn, o, e)) return nullptr;
      c.rgbBlendOperation = o;
      if (!Op(blend.alpha_comb_fcn, o, e)) return nullptr;
      c.alphaBlendOperation = o;
      if (!e.empty()) return nullptr;
    }
  }
  if (pso_key.depth_fmt) {
    pd.depthAttachmentPixelFormat = MTLPixelFormat(pso_key.depth_fmt);
    pd.stencilAttachmentPixelFormat = MTLPixelFormat(pso_key.depth_fmt);
  }
  pd.rasterSampleCount = pso_key.sample_count;
  pd.alphaToCoverageEnabled = (pso_key.flags & 4) != 0;
  timing::Scope pipeline_timing(timing::PipelineCreate);
  NSError* n = nil;
  auto pipeline = PsoBinaryArchiveCache::Instance(shaders.is_msl).CreatePipeline(d, pd, pso_key.Recipe(), &n);
  pipeline_timing.Stop();
  if (!pipeline) {
    e = std::string("Metal pipeline creation error: ") +
        (n.localizedDescription.UTF8String ?: "unknown");
    return nullptr;
  }
  recipes::RecordPipeline(pso_key.Recipe());
  std::lock_guard<std::mutex> lock(s_pso_mutex);
  const auto entry = s_pipeline_cache.emplace(pso_key, pipeline).first;
  tls_slot = {pso_hash, pso_key, (__bridge void*)entry->second};
  return tls_slot.ptr;
}
}  // namespace

bool WarmupMetalFunctions(void* device, const TranslatedPair& shaders) {
  @autoreleasepool {
    id<MTLDevice> d = (__bridge id<MTLDevice>)device;
    std::string error;
    return FunctionFromMsl(d, shaders.vertex_msl, MTLFunctionTypeVertex, error) &&
           (!shaders.pixel_present ||
            FunctionFromMsl(d, shaders.pixel_msl, MTLFunctionTypeFragment, error));
  }
}

bool WarmupMetalPixelMsl(void* device, const std::string& pixel_msl) {
  @autoreleasepool {
    if (!device || pixel_msl.empty()) return false;
    std::string error;
    return FunctionFromMsl((__bridge id<MTLDevice>)device, pixel_msl, MTLFunctionTypeFragment, error) != nil;
  }
}

bool WarmupMetalPipeline(void* device, const recipes::Pipeline& recipe, const TranslatedPair& shaders) {
  @autoreleasepool {
    PipelineKey key{device,           recipe.vh,           recipe.vmod,         recipe.ph,
                    recipe.pmod,      recipe.color_fmt,    recipe.write_mask,   recipe.blend_val,
                    recipe.depth_fmt, recipe.sample_count, recipe.render_scale,
                    recipe.flags | (shaders.is_msl ? (1u << 16) : 0u)};
    std::string error;
    return GetGuestPipeline((__bridge id<MTLDevice>)device, key, shaders, error) != nullptr;
  }
}
namespace {
MTLCompareFunction MapCompareFunction(x::CompareFunction f) {
  switch (f) {
    case x::CompareFunction::kNever:
      return MTLCompareFunctionNever;
    case x::CompareFunction::kLess: return MTLCompareFunctionLess;
    case x::CompareFunction::kEqual: return MTLCompareFunctionEqual;
    case x::CompareFunction::kLessEqual: return MTLCompareFunctionLessEqual;
    case x::CompareFunction::kGreater: return MTLCompareFunctionGreater;
    case x::CompareFunction::kNotEqual: return MTLCompareFunctionNotEqual;
    case x::CompareFunction::kGreaterEqual: return MTLCompareFunctionGreaterEqual;
    case x::CompareFunction::kAlways: return MTLCompareFunctionAlways;
    default: return MTLCompareFunctionAlways;
  }
}
MTLStencilOperation MapStencilOp(x::StencilOp o) {
  switch(o) {
    case x::StencilOp::kKeep: return MTLStencilOperationKeep;
    case x::StencilOp::kZero: return MTLStencilOperationZero;
    case x::StencilOp::kReplace: return MTLStencilOperationReplace;
    case x::StencilOp::kIncrementClamp: return MTLStencilOperationIncrementClamp;
    case x::StencilOp::kDecrementClamp: return MTLStencilOperationDecrementClamp;
    case x::StencilOp::kInvert: return MTLStencilOperationInvert;
    case x::StencilOp::kIncrementWrap: return MTLStencilOperationIncrementWrap;
    case x::StencilOp::kDecrementWrap: return MTLStencilOperationDecrementWrap;
    default: return MTLStencilOperationKeep;
  }
}
const void* GetDepthStencilState(id<MTLDevice> d,const x::RegisterFile& regs,const reg::RB_DEPTHCONTROL& c,const reg::RB_STENCILREFMASK& masks) {
  auto masks_bf=regs.Get<reg::RB_STENCILREFMASK>(x::Register::RB_STENCILREFMASK_BF);
  using Key=std::tuple<void*,uint32_t,uint32_t,uint32_t,bool>;
  static std::unordered_map<Key,id<MTLDepthStencilState>,TupleHash> s_cache;
  static std::mutex s_mutex;
  Key key{(__bridge void*)d,c.value,masks.value,masks_bf.value,c.backface_enable!=0};
  const uint32_t dss_hash = c.value ^ masks.value ^ (masks_bf.value * 31u) ^ (c.backface_enable ? 0x9e3779b9u : 0);
  struct LocalDssSlot { uint32_t hash = 0; Key key{}; void* ptr = nullptr; };
  static thread_local std::array<LocalDssSlot, 64> s_tls_dss{};
  auto& dss_slot = s_tls_dss[dss_hash & 63];
  if (dss_slot.ptr && dss_slot.hash == dss_hash && dss_slot.key == key) {
    return dss_slot.ptr;
  }
  {
    std::lock_guard<std::mutex> lock(s_mutex);
    if (auto it=s_cache.find(key); it!=s_cache.end()) {
      dss_slot = {dss_hash, key, (__bridge void*)it->second};
      return dss_slot.ptr;
    }
  }
  auto makeDescriptor=[&](x::CompareFunction func,x::StencilOp sfail,x::StencilOp zfail,x::StencilOp zpass,uint32_t rmask,uint32_t wmask) {
    auto sd=[MTLStencilDescriptor new];
    sd.stencilCompareFunction=MapCompareFunction(func);
    sd.stencilFailureOperation=MapStencilOp(sfail);
    sd.depthFailureOperation=MapStencilOp(zfail);
    sd.depthStencilPassOperation=MapStencilOp(zpass);
    sd.readMask=rmask;sd.writeMask=wmask;
    return sd;
  };
  auto dd=[MTLDepthStencilDescriptor new];
  dd.depthCompareFunction=c.z_enable?MapCompareFunction(c.zfunc):MTLCompareFunctionAlways;
  dd.depthWriteEnabled=c.z_write_enable?YES:NO;
  // Metal enables stencil testing by the presence of these descriptors.
  // Disabled guest stencil must ignore its retained compare/op registers.
  if(c.stencil_enable){
    dd.frontFaceStencil=makeDescriptor(c.stencilfunc,c.stencilfail,c.stencilzfail,c.stencilzpass,masks.stencilmask,masks.stencilwritemask);
    dd.backFaceStencil=c.backface_enable?makeDescriptor(c.stencilfunc_bf,c.stencilfail_bf,c.stencilzfail_bf,c.stencilzpass_bf,masks_bf.stencilmask,masks_bf.stencilwritemask):dd.frontFaceStencil;
  }
  id<MTLDepthStencilState> state=[d newDepthStencilStateWithDescriptor:dd];
  if(state){
    std::lock_guard<std::mutex> lock(s_mutex);
    const auto entry = s_cache.emplace(key, state).first;
    dss_slot = {dss_hash, key, (__bridge void*)entry->second};
    return dss_slot.ptr;
  }
  return nullptr;
}
}  // namespace
struct IndexAllocation {
  __unsafe_unretained id<MTLBuffer> buffer = nil;
  size_t offset = 0;
  uint8_t* contents = nullptr;
  __strong id<MTLBuffer> owned_buffer = nil;
};

IndexAllocation AllocateIndexScratch(id<MTLDevice> d, size_t byte_count, std::string& error) {
  const size_t aligned_bytes = (std::max(byte_count, size_t(256)) + 255) & ~size_t(255);
  if (active_submission) {
    const size_t bank = active_submission->batch_id % SubmissionBatch::kFrames;
    auto& ring = active_submission->indices[bank];
    if (!ring) {
      ring = [d newBufferWithLength:SubmissionBatch::kIndexRingBytes options:MTLResourceStorageModeShared];
      timing::CountAllocation();
      if (!ring) { error = "batched index ring allocation failed"; return {}; }
      active_submission->indices_contents[bank] = static_cast<uint8_t*>(ring.contents);
      active_submission->indices_lengths[bank] = ring.length;
    }
    size_t start = (active_submission->index_offset + 255) & ~size_t(255);
    if (start + aligned_bytes <= active_submission->indices_lengths[bank]) {
      active_submission->index_offset = start + aligned_bytes;
      return {ring, start, active_submission->indices_contents[bank] + start, nil};
    }
    timing::CountScratchGrowth(aligned_bytes);
    timing::CountAllocation();
    auto overflow = [d newBufferWithLength:aligned_bytes options:MTLResourceStorageModeShared];
    if (!overflow) { error = "overflow index buffer allocation failed"; return {}; }
    return {overflow, 0, static_cast<uint8_t*>(overflow.contents), overflow};
  }
  static __strong id<MTLBuffer> s_standalone_index_ring = nil;
  static size_t s_standalone_index_offset = 0;
  if (!s_standalone_index_ring) {
    s_standalone_index_ring = [d newBufferWithLength:SubmissionBatch::kIndexRingBytes options:MTLResourceStorageModeShared];
    timing::CountAllocation();
  }
  size_t start = (s_standalone_index_offset + 255) & ~size_t(255);
  if (start + aligned_bytes <= s_standalone_index_ring.length) {
    s_standalone_index_offset = start + aligned_bytes;
    return {s_standalone_index_ring, start, static_cast<uint8_t*>(s_standalone_index_ring.contents) + start, nil};
  }
  s_standalone_index_offset = aligned_bytes;
  return {s_standalone_index_ring, 0, static_cast<uint8_t*>(s_standalone_index_ring.contents), nil};
}

// Completion-fenced stencil resource banks (one per in-flight frame), mirroring
// the color path so deferred stencil draws never overwrite constants a queued
// GPU submission still reads.
struct StencilResourceBank {
  id<MTLBuffer> system=nil, unused=nil, bool_loop=nil, fetches=nil;
  id<MTLBuffer> descriptors=nil, root=nil, visibility=nil;
};
id<MTLBuffer> GetSharedGuestMemoryBuffer(id<MTLDevice> d, const uint8_t* memory) {
  if (active_submission) return active_submission->GuestMemoryBuffer(d, memory);
  if (!memory) return nil;
  static std::mutex mutex;
  static id<MTLBuffer> buffer = nil;
  std::lock_guard lock(mutex);
  if (!buffer || buffer.device != d || buffer.contents != memory)
    buffer = [d newBufferWithBytesNoCopy:const_cast<uint8_t*>(memory)
               length:512u<<20 options:MTLResourceStorageModeShared deallocator:nil];
  return buffer;
}
static id<MTLTexture> DetilePendingPartialResolve(id<MTLDevice> device, id<MTLCommandQueue> queue,
                                                 const uint8_t* memory, const x::TextureFetch& fetch,
                                                 uint32_t width, uint32_t height, uint32_t base,
                                                 uint32_t pitch_bytes, uint32_t extent) {
  if (fetch.dimension != x::DataDimension::k2DOrStacked || fetch.stacked ||
      width > 1024 || height > 1024 || pitch_bytes % 4 || pitch_bytes / 4 < width ||
      uint64_t(base) + extent > (512ull << 20) ||
      (fetch.endianness != x::Endian::kNone && fetch.endianness != x::Endian::k8in32) ||
      !active_submission->HasPendingGuestWrite(base, extent)) return nil;

  // Derive addresses with the same SDK tiling function as the CPU decode.
  using Key = std::tuple<void*, uint32_t, uint32_t, uint32_t, uint32_t>;
  static std::unordered_map<Key, id<MTLBuffer>, TupleHash> offset_cache;
  const Key key{(__bridge void*)device, width, height, pitch_bytes, extent};
  auto found = offset_cache.find(key);
  id<MTLBuffer> offset_buffer;
  if (found != offset_cache.end()) {
    offset_buffer = found->second;
  } else {
    offset_buffer = [device newBufferWithLength:size_t(width) * height * sizeof(uint32_t)
                                        options:MTLResourceStorageModeShared];
    if (!offset_buffer) return nil;
    auto* offsets = static_cast<uint32_t*>(offset_buffer.contents);
    for (uint32_t y = 0; y < height; ++y) {
      for (uint32_t column = 0; column < width; ++column) {
        const uint32_t offset = x::GetTiledOffset2D(column, y, pitch_bytes / 4, 2);
        if ((offset & 3) || uint64_t(offset) + 4 > extent) return nil;
        offsets[size_t(y) * width + column] = offset / 4;
      }
    }
    if (offset_cache.size() >= 8) offset_cache.clear();
    offset_cache.emplace(key, offset_buffer);
  }
  auto desc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                                               width:width height:height mipmapped:NO];
  desc.storageMode = MTLStorageModePrivate;
  desc.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite | MTLTextureUsagePixelFormatView;
  auto texture = [device newTextureWithDescriptor:desc];
  uint32_t detile_offset = base;
  auto guest = active_submission->GuestMemoryRangeBuffer(device, memory, base, extent, detile_offset);
  std::string error;
  if (!texture || !DetileGuestColor((__bridge void*)device, (__bridge void*)queue,
                                     (__bridge void*)guest, detile_offset, (__bridge void*)offset_buffer,
                                     (__bridge void*)texture, fetch.endianness == x::Endian::k8in32,
                                     error)) return nil;
  timing::CountAllocation();
  if (timing::active) ++timing::active->counters.gpu_partial_resolve_detiles;
  return texture;
}

void* PrepareResolvedSampling(void* dp,void* qp,const ResolvedTexture& producer,
                              uint32_t w,uint32_t h,std::string& error){
  auto d=(__bridge id<MTLDevice>)dp;auto q=(__bridge id<MTLCommandQueue>)qp;
  auto backing=(__bridge id<MTLTexture>)producer.texture;
  RenderScale scale{producer.render_scale};uint32_t backing_w=0,backing_h=0,host_w=0,host_h=0;
  const uint32_t backing_height = producer.backing_height ? producer.backing_height : producer.height;
  if(backing_height > producer.height ||
     !scale.Extent(producer.width,backing_height,backing_w,backing_h) ||
     !scale.Extent(w,h,host_w,host_h) || !backing || backing.device!=d ||
     backing.width!=backing_w || backing.height!=backing_h || w>producer.width || h>backing_height ||
     !producer.HasCompleteCoverage(w,h)){error="resolved sampling extent/coverage invalid";return nullptr;}
  if(host_w == backing_w && host_h == backing_h) return producer.texture;
  auto logical = (__bridge id<MTLTexture>)producer.logical_texture.get();
  const bool same_extent = logical && logical.width == host_w && logical.height == host_h &&
                           logical.pixelFormat == backing.pixelFormat;
  if (same_extent && producer.logical_source == producer.texture &&
      producer.logical_sequence == producer.last_resolve_sequence) return producer.logical_texture.get();
  if (!same_extent) {
    auto desc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:backing.pixelFormat
                                                                   width:host_w height:host_h mipmapped:NO];
    desc.storageMode = MTLStorageModePrivate;
    desc.usage = MTLTextureUsageShaderRead | MTLTextureUsagePixelFormatView;
    logical = [d newTextureWithDescriptor:desc];
    if (!logical) { error = "resolve sampling crop allocation failed"; return nullptr; }
  }
  auto command = BatchCommand(q);
  auto blit = [command blitCommandEncoder];
  if (!blit) { error = "resolve sampling crop command unavailable"; return nullptr; }
  if (timing::active) {
    ++timing::active->counters.resolve_crop_blits;
    timing::active->counters.resolve_crop_bytes += uint64_t(host_w) * host_h * 4;
  }
  if (auto census = MetalGpuCensus::GetGlobalInstance(); census && census->IsEnabled()) {
    AttachmentSignature signature{};
    signature.width = host_w;
    signature.height = host_h;
    signature.sample_count = 1;
    signature.color_pixel_format = uint32_t(backing.pixelFormat);
    census->LabelEncoder(blit,EncoderRole::kLogicalCrop,signature);
    census->RecordEncoderStart(MetalGpuCensus::encoding_frame_id,EncoderKind::kBlit,
                               EncoderRole::kLogicalCrop,EncoderBreakReason::kCrop,
                               ClearEligibility::kNone,signature);
  }
  [blit copyFromTexture:backing sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0,0,0)
             sourceSize:MTLSizeMake(host_w,host_h,1) toTexture:logical destinationSlice:0
       destinationLevel:0 destinationOrigin:MTLOriginMake(0,0,0)];
  [blit endEncoding];
  if (!FinishBatchCommand(command,error,active_submission != nullptr)) return nullptr;
  if (!same_extent)
    producer.logical_texture = std::shared_ptr<void>((__bridge_retained void*)logical, [](void* p){ CFRelease(p); });
  producer.logical_width = w;
  producer.logical_height = h;
  producer.logical_sequence = producer.last_resolve_sequence;
  producer.logical_source = producer.texture;
  return producer.logical_texture.get();
}
bool LoadGuestTexture(void* device, const uint8_t* memory, const x::TextureFetch& fetch,
    const std::vector<ResolvedTexture>& resolved, const std::filesystem::path& dir, void*& out_texture,
    uint32_t& levels, std::string& error, bool debug_evidence,
    void* compute_queue, bool upscale_r8) {
  id<MTLDevice> d = (__bridge id<MTLDevice>)device;
  id<MTLCommandQueue> cq = (__bridge id<MTLCommandQueue>)compute_queue;
  id<MTLTexture> out = nil;
  nlohmann::json evidence;
  uint32_t wm1, hm1, dm1, base_page, mip_page, mip_min, mip_max;
  x::GetSubresourcesFromFetchConstant(fetch, &wm1, &hm1, &dm1, &base_page, &mip_page, &mip_min, &mip_max);
  if (base_page) {
    auto layout = x::GetGuestTextureLayout(fetch.dimension, fetch.pitch, wm1 + 1, hm1 + 1, 1, fetch.tiled, fetch.format, fetch.packed_mips, true, mip_max);
    RegisterGuestMemoryRange(uint32_t(base_page) << 12, layout.base.level_data_extent_bytes);
  }
  bool ok = GuestTexture(d, memory, fetch, resolved, dir, out, levels, evidence, error, debug_evidence, nil, cq, upscale_r8);
  if (ok && out) {
    out_texture = (__bridge_retained void*)out;
  }
  return ok;
}
namespace {
bool DecodeDmaIndexData(void* dst, const void* src, size_t count, bool is16,
                        x::Endian swap, std::string& e) {
  if (is16) {
    auto* out = static_cast<uint16_t*>(dst);
    const auto* in_bytes = static_cast<const uint8_t*>(src);
    switch (swap) {
      case x::Endian::kNone:
        std::memcpy(dst, src, count * sizeof(uint16_t));
        return true;
      case x::Endian::k8in16: {
        size_t i = 0;
        for (; i + 4 <= count; i += 4) {
          uint64_t w;
          std::memcpy(&w, in_bytes + i * 2, sizeof(w));
          w = ((w & 0x00FF00FF00FF00FFull) << 8) | ((w & 0xFF00FF00FF00FF00ull) >> 8);
          std::memcpy(out + i, &w, sizeof(w));
        }
        for (; i < count; ++i) {
          uint16_t v;
          std::memcpy(&v, in_bytes + i * 2, sizeof(v));
          out[i] = static_cast<uint16_t>((v << 8) | (v >> 8));
        }
        return true;
      }
      default:
        e = "DMA 16-bit index endian mode unsupported";
        return false;
    }
  }
  auto* out = static_cast<uint32_t*>(dst);
  const auto* in_bytes = static_cast<const uint8_t*>(src);
  if (((uintptr_t)in_bytes & 3) == 0) {
    const uint32_t* in32 = reinterpret_cast<const uint32_t*>(in_bytes);
    switch (swap) {
      case x::Endian::kNone:
        for (size_t i = 0; i < count; ++i) out[i] = in32[i] & x::kVertexIndexMask;
        return true;
      case x::Endian::k8in16:
        for (size_t i = 0; i < count; ++i) {
          const uint32_t v = in32[i];
          out[i] = (((v << 8) & 0xFF00FF00u) | ((v >> 8) & 0x00FF00FFu)) & x::kVertexIndexMask;
        }
        return true;
      case x::Endian::k8in32:
        for (size_t i = 0; i < count; ++i) out[i] = __builtin_bswap32(in32[i]) & x::kVertexIndexMask;
        return true;
      case x::Endian::k16in32:
        for (size_t i = 0; i < count; ++i) {
          const uint32_t v = in32[i];
          out[i] = ((v >> 16) | (v << 16)) & x::kVertexIndexMask;
        }
        return true;
      default:
        break;
    }
  }
  switch (swap) {
    case x::Endian::kNone:
      for (size_t i = 0; i < count; ++i) {
        uint32_t v;
        std::memcpy(&v, in_bytes + i * 4, sizeof(v));
        out[i] = v & x::kVertexIndexMask;
      }
      return true;
    case x::Endian::k8in16:
      for (size_t i = 0; i < count; ++i) {
        uint32_t v;
        std::memcpy(&v, in_bytes + i * 4, sizeof(v));
        v = ((v << 8) & 0xFF00FF00u) | ((v >> 8) & 0x00FF00FFu);
        out[i] = v & x::kVertexIndexMask;
      }
      return true;
    case x::Endian::k8in32:
      for (size_t i = 0; i < count; ++i) {
        uint32_t v;
        std::memcpy(&v, in_bytes + i * 4, sizeof(v));
        out[i] = __builtin_bswap32(v) & x::kVertexIndexMask;
      }
      return true;
    case x::Endian::k16in32:
      for (size_t i = 0; i < count; ++i) {
        uint32_t v;
        std::memcpy(&v, in_bytes + i * 4, sizeof(v));
        v = (v >> 16) | (v << 16);
        out[i] = v & x::kVertexIndexMask;
      }
      return true;
    default:
      for (size_t i = 0; i < count; ++i) {
        uint32_t v;
        std::memcpy(&v, in_bytes + i * 4, sizeof(v));
        out[i] = x::GPUSwap(v, swap) & x::kVertexIndexMask;
      }
      return true;
  }
}
}  // namespace

__unsafe_unretained id<MTLBuffer> DecodeDmaIndicesFast(
    id<MTLDevice> d, const uint8_t* memory, const x::RegisterFile& regs,
    bool allow_static_cache, size_t& out_offset, const uint8_t*& out_contents,
    __strong id<MTLBuffer>& out_owned, std::string& e) {
  timing::Scope index_timing(timing::IndexDecodeConversion);
  const uint32_t base = regs[x::Register::VGT_DMA_BASE] & 0x1FFFFFFFu;
  const auto init = regs.Get<reg::VGT_DRAW_INITIATOR>();
  const size_t count = init.num_indices;
  const bool is16 = init.index_size == x::IndexFormat::kInt16;
  const size_t element_bytes = is16 ? 2 : 4;
  const size_t byte_count = count * element_bytes;
  const auto swap = regs.Get<reg::VGT_DMA_SIZE>().swap_mode;
  if (count == 0) return nil;
  if (byte_count > (16u << 20) || uint64_t(base) + byte_count > (512ull << 20)) {
    e = "DMA index buffer out of bounds (base=0x" + std::to_string(base) + ", size=" + std::to_string(byte_count) + ")";
    return nil;
  }
  if (allow_static_cache && active_submission &&
      active_submission->frame_settings.direct_state_cache &&
      active_submission->texture_write_watch && *active_submission->texture_write_watch &&
      active_submission->guest_writes.empty() && !active_submission->static_index_needs_reset &&
      byte_count <= (2u << 20) && count <= 0xFFFFFFu &&
      !active_submission->vertex_watch.IsDynamic(base, uint32_t(byte_count))) {
    const uint64_t ikey = (uint64_t(base) << 35) | (uint64_t(count & 0xFFFFFFu) << 11) |
                          (uint64_t(is16 ? 1u : 0u) << 3) | uint64_t(uint32_t(swap) & 7u);
    auto* entry = active_submission->FindStaticIndex(ikey);
    if (entry) {
      if (entry->gen == active_submission->static_index_gen &&
          active_submission->vertex_watch.Clean(base, uint32_t(byte_count), entry->watch_epoch)) {
        out_offset = entry->offset;
        out_contents = active_submission->static_index_contents + entry->offset;
        return active_submission->static_index_slab;
      }
      const size_t aligned = (std::max(byte_count, size_t(256)) + 255) & ~size_t(255);
      if (active_submission->static_index_offset + aligned <= SubmissionBatch::kStaticIndexSlabBytes) {
        if (!active_submission->static_index_slab) {
          active_submission->static_index_slab =
              [d newBufferWithLength:SubmissionBatch::kStaticIndexSlabBytes
                             options:MTLResourceStorageModeShared];
          timing::CountAllocation();
          if (!active_submission->static_index_slab) {
            e = "static index slab allocation failed";
            return nil;
          }
          active_submission->static_index_contents =
              static_cast<uint8_t*>(active_submission->static_index_slab.contents);
        }
        (*active_submission->texture_write_watch)(base, uint32_t(byte_count));
        const uint64_t watch_epoch = active_submission->vertex_watch.Epoch();
        const size_t off = active_submission->static_index_offset;
        timing::CountIndexBytes(byte_count, 0);
        if (!DecodeDmaIndexData(active_submission->static_index_contents + off, memory + base,
                                count, is16, swap, e)) {
          return nil;
        }
        *entry = {ikey, off, watch_epoch, active_submission->static_index_gen};
        active_submission->static_index_offset = off + aligned;
        out_offset = off;
        out_contents = active_submission->static_index_contents + off;
        return active_submission->static_index_slab;
      } else {
        active_submission->static_index_needs_reset = true;
      }
    }
  }
  timing::CountIndexBytes(byte_count, 0);
  auto alloc = AllocateIndexScratch(d, byte_count, e);
  if (!alloc.buffer) return nil;
  out_offset = alloc.offset;
  out_contents = alloc.contents;
  out_owned = alloc.owned_buffer;
  if (!DecodeDmaIndexData(alloc.contents, memory + base, count, is16, swap, e)) return nil;
  return alloc.buffer;
}

id<MTLBuffer> DecodeDmaIndices(id<MTLDevice> d, const uint8_t* memory, const x::RegisterFile& regs, size_t& out_offset, std::string& e) {
  const uint8_t* contents = nullptr;
  __strong id<MTLBuffer> owned = nil;
  __unsafe_unretained id<MTLBuffer> buf = DecodeDmaIndicesFast(d, memory, regs, false, out_offset, contents, owned, e);
  return owned ? owned : buf;
}

id<MTLBuffer> DecodeDmaIndices(id<MTLDevice> d, const uint8_t* memory, const x::RegisterFile& regs, std::string& e) {
  const uint32_t base = regs[x::Register::VGT_DMA_BASE] & 0x1FFFFFFFu;
  const size_t count = regs.Get<reg::VGT_DRAW_INITIATOR>().num_indices;
  const bool is16 = regs.Get<reg::VGT_DRAW_INITIATOR>().index_size == x::IndexFormat::kInt16;
  const size_t element_bytes = is16 ? 2 : 4;
  const size_t byte_count = count * element_bytes;
  if (count == 0) return nil;
  if (byte_count > (16u << 20) || uint64_t(base) + byte_count > (512ull << 20)) {
    e = "DMA index buffer out of bounds";
    return nil;
  }
  auto buf = [d newBufferWithLength:std::max(byte_count, size_t(256)) options:MTLResourceStorageModeShared];
  if (!buf) { e = "buffer allocation failed"; return nil; }
  const auto swap = regs.Get<reg::VGT_DMA_SIZE>().swap_mode;
  if (!DecodeDmaIndexData(buf.contents, memory + base, count, is16, swap, e)) return nil;
  return buf;
}
namespace {
constexpr size_t kVertexRingBytes = 32u << 20;

bool UploadVertexStreams(id<MTLDevice> d, const uint8_t* source, const x::RegisterFile& regs,
                         std::span<const uint8_t> slots, std::span<const InlineCopy> copies,
                         std::array<size_t, 96>& vertex_ring_offsets,
                         __unsafe_unretained id<MTLBuffer>& draw_shared, std::string& e) {
   timing::Scope vertex_timing(timing::VertexCopy);
   // Fast static VB slab: avoid per-batch memcpy and VertexBytesEqual for
   // unchanged vertex streams protected by hardware write watches.
   const bool static_eligible =
       active_submission->frame_settings.direct_state_cache &&
       copies.empty() && active_submission->guest_writes.empty() &&
       active_submission->texture_write_watch && *active_submission->texture_write_watch &&
       !slots.empty() && !active_submission->static_vb_needs_reset;
   if (static_eligible) {
     bool all_static = true;
     for (uint32_t slot : slots) {
       const auto fetch = regs.GetVertexFetch(slot);
       const uint64_t address = uint64_t(fetch.address) * 4;
       const uint64_t bytes = uint64_t(fetch.size) * 4;
       if (bytes > (4u << 20) ||
           active_submission->vertex_watch.IsDynamic(uint32_t(address), uint32_t(bytes))) {
         all_static = false;
         break;
       }
     }
     if (all_static) {
       bool static_ok = true;
       uint64_t prev_key = 0;
       size_t prev_off = 0;
       for (uint32_t slot : slots) {
         const auto fetch = regs.GetVertexFetch(slot);
         const uint64_t address = uint64_t(fetch.address) * 4;
         const uint64_t bytes = uint64_t(fetch.size) * 4;
         const uint64_t key = (address << 32) | bytes;
         if (key == prev_key) {
           vertex_ring_offsets[slot] = prev_off;
           continue;
         }
         prev_key = key;
         auto* entry = active_submission->FindStaticVb(key);
         if (!entry) {
           static_ok = false;
           break;
         }
         if (entry->gen == active_submission->static_vb_gen &&
             active_submission->vertex_watch.Clean(uint32_t(address), uint32_t(bytes), entry->watch_epoch)) {
           vertex_ring_offsets[slot] = prev_off = entry->offset;
           continue;
         }
         const size_t aligned = (size_t(bytes) + 255) & ~size_t(255);
         if (active_submission->static_vb_offset + aligned > SubmissionBatch::kStaticVbSlabBytes) {
           active_submission->static_vb_needs_reset = true;
           static_ok = false;
           break;
         }
         if (!active_submission->static_vb_slab) {
           active_submission->static_vb_slab =
               [d newBufferWithLength:SubmissionBatch::kStaticVbSlabBytes
                              options:MTLResourceStorageModeShared];
           timing::CountAllocation();
           if (!active_submission->static_vb_slab) {
             e = "static vertex slab allocation failed";
             return false;
           }
           active_submission->static_vb_contents =
               static_cast<uint8_t*>(active_submission->static_vb_slab.contents);
         }
         (*active_submission->texture_write_watch)(uint32_t(address), uint32_t(bytes));
         const uint64_t watch_epoch = active_submission->vertex_watch.Epoch();
         const size_t off = active_submission->static_vb_offset;
         std::memcpy(active_submission->static_vb_contents + off, source + address, bytes);
         *entry = {key, off, watch_epoch, active_submission->static_vb_gen};
         active_submission->static_vb_offset = off + aligned;
         vertex_ring_offsets[slot] = prev_off = off;
       }
       if (static_ok) {
         draw_shared = active_submission->static_vb_slab;
         return true;
       }
     }
   }
   // Fetch descriptors are draw-local: relocate their addresses into a
   // completion-fenced shared ring rather than blitting a guest address space.
   const size_t bank = active_submission->batch_id % SubmissionBatch::kFrames;
   auto& ring = active_submission->vertices[bank];
   if (!ring) {
     ring = [d newBufferWithLength:kVertexRingBytes options:MTLResourceStorageModeShared];
     if (!ring) { e = "batched vertex ring allocation failed"; return false; }
     active_submission->vertices_contents[bank] = static_cast<uint8_t*>(ring.contents);
   }
   draw_shared = ring;
   auto* destination = active_submission->vertices_contents[bank];
   uint64_t previous_key = 0;
   size_t previous_offset = 0;
   for (uint32_t slot : slots) {
     const auto fetch = regs.GetVertexFetch(slot);
     const uint64_t address = uint64_t(fetch.address) * 4;
     const uint64_t bytes = uint64_t(fetch.size) * 4;
     const uint64_t key = (address << 32) | bytes;
     // Adjacent fetch descriptors can use different formats over the same
     // stream. The inline overlays and the snapshot are common to this draw.
     if (key == previous_key) {
       vertex_ring_offsets[slot] = previous_offset;
       continue;
     }
     previous_key = key;
     const bool has_inline_overlay = !copies.empty() && std::any_of(copies.begin(), copies.end(), [&](const InlineCopy& copy) {
       const uint64_t start = copy.address & 0x1fffffffu;
       return start < address + bytes && address < start + copy.size;
     });
     auto* entry = has_inline_overlay ? nullptr : active_submission->FindVertexUpload(key);
     const bool reused_key = entry && entry->generation == active_submission->vertex_upload_gen;
     uint64_t watch_epoch = 0;
     bool watch_clean = false;
     if (entry && bytes >= 4096 && active_submission->frame_settings.VertexWriteWatchEnabled()) {
       const auto* arm_watch = active_submission->texture_write_watch;
       if (arm_watch && *arm_watch) {
         watch_clean = reused_key &&
             active_submission->vertex_watch.Clean(address, bytes, entry->watch_epoch);
         if (watch_clean) {
           watch_epoch = active_submission->vertex_watch.Epoch();
           if (timing::active) {
             ++timing::active->counters.vertex_watch_clean;
             timing::active->counters.vertex_watch_clean_bytes += bytes;
           }
         } else {
           (*arm_watch)(address, bytes);
           watch_epoch = active_submission->vertex_watch.Epoch();
           if (timing::active) {
             ++timing::active->counters.vertex_watch_armed;
             if (reused_key && entry->watch_epoch) {
               ++timing::active->counters.vertex_watch_invalidated;
             }
           }
         }
       }
     }
     // Raw host physical writes may bypass SDK notifications. Only a provider
     // guaranteeing coverage for this whole range can authorize skipping bytes.
     const auto& covers = active_submission->texture_write_coverage;
     if (watch_clean && active_submission->frame_settings.vertex_write_watch_fast_path &&
         !active_submission->frame_settings.vertex_write_watch_shadow &&
         covers && covers(address, bytes)) {
       entry->watch_epoch = watch_epoch;
       if (timing::active) ++timing::active->counters.vertex_watch_skipped_compares;
       vertex_ring_offsets[slot] = previous_offset = entry->offset;
       continue;
     }
     const bool bytes_match = reused_key &&
         VertexBytesEqual(source + address, destination + entry->offset, bytes);
     if (watch_clean && !bytes_match && timing::active) {
       ++timing::active->counters.vertex_watch_false_clean;
     }
     if (bytes_match) {
       entry->watch_epoch = watch_epoch;
       vertex_ring_offsets[slot] = previous_offset = entry->offset;
       continue;
     }
     if (entry) {
       *entry = {key, active_submission->vertex_offset,
                 watch_clean ? 0 : watch_epoch, active_submission->vertex_upload_gen};
     }
     const size_t offset = active_submission->vertex_offset;
     vertex_ring_offsets[slot] = previous_offset = offset;
     std::memcpy(destination + offset, source + address, bytes);
     for(const auto& copy:copies){
       const uint64_t start=copy.address&0x1fffffff,end=start+copy.size;
       const uint64_t lo=std::max(start,address),hi=std::min(end,address+bytes);
       if(lo<hi)std::memcpy(destination + offset + lo - address,copy.data+lo-start,hi-lo);
     }
     active_submission->vertex_offset+=(bytes+255)&~size_t(255);
   }
   return true;
}

bool ExecuteDrawImpl(void* dp,void* qp,void* tp,const uint8_t* memory,const x::RegisterFile& regs,uint64_t vh,const std::vector<uint32_t>& vs,uint64_t ph,const std::vector<uint32_t>& ps,const std::vector<ResolvedTexture>& resolved,std::span<const InlineCopy> copies,const std::filesystem::path& dir,DrawResult& result,std::string& e,bool debug_evidence,bool verify_pixels,void* dt_ptr,uint32_t diagnostic_mode,uint32_t render_scale,bool downsample_gbuffer_linear){
  const bool measure_samples=diagnostic_mode!=0,coverage_only=diagnostic_mode==2;
  const bool audit_enabled = active_submission
      ? active_submission->frame_settings.upscale_audit_enabled
      : UpscaleAuditState::Enabled();
  const bool private_guest_textures = active_submission
      ? active_submission->frame_settings.private_guest_textures
      : GetNativeMetalSettings().private_guest_textures.Get();
  const bool trust_dxt_write_watch = active_submission
      ? active_submission->frame_settings.trust_dxt_write_watch
      : GetNativeMetalSettings().trust_dxt_write_watch.Get();
  const uint32_t forced_anisotropy = active_submission
      ? active_submission->frame_settings.anisotropy
      : GetNativeMetalSettings().anisotropy.Get();
  const bool half_pixel_offset = active_submission
      ? active_submission->frame_settings.half_pixel_offset
      : GetXenosSettingsForMetal().half_pixel_offset.Get();
  const bool has_guest_copies = std::any_of(copies.begin(), copies.end(),
      [](const InlineCopy& copy) { return !copy.is_synthetic_inline; });
  if (has_guest_copies && active_submission) {
    ++active_submission->texture_fetch_generation;
  }
  for (const auto& copy : copies) {
    if (!copy.is_synthetic_inline) {
      RegisterGuestMemoryRange(copy.address, copy.size);
      InvalidateTextureCacheRange(copy.address & 0x1fffffff, copy.size);
    }
  }
 verify_pixels |= debug_evidence;
 if(debug_evidence&&!dir.empty()){std::error_code ec;std::filesystem::create_directories(dir,ec);}
 __unsafe_unretained id<MTLDevice> d = (__bridge id<MTLDevice>)dp;
 __unsafe_unretained id<MTLCommandQueue> q = (__bridge id<MTLCommandQueue>)qp;
 __unsafe_unretained id<MTLTexture> target = (__bridge id<MTLTexture>)tp;
 __unsafe_unretained id<MTLTexture> depth_target = (__bridge id<MTLTexture>)dt_ptr;
 if(!memory||(!target&&!depth_target)){e="draw target/guest-memory contract unsupported";return false;}
 const uint32_t target_w = target ? uint32_t(target.width) : 0;
 const uint32_t target_h = target ? uint32_t(target.height) : 0;
 const uint32_t target_samples = target ? uint32_t(target.sampleCount) : 0;
 const uint32_t target_fmt = target ? uint32_t(target.pixelFormat) : 0;
 uint32_t depth_w = depth_target ? uint32_t(depth_target.width) : 0;
 uint32_t depth_h = depth_target ? uint32_t(depth_target.height) : 0;
 uint32_t depth_samples = depth_target ? uint32_t(depth_target.sampleCount) : 0;
 uint32_t depth_fmt = depth_target ? uint32_t(depth_target.pixelFormat) : 0;
 if(target&&(target_samples>4||target_fmt!=MTLPixelFormatRGBA8Unorm)){e="draw target/guest-memory contract unsupported";return false;}
 if(depth_target&&(depth_fmt!=MTLPixelFormatDepth32Float_Stencil8||depth_samples>4)){e="depth attachment must match D24S8 sample count";return false;}
 if(target&&depth_target&&depth_samples!=target_samples){e="depth attachment must match color sample count (D24S8)";return false;}
 if(!target||target_samples>1)verify_pixels=false; // MSAA or depth-only texels cannot be compared bytewise
 auto init=regs.Get<reg::VGT_DRAW_INITIATOR>();auto mode=regs.Get<reg::PA_SU_SC_MODE_CNTL>();auto depth=rg::draw_state::GetNormalizedDepthControl(regs);
 auto blend=regs.Get<reg::RB_BLENDCONTROL>(reg::RB_BLENDCONTROL::kRTRegisterIndices[0]);
 const auto prim=init.prim_type;
 const bool is_strip=prim==x::PrimitiveType::kTriangleStrip;
 const bool is_triangles=prim==x::PrimitiveType::kTriangleList;
 const bool is_quads=prim==x::PrimitiveType::kQuadList;
 const bool is_fan=prim==x::PrimitiveType::kTriangleFan;
 const bool is_lines=prim==x::PrimitiveType::kLineList;
 const bool is_line_strip=prim==x::PrimitiveType::kLineStrip;
 const bool is_points=prim==x::PrimitiveType::kPointList;
 const bool valid_topology=is_strip||is_triangles||is_quads||is_fan||is_lines||is_line_strip||is_points;
 if(!valid_topology||init.major_mode!=x::MajorMode::kImplicit){
  e="unsupported draw topology/source/count: primitive="+std::to_string(uint32_t(init.prim_type))+", source="+std::to_string(uint32_t(init.source_select));return false;
 }
 if(init.num_indices==0){
  result.passing_samples=0;result.changed_pixels=0;result.vertex_hash=vh;result.pixel_hash=ph;return true;
 }
 if((is_strip&&init.num_indices<3)||(is_triangles&&init.num_indices%3)||(is_quads&&init.num_indices%4)||(is_fan&&init.num_indices<3)||(is_lines&&init.num_indices%2)){
  e="unsupported draw topology count: primitive="+std::to_string(uint32_t(init.prim_type))+", count="+std::to_string(uint32_t(init.num_indices));return false;
 }
 const bool is_dma = init.source_select==x::SourceSelect::kDMA;
 if(!is_dma && init.source_select!=x::SourceSelect::kAutoIndex){
  e="unsupported draw source select: source="+std::to_string(uint32_t(init.source_select));return false;
 }

 // Resolve CPU fallback dependencies before choosing any completion-fenced draw
 // bank or allocating indices. Flushing halfway through setup would change the
 // batch ID underneath those allocations.
 const TranslatedPair* shaders_ptr=FindOrTranslateGuestPair(regs,vh,vs,ph,ps,debug_evidence?(dir/"shaders"):std::filesystem::path{},e,debug_evidence,render_scale);
 if(!shaders_ptr)return false;
 const TranslatedPair& shaders=*shaders_ptr;
 const bool allow_invalid = active_submission ? active_submission->allow_invalid_texture_fetches
                                               : GetXenosBoolSetting("gpu.xenos.allow_invalid_fetch_constants", true);
 std::array<__unsafe_unretained id<MTLTexture>, 32> detiled_fetches{};
 NSMutableArray<id<MTLTexture>>* draw_keepalive = nil;
 auto retain_for_draw = [&](id<MTLTexture> tex) {
   if (!tex) return;
   if (!draw_keepalive) draw_keepalive = [NSMutableArray arrayWithCapacity:4];
   [draw_keepalive addObject:tex];
 };
 if(active_submission && !active_submission->guest_writes.empty()){
   const bool gpu_detile = !debug_evidence && !verify_pixels &&
       active_submission->frame_settings.texture_dump_dir_empty &&
       !active_submission->frame_settings.hd_pack_sync;
   const bool can_skip_prepare_via_cache =
       !debug_evidence && !verify_pixels && !has_guest_copies && !audit_enabled;
   const uint64_t prepare_epoch = can_skip_prepare_via_cache
       ? s_tex_cache_epoch.load(std::memory_order_relaxed)
       : 0;
   auto prepare_fetch=[&](uint32_t slot)->bool{
     if (detiled_fetches[slot]) return true;
     if (can_skip_prepare_via_cache && active_submission->reg_dirty.active) {
       const auto& local = active_submission->texture_fetch_cache[slot & 31u];
       if (local.fetch_gen == active_submission->reg_dirty.fetch_slot_gen[slot & 31u] &&
           local.generation == active_submission->texture_fetch_generation &&
           local.epoch == prepare_epoch &&
           local.is_msl == shaders.is_msl &&
           local.downsample_gbuffer_linear == downsample_gbuffer_linear) {
         return true;
       }
     }
     const auto f=regs.GetTextureFetch(slot);
     if (can_skip_prepare_via_cache) {
       std::array<uint32_t, 6> raw_fetch{};
       std::memcpy(raw_fetch.data(), &f, sizeof(raw_fetch));
       const auto& local = active_submission->texture_fetch_cache[slot & 31u];
       if (local.generation == active_submission->texture_fetch_generation &&
           local.epoch == prepare_epoch &&
           local.is_msl == shaders.is_msl &&
           local.downsample_gbuffer_linear == downsample_gbuffer_linear &&
           local.raw == raw_fetch) {
         return true;
       }
     }
     if((f.type!=x::FetchConstantType::kTexture &&
        !(f.type==x::FetchConstantType::kInvalidTexture && allow_invalid)) || !f.base_address)return true;
     const uint32_t w=f.size_2d.width+1,h=f.size_2d.height+1;
     bool partial = false;
     for (const auto& r : resolved) {
       if (r.address != (uint32_t(f.base_address) << 12) || r.format != uint32_t(f.format) ||
           r.endian != uint32_t(f.endianness) || r.width < w || r.height < h ||
           (uint32_t(f.pitch) << 5) != r.width || !f.tiled || (f.mip_address && f.mip_max_level)) {
         continue;
       }
       if (r.HasCompleteCoverage(w, h)) return true;
       partial |= r.texture && !r.dirty_by_cpu && !r.ram_scatter_pending;
     }
     uint32_t wm,hm,dm,bp,mp,mn,mx;
     x::GetSubresourcesFromFetchConstant(f,&wm,&hm,&dm,&bp,&mp,&mn,&mx);
     auto layout=x::GetGuestTextureLayout(f.dimension,f.pitch,wm+1,hm+1,1,f.tiled,f.format,f.packed_mips,true,mx);
     // Partial resolves contain GPU-produced pixels. Static HD assets use the regular loader.
     if (gpu_detile && partial && f.format == x::TextureFormat::k_8_8_8_8 && !dm && !mn && !mx &&
         bp && wm + 1 == w && hm + 1 == h && layout.packed_level != 0) {
       id<MTLTexture> detiled = DetilePendingPartialResolve(
           d, q, memory, f, w, h, bp << 12, layout.base.row_pitch_bytes,
           layout.base.level_data_extent_bytes);
       if (detiled) {
         retain_for_draw(detiled);
         detiled_fetches[slot] = detiled;
         return true;
       }
     }
     if(!active_submission->EnsureGuestMemoryReady(uint64_t(bp)<<12,layout.base.level_data_extent_bytes,e))return false;
     uint64_t extent=0;
     for(uint32_t l=1;l<=mx;++l){auto stored=l>=layout.packed_level?layout.packed_level:l;
       extent=std::max(extent,uint64_t(layout.mip_offsets_bytes[stored])+layout.mips[stored].level_data_extent_bytes);}
     return !mx || active_submission->EnsureGuestMemoryReady(uint64_t(mp)<<12,extent,e);
   };
   if(!coverage_only){for(const auto& b:shaders.pixel_textures)if(!prepare_fetch(b.fetch_constant))return false;}
   for(const auto& b:shaders.vertex_textures)if(!prepare_fetch(b.fetch_constant))return false;
   if(is_dma && !active_submission->EnsureGuestMemoryReady(regs[x::Register::VGT_DMA_BASE]&0x1fffffff,
       uint64_t(init.num_indices)*(init.index_size==x::IndexFormat::kInt16?2:4),e))return false;
 }
 __unsafe_unretained id<MTLBuffer> dma_indices_scratch = nil;
 const uint8_t* dma_indices_contents = nullptr;
 __strong id<MTLBuffer> dma_indices_owned = nil;
 size_t dma_indices_offset = 0;
 if(is_dma){
   dma_indices_scratch = DecodeDmaIndicesFast(
       d, memory, regs, !debug_evidence && !has_guest_copies,
       dma_indices_offset, dma_indices_contents, dma_indices_owned, e);
   if(!dma_indices_scratch) return false;
    if(debug_evidence){
      const size_t bytes=size_t(init.num_indices)*(init.index_size==x::IndexFormat::kInt16?2:4);
      const uint32_t base=regs[x::Register::VGT_DMA_BASE]&0x1fffffffu;
      std::ofstream raw(dir/"indices-guest.bin",std::ios::binary);raw.write(reinterpret_cast<const char*>(memory+base),bytes);raw.close();if(!raw){e="index input capture write failed";return false;}
    }
 }

 auto ShouldElideSubpixelUiQuad = [&]() -> bool {
   if (render_scale <= 1) return false;
   auto clip_reg = regs.Get<reg::PA_CL_CLIP_CNTL>();
   if (clip_reg.clip_disable || depth.z_enable) return false;
   if (vh != 0x7a0841365e75a823ULL) return false;
   if (init.num_indices != 4 ||
       (prim != x::PrimitiveType::kTriangleStrip && prim != x::PrimitiveType::kQuadList)) {
     return false;
   }

   const float* c8  = reinterpret_cast<const float*>(&regs[std::to_underlying(x::Register::SHADER_CONSTANT_000_X) + 8 * 4]);
   const float* c9  = reinterpret_cast<const float*>(&regs[std::to_underlying(x::Register::SHADER_CONSTANT_000_X) + 9 * 4]);
   const float* c10 = reinterpret_cast<const float*>(&regs[std::to_underlying(x::Register::SHADER_CONSTANT_000_X) + 10 * 4]);
   const float* c11 = reinterpret_cast<const float*>(&regs[std::to_underlying(x::Register::SHADER_CONSTANT_000_X) + 11 * 4]);

   auto vte = regs.Get<reg::PA_CL_VTE_CNTL>();
   const float vport_sx = vte.vport_x_scale_ena  ? regs.Get<float>(x::Register::PA_CL_VPORT_XSCALE)  : 1.0f;
   const float vport_sy = vte.vport_y_scale_ena  ? regs.Get<float>(x::Register::PA_CL_VPORT_YSCALE)  : 1.0f;
   const float vport_ox = vte.vport_x_offset_ena ? regs.Get<float>(x::Register::PA_CL_VPORT_XOFFSET) : 0.0f;
   const float vport_oy = vte.vport_y_offset_ena ? regs.Get<float>(x::Register::PA_CL_VPORT_YOFFSET) : 0.0f;

   auto vtx_cntl = regs.Get<reg::PA_SU_VTX_CNTL>();
   float add_x = 0.0f, add_y = 0.0f;
   if (mode.vtx_window_offset_enable) {
     auto win_off = regs.Get<reg::PA_SC_WINDOW_OFFSET>();
     add_x += float(win_off.window_x_offset);
     add_y += float(win_off.window_y_offset);
   }
   if (GetXenosBoolSetting("gpu.xenos.half_pixel_offset", true) && vtx_cntl.pix_center == x::PixelCenter::kD3DZero) {
     add_x += 0.5f;
     add_y += 0.5f;
   }

   auto ReadUiQuadVertexXYZ = [&](uint32_t i, float& vx, float& vy, float& vz) -> bool {
     uint32_t vidx = i;
     if (is_dma && dma_indices_contents) {
       if (init.index_size == x::IndexFormat::kInt16) {
         const uint16_t* idx_ptr = reinterpret_cast<const uint16_t*>(dma_indices_contents);
         vidx = idx_ptr[i];
       } else {
         const uint32_t* idx_ptr = reinterpret_cast<const uint32_t*>(dma_indices_contents);
         vidx = idx_ptr[i];
       }
     }
     auto f = regs.GetVertexFetch(95);
     if (f.type != x::FetchConstantType::kVertex) {
       f = regs.GetVertexFetch(0);
       if (f.type != x::FetchConstantType::kVertex) return false;
     }
     uint64_t addr = uint64_t(f.address) << 2;
     uint64_t sz = uint64_t(f.size) << 2;
     if (addr + sz > (512ull << 20)) return false;
     const size_t stride = 24;
     if (sz >= (vidx + 1) * stride) {
       const uint64_t v_addr = addr + uint64_t(vidx) * stride;
       uint8_t vbytes[12];
       std::memcpy(vbytes, memory + v_addr, sizeof(vbytes));
       for (const auto& copy : copies) {
         const uint64_t start = copy.address & 0x1fffffffu;
         const uint64_t end = start + copy.size;
         const uint64_t lo = std::max(start, v_addr);
         const uint64_t hi = std::min(end, v_addr + sizeof(vbytes));
         if (lo < hi) {
           std::memcpy(vbytes + (lo - v_addr), copy.data + (lo - start), hi - lo);
         }
       }
       uint32_t raw_x, raw_y, raw_z;
       std::memcpy(&raw_x, vbytes + 0, 4);
       std::memcpy(&raw_y, vbytes + 4, 4);
       std::memcpy(&raw_z, vbytes + 8, 4);
       if (f.endian == x::Endian::k8in32) {
         raw_x = __builtin_bswap32(raw_x);
         raw_y = __builtin_bswap32(raw_y);
         raw_z = __builtin_bswap32(raw_z);
       }
       std::memcpy(&vx, &raw_x, sizeof(float));
       std::memcpy(&vy, &raw_y, sizeof(float));
       std::memcpy(&vz, &raw_z, sizeof(float));
       return true;
     }
     return false;
   };

   float min_x =  std::numeric_limits<float>::infinity();
   float max_x = -std::numeric_limits<float>::infinity();
   float min_y =  std::numeric_limits<float>::infinity();
   float max_y = -std::numeric_limits<float>::infinity();

   for (uint32_t i = 0; i < 4; ++i) {
     float vx = 0.0f, vy = 0.0f, vz = 0.0f;
     if (!ReadUiQuadVertexXYZ(i, vx, vy, vz)) return false;

     const float ox = vx * c8[0] + vy * c9[0] + vz * c10[0] + c11[0];
     const float oy = vx * c8[1] + vy * c9[1] + vz * c10[1] + c11[1];
     const float ow = vx * c8[3] + vy * c9[3] + vz * c10[3] + c11[3];
     if (!(ow > 0.0f)) return false;

     const float gx = (ox / ow) * vport_sx + vport_ox + add_x;
     const float gy = (oy / ow) * vport_sy + vport_oy + add_y;
     min_x = std::min(min_x, gx);
     max_x = std::max(max_x, gx);
     min_y = std::min(min_y, gy);
     max_y = std::max(max_y, gy);
   }

   const bool covers_guest_x = std::ceil(min_x - 0.5f) < (max_x - 0.5f);
   const bool covers_guest_y = std::ceil(min_y - 0.5f) < (max_y - 0.5f);
   return !covers_guest_x || !covers_guest_y;
 };

 if (ShouldElideSubpixelUiQuad()) {
   result.passing_samples = 0;
   result.changed_pixels = 0;
   result.vertex_hash = vh;
   result.pixel_hash = ph;
   return true;
 }
 if(depth.z_enable && !depth_target){ e="depth test enabled without depth attachment"; return false; }
 const bool needs_depth = depth.z_enable || depth.z_write_enable || depth.stencil_enable || shaders.pixel_writes_depth;
 if (target && !needs_depth) {
   if (active_submission && active_submission->render_encoder &&
       active_submission->current_render_target == target && active_submission->current_depth_target) {
     depth_target = active_submission->current_depth_target;
     depth_w = uint32_t(depth_target.width);
     depth_h = uint32_t(depth_target.height);
     depth_samples = uint32_t(depth_target.sampleCount);
     depth_fmt = uint32_t(depth_target.pixelFormat);
   } else if (!dt_ptr) {
     depth_target = nil;
     depth_w = 0;
     depth_h = 0;
     depth_samples = 0;
     depth_fmt = 0;
   }
 }
 if(target && (regs.Get<reg::RB_SURFACE_INFO>().msaa_samples>x::MSAASamples::k4X ||
     (regs.Get<reg::RB_COLOR_INFO>().color_format!=x::ColorRenderTargetFormat::k_8_8_8_8 &&
      regs.Get<reg::RB_COLOR_INFO>().color_format!=x::ColorRenderTargetFormat::k_8_8_8_8_GAMMA))){
   e="render target format/MSAA unsupported";return false;
 }
 if(regs[x::Register::SQ_VS_CONST]!=0xFF000||regs[x::Register::SQ_PS_CONST]!=0xFF100){e="constant bank bases unsupported";return false;}

 static const std::vector<MslTextureBinding> s_empty_pixel_textures;
 static const std::vector<MslSamplerBinding> s_empty_pixel_samplers;
 const auto& pixel_textures = coverage_only ? s_empty_pixel_textures : shaders.pixel_textures;
 const auto& pixel_samplers = coverage_only ? s_empty_pixel_samplers : shaders.pixel_samplers;
 bool is_planar = (pixel_textures.size() == 6 && pixel_samplers.size() == 3);
 if (is_planar) {
   for (const auto& tb : pixel_textures) {
     auto f = regs.GetTextureFetch(tb.fetch_constant);
     const bool is_tex = (f.type == x::FetchConstantType::kTexture) ||
                         (allow_invalid && f.type == x::FetchConstantType::kInvalidTexture && (f.base_address != 0 || f.mip_address != 0));
     if (is_tex && (f.format != x::TextureFormat::k_8 || f.tiled)) {
       is_planar = false;
       break;
     }
   }
 }
 const bool planar = is_planar;
 bool defer_draw=active_submission && !verify_pixels && !debug_evidence && !measure_samples;
 if(timing::active){if(defer_draw)++timing::active->draws_deferred;else ++timing::active->draws_synchronous;}
 const auto& active_vertex_slots = shaders.vertex_slots;
 std::array<size_t,96> vertex_ring_offsets;
 if(defer_draw){
   size_t required=0;
   for (uint32_t slot : active_vertex_slots) {
     auto f=regs.GetVertexFetch(slot);
     const uint64_t address = uint64_t(f.address) * 4;
     const uint64_t bytes = uint64_t(f.size) * 4;
     if (f.type != x::FetchConstantType::kVertex || !bytes || address + bytes > (512ull << 20)) {
       e = "batched vertex fetch bounds invalid";
       return false;
     }
     if (!active_submission->EnsureGuestMemoryReady(address, bytes, e)) return false;
     required += (size_t(bytes) + 255) & ~size_t(255);
   }
   if(required>kVertexRingBytes)defer_draw=false;
   else if(active_submission->vertex_offset+required>kVertexRingBytes){
     if(timing::active)++timing::active->flushes_ring_wrap;
     if(!active_submission->Flush(e, /*async=*/true))return false;
   }
 }
 if(active_submission && !defer_draw && !active_submission->Flush(e))return false;
 if(active_submission && !active_submission->Prepare(e))return false;
 const size_t planar_bank = active_submission ? (active_submission->batch_id % SubmissionBatch::kFrames) : 0;
 static uint64_t s_last_planar_batch_id = UINT64_MAX;
 static uint32_t s_planar_draw_index = 0;
 uint32_t planar_draw_idx = 0;
 if (planar) {
   if (active_submission) active_submission->had_planar_video_draw = true;
   if (!defer_draw || !active_submission) {
     planar_draw_idx = 0;
   } else {
     const uint64_t current_batch_id = active_submission->batch_id;
     if (current_batch_id != s_last_planar_batch_id) {
       s_last_planar_batch_id = current_batch_id;
       s_planar_draw_index = 0;
     }
     planar_draw_idx = s_planar_draw_index++;
   }
 }
 static id<MTLBuffer> s_quad_index_buf = nil;
 if (!s_quad_index_buf) {
   constexpr uint32_t kMaxQuads = 16384;
   std::vector<uint16_t> qidx(kMaxQuads * 6);
   for (uint32_t quad = 0; quad < kMaxQuads; ++quad) {
     const uint16_t b = uint16_t(quad * 4);
     qidx[quad * 6 + 0] = b;
     qidx[quad * 6 + 1] = b + 1;
     qidx[quad * 6 + 2] = b + 2;
     qidx[quad * 6 + 3] = b;
     qidx[quad * 6 + 4] = b + 2;
     qidx[quad * 6 + 5] = b + 3;
   }
   s_quad_index_buf = [d newBufferWithBytes:qidx.data()
                                     length:qidx.size() * sizeof(uint16_t)
                                    options:MTLResourceStorageModeShared];
 }
 uint32_t addr=0,w=0,h=0,sw=0;
 static thread_local nlohmann::json s_unused_json;
 std::optional<nlohmann::json> guest_texture_json_opt, plane_evidence_opt;
 nlohmann::json& guest_texture_json =
     debug_evidence ? guest_texture_json_opt.emplace() : s_unused_json;
 nlohmann::json& plane_evidence =
     (debug_evidence && planar) ? plane_evidence_opt.emplace() : s_unused_json;

 static std::unordered_map<void*,id<MTLTexture>> s_null_black;
 static void* s_last_null_dev = nullptr;
 static id<MTLTexture> s_last_null_tex = nil;
 auto get_null_black = [&]() -> __unsafe_unretained id<MTLTexture> {
   void* dp_raw = (__bridge void*)d;
   if (dp_raw == s_last_null_dev && s_last_null_tex) return s_last_null_tex;
   auto& tex = s_null_black[dp_raw];
   if(!tex){
     auto nd=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:1 height:1 mipmapped:NO];
     nd.textureType=MTLTextureType2DArray;nd.arrayLength=1;nd.storageMode=MTLStorageModeShared;nd.usage=MTLTextureUsageShaderRead;
     tex=[d newTextureWithDescriptor:nd];
     if(tex){
       uint32_t black=0;
       [tex replaceRegion:MTLRegionMake2D(0,0,1,1) mipmapLevel:0 slice:0 withBytes:&black bytesPerRow:4 bytesPerImage:4];
     }
   }
   s_last_null_dev = dp_raw;
   s_last_null_tex = tex;
   return tex;
 };
 __unsafe_unretained id<MTLTexture> null_texture = get_null_black();
 if(!null_texture){e="null texture allocation failed";return false;}

 uint32_t scaled_texture_mask=0;
 uint32_t bilinear_upsample_mask=0;
 uint32_t hd_replaced_mask=0;
 bool samples_resolved_rt = false;
 __unsafe_unretained id<MTLCommandQueue> upload_queue = defer_draw && private_guest_textures ? q : nil;
 auto load_texture_fetch = [&](uint32_t fetch_idx, __unsafe_unretained id<MTLTexture>& out_base, __unsafe_unretained id<MTLTexture>& out_view) -> bool {
   timing::Scope tex_lookup(timing::TextureLookupVerification);
   const bool can_batch_fast = !debug_evidence && !planar && active_submission && !has_guest_copies && !audit_enabled;
   const uint64_t cur_epoch =
       can_batch_fast ? s_tex_cache_epoch.load(std::memory_order_relaxed) : 0;
   if (can_batch_fast && active_submission->reg_dirty.active) {
     const auto& local = active_submission->texture_fetch_cache[fetch_idx & 31u];
     if (local.fetch_gen == active_submission->reg_dirty.fetch_slot_gen[fetch_idx & 31u] &&
         local.generation == active_submission->texture_fetch_generation &&
         local.epoch == cur_epoch &&
         local.is_msl == shaders.is_msl &&
         local.downsample_gbuffer_linear == downsample_gbuffer_linear) {
       timing::CountTextureVerificationHit();
       timing::CountTextureHit();
       if (local.hd_replaced && fetch_idx < 32) hd_replaced_mask |= 1u << fetch_idx;
       if (local.scaled_texture && fetch_idx < 32) scaled_texture_mask |= 1u << fetch_idx;
       if (local.bilinear_upsample && fetch_idx < 32) bilinear_upsample_mask |= 1u << fetch_idx;
       if (local.samples_resolved_rt) samples_resolved_rt = true;
       out_base = local.base;
       out_view = local.view;
       return true;
     }
   }
   auto fetch = regs.GetTextureFetch(fetch_idx);
   const bool is_texture = (fetch.type == x::FetchConstantType::kTexture) ||
                           (allow_invalid && fetch.type == x::FetchConstantType::kInvalidTexture && (fetch.base_address != 0 || fetch.mip_address != 0));
   if(!is_texture){
     out_base = null_texture;
     out_view = null_texture;
     return true;
   }
   if(fetch.dimension!=x::DataDimension::k2DOrStacked||fetch.stacked){
     e="texture fetch outside supported 2D contract: fetch="+std::to_string(fetch_idx);return false;
   }
   const bool can_dxt_fast = !debug_evidence && !planar && active_submission &&
       trust_dxt_write_watch &&
       (fetch.format == x::TextureFormat::k_DXT1 || fetch.format == x::TextureFormat::k_DXT4_5);
   std::array<uint32_t, 6> raw_fetch{};
   SubmissionBatch::DxtSlot* dxt_slot = nullptr;
   uint64_t dxt_epoch = 0;
   if (can_batch_fast || can_dxt_fast) {
     std::memcpy(raw_fetch.data(), &fetch, sizeof(raw_fetch));
     if (can_batch_fast) {
       auto& local = active_submission->texture_fetch_cache[fetch_idx & 31u];
       if (local.generation == active_submission->texture_fetch_generation &&
           local.epoch == cur_epoch &&
           local.is_msl == shaders.is_msl &&
           local.downsample_gbuffer_linear == downsample_gbuffer_linear &&
           local.raw == raw_fetch) {
         local.fetch_gen = active_submission->reg_dirty.fetch_slot_gen[fetch_idx & 31u];
         timing::CountTextureVerificationHit();
         timing::CountTextureHit();
         if (local.hd_replaced && fetch_idx < 32) hd_replaced_mask |= 1u << fetch_idx;
         if (local.scaled_texture && fetch_idx < 32) scaled_texture_mask |= 1u << fetch_idx;
         if (local.bilinear_upsample && fetch_idx < 32) bilinear_upsample_mask |= 1u << fetch_idx;
         if (local.samples_resolved_rt) samples_resolved_rt = true;
         out_base = local.base;
         out_view = local.view;
         return true;
       }
     }
   }
   if (can_dxt_fast) {
     dxt_epoch = s_dxt_cache_epoch.load(std::memory_order_relaxed);
     // Include mip address and sampler words as well as base address. A
     // masked low-bit index made whole groups of aligned fetches collide.
     const uint64_t hash = XXH3_64bits(raw_fetch.data(), sizeof(raw_fetch));
     bool hit = false;
     dxt_slot = &active_submission->FindDxtSlot(hash, raw_fetch, dxt_epoch, (__bridge void*)d, hit);
     if (timing::active) ++timing::active->counters.dxt_cache_lookups;
     const auto& ds = *dxt_slot;
     if (hit && ds.base && ds.view &&
         ds.view.textureType == (shaders.is_msl ? MTLTextureType2D : MTLTextureType2DArray)) {
       if (timing::active) {
         ++timing::active->counters.dxt_cache_hits;
         const auto& slots = active_submission->dxt_slots;
         if (dxt_slot != &slots[hash & (slots.size() - 1)])
           ++timing::active->counters.dxt_cache_collision_hits;
       }
       timing::CountTextureVerificationHit();
       timing::CountTextureHit();
       if (ds.hd_replaced && fetch_idx < 32) hd_replaced_mask |= 1u << fetch_idx;
       out_base = ds.base;
       out_view = ds.view;
       if (can_batch_fast) {
         active_submission->texture_fetch_cache[fetch_idx & 31u] = {
             raw_fetch, active_submission->texture_fetch_generation, cur_epoch,
             active_submission->reg_dirty.fetch_slot_gen[fetch_idx & 31u],
             ds.base, ds.view, ds.hd_replaced, false, false, false,
             shaders.is_msl, downsample_gbuffer_linear};
       }
       return true;
     }
   }
   addr=fetch.base_address<<12;w=fetch.size_2d.width+1;h=fetch.size_2d.height+1;
   const ResolvedTexture* source=nullptr;
   const ResolvedTexture* partial_source=nullptr;
   timing::ProducerRejection rejection=timing::ProducerRejection::NoProducer;
   uint64_t producer_sequence=0;
   const uint32_t expected_format=fetch.format==x::TextureFormat::k_8_8_8_8?6:uint32_t(fetch.format);
   for(const auto& r:resolved){
     if(r.address!=addr)continue;
     producer_sequence=r.last_resolve_sequence;
     if(r.format!=expected_format){rejection=timing::ProducerRejection::Format;continue;}
     if(r.endian!=uint32_t(fetch.endianness)){rejection=timing::ProducerRejection::Endian;continue;}
     if(r.dirty_by_cpu){rejection=timing::ProducerRejection::CpuDirty;continue;}
     if(r.width<w || r.height<h || (uint32_t(fetch.pitch)<<5)!=r.width || !fetch.tiled ||
        (fetch.mip_address && fetch.mip_max_level)){rejection=timing::ProducerRejection::Layout;continue;}
     if(!r.HasCompleteCoverage(w,h)){
       rejection=timing::ProducerRejection::Coverage;
       partial_source=&r;
       continue;
     }
     source=&r;rejection=timing::ProducerRejection::None;break;
   }
   if (source || planar) samples_resolved_rt = true;
   timing::TextureResourceStat producer_event{};
   producer_event.address=addr;producer_event.mip_address=fetch.mip_address<<12;
   producer_event.format=uint32_t(fetch.format);producer_event.width=w;producer_event.height=h;
   producer_event.pitch=uint32_t(fetch.pitch)<<5;producer_event.endian=uint32_t(fetch.endianness);
   producer_event.tiled=fetch.tiled;producer_event.rejection=rejection;
   producer_event.producer_sequence=producer_sequence;producer_event.calls=1;
   if(producer_sequence)timing::RecordTextureResourceEvent(producer_event);
   id<MTLTexture> guest_texture=nil;MTLPixelFormat view_format=MTLPixelFormatRGBA8Unorm;uint32_t view_levels=1;bool this_hd_replaced=false;
   if(planar){
     timing::Scope upload_timing(timing::TextureUpload);
     const uint32_t pitch=uint32_t(fetch.pitch)<<5;
     if(fetch.format!=x::TextureFormat::k_8||fetch.tiled||fetch.endianness!=x::Endian::kNone||fetch.num_format||fetch.exp_adjust||fetch.mip_min_level||fetch.mip_max_level||fetch.mip_address||pitch<w||!addr||uint64_t(addr)+uint64_t(h-1)*pitch+w>(512ull<<20)){
       e="planar texture outside linear unsigned R8 base-level bounds contract";return false;
     }
     const PlanarTexKey pkey{(__bridge void*)d, planar_draw_idx, fetch_idx, w, h};
     {
       std::lock_guard<std::mutex> lock(s_tex_cache_mutex);
       auto it_p = s_planar_texture_banks[planar_bank].find(pkey);
       if (it_p != s_planar_texture_banks[planar_bank].end()) {
         guest_texture = it_p->second;
       }
     }
     if(!guest_texture){
       auto td=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR8Unorm width:w height:h mipmapped:NO];
       td.storageMode=MTLStorageModeShared;td.usage=MTLTextureUsageShaderRead|MTLTextureUsagePixelFormatView;
       id<MTLTexture> created=[d newTextureWithDescriptor:td];
       if(!created){e="R8 plane allocation failed";return false;}
       std::lock_guard<std::mutex> lock(s_tex_cache_mutex);
       auto [it_p, inserted] = s_planar_texture_banks[planar_bank].emplace(pkey, created);
       guest_texture = it_p->second;
     }
     [guest_texture replaceRegion:MTLRegionMake2D(0,0,w,h) mipmapLevel:0 withBytes:memory+addr bytesPerRow:pitch];
     if(debug_evidence){
       auto file="plane-"+std::to_string(fetch_idx)+".r8";
       std::ofstream raw(dir/file,std::ios::binary);
       for(uint32_t y=0;y<h;++y)raw.write(reinterpret_cast<const char*>(memory+addr+size_t(y)*pitch),w);
       raw.close();
       if(!raw){e="plane evidence write failed";return false;}
       plane_evidence.push_back({{"slot",fetch_idx},{"address",addr},{"width",w},{"height",h},{"pitch",pitch},{"file",file},{"cpu_writer_verified",false}});
     }
     view_format=MTLPixelFormatR8Unorm;
   } else if(fetch.format==x::TextureFormat::k_8){
     if(!GuestTexture(d,memory,fetch,resolved,dir,guest_texture,view_levels,guest_texture_json,e,debug_evidence,upload_queue,q,render_scale > 1))return false;
     view_format=MTLPixelFormatR8Unorm;
   } else if(fetch.format==x::TextureFormat::k_8_8_8_8){
     if(!source){
       guest_texture = detiled_fetches[fetch_idx];
       if(!guest_texture && !GuestTexture(d,memory,fetch,resolved,dir,guest_texture,view_levels,guest_texture_json,e,debug_evidence,upload_queue,nil,false,&this_hd_replaced))return false;
       view_format=guest_texture.pixelFormat;
       // One-time lazy seed: if a GPU-resident partial RGBA8 resolve was rejected only
       // for incomplete coverage, seed its backing from the already-decoded guest texture
       // so all subsequent draws/frames stay 100% GPU-resident without sync drains or CPU decodes.
       if(!debug_evidence && partial_source && partial_source->texture &&
          !partial_source->dirty_by_cpu && !partial_source->backing_height &&
          guest_texture && guest_texture.pixelFormat==MTLPixelFormatRGBA8Unorm) {
         id<MTLTexture> dst_tex = (__bridge id<MTLTexture>)partial_source->texture;
         const uint32_t host_w = std::min<uint32_t>(RenderScale{partial_source->render_scale}.HostCoord(w), uint32_t(dst_tex.width));
         const uint32_t host_h = std::min<uint32_t>(RenderScale{partial_source->render_scale}.HostCoord(h), uint32_t(dst_tex.height));
         std::string seed_err;
         if(SeedResolvedColorFromGuest(dp, qp, (__bridge void*)guest_texture, partial_source->texture,
                                       host_w, host_h, partial_source->swap_rb, seed_err, true)) {
           partial_source->MarkSeededCoverage(w, h);
           if (active_submission) ++active_submission->texture_fetch_generation;
         }
       }
     }
   } else if(fetch.format==x::TextureFormat::k_24_8||fetch.format==x::TextureFormat::k_24_8_FLOAT){
     if(source){
       id<MTLTexture> st = (__bridge id<MTLTexture>)source->texture;
       view_format = st ? st.pixelFormat : MTLPixelFormatR32Float;
     } else {
       if(!GuestTexture(d,memory,fetch,resolved,dir,guest_texture,view_levels,guest_texture_json,e,debug_evidence,upload_queue))return false;
       view_format=MTLPixelFormatR32Float;
     }
   } else if(fetch.format==x::TextureFormat::k_DXT4_5||fetch.format==x::TextureFormat::k_DXT1){
     for(auto& r:resolved)if(r.address==addr&&!r.dirty_by_cpu){e="DXT fetch aliases a resolved RGBA8 texture; reinterpretation unsupported";return false;}
     if(!GuestTexture(d,memory,fetch,resolved,dir,guest_texture,view_levels,guest_texture_json,e,debug_evidence,upload_queue,nil,false,&this_hd_replaced))return false;
     view_format=guest_texture.pixelFormat;
   } else {
     e="texture format "+std::to_string(uint32_t(fetch.format))+" unsupported (RGBA8, guest DXT1/DXT4_5, R8, or D24S8 only)";return false;
   }
   if (this_hd_replaced && fetch_idx < 32) hd_replaced_mask |= 1u << fetch_idx;
   if (source && audit_enabled) {
     if (source->render_scale > 1) UpscaleAuditState::Get().resolved_samples_scaled.fetch_add(1, std::memory_order_relaxed);
     else UpscaleAuditState::Get().resolved_samples_1x.fetch_add(1, std::memory_order_relaxed);
   }
   if(source&&source->render_scale>1)scaled_texture_mask|=1u<<fetch_idx;
   bool this_bilinear_upsample = false;
   if (source && source->half_res_light && render_scale > 1 && fetch_idx < 32) {
     bilinear_upsample_mask |= 1u << fetch_idx;
     this_bilinear_upsample = true;
   }
   if (downsample_gbuffer_linear && source && source->render_scale > 1 &&
       fetch.format == x::TextureFormat::k_8_8_8_8 && fetch_idx < 32) {
     bilinear_upsample_mask |= 1u << fetch_idx;
     this_bilinear_upsample = true;
   }
   const bool is_depth = fetch.format == x::TextureFormat::k_24_8 || fetch.format == x::TextureFormat::k_24_8_FLOAT;
   const bool is_r8 = fetch.format == x::TextureFormat::k_8;
   const uint32_t host_swizzle = (planar || is_r8 || is_depth)
       ? x::REXGPU_SWIZZLE_RRRR
       : ((source && source->swap_rb) ? REXGPU_SWIZZLE(B, G, R, A)
                                      : x::REXGPU_SWIZZLE_RGBA);
   sw=rg::TextureCache::GuestToHostSwizzle(fetch.swizzle,host_swizzle);
   auto map=[&](uint32_t c){c=(sw>>(3*c))&7;return c<4?MTLTextureSwizzle(MTLTextureSwizzleRed+c):c==4?MTLTextureSwizzleZero:MTLTextureSwizzleOne;};
   auto base=guest_texture?guest_texture:(__bridge id<MTLTexture>)PrepareResolvedSampling(dp,qp,*source,w,h,e);
   if(!base)return false;
   id<MTLTexture> resolved_view = nil;
   if (sw == x::REXGPU_SWIZZLE_RGBA &&
       base.textureType == MTLTextureType2D &&
       base.pixelFormat == view_format &&
       base.mipmapLevelCount == view_levels) {
     resolved_view = base;
   } else {
     const ViewKey key{(__bridge void*)base, uint32_t(view_format), view_levels, sw};
     std::lock_guard<std::mutex> lock(s_tex_cache_mutex);
     auto& cached = s_texture_views[TupleHash{}(key) % s_texture_views.size()];
     if (!cached.view || cached.key != key) {
       auto view = [base newTextureViewWithPixelFormat:view_format textureType:MTLTextureType2D
                  levels:NSMakeRange(0,view_levels) slices:NSMakeRange(0,1)
                  swizzle:MTLTextureSwizzleChannelsMake(map(0),map(1),map(2),map(3))];
       if(!view){e="texture view allocation failed";return false;}
       if (cached.view) retain_for_draw(cached.view);
       cached = {key, view};
     }
     resolved_view = cached.view;
   }
   out_base=base;out_view=resolved_view;
   // Cache verified batch-local texture fetches (including resolved render targets)
   // within the current texture_fetch_generation; keep cross-batch reuse DXT-only.
   if (can_batch_fast && !partial_source && !detiled_fetches[fetch_idx]) {
     const bool this_scaled = source && source->render_scale > 1;
     active_submission->texture_fetch_cache[fetch_idx & 31u] = {
         raw_fetch, active_submission->texture_fetch_generation, cur_epoch,
         active_submission->reg_dirty.fetch_slot_gen[fetch_idx & 31u],
         base, resolved_view, this_hd_replaced, this_scaled, this_bilinear_upsample,
         source != nullptr, shaders.is_msl, downsample_gbuffer_linear};
   }
   if (dxt_slot && !source && !partial_source) {
     *dxt_slot = {dxt_epoch, active_submission->texture_cache_session, (__bridge void*)d,
                  raw_fetch, base, resolved_view, this_hd_replaced};
   }
   return true;
 };

 auto create_sampler = [&](const MslSamplerBinding& sb, const x::TextureFetch& fetch, bool& clamp_neg_lod, uint32_t* out_max_aniso = nullptr) -> __unsafe_unretained id<MTLSamplerState> {
   clamp_neg_lod = false;
   x::TextureFilter mag=sb.mag_filter==x::TextureFilter::kUseFetchConst?fetch.mag_filter:sb.mag_filter;
   x::TextureFilter min=sb.min_filter==x::TextureFilter::kUseFetchConst?fetch.min_filter:sb.min_filter;
   if (sb.fetch_constant < 32 && (bilinear_upsample_mask & (1u << sb.fetch_constant))) {
     mag = x::TextureFilter::kLinear;
     min = x::TextureFilter::kLinear;
   }
   x::TextureFilter mip=sb.mip_filter==x::TextureFilter::kUseFetchConst?fetch.mip_filter:sb.mip_filter;
   x::AnisoFilter aniso=sb.aniso_filter==x::AnisoFilter::kUseFetchConst?fetch.aniso_filter:sb.aniso_filter;
   x::ClampMode cx,cy,cz;x::GetClampModesForDimension(fetch,cx,cy,cz);
   MTLSamplerAddressMode ax=MTLSamplerAddressModeClampToEdge,ay=MTLSamplerAddressModeClampToEdge,az=MTLSamplerAddressModeClampToEdge;
   MTLSamplerBorderColor border_color=MTLSamplerBorderColorTransparentBlack;
   auto address=[&](x::ClampMode c,MTLSamplerAddressMode& out)->bool{
     switch(c){
       case x::ClampMode::kRepeat: out=MTLSamplerAddressModeRepeat; return true;
       case x::ClampMode::kMirroredRepeat: out=MTLSamplerAddressModeMirrorRepeat; return true;
       case x::ClampMode::kClampToEdge:
       case x::ClampMode::kClampToHalfway: out=MTLSamplerAddressModeClampToEdge; return true;
       case x::ClampMode::kMirrorClampToEdge:
       case x::ClampMode::kMirrorClampToHalfway: out=MTLSamplerAddressModeMirrorClampToEdge; return true;
       case x::ClampMode::kClampToBorder:
       case x::ClampMode::kMirrorClampToBorder:
         out=MTLSamplerAddressModeClampToBorderColor;
         border_color=(fetch.border_color==x::BorderColor::k_ABGR_White)?MTLSamplerBorderColorOpaqueWhite:MTLSamplerBorderColorTransparentBlack;
         return true;
       default: return false;
     }
   };
   if(!address(cx,ax)||!address(cy,ay)||!address(cz,az))return nil;
   NSUInteger max_aniso=1;
   switch(aniso){
     case x::AnisoFilter::kDisabled:
     case x::AnisoFilter::kMax11: max_aniso=1; break;
     case x::AnisoFilter::kMax21: max_aniso=2; break;
     case x::AnisoFilter::kMax41: max_aniso=4; break;
     case x::AnisoFilter::kMax81: max_aniso=8; break;
     case x::AnisoFilter::kMax161: max_aniso=16; break;
     default: max_aniso=1; break;
   }
   bool base_map=mip==x::TextureFilter::kBaseMap;
   if (const uint32_t forced_aniso = forced_anisotropy;
       forced_aniso > 0 &&
       min == x::TextureFilter::kLinear &&
       mag == x::TextureFilter::kLinear &&
       !base_map &&
       fetch.mip_address != 0 &&
       fetch.mip_max_level > fetch.mip_min_level) {
     const NSUInteger clamped_aniso = NSUInteger(std::clamp(forced_aniso, 1u, 16u));
     max_aniso = std::max(max_aniso, clamped_aniso);
     mip = x::TextureFilter::kLinear;
     clamp_neg_lod = true;
   }
   if (out_max_aniso) *out_max_aniso = uint32_t(max_aniso);
   const uint64_t skey_bits =
       (uint64_t(uint32_t(mag) & 3u)) |
       (uint64_t(uint32_t(min) & 3u) << 2) |
       (uint64_t(uint32_t(mip) & 3u) << 4) |
       (uint64_t(uint32_t(ax) & 7u) << 6) |
       (uint64_t(uint32_t(ay) & 7u) << 9) |
       (uint64_t(uint32_t(az) & 7u) << 12) |
       (uint64_t(uint32_t(border_color) & 3u) << 15) |
       (uint64_t(uint32_t(max_aniso) & 31u) << 17) |
       (uint64_t(uint32_t(fetch.mip_min_level) & 15u) << 22) |
       (uint64_t(base_map ? 1u : 0u) << 26);
   struct SamplerFastSlot { void* dev = nullptr; uint64_t bits = 0; void* ptr = nullptr; };
   static std::array<SamplerFastSlot, 256> s_sampler_fast{};
   const size_t s_idx = size_t((skey_bits ^ (skey_bits >> 8) ^ (skey_bits >> 16)) & 255u);
   if (s_sampler_fast[s_idx].ptr && s_sampler_fast[s_idx].dev == (__bridge void*)d &&
       s_sampler_fast[s_idx].bits == skey_bits) {
     return (__bridge id<MTLSamplerState>)s_sampler_fast[s_idx].ptr;
   }
   static std::unordered_map<uint64_t,id<MTLSamplerState>> s_sampler_cache;
   const uint64_t map_key = skey_bits ^ (reinterpret_cast<uintptr_t>((__bridge void*)d) << 28);
   auto it_s = s_sampler_cache.find(map_key);
   id<MTLSamplerState> samp = (it_s != s_sampler_cache.end()) ? it_s->second : nil;
   if(!samp){
     auto sd=[MTLSamplerDescriptor new];
     sd.magFilter=mag==x::TextureFilter::kLinear?MTLSamplerMinMagFilterLinear:MTLSamplerMinMagFilterNearest;
     sd.minFilter=min==x::TextureFilter::kLinear?MTLSamplerMinMagFilterLinear:MTLSamplerMinMagFilterNearest;
     sd.mipFilter=mip==x::TextureFilter::kLinear?MTLSamplerMipFilterLinear:MTLSamplerMipFilterNearest;
     sd.sAddressMode=ax;sd.tAddressMode=ay;sd.rAddressMode=az;
     sd.borderColor=border_color;sd.maxAnisotropy=max_aniso;
     sd.lodMinClamp=fetch.mip_min_level;
     sd.lodMaxClamp=base_map?fetch.mip_min_level+0.25f:FLT_MAX;
     sd.supportArgumentBuffers=YES;
     samp=[d newSamplerStateWithDescriptor:sd];
     if(samp)s_sampler_cache.emplace(map_key, samp);
   }
   if (samp) s_sampler_fast[s_idx] = {(__bridge void*)d, skey_bits, (__bridge void*)samp};
   return samp;
 };

 // Populate pixel shader bindings (unretained: every texture/sampler is owned by a persistent cache or draw_keepalive).
 // Track valid slots via bitmasks so unpopulated slots need no upfront zeroing.
 std::array<__unsafe_unretained id<MTLTexture>, kMslMaxTextureBindings> msl_ps_textures;
 std::array<__unsafe_unretained id<MTLSamplerState>, kMslMaxSamplerBindings> msl_ps_samplers;
 std::array<float, kMslMaxSamplerBindings> msl_ps_lod_bias{};
 std::array<__unsafe_unretained id<MTLTexture>, kMslMaxTextureBindings> msl_vs_textures;
 std::array<__unsafe_unretained id<MTLSamplerState>, kMslMaxSamplerBindings> msl_vs_samplers;
 std::array<float, kMslMaxSamplerBindings> msl_vs_lod_bias;
 uint32_t ps_tex_mask = 0, ps_samp_mask = 0, vs_tex_mask = 0, vs_samp_mask = 0;

 for (const auto& tb : pixel_textures) {
   __unsafe_unretained id<MTLTexture> base = nil, view = nil;
   if (!load_texture_fetch(tb.fetch_constant, base, view)) return false;
   if (tb.bindless_descriptor_index < kMslMaxTextureBindings) {
     __unsafe_unretained id<MTLTexture> tex = tb.is_signed ? null_texture : view;
     if (tex) {
       msl_ps_textures[tb.bindless_descriptor_index] = tex;
       ps_tex_mask |= uint32_t{1} << tb.bindless_descriptor_index;
     }
   }
 }
 const bool reg_dirty_active = active_submission && active_submission->reg_dirty.active;
 for (const auto& sb : pixel_samplers) {
   const uint32_t bilinear_bit =
       (sb.fetch_constant < 32 && (bilinear_upsample_mask & (1u << sb.fetch_constant))) ? 1u : 0u;
   const uint32_t sb_key =
       (uint32_t(sb.mag_filter) & 3u) |
       ((uint32_t(sb.min_filter) & 3u) << 2) |
       ((uint32_t(sb.mip_filter) & 3u) << 4) |
       ((uint32_t(sb.aniso_filter) & 7u) << 6) |
       (bilinear_bit << 9);
   __unsafe_unretained id<MTLSamplerState> samp = nil;
   float bias = 0.0f;
   if (reg_dirty_active && !audit_enabled && sb.fetch_constant < 32) {
     const auto& sc_ent = active_submission->sampler_fetch_cache[sb.fetch_constant];
     if (sc_ent.sampler &&
         sc_ent.fetch_gen == active_submission->reg_dirty.fetch_slot_gen[sb.fetch_constant] &&
         sc_ent.sb_key == sb_key &&
         sc_ent.forced_aniso == forced_anisotropy &&
         sc_ent.device == (__bridge void*)d) {
       samp = sc_ent.sampler;
       bias = sc_ent.lod_bias;
     }
   }
   if (!samp) {
     bool clamp_neg_lod = false;
     uint32_t max_aniso_used = 1;
     const auto s_fetch = regs.GetTextureFetch(sb.fetch_constant);
     samp = create_sampler(sb, s_fetch, clamp_neg_lod, &max_aniso_used);
     if (!samp) { e = "pixel sampler creation failed"; return false; }
     bias = float(s_fetch.lod_bias) / 32.0f;
     if (clamp_neg_lod && bias < 0.0f) bias = 0.0f;
     if (reg_dirty_active && !audit_enabled && sb.fetch_constant < 32) {
       active_submission->sampler_fetch_cache[sb.fetch_constant] = {
           active_submission->reg_dirty.fetch_slot_gen[sb.fetch_constant],
           sb_key, forced_anisotropy, (__bridge void*)d, samp, bias};
     }
     if (audit_enabled) {
       auto& audit = UpscaleAuditState::Get();
       const bool is_hd = (sb.fetch_constant < 32 && ((hd_replaced_mask & (1u << sb.fetch_constant)) != 0));
       if (is_hd) {
         audit.hd_sampled_draws.fetch_add(1, std::memory_order_relaxed);
         if (s_fetch.mip_min_level == 0) audit.hd_mip0_allowed_draws.fetch_add(1, std::memory_order_relaxed);
         else audit.hd_lod_min_nonzero_draws.fetch_add(1, std::memory_order_relaxed);
       }
       const x::TextureFilter mip_f = sb.mip_filter == x::TextureFilter::kUseFetchConst ? s_fetch.mip_filter : sb.mip_filter;
       const bool base_map = (mip_f == x::TextureFilter::kBaseMap);
       std::lock_guard<std::mutex> alock(audit.mutex);
       if (!audit.has_lod_bias) {
         audit.min_lod_bias = double(bias);
         audit.max_lod_bias = double(bias);
         audit.has_lod_bias = true;
       } else {
         audit.min_lod_bias = std::min(audit.min_lod_bias, double(bias));
         audit.max_lod_bias = std::max(audit.max_lod_bias, double(bias));
       }
       if (audit.samplers.size() < UpscaleAuditState::kMaxUniqueSamplers) {
         audit.samplers.insert(UpscaleAuditState::SamplerRecord{
             uint32_t(s_fetch.mip_min_level), uint32_t(s_fetch.mip_max_level), bias,
             max_aniso_used, base_map, is_hd});
       }
     }
   }
   if (sb.bindless_descriptor_index < kMslMaxSamplerBindings) {
     msl_ps_samplers[sb.bindless_descriptor_index] = samp;
     msl_ps_lod_bias[sb.bindless_descriptor_index] = bias;
     ps_samp_mask |= uint32_t{1} << sb.bindless_descriptor_index;
   }
 }
 for (const auto& tb : shaders.vertex_textures) {
   __unsafe_unretained id<MTLTexture> base = nil, view = nil;
   if (!load_texture_fetch(tb.fetch_constant, base, view)) return false;
   if (tb.bindless_descriptor_index < kMslMaxTextureBindings) {
     __unsafe_unretained id<MTLTexture> tex = tb.is_signed ? null_texture : view;
     if (tex) {
       msl_vs_textures[tb.bindless_descriptor_index] = tex;
       vs_tex_mask |= uint32_t{1} << tb.bindless_descriptor_index;
     }
   }
 }
 if (!shaders.vertex_samplers.empty()) {
   msl_vs_lod_bias.fill(0.0f);
   for (const auto& sb : shaders.vertex_samplers) {
     bool clamp_neg_lod = false;
     const auto s_fetch = regs.GetTextureFetch(sb.fetch_constant);
     __unsafe_unretained id<MTLSamplerState> samp = create_sampler(sb, s_fetch, clamp_neg_lod);
     if (!samp) { e = "vertex sampler creation failed"; return false; }
     float bias = float(s_fetch.lod_bias) / 32.0f;
     if (clamp_neg_lod && bias < 0.0f) bias = 0.0f;
     if (sb.bindless_descriptor_index < kMslMaxSamplerBindings) {
       msl_vs_samplers[sb.bindless_descriptor_index] = samp;
       msl_vs_lod_bias[sb.bindless_descriptor_index] = bias;
       vs_samp_mask |= uint32_t{1} << sb.bindless_descriptor_index;
     }
   }
 }

 if(planar&&debug_evidence){std::ofstream metadata(dir/"planes.json");metadata<<plane_evidence.dump(2);metadata.close();if(!metadata){e="plane metadata write failed";return false;}}
 timing::Scope sys_vp_timing(timing::DrawSystemViewportSetup);
 const RenderScale rs{render_scale};
 const uint32_t int_scale = (render_scale == RenderScale::k1_5x) ? 1u : render_scale;
 const uint32_t bound_w = target ? target_w : depth_w;
 const uint32_t bound_h = target ? target_h : depth_h;
 struct ViewportScissorCache {
   std::array<uint32_t, 23> key{};
   rg::draw_state::HostViewport viewport{};
   rg::draw_state::Scissor scissor{};
   bool valid = false;
   bool gen_valid = false;
   const void* submission_tag = nullptr;
   uint32_t vp_gen = 0;
   uint64_t tiled_key = 0;
   uint32_t render_scale = 0;
   bool pixel_writes_depth = false;
   uint32_t bound_w = 0, bound_h = 0;
   bool half_pixel_offset = false;
 };
 static thread_local ViewportScissorCache cached;
 rg::draw_state::HostViewport vp;
 rg::draw_state::Scissor sc;
 const void* dirty_tag = reg_dirty_active ? static_cast<const void*>(&active_submission->reg_dirty) : nullptr;
 if (reg_dirty_active && !audit_enabled && cached.valid && cached.gen_valid &&
     cached.submission_tag == dirty_tag &&
     cached.vp_gen == active_submission->reg_dirty.vp_scissor_gen &&
     cached.tiled_key == active_submission->reg_dirty.tiled_state_key &&
     cached.render_scale == render_scale &&
     cached.pixel_writes_depth == shaders.pixel_writes_depth &&
     cached.bound_w == bound_w && cached.bound_h == bound_h &&
     cached.half_pixel_offset == half_pixel_offset) {
   vp = cached.viewport;
   sc = cached.scissor;
 } else {
   const std::array<uint32_t, 23> key{
         regs[x::Register::PA_CL_VPORT_XSCALE],
         regs[x::Register::PA_CL_VPORT_XOFFSET],
         regs[x::Register::PA_CL_VPORT_YSCALE],
         regs[x::Register::PA_CL_VPORT_YOFFSET],
         regs[x::Register::PA_CL_VPORT_ZSCALE],
         regs[x::Register::PA_CL_VPORT_ZOFFSET],
         regs[x::Register::PA_CL_VTE_CNTL],
         regs[x::Register::PA_SC_WINDOW_OFFSET],
         regs[x::Register::PA_SC_WINDOW_SCISSOR_TL],
         regs[x::Register::PA_SC_WINDOW_SCISSOR_BR],
         regs[x::Register::PA_SC_SCREEN_SCISSOR_TL],
         regs[x::Register::PA_SC_SCREEN_SCISSOR_BR],
         regs[x::Register::PA_CL_CLIP_CNTL],
         regs[x::Register::PA_SU_SC_MODE_CNTL],
         regs[x::Register::PA_SU_VTX_CNTL],
         regs[x::Register::RB_DEPTH_INFO],
         regs[x::Register::RB_SURFACE_INFO],
         depth.value, render_scale, uint32_t(shaders.pixel_writes_depth), bound_w, bound_h,
         uint32_t(half_pixel_offset)};
   if (!audit_enabled && cached.valid && cached.key == key) {
     vp = cached.viewport;
     sc = cached.scissor;
   } else {
     rg::draw_state::GetHostViewport(GetXenosSettingsForMetal(),regs,int_scale,int_scale,true,16384,16384,true,depth,false,false,shaders.pixel_writes_depth,vp);
     if(render_scale == RenderScale::k1_5x){
       for(unsigned axis=0;axis<2;++axis){
         const int32_t x0=vp.xy_offset[axis];
         const int32_t x1=x0+int32_t(vp.xy_extent[axis]);
         const int32_t hx0=(x0>=0)?int32_t(rs.HostCoord(uint32_t(x0))):-int32_t(rs.HostCoord(uint32_t(-x0)));
         const int32_t hx1=(x1>=0)?int32_t(rs.HostCoord(uint32_t(x1))):-int32_t(rs.HostCoord(uint32_t(-x1)));
         vp.xy_offset[axis]=hx0;
         vp.xy_extent[axis]=uint32_t(std::max(hx1-hx0,1));
       }
     }
    rg::draw_state::GetScissor(regs,sc);
     Rect host_sc{};
     if(!rs.Rectangle({sc.offset[0],sc.offset[1],sc.extent[0],sc.extent[1]},host_sc)){e="scaled scissor extent unsupported";return false;}
     sc.offset[0]=host_sc.x;sc.offset[1]=host_sc.y;sc.extent[0]=host_sc.width;sc.extent[1]=host_sc.height;
   }
   if (!audit_enabled) {
     cached = {key, vp, sc, true, reg_dirty_active, dirty_tag,
               reg_dirty_active ? active_submission->reg_dirty.vp_scissor_gen : 0u,
               reg_dirty_active ? active_submission->reg_dirty.tiled_state_key : 0ULL,
               render_scale, shaders.pixel_writes_depth, bound_w, bound_h, half_pixel_offset};
   }
 }
 const bool reuse_existing_enc = defer_draw && active_submission && active_submission->render_encoder &&
                                 active_submission->current_render_target == target &&
                                 active_submission->current_depth_target == depth_target;
 const bool temporal_active = active_submission && active_submission->temporal_enabled &&
                              target &&
                              target_w == active_submission->temporal_target_w &&
                              target_h == active_submission->temporal_target_h;
 const bool base_sys_clean = reuse_existing_enc && reg_dirty_active && !temporal_active && !audit_enabled &&
                             active_submission->encoder_state.has_base_sys &&
                             active_submission->encoder_state.base_sys_gen == active_submission->reg_dirty.sys_gen &&
                             active_submission->encoder_state.base_sys_vp_gen == active_submission->reg_dirty.vp_scissor_gen &&
                             active_submission->encoder_state.base_sys_tiled_key == active_submission->reg_dirty.tiled_state_key &&
                             active_submission->encoder_state.base_sys_prim == uint32_t(init.prim_type) &&
                             active_submission->encoder_state.base_sys_scaled_mask == scaled_texture_mask &&
                             active_submission->encoder_state.base_sys_render_scale == render_scale &&
                             active_submission->encoder_state.base_sys_bound_w == bound_w &&
                             active_submission->encoder_state.base_sys_bound_h == bound_h &&
                             active_submission->encoder_state.base_sys_pixel_writes_depth == shaders.pixel_writes_depth &&
                             active_submission->encoder_state.base_sys_half_pixel_offset == half_pixel_offset;
 MSLSystemConstants sys;
 const MSLSystemConstants* base_sys_ptr = nullptr;
 auto color_control=regs.Get<reg::RB_COLORCONTROL>();
 const auto pack_texture_constants = [&](MSLSystemConstants& constants, const auto& textures) {
   for (const auto& tb : textures) {
     const uint32_t slot = tb.fetch_constant;
     if (slot >= 32) continue;
     const auto fetch = regs.GetTextureFetch(slot);
     const uint32_t shift = (slot & 3u) * 8u;
     constants.texture_exp_adjust[slot >> 2] |= uint32_t(uint8_t(fetch.exp_adjust)) << shift;
   }
 };
 if (base_sys_clean) {
   base_sys_ptr = reinterpret_cast<const MSLSystemConstants*>(active_submission->encoder_state.cached_base_sys.data());
 } else {
   sys = MSLSystemConstants{};
   sys.textures_resolution_scaled = scaled_texture_mask;
   {
     const float sf = rs.Factor();
     sys.shader_resolution_scale[0] = sf;
     sys.shader_resolution_scale[1] = sf;
   }
   auto vte=regs.Get<reg::PA_CL_VTE_CNTL>();
   if(vte.vtx_xy_fmt)sys.flags|=kSysFlagXYDividedByW;
   if(vte.vtx_z_fmt)sys.flags|=kSysFlagZDividedByW;
   if(vte.vtx_w0_fmt)sys.flags|=kSysFlagWNotReciprocal;
   const bool is_line=rg::draw_state::IsPrimitiveLine(regs);
   const bool is_polygonal=!is_line && (init.prim_type!=x::PrimitiveType::kPointList);
   if(is_polygonal)sys.flags|=kSysFlagPrimitivePolygonal;
   if(is_line)sys.flags|=kSysFlagPrimitiveLine;
   auto depth_info=regs.Get<reg::RB_DEPTH_INFO>();
   if(depth_info.depth_format==x::DepthRenderTargetFormat::kD24FS8)sys.flags|=kSysFlagDepthFloat24;
   x::CompareFunction alpha_func=color_control.alpha_test_enable?color_control.alpha_func:x::CompareFunction::kAlways;
   sys.flags|=(uint32_t(alpha_func)<<kSysFlagAlphaPassIfLessShift);
   for(uint32_t i=0;i<4;++i){
     auto ci=regs.Get<reg::RB_COLOR_INFO>(reg::RB_COLOR_INFO::kRTRegisterIndices[i]);
     if(ci.color_format==x::ColorRenderTargetFormat::k_8_8_8_8_GAMMA)sys.flags|=(kSysFlagConvertColor0ToGamma<<i);
     uint32_t bits=0x3F800000u+(uint32_t(ci.color_exp_bias)<<23);
     std::memcpy(&sys.color_exp_bias[i],&bits,4);
   }
   sys.alpha_test_reference=regs.Get<float>(x::Register::RB_ALPHA_REF);
   sys.alpha_to_mask=color_control.alpha_to_mask_enable?(color_control.value>>24)|(1<<8):0;
   auto surface_info=regs.Get<reg::RB_SURFACE_INFO>();
   sys.sample_count_log2[0]=surface_info.msaa_samples>=x::MSAASamples::k4X?1:0;
   sys.sample_count_log2[1]=surface_info.msaa_samples>=x::MSAASamples::k2X?1:0;
   sys.vertex_index_endian=uint32_t(x::Endian::kNone);
   sys.vertex_index_offset=regs.Get<reg::VGT_INDX_OFFSET>().indx_offset;
   sys.vertex_index_min=regs.Get<reg::VGT_MIN_VTX_INDX>().min_indx;
   sys.vertex_index_max=regs.Get<reg::VGT_MAX_VTX_INDX>().max_indx;
   for(int i=0;i<3;++i){sys.ndc_scale[i]=vp.ndc_scale[i];sys.ndc_offset[i]=vp.ndc_offset[i];}
   if (temporal_active) {
     const bool is_3d_scene = (depth_target != nil) && depth.z_enable;
     const bool is_2d_ui = !is_3d_scene && !samples_resolved_rt && active_submission->temporal_prev_had_depth;
     if (is_3d_scene || is_2d_ui) {
       sys.ndc_offset[0] += 2.0f * active_submission->temporal_jitter_x / float(target_w);
       sys.ndc_offset[1] -= 2.0f * active_submission->temporal_jitter_y / float(target_h);
     }
     if (is_3d_scene) {
       active_submission->temporal_depth = depth_target;
       active_submission->temporal_depth_reversed =
           (depth.zfunc == x::CompareFunction::kGreater || depth.zfunc == x::CompareFunction::kGreaterEqual);
       if (depth.z_write_enable) {
         float vp_mat[16];
         std::memcpy(vp_mat, &regs[std::to_underlying(x::Register::SHADER_CONSTANT_000_X) + 8 * 4], 64);
         // Filter out degenerate/zero matrices
         if (std::isfinite(vp_mat[0]) && std::isfinite(vp_mat[15]) &&
             (std::fabs(vp_mat[3]) + std::fabs(vp_mat[7]) + std::fabs(vp_mat[11]) + std::fabs(vp_mat[15])) > 1e-4f) {
           active_submission->RecordTemporalVpCandidate(vp_mat);
         }
       }
     }
   }
   auto clip_reg=regs.Get<reg::PA_CL_CLIP_CNTL>();
   if(!clip_reg.clip_disable && clip_reg.ucp_ena){
     float* ucp_ptr=sys.user_clip_planes[0];
     uint32_t rem=clip_reg.ucp_ena;
     uint32_t idx;
     while(rex::bit_scan_forward(rem,&idx)){
       rem&=~(1u<<idx);
       std::memcpy(ucp_ptr,&regs[std::to_underlying(x::Register::PA_CL_UCP_0_X)+idx*4],16);
       ucp_ptr+=4;
     }
   }
   if(init.prim_type==x::PrimitiveType::kPointList){
     auto pa_su_point_minmax=regs.Get<reg::PA_SU_POINT_MINMAX>();
     auto pa_su_point_size=regs.Get<reg::PA_SU_POINT_SIZE>();
     sys.point_vertex_diameter_min=float(pa_su_point_minmax.min_size)*(2.0f/16.0f);
     sys.point_vertex_diameter_max=float(pa_su_point_minmax.max_size)*(2.0f/16.0f);
     sys.point_constant_diameter[0]=float(pa_su_point_size.width)*(2.0f/16.0f);
     sys.point_constant_diameter[1]=float(pa_su_point_size.height)*(2.0f/16.0f);
     sys.point_screen_diameter_to_ndc_radius[0]=rs.Factor()/std::max(vp.xy_extent[0],uint32_t(1));
     sys.point_screen_diameter_to_ndc_radius[1]=rs.Factor()/std::max(vp.xy_extent[1],uint32_t(1));
   }
   base_sys_ptr = &sys;
 }
 if(!vp.xy_extent[0]||!vp.xy_extent[1]||!sc.extent[0]||!sc.extent[1]||sc.offset[0]+sc.extent[0]>bound_w||sc.offset[1]+sc.extent[1]>bound_h){e="viewport/scissor outside target";return false;}
 if (audit_enabled) {
   auto& audit = UpscaleAuditState::Get();
   std::lock_guard<std::mutex> alock(audit.mutex);
   audit.viewports.insert(UpscaleAuditState::ViewportScissorRecord{
       double(vp.xy_extent[0]), double(vp.xy_extent[1]),
       sc.offset[0], sc.offset[1], sc.extent[0], sc.extent[1],
       bound_w, bound_h});
 }
 sys_vp_timing.Stop();
 const size_t vfloat_size=16*std::max(1u,shaders.vertex_constants.float_count),pfloat_size=16*std::max(1u,shaders.pixel_constants.float_count);
 timing::Scope snapshot_timing(timing::GuestSnapshot);
 __strong id<MTLBuffer> shared_owned = nil;
 __unsafe_unretained id<MTLBuffer> shared = active_submission
     ? active_submission->GuestMemoryBuffer(d, memory)
     : (shared_owned = GetSharedGuestMemoryBuffer(d, memory));
 snapshot_timing.Stop();timing::Snapshot(0);
 if(!shared){e="shared-memory buffer mapping failed";return false;}
 const uint8_t* shared_contents = (active_submission && shared == active_submission->shared_guest_memory)
     ? active_submission->shared_guest_memory_contents
     : static_cast<const uint8_t*>(shared.contents);
 const size_t shared_length = (active_submission && shared == active_submission->shared_guest_memory)
     ? (512u << 20)
     : shared.length;
 __unsafe_unretained id<MTLBuffer> draw_shared = shared;
 __strong id<MTLCommandBuffer> cmd_owned = nil;
 __unsafe_unretained id<MTLCommandBuffer> cmd = nil;
 if (active_submission && defer_draw) {
   cmd = BatchCommand(q, true);
 } else {
   cmd_owned = BatchCommand(q, defer_draw);
   cmd = cmd_owned;
 }
 std::unique_ptr<std::vector<std::pair<uint32_t, std::vector<uint8_t>>>> original_words;
  if(!defer_draw && !copies.empty()){
   original_words = std::make_unique<std::vector<std::pair<uint32_t, std::vector<uint8_t>>>>();
   for(auto& copy:copies){
   uint32_t physical=copy.address&0x1fffffff;
   if(copy.data && copy.size && uint64_t(physical)+copy.size <= shared_length){
     std::vector<uint8_t> orig(copy.size);
     std::memcpy(orig.data(), shared_contents + physical, copy.size);
     original_words->emplace_back(physical, std::move(orig));
     std::memcpy(const_cast<uint8_t*>(shared_contents) + physical, copy.data, copy.size);
   }
  }
 }
  if(debug_evidence){
  nlohmann::json vertices=nlohmann::json::array();
  for(uint32_t slot : active_vertex_slots){
    auto f=regs.GetVertexFetch(slot);uint64_t address=uint64_t(f.address)<<2,bytes=uint64_t(f.size)<<2;
    if(f.type!=x::FetchConstantType::kVertex||!bytes||address+bytes>shared_length){e="planar draw vertex fetch outside guest memory";return false;}
    // Capture only the bounded observed stream, never the 512 MB snapshot.
    if(bytes>(4u<<20)){e="planar vertex stream exceeds observed capture bound";return false;}
    auto file="vertex-fetch-"+std::to_string(slot)+".bin";if(debug_evidence){std::ofstream raw(dir/file,std::ios::binary);
    raw.write(reinterpret_cast<const char*>(shared_contents)+address,bytes);raw.close();if(!raw){e="vertex fetch evidence write failed";return false;}}
    vertices.push_back({{"slot",slot},{"address",address},{"size",bytes},{"file",file}});
  }
  if(debug_evidence){std::ofstream meta(dir/"vertex-fetches.json");meta<<vertices.dump(2);meta.close();if(!meta){e="vertex fetch metadata write failed";return false;}}
 }
 for(auto& copy:copies){uint32_t physical=copy.address&0x1fffffff;if(!copy.data||!copy.size||uint64_t(physical)+copy.size>shared_length){e="inline copy outside guest physical memory";return false;}
   if(debug_evidence)std::ofstream(dir/("inline-"+std::to_string(physical)+".bin"),std::ios::binary).write((const char*)copy.data,copy.size);}
 if(defer_draw){
   if (!UploadVertexStreams(d, shared_contents, regs, active_vertex_slots, copies,
                            vertex_ring_offsets, draw_shared, e)) return false;
 }
  __strong id<MTLBuffer> visibility = defer_draw ? nil : [d newBufferWithLength:8 options:MTLResourceStorageModeShared];
 bool blend_on=!(blend.color_srcblend==x::BlendFactor::kOne&&blend.color_destblend==x::BlendFactor::kZero&&blend.color_comb_fcn==x::BlendOp::kAdd&&blend.alpha_srcblend==x::BlendFactor::kOne&&blend.alpha_destblend==x::BlendFactor::kZero&&blend.alpha_comb_fcn==x::BlendOp::kAdd);

 auto color_mask_reg=regs.Get<reg::RB_COLOR_MASK>();
 MTLColorWriteMask write_mask=MTLColorWriteMaskNone;
 if(color_mask_reg.write_red0)write_mask|=MTLColorWriteMaskRed;
 if(color_mask_reg.write_green0)write_mask|=MTLColorWriteMaskGreen;
 if(color_mask_reg.write_blue0)write_mask|=MTLColorWriteMaskBlue;
 if(color_mask_reg.write_alpha0)write_mask|=MTLColorWriteMaskAlpha;

 const uint32_t sample_count=target?target_samples:(depth_target?depth_samples:1);
 const uint32_t color_fmt=target?target_fmt:0;

 // Key PSOs by device, translated programs, attachment formats, sample count, color write mask, blend, and alpha-to-coverage.
 timing::Scope bind_timing(timing::ResourceResidencyBind);
 const bool drop_fragment = (write_mask == MTLColorWriteMaskNone) && !coverage_only &&
     shaders.pixel_present && shaders.pixel_early_z_safe &&
     !shaders.pixel_writes_depth &&
     !color_control.alpha_test_enable && !color_control.alpha_to_mask_enable;
 const bool effective_pixel = shaders.pixel_present && !drop_fragment;

 const uint64_t effective_ph = effective_pixel ? ph : 0;
 const uint64_t effective_pmod = effective_pixel ? shaders.pixel_modification : 0;
 const uint32_t pso_flags = (effective_pixel ? 1u : 0u) | (blend_on ? 2u : 0u) |
                            (color_control.alpha_to_mask_enable ? 4u : 0u) | (coverage_only ? 8u : 0u) |
                            (shaders.is_msl ? (1u << 16) : 0u);
 __unsafe_unretained id<MTLRenderPipelineState> pipeline = nil;
 if (reuse_existing_enc && reg_dirty_active) {
   const auto& es = active_submission->encoder_state;
   if (es.pipeline && es.pso_vh == vh && es.pso_ph == effective_ph &&
       es.pso_vmod == shaders.vertex_modification && es.pso_pmod == effective_pmod &&
       es.pso_state_gen == active_submission->reg_dirty.pso_gen &&
       es.pso_color_fmt == color_fmt && es.pso_depth_fmt == depth_fmt &&
       es.pso_sample_count == sample_count && es.pso_render_scale == render_scale &&
       es.pso_flags == pso_flags) {
     pipeline = es.pipeline;
   }
 }
 if (!pipeline) {
   PipelineKey pso_key{};
   pso_key.device = (__bridge void*)d;
   pso_key.vh = vh;
   pso_key.vmod = shaders.vertex_modification;
   pso_key.ph = effective_ph;
   pso_key.pmod = effective_pmod;
   pso_key.color_fmt = color_fmt;
   pso_key.write_mask = uint32_t(write_mask);
   pso_key.blend_val = blend_on ? blend.value : 0;
   pso_key.depth_fmt = depth_fmt;
   pso_key.sample_count = sample_count;
   pso_key.render_scale = render_scale;
   pso_key.flags = pso_flags;
   pipeline = (__bridge id<MTLRenderPipelineState>)GetGuestPipeline(d, pso_key, shaders, e);
   if (!pipeline) return false;
 }
 size_t row=target?(target_w*4):0,size=target?(row*target_h):0;
 static id<MTLBuffer> s_draw_before = nil, s_draw_after = nil;
 static size_t s_draw_buf_size = 0;
 if (verify_pixels && target && (!s_draw_before || s_draw_buf_size < size)) {
   s_draw_buf_size = std::max(size, size_t(1280 * 720 * 4));
   s_draw_before = [d newBufferWithLength:s_draw_buf_size options:MTLResourceStorageModeShared];
   s_draw_after = [d newBufferWithLength:s_draw_buf_size options:MTLResourceStorageModeShared];
 }
 __unsafe_unretained id<MTLBuffer> before = verify_pixels ? s_draw_before : nil;
 __unsafe_unretained id<MTLBuffer> after = verify_pixels ? s_draw_after : nil;
 if(verify_pixels && target){auto blit=[cmd blitCommandEncoder];[blit copyFromTexture:target sourceSlice:0 sourceLevel:0 sourceOrigin:{} sourceSize:MTLSizeMake(target_w,target_h,1) toBuffer:before destinationOffset:0 destinationBytesPerRow:row destinationBytesPerImage:size];[blit endEncoding];}
  // Measure the authentic pipeline independently of whether its output bytes
  // differ from the loaded attachment. This buffer never supplies guest data.
  if(!defer_draw){
    if(!visibility||!visibility.contents){e="draw visibility buffer allocation failed";return false;}
    std::memset(visibility.contents,0,8);
  }
 __strong id<MTLRenderCommandEncoder> enc_owned = nil;
 __unsafe_unretained id<MTLRenderCommandEncoder> enc = nil;
 if(defer_draw && active_submission->current_render_target==target && active_submission->current_depth_target==depth_target)enc=active_submission->render_encoder;
 if(!enc){
   if(active_submission)active_submission->EndRender();
   auto pass=[MTLRenderPassDescriptor renderPassDescriptor];
   if(target){
     pass.colorAttachments[0].texture=target;
     pass.colorAttachments[0].loadAction=MTLLoadActionLoad;
     pass.colorAttachments[0].storeAction=defer_draw&&active_submission?MTLStoreActionUnknown:MTLStoreActionStore;
   }
   if(!defer_draw)pass.visibilityResultBuffer=visibility;
   if(depth_target){
     auto dAtt=pass.depthAttachment;dAtt.texture=depth_target;dAtt.loadAction=MTLLoadActionLoad;dAtt.storeAction=defer_draw&&active_submission?MTLStoreActionUnknown:MTLStoreActionStore;
     auto sAtt=pass.stencilAttachment;sAtt.texture=depth_target;sAtt.loadAction=MTLLoadActionLoad;sAtt.storeAction=defer_draw&&active_submission?MTLStoreActionUnknown:MTLStoreActionStore;
   }
   ConsumedLoadClear color_clear{}, ds_clear{};
   auto* tracker = MetalDeferredClearTracker::GetActiveTracker();
   if(tracker && tracker->IsEnabled()){
     if(tracker->ConsumeForDrawPass(target, depth_target, color_clear, ds_clear)){
       if(color_clear.use_clear_color && target){
         pass.colorAttachments[0].loadAction = MTLLoadActionClear;
         pass.colorAttachments[0].clearColor = MTLClearColorMake(
             color_clear.color_rgba[0], color_clear.color_rgba[1],
             color_clear.color_rgba[2], color_clear.color_rgba[3]);
       }
       if(ds_clear.use_clear_depth && depth_target){
         pass.depthAttachment.loadAction = MTLLoadActionClear;
         pass.depthAttachment.clearDepth = ds_clear.clear_depth;
       }
       if(ds_clear.use_clear_stencil && depth_target){
         pass.stencilAttachment.loadAction = MTLLoadActionClear;
         pass.stencilAttachment.clearStencil = ds_clear.clear_stencil;
       }
       auto census = MetalGpuCensus::GetGlobalInstance();
       if(census && census->IsEnabled()){
         census->NoteDeferredClearMergedIntoDraw(MetalGpuCensus::encoding_frame_id);
       }
     }
   }
   id<MTLRenderCommandEncoder> created_enc = [cmd renderCommandEncoderWithDescriptor:pass];
   if(!created_enc){e="draw encoder allocation failed";return false;}
   auto census = MetalGpuCensus::GetGlobalInstance();
   if(census && census->IsEnabled()){
     AttachmentSignature sig{};
     if(target){sig.width=target_w;sig.height=target_h;sig.sample_count=uint8_t(target_samples);sig.color_pixel_format=target_fmt;}
     if(depth_target){if(!target){sig.width=depth_w;sig.height=depth_h;sig.sample_count=uint8_t(depth_samples);}sig.depth_pixel_format=depth_fmt;}
     sig.color_load_action=pass.colorAttachments[0].loadAction;sig.color_store_action=pass.colorAttachments[0].storeAction;
     sig.depth_load_action=pass.depthAttachment.loadAction;sig.depth_store_action=pass.depthAttachment.storeAction;
     sig.stencil_load_action=pass.stencilAttachment.loadAction;sig.stencil_store_action=pass.stencilAttachment.storeAction;
     census->LabelEncoder(created_enc, EncoderRole::kDrawAttachmentGroup, sig);
     census->RecordEncoderStart(MetalGpuCensus::encoding_frame_id, EncoderKind::kRender, EncoderRole::kDrawAttachmentGroup,
                               EncoderBreakReason::kChangedAttachments, ClearEligibility::kNone, sig);
   }
   if(defer_draw){
     active_submission->render_encoder=created_enc;
     active_submission->current_render_target=target;
     active_submission->current_depth_target=depth_target;
     active_submission->encoder_state.Reset();
     enc = created_enc;
   } else {
     enc_owned = created_enc;
     enc = enc_owned;
   }
 }
 const bool can_dedup = active_submission && (active_submission->render_encoder == enc);
 if (can_dedup) {
   auto& es = active_submission->encoder_state;
   if (es.pipeline != pipeline) {
     [enc setRenderPipelineState:pipeline];
     es.pipeline = pipeline;
   } else {
     if (timing::active) ++timing::active->counters.pso_skips;
   }
   if (reg_dirty_active) {
     es.pso_vh = vh;
     es.pso_ph = effective_ph;
     es.pso_vmod = shaders.vertex_modification;
     es.pso_pmod = effective_pmod;
     es.pso_state_gen = active_submission->reg_dirty.pso_gen;
     es.pso_color_fmt = color_fmt;
     es.pso_depth_fmt = depth_fmt;
     es.pso_sample_count = sample_count;
     es.pso_render_scale = render_scale;
     es.pso_flags = pso_flags;
   }
 } else {
   [enc setRenderPipelineState:pipeline];
 }
 if(depth_target){
   if (can_dedup && reg_dirty_active && active_submission->encoder_state.has_dss &&
       active_submission->encoder_state.dss_state_gen == active_submission->reg_dirty.dss_gen) {
     if (timing::active) ++timing::active->counters.dss_skips;
   } else {
     __unsafe_unretained id<MTLDepthStencilState> dss =
         (__bridge id<MTLDepthStencilState>)GetDepthStencilState(
             d, regs, depth, regs.Get<reg::RB_STENCILREFMASK>());
     if(!dss){e="depth stencil state creation failed";return false;}
     if (can_dedup) {
       if (!active_submission->encoder_state.has_dss || active_submission->encoder_state.dss != dss) {
         [enc setDepthStencilState:dss];
         active_submission->encoder_state.dss = dss;
         active_submission->encoder_state.has_dss = true;
       } else {
         if (timing::active) ++timing::active->counters.dss_skips;
       }
       if (reg_dirty_active) {
         active_submission->encoder_state.dss_state_gen = active_submission->reg_dirty.dss_gen;
       }
     } else {
       [enc setDepthStencilState:dss];
     }
   }
   if(depth.stencil_enable){
     auto masks_front=regs.Get<reg::RB_STENCILREFMASK>();
     auto masks_back=regs.Get<reg::RB_STENCILREFMASK>(x::Register::RB_STENCILREFMASK_BF);
     uint32_t front_ref = masks_front.stencilref;
     uint32_t back_ref = depth.backface_enable?masks_back.stencilref:masks_front.stencilref;
     if (!can_dedup ||
         active_submission->encoder_state.stencil_ref_front != front_ref ||
         active_submission->encoder_state.stencil_ref_back != back_ref) {
       [enc setStencilFrontReferenceValue:front_ref backReferenceValue:back_ref];
       if (can_dedup) {
         active_submission->encoder_state.stencil_ref_front = front_ref;
         active_submission->encoder_state.stencil_ref_back = back_ref;
       }
     }
   }
 }
  {
    alignas(16) uint8_t vfb_scratch[4096];
    alignas(16) uint8_t pfb_scratch[4096];
    alignas(16) uint8_t fetches_local[768];
    auto* es = can_dedup ? &active_submission->encoder_state : nullptr;
    if (es) static_assert(sizeof(*base_sys_ptr) == sizeof(es->cached_base_sys));
    if (es && reg_dirty_active && !base_sys_clean && !temporal_active && !audit_enabled) {
      std::memcpy(es->cached_base_sys.data(), base_sys_ptr, sizeof(*base_sys_ptr));
      es->has_base_sys = true;
      es->base_sys_gen = active_submission->reg_dirty.sys_gen;
      es->base_sys_vp_gen = active_submission->reg_dirty.vp_scissor_gen;
      es->base_sys_tiled_key = active_submission->reg_dirty.tiled_state_key;
      es->base_sys_prim = uint32_t(init.prim_type);
      es->base_sys_scaled_mask = scaled_texture_mask;
      es->base_sys_render_scale = render_scale;
      es->base_sys_bound_w = bound_w;
      es->base_sys_bound_h = bound_h;
      es->base_sys_pixel_writes_depth = shaders.pixel_writes_depth;
      es->base_sys_half_pixel_offset = half_pixel_offset;
      es->ps_sys_base_matched = false;
    } else if (es && (temporal_active || audit_enabled)) {
      es->has_base_sys = false;
      es->ps_sys_base_matched = false;
    }
    const bool has_vs_tex_or_samp = !shaders.vertex_textures.empty() || !shaders.vertex_samplers.empty();
    const bool vs_sys_clean = es && base_sys_clean && !has_vs_tex_or_samp && es->has_vs_sys && es->vs_sys_from_base;
    const MSLSystemConstants* vs_sys_ptr = base_sys_ptr;
    MSLSystemConstants msl_vs_sys;
    if (!vs_sys_clean && has_vs_tex_or_samp) {
      msl_vs_sys = *base_sys_ptr;
      if (!shaders.vertex_textures.empty()) pack_texture_constants(msl_vs_sys, shaders.vertex_textures);
      if (!shaders.vertex_samplers.empty()) {
        std::memcpy(msl_vs_sys.lod_bias, msl_vs_lod_bias.data(), sizeof(msl_vs_sys.lod_bias));
      }
      vs_sys_ptr = &msl_vs_sys;
    }
    bool skip_vs_fetches = false;
    if (shaders.vertex_fetches_bytes) {
      if (es && reg_dirty_active &&
          es->bound_vs_fetches_size == shaders.vertex_fetches_bytes &&
          es->vs_fetches_gen == active_submission->reg_dirty.fetch_all_gen) {
        if (!defer_draw) {
          skip_vs_fetches = true;
        } else if (active_vertex_slots.size() <= 4 &&
                   active_vertex_slots.size() == es->vs_fetches_slot_count) {
          bool same_slots = true;
          for (size_t si = 0; si < active_vertex_slots.size(); ++si) {
            const uint8_t sl = active_vertex_slots[si];
            if (es->vs_fetches_slots[si] != sl ||
                es->vs_fetches_offsets[si] != vertex_ring_offsets[sl]) {
              same_slots = false;
              break;
            }
          }
          skip_vs_fetches = same_slots;
        }
      }
      if (!skip_vs_fetches) {
        std::memcpy(fetches_local, &regs[x::Register::SHADER_CONSTANT_FETCH_00_0],
                    shaders.vertex_fetches_bytes);
        if (defer_draw) {
          for (uint32_t slot : active_vertex_slots) {
            auto f = regs.GetVertexFetch(slot);
            if ((slot + 1) * sizeof(f) > shaders.vertex_fetches_bytes) continue;
            f.address = vertex_ring_offsets[slot] / 4;
            std::memcpy(fetches_local + slot * sizeof(f), &f, sizeof(f));
          }
        }
      }
    }
    if (!vs_sys_clean) {
      if (es) static_assert(sizeof(*vs_sys_ptr) == sizeof(es->bound_vs_sys));
      if (!es || !es->has_vs_sys ||
          std::memcmp(es->bound_vs_sys.data(), vs_sys_ptr, sizeof(*vs_sys_ptr)) != 0) {
        [enc setVertexBytes:vs_sys_ptr length:sizeof(*vs_sys_ptr) atIndex:0];
        if (es) {
          std::memcpy(es->bound_vs_sys.data(), vs_sys_ptr, sizeof(*vs_sys_ptr));
          es->has_vs_sys = true;
        }
      }
      if (es) {
        es->vs_sys_from_base = reg_dirty_active && !has_vs_tex_or_samp && !temporal_active && !audit_enabled;
      }
    }
    if (shaders.vertex_layout.uses_bool_or_loop) {
      if (!es || !reg_dirty_active || !es->has_vs_bl ||
          es->bound_vs_bl_gen != active_submission->reg_dirty.bool_loop_gen) {
        const void* vs_bl_ptr = &regs[x::Register::SHADER_CONSTANT_BOOL_000_031];
        if (!es || !es->has_vs_bl || std::memcmp(es->bound_vs_bl.data(), vs_bl_ptr, 160) != 0) {
          [enc setVertexBytes:vs_bl_ptr length:160 atIndex:1];
          if (es) {
            std::memcpy(es->bound_vs_bl.data(), vs_bl_ptr, 160);
            es->has_vs_bl = true;
          }
        }
        if (es && reg_dirty_active) es->bound_vs_bl_gen = active_submission->reg_dirty.bool_loop_gen;
      }
    }
    if (shaders.vertex_constants.float_count > 0) {
      const bool vs_clean = es && reg_dirty_active &&
                            es->bound_vfb_size != 0 &&
                            es->bound_vfb_size == vfloat_size &&
                            es->bound_vfb_vh == vh &&
                            es->bound_vfb_vmod == shaders.vertex_modification &&
                            (es->vs_dirty_blocks & shaders.vertex_layout.used_block_mask) == 0;
      if (!vs_clean) {
        const void* vfb_local = shaders.vertex_layout.Pack(
            &regs[x::Register::SHADER_CONSTANT_000_X], vfb_scratch);
        if (!es || vfloat_size > es->bound_vfb.size() ||
            es->bound_vfb_size != vfloat_size ||
            std::memcmp(es->bound_vfb.data(), vfb_local, vfloat_size) != 0) {
          [enc setVertexBytes:vfb_local length:vfloat_size atIndex:2];
          if (es && vfloat_size <= es->bound_vfb.size()) {
            std::memcpy(es->bound_vfb.data(), vfb_local, vfloat_size);
            es->bound_vfb_size = vfloat_size;
          } else if (es) {
            es->bound_vfb_size = 0;
          }
        }
        if (es && reg_dirty_active) {
          es->bound_vfb_vh = vh;
          es->bound_vfb_vmod = shaders.vertex_modification;
          es->vs_dirty_blocks &= ~shaders.vertex_layout.used_block_mask;
        }
      }
    }
    if (shaders.vertex_fetches_bytes && !skip_vs_fetches) {
      if (!es || shaders.vertex_fetches_bytes > es->bound_vs_fetches.size() ||
          es->bound_vs_fetches_size != shaders.vertex_fetches_bytes ||
          std::memcmp(es->bound_vs_fetches.data(), fetches_local, shaders.vertex_fetches_bytes) != 0) {
        [enc setVertexBytes:fetches_local length:shaders.vertex_fetches_bytes atIndex:3];
        if (es && shaders.vertex_fetches_bytes <= es->bound_vs_fetches.size()) {
          std::memcpy(es->bound_vs_fetches.data(), fetches_local, shaders.vertex_fetches_bytes);
          es->bound_vs_fetches_size = shaders.vertex_fetches_bytes;
        } else if (es) {
          es->bound_vs_fetches_size = 0;
        }
      }
      if (es && reg_dirty_active) {
        es->vs_fetches_gen = active_submission->reg_dirty.fetch_all_gen;
        if (!defer_draw) {
          es->vs_fetches_slot_count = 0;
        } else if (active_vertex_slots.size() <= 4) {
          es->vs_fetches_slot_count = uint32_t(active_vertex_slots.size());
          for (size_t si = 0; si < active_vertex_slots.size(); ++si) {
            const uint8_t sl = active_vertex_slots[si];
            es->vs_fetches_slots[si] = sl;
            es->vs_fetches_offsets[si] = vertex_ring_offsets[sl];
          }
        } else {
          es->vs_fetches_slot_count = UINT32_MAX;
        }
      }
    }
    if (!can_dedup || active_submission->encoder_state.bound_views != draw_shared) {
      [enc setVertexBuffer:draw_shared offset:0 atIndex:4];
      if (can_dedup) active_submission->encoder_state.bound_views = draw_shared;
    }
    for (const auto& tb : shaders.vertex_textures) {
      if (tb.bindless_descriptor_index < kMslMaxTextureBindings &&
          (vs_tex_mask & (uint32_t{1} << tb.bindless_descriptor_index))) {
        const void* resource = (__bridge const void*)msl_vs_textures[tb.bindless_descriptor_index];
        if (!es || es->bound_vs_textures[tb.bindless_descriptor_index] != resource) {
          [enc setVertexTexture:msl_vs_textures[tb.bindless_descriptor_index] atIndex:tb.bindless_descriptor_index];
          if (es) es->bound_vs_textures[tb.bindless_descriptor_index] = resource;
        }
      }
    }
    for (const auto& sb : shaders.vertex_samplers) {
      if (sb.bindless_descriptor_index < kMslMaxSamplerBindings &&
          (vs_samp_mask & (uint32_t{1} << sb.bindless_descriptor_index))) {
        const void* resource = (__bridge const void*)msl_vs_samplers[sb.bindless_descriptor_index];
        if (!es || es->bound_vs_samplers[sb.bindless_descriptor_index] != resource) {
          [enc setVertexSamplerState:msl_vs_samplers[sb.bindless_descriptor_index] atIndex:sb.bindless_descriptor_index];
          if (es) es->bound_vs_samplers[sb.bindless_descriptor_index] = resource;
        }
      }
    }
    if (effective_pixel) {
      const bool ps_sys_clean = es && base_sys_clean && es->has_ps_sys && es->ps_sys_base_matched &&
                                es->ps_sys_fetch_all_gen == active_submission->reg_dirty.fetch_all_gen &&
                                es->ps_sys_ph == ph &&
                                es->ps_sys_pmod == shaders.pixel_modification &&
                                es->ps_sys_bilinear_mask == bilinear_upsample_mask &&
                                es->ps_sys_forced_aniso == forced_anisotropy;
      if (!ps_sys_clean) {
        MSLSystemConstants msl_ps_sys = *base_sys_ptr;
        for (const auto& tb : pixel_textures) {
          const uint32_t slot = tb.fetch_constant;
          if (slot < 32) {
            msl_ps_sys.texture_swizzled_signs[slot >> 2] |=
                uint32_t(x::SwizzleSigns(regs.GetTextureFetch(slot))) << ((slot & 3u) * 8u);
          }
        }
        pack_texture_constants(msl_ps_sys, pixel_textures);
        std::memcpy(msl_ps_sys.lod_bias, msl_ps_lod_bias.data(), sizeof(msl_ps_sys.lod_bias));
        if (!es || !es->has_ps_sys ||
            std::memcmp(es->bound_ps_sys.data(), &msl_ps_sys, sizeof(msl_ps_sys)) != 0) {
          [enc setFragmentBytes:&msl_ps_sys length:sizeof(msl_ps_sys) atIndex:0];
          if (es) {
            std::memcpy(es->bound_ps_sys.data(), &msl_ps_sys, sizeof(msl_ps_sys));
            es->has_ps_sys = true;
          }
        }
        if (es && reg_dirty_active && !temporal_active && !audit_enabled) {
          es->ps_sys_base_matched = true;
          es->ps_sys_fetch_all_gen = active_submission->reg_dirty.fetch_all_gen;
          es->ps_sys_ph = ph;
          es->ps_sys_pmod = shaders.pixel_modification;
          es->ps_sys_bilinear_mask = bilinear_upsample_mask;
          es->ps_sys_forced_aniso = forced_anisotropy;
        }
      }
      if (shaders.pixel_layout.uses_bool_or_loop) {
        if (!es || !reg_dirty_active || !es->has_ps_bl ||
            es->bound_ps_bl_gen != active_submission->reg_dirty.bool_loop_gen) {
          const void* ps_bl_ptr = &regs[x::Register::SHADER_CONSTANT_BOOL_000_031];
          if (!es || !es->has_ps_bl || std::memcmp(es->bound_ps_bl.data(), ps_bl_ptr, 160) != 0) {
            [enc setFragmentBytes:ps_bl_ptr length:160 atIndex:1];
            if (es) {
              std::memcpy(es->bound_ps_bl.data(), ps_bl_ptr, 160);
              es->has_ps_bl = true;
            }
          }
          if (es && reg_dirty_active) es->bound_ps_bl_gen = active_submission->reg_dirty.bool_loop_gen;
        }
      }
      if (shaders.pixel_constants.float_count > 0) {
        const bool ps_clean = es && reg_dirty_active &&
                              es->bound_pfb_size != 0 &&
                              es->bound_pfb_size == pfloat_size &&
                              es->bound_pfb_ph == ph &&
                              es->bound_pfb_pmod == shaders.pixel_modification &&
                              (es->ps_dirty_blocks & shaders.pixel_layout.used_block_mask) == 0;
        if (!ps_clean) {
          const void* pfb_local = shaders.pixel_layout.Pack(
              &regs[x::Register::SHADER_CONSTANT_256_X], pfb_scratch);
          if (!es || pfloat_size > es->bound_pfb.size() ||
              es->bound_pfb_size != pfloat_size ||
              std::memcmp(es->bound_pfb.data(), pfb_local, pfloat_size) != 0) {
            [enc setFragmentBytes:pfb_local length:pfloat_size atIndex:2];
            if (es && pfloat_size <= es->bound_pfb.size()) {
              std::memcpy(es->bound_pfb.data(), pfb_local, pfloat_size);
              es->bound_pfb_size = pfloat_size;
            } else if (es) {
              es->bound_pfb_size = 0;
            }
          }
          if (es && reg_dirty_active) {
            es->bound_pfb_ph = ph;
            es->bound_pfb_pmod = shaders.pixel_modification;
            es->ps_dirty_blocks &= ~shaders.pixel_layout.used_block_mask;
          }
        }
      }
      if (shaders.pixel_uses_fetches) {
        if (!es || !reg_dirty_active || !es->has_ps_fetches ||
            es->bound_ps_fetches_gen != active_submission->reg_dirty.fetch_all_gen) {
          const void* ps_fetch_ptr = &regs[x::Register::SHADER_CONSTANT_FETCH_00_0];
          if (!es || !es->has_ps_fetches ||
              std::memcmp(es->bound_ps_fetches.data(), ps_fetch_ptr, 768) != 0) {
            [enc setFragmentBytes:ps_fetch_ptr length:768 atIndex:3];
            if (es) {
              std::memcpy(es->bound_ps_fetches.data(), ps_fetch_ptr, 768);
              es->has_ps_fetches = true;
            }
          }
          if (es && reg_dirty_active) es->bound_ps_fetches_gen = active_submission->reg_dirty.fetch_all_gen;
        }
      }
      uint32_t dirty_textures = 0;
      for (const auto& binding : pixel_textures) {
        const auto slot = binding.bindless_descriptor_index;
        if (slot < kMslMaxTextureBindings && (ps_tex_mask & (uint32_t{1} << slot))) {
          const void* resource = (__bridge const void*)msl_ps_textures[slot];
          if (!es || es->bound_ps_textures[slot] != resource) {
            dirty_textures |= uint32_t{1} << slot;
            if (es) es->bound_ps_textures[slot] = resource;
          }
        }
      }
      uint32_t dirty_samplers = 0;
      for (const auto& binding : pixel_samplers) {
        const auto slot = binding.bindless_descriptor_index;
        if (slot < kMslMaxSamplerBindings && (ps_samp_mask & (uint32_t{1} << slot))) {
          const void* resource = (__bridge const void*)msl_ps_samplers[slot];
          if (!es || es->bound_ps_samplers[slot] != resource) {
            dirty_samplers |= uint32_t{1} << slot;
            if (es) es->bound_ps_samplers[slot] = resource;
          }
        }
      }
      // Bind contiguous runs so gaps keep their previous encoder bindings.
      static_assert(kMslMaxTextureBindings <= 32 && kMslMaxSamplerBindings <= 32);
      auto bind_dirty_ranges = [](uint32_t mask, auto bind) {
        while (mask) {
          const unsigned start = std::countr_zero(mask);
          const unsigned count = std::countr_one(mask >> start);
          bind(start, count);
          mask &= ~(uint32_t(UINT32_MAX >> (32 - count)) << start);
        }
      };
      bind_dirty_ranges(dirty_textures, [&](unsigned start, unsigned count) {
        if (count == 1) {
          [enc setFragmentTexture:msl_ps_textures[start] atIndex:start];
        } else {
          [enc setFragmentTextures:msl_ps_textures.data() + start
                         withRange:NSMakeRange(start, count)];
        }
      });
      bind_dirty_ranges(dirty_samplers, [&](unsigned start, unsigned count) {
        if (count == 1) {
          [enc setFragmentSamplerState:msl_ps_samplers[start] atIndex:start];
        } else {
          [enc setFragmentSamplerStates:msl_ps_samplers.data() + start
                              withRange:NSMakeRange(start, count)];
        }
      });
    }
  }

 if (can_dedup) {
   const auto& es = active_submission->encoder_state;
   if (!es.has_viewport ||
       es.viewport.originX != double(vp.xy_offset[0]) || es.viewport.originY != double(vp.xy_offset[1]) ||
       es.viewport.width != double(vp.xy_extent[0]) || es.viewport.height != double(vp.xy_extent[1]) ||
       es.viewport.znear != vp.z_min || es.viewport.zfar != vp.z_max) {
     MTLViewport v = {double(vp.xy_offset[0]),double(vp.xy_offset[1]),double(vp.xy_extent[0]),double(vp.xy_extent[1]),vp.z_min,vp.z_max};
     [enc setViewport:v];
     active_submission->encoder_state.viewport = v;
     active_submission->encoder_state.has_viewport = true;
   } else {
     if (timing::active) ++timing::active->counters.viewport_skips;
   }
   if (!es.has_scissor ||
       es.scissor.x != sc.offset[0] || es.scissor.y != sc.offset[1] ||
       es.scissor.width != sc.extent[0] || es.scissor.height != sc.extent[1]) {
     MTLScissorRect r = {sc.offset[0],sc.offset[1],sc.extent[0],sc.extent[1]};
     [enc setScissorRect:r];
     active_submission->encoder_state.scissor = r;
     active_submission->encoder_state.has_scissor = true;
   } else {
     if (timing::active) ++timing::active->counters.scissor_skips;
   }
 } else {
   [enc setViewport:{double(vp.xy_offset[0]),double(vp.xy_offset[1]),double(vp.xy_extent[0]),double(vp.xy_extent[1]),vp.z_min,vp.z_max}];
   [enc setScissorRect:{sc.offset[0],sc.offset[1],sc.extent[0],sc.extent[1]}];
 }

 const bool skip_raster = can_dedup && reg_dirty_active &&
                          active_submission->encoder_state.has_raster_state &&
                          active_submission->encoder_state.raster_state_gen == active_submission->reg_dirty.raster_gen &&
                          active_submission->encoder_state.raster_render_scale == render_scale;
 if (!skip_raster) {
   MTLWinding cur_winding = mode.face?MTLWindingClockwise:MTLWindingCounterClockwise;
   if (!can_dedup || !active_submission->encoder_state.has_winding || active_submission->encoder_state.winding != cur_winding) {
     [enc setFrontFacingWinding:cur_winding];
     if (can_dedup) {
       active_submission->encoder_state.winding = cur_winding;
       active_submission->encoder_state.has_winding = true;
     }
   }

   MTLCullMode cur_cull = mode.cull_front&&mode.cull_back?MTLCullModeNone:mode.cull_front?MTLCullModeFront:mode.cull_back?MTLCullModeBack:MTLCullModeNone;
   if (!can_dedup || !active_submission->encoder_state.has_cull_mode || active_submission->encoder_state.cull_mode != cur_cull) {
     [enc setCullMode:cur_cull];
     if (can_dedup) {
       active_submission->encoder_state.cull_mode = cur_cull;
       active_submission->encoder_state.has_cull_mode = true;
     }
   }
   if(mode.cull_front&&mode.cull_back){e="both faces culled";return false;}

   float br=regs.Get<float>(x::Register::RB_BLEND_RED);
   float bg=regs.Get<float>(x::Register::RB_BLEND_GREEN);
   float bb=regs.Get<float>(x::Register::RB_BLEND_BLUE);
   float ba=regs.Get<float>(x::Register::RB_BLEND_ALPHA);

   const auto* blend_state = can_dedup ? &active_submission->encoder_state : nullptr;
   if (!blend_state || !blend_state->has_blend_color ||
       blend_state->blend_color.r != br || blend_state->blend_color.g != bg ||
       blend_state->blend_color.b != bb || blend_state->blend_color.a != ba) {
     [enc setBlendColorRed:br green:bg blue:bb alpha:ba];
     if (can_dedup) {
       active_submission->encoder_state.blend_color = {br, bg, bb, ba};
       active_submission->encoder_state.has_blend_color = true;
     }
   }

   float depth_bias = 0.0f, depth_slope = 0.0f;
   if (mode.poly_offset_front_enable || mode.poly_offset_back_enable) {
     float front_scale = regs.Get<float>(x::Register::PA_SU_POLY_OFFSET_FRONT_SCALE);
     float front_offset = regs.Get<float>(x::Register::PA_SU_POLY_OFFSET_FRONT_OFFSET);
     depth_slope = front_scale * x::kPolygonOffsetScaleSubpixelUnit * RenderScale{render_scale}.Factor();
     depth_bias = front_offset * rg::draw_state::kD3D10PolygonOffsetFactorUnorm24;
   }
   if (!can_dedup || !active_submission->encoder_state.has_depth_bias ||
       active_submission->encoder_state.depth_bias.bias != depth_bias ||
       active_submission->encoder_state.depth_bias.slope != depth_slope) {
     [enc setDepthBias:depth_bias slopeScale:depth_slope clamp:0.0f];
     if (can_dedup) {
       active_submission->encoder_state.depth_bias = {depth_bias, depth_slope, 0.0f};
       active_submission->encoder_state.has_depth_bias = true;
     }
   }

   MTLTriangleFillMode cur_fill = (mode.poly_mode != x::PolygonModeEnable::kDisabled &&
       (mode.polymode_front_ptype == x::PolygonType::kLines || mode.polymode_back_ptype == x::PolygonType::kLines))
       ? MTLTriangleFillModeLines : MTLTriangleFillModeFill;
   if (!can_dedup || !active_submission->encoder_state.has_fill_mode || active_submission->encoder_state.fill_mode != cur_fill) {
     [enc setTriangleFillMode:cur_fill];
     if (can_dedup) {
       active_submission->encoder_state.fill_mode = cur_fill;
       active_submission->encoder_state.has_fill_mode = true;
     }
   }
   if (can_dedup && reg_dirty_active) {
     active_submission->encoder_state.has_raster_state = true;
     active_submission->encoder_state.raster_state_gen = active_submission->reg_dirty.raster_gen;
     active_submission->encoder_state.raster_render_scale = render_scale;
   }
 }
 bind_timing.Stop();
  timing::Scope enc_timing(timing::MetalStateDrawEncoding);
  if(!defer_draw)[enc setVisibilityResultMode:MTLVisibilityResultModeCounting offset:0];
  auto emit_draw_indexed = [&](MTLPrimitiveType prim, NSUInteger count, MTLIndexType itype,
                               id<MTLBuffer> ibuf, NSUInteger ioff) {
    [enc drawIndexedPrimitives:prim indexCount:count indexType:itype indexBuffer:ibuf indexBufferOffset:ioff];
  };
  auto emit_draw_primitives = [&](MTLPrimitiveType prim, NSUInteger start, NSUInteger count) {
    [enc drawPrimitives:prim vertexStart:start vertexCount:count];
  };
  if(is_dma){
    const auto idx_type = init.index_size==x::IndexFormat::kInt16 ? MTLIndexTypeUInt16 : MTLIndexTypeUInt32;
    if(is_quads){
      const uint32_t num_quads=init.num_indices/4,total=num_quads*6;
      if(init.index_size==x::IndexFormat::kInt16){
        const uint16_t* src_idx=reinterpret_cast<const uint16_t*>(dma_indices_contents);
        const size_t conv_bytes = total * sizeof(uint16_t);
        auto alloc = AllocateIndexScratch(d, conv_bytes, e);
        if(!alloc.buffer) return false;
        uint16_t* conv = reinterpret_cast<uint16_t*>(alloc.contents);
        {
          timing::Scope conv_timing(timing::IndexDecodeConversion);
          for(uint32_t quad=0;quad<num_quads;++quad){
            uint16_t v0=src_idx[quad*4+0],v1=src_idx[quad*4+1],v2=src_idx[quad*4+2],v3=src_idx[quad*4+3];
            conv[quad*6+0]=v0;conv[quad*6+1]=v1;conv[quad*6+2]=v2;
            conv[quad*6+3]=v0;conv[quad*6+4]=v2;conv[quad*6+5]=v3;
          }
          timing::CountIndexBytes(0, conv_bytes);
        }
        timing::CountDraw(num_quads * 2, total);
        emit_draw_indexed(MTLPrimitiveTypeTriangle,total,MTLIndexTypeUInt16,alloc.buffer,alloc.offset);
      } else {
        const uint32_t* src_idx=reinterpret_cast<const uint32_t*>(dma_indices_contents);
        const size_t conv_bytes = total * sizeof(uint32_t);
        auto alloc = AllocateIndexScratch(d, conv_bytes, e);
        if(!alloc.buffer) return false;
        uint32_t* conv = reinterpret_cast<uint32_t*>(alloc.contents);
        {
          timing::Scope conv_timing(timing::IndexDecodeConversion);
          for(uint32_t quad=0;quad<num_quads;++quad){
            uint32_t v0=src_idx[quad*4+0],v1=src_idx[quad*4+1],v2=src_idx[quad*4+2],v3=src_idx[quad*4+3];
            conv[quad*6+0]=v0;conv[quad*6+1]=v1;conv[quad*6+2]=v2;
            conv[quad*6+3]=v0;conv[quad*6+4]=v2;conv[quad*6+5]=v3;
          }
          timing::CountIndexBytes(0, conv_bytes);
        }
        timing::CountDraw(num_quads * 2, total);
        emit_draw_indexed(MTLPrimitiveTypeTriangle,total,MTLIndexTypeUInt32,alloc.buffer,alloc.offset);
      }
    } else if(is_fan){
      const uint32_t total=(init.num_indices>2)?(init.num_indices-2)*3:0;
      if(total>0){
        if(init.index_size==x::IndexFormat::kInt16){
          const uint16_t* src_idx=reinterpret_cast<const uint16_t*>(dma_indices_contents);
          const size_t conv_bytes = total * sizeof(uint16_t);
          auto alloc = AllocateIndexScratch(d, conv_bytes, e);
          if(!alloc.buffer) return false;
          uint16_t* conv = reinterpret_cast<uint16_t*>(alloc.contents);
          uint16_t v0=src_idx[0],prev=src_idx[1];uint32_t k=0;
          {
            timing::Scope conv_timing(timing::IndexDecodeConversion);
            for(uint32_t i=2;i<init.num_indices;++i){
              uint16_t curr=src_idx[i];
              conv[k++]=prev;conv[k++]=curr;conv[k++]=v0;
              prev=curr;
            }
            timing::CountIndexBytes(0, conv_bytes);
          }
          timing::CountDraw(init.num_indices > 2 ? init.num_indices - 2 : 0, total);
          emit_draw_indexed(MTLPrimitiveTypeTriangle,total,MTLIndexTypeUInt16,alloc.buffer,alloc.offset);
        } else {
          const uint32_t* src_idx=reinterpret_cast<const uint32_t*>(dma_indices_contents);
          const size_t conv_bytes = total * sizeof(uint32_t);
          auto alloc = AllocateIndexScratch(d, conv_bytes, e);
          if(!alloc.buffer) return false;
          uint32_t* conv = reinterpret_cast<uint32_t*>(alloc.contents);
          uint32_t v0=src_idx[0],prev=src_idx[1];uint32_t k=0;
          {
            timing::Scope conv_timing(timing::IndexDecodeConversion);
            for(uint32_t i=2;i<init.num_indices;++i){
              uint32_t curr=src_idx[i];
              conv[k++]=prev;conv[k++]=curr;conv[k++]=v0;
              prev=curr;
            }
            timing::CountIndexBytes(0, conv_bytes);
          }
          timing::CountDraw(init.num_indices > 2 ? init.num_indices - 2 : 0, total);
          emit_draw_indexed(MTLPrimitiveTypeTriangle,total,MTLIndexTypeUInt32,alloc.buffer,alloc.offset);
        }
      }
    } else {
      MTLPrimitiveType mtl_prim = is_strip ? MTLPrimitiveTypeTriangleStrip :
                                 is_triangles ? MTLPrimitiveTypeTriangle :
                                 is_lines ? MTLPrimitiveTypeLine :
                                 is_line_strip ? MTLPrimitiveTypeLineStrip :
                                 MTLPrimitiveTypePoint;
      uint64_t prims = is_triangles ? init.num_indices / 3 :
                       (is_strip ? (init.num_indices > 2 ? init.num_indices - 2 : 0) :
                       (is_lines ? init.num_indices / 2 :
                       (is_line_strip ? (init.num_indices > 1 ? init.num_indices - 1 : 0) : init.num_indices)));
      timing::CountDraw(prims, init.num_indices);
      emit_draw_indexed(mtl_prim,init.num_indices,idx_type,dma_indices_scratch,dma_indices_offset);
    }
  } else if(is_quads){
    const uint32_t num_quads=init.num_indices/4,total=num_quads*6;
    if(init.num_indices>65535){
      const size_t conv_bytes = total * sizeof(uint32_t);
      auto alloc = AllocateIndexScratch(d, conv_bytes, e);
      if(!alloc.buffer) return false;
      uint32_t* convert = reinterpret_cast<uint32_t*>(alloc.contents);
      {
        timing::Scope conv_timing(timing::IndexDecodeConversion);
        for(uint32_t quad=0;quad<num_quads;++quad){
          const uint32_t base=quad*4;
          convert[quad*6+0]=base;convert[quad*6+1]=base+1;convert[quad*6+2]=base+2;
          convert[quad*6+3]=base;convert[quad*6+4]=base+2;convert[quad*6+5]=base+3;
        }
        timing::CountIndexBytes(0, conv_bytes);
      }
      timing::CountDraw(num_quads * 2, total);
      emit_draw_indexed(MTLPrimitiveTypeTriangle,total,MTLIndexTypeUInt32,alloc.buffer,alloc.offset);
    } else {
      timing::CountDraw(num_quads * 2, total);
      if (num_quads <= 16384 && s_quad_index_buf) {
        emit_draw_indexed(MTLPrimitiveTypeTriangle,total,MTLIndexTypeUInt16,s_quad_index_buf,0);
      } else {
        const size_t conv_bytes = total * sizeof(uint16_t);
        auto alloc = AllocateIndexScratch(d, conv_bytes, e);
        if(!alloc.buffer) return false;
        uint16_t* convert = reinterpret_cast<uint16_t*>(alloc.contents);
        {
          timing::Scope conv_timing(timing::IndexDecodeConversion);
          for(uint32_t quad=0;quad<num_quads;++quad){
            const uint16_t base=uint16_t(quad*4);
            convert[quad*6+0]=base;convert[quad*6+1]=base+1;convert[quad*6+2]=base+2;
            convert[quad*6+3]=base;convert[quad*6+4]=base+2;convert[quad*6+5]=base+3;
          }
          timing::CountIndexBytes(0, conv_bytes);
        }
        emit_draw_indexed(MTLPrimitiveTypeTriangle,total,MTLIndexTypeUInt16,alloc.buffer,alloc.offset);
      }
    }
  } else if(is_fan){
    const uint32_t total=(init.num_indices>2)?(init.num_indices-2)*3:0;
    if(total>0){
      if(init.num_indices>65535){
        const size_t conv_bytes = total * sizeof(uint32_t);
        auto alloc = AllocateIndexScratch(d, conv_bytes, e);
        if(!alloc.buffer) return false;
        uint32_t* convert = reinterpret_cast<uint32_t*>(alloc.contents);
        uint32_t k=0;
        {
          timing::Scope conv_timing(timing::IndexDecodeConversion);
          for(uint32_t i=2;i<init.num_indices;++i){
            convert[k++]=i-1;convert[k++]=i;convert[k++]=0;
          }
          timing::CountIndexBytes(0, conv_bytes);
        }
        timing::CountDraw(init.num_indices > 2 ? init.num_indices - 2 : 0, total);
        emit_draw_indexed(MTLPrimitiveTypeTriangle,total,MTLIndexTypeUInt32,alloc.buffer,alloc.offset);
      } else {
        const size_t conv_bytes = total * sizeof(uint16_t);
        auto alloc = AllocateIndexScratch(d, conv_bytes, e);
        if(!alloc.buffer) return false;
        uint16_t* convert = reinterpret_cast<uint16_t*>(alloc.contents);
        uint32_t k=0;
        {
          timing::Scope conv_timing(timing::IndexDecodeConversion);
          for(uint32_t i=2;i<init.num_indices;++i){
            convert[k++]=uint16_t(i-1);convert[k++]=uint16_t(i);convert[k++]=0;
          }
          timing::CountIndexBytes(0, conv_bytes);
        }
        timing::CountDraw(init.num_indices > 2 ? init.num_indices - 2 : 0, total);
        emit_draw_indexed(MTLPrimitiveTypeTriangle,total,MTLIndexTypeUInt16,alloc.buffer,alloc.offset);
      }
    }
  } else {
    MTLPrimitiveType mtl_prim = is_strip ? MTLPrimitiveTypeTriangleStrip :
                               is_triangles ? MTLPrimitiveTypeTriangle :
                               is_lines ? MTLPrimitiveTypeLine :
                               is_line_strip ? MTLPrimitiveTypeLineStrip :
                               MTLPrimitiveTypePoint;
    uint64_t prims = is_triangles ? init.num_indices / 3 :
                     (is_strip ? (init.num_indices > 2 ? init.num_indices - 2 : 0) :
                     (is_lines ? init.num_indices / 2 :
                     (is_line_strip ? (init.num_indices > 1 ? init.num_indices - 1 : 0) : init.num_indices)));
    timing::CountDraw(prims, init.num_indices);
    emit_draw_primitives(mtl_prim,0,init.num_indices);
  }
 if(!defer_draw)[enc endEncoding];
 if(verify_pixels){auto blit=[cmd blitCommandEncoder];[blit copyFromTexture:target sourceSlice:0 sourceLevel:0 sourceOrigin:{} sourceSize:MTLSizeMake(target_w,target_h,1) toBuffer:after destinationOffset:0 destinationBytesPerRow:row destinationBytesPerImage:size];[blit endEncoding];}
 enc_timing.Stop();
 if(!FinishBatchCommand(cmd,e,defer_draw))return false;
 timing::Scope cleanup_timing(timing::DrawPostCleanup);
 result.pending=defer_draw;
 const uint8_t* b = verify_pixels ? static_cast<const uint8_t*>(before.contents) : nullptr;
 const uint8_t* c = verify_pixels ? static_cast<const uint8_t*>(after.contents) : nullptr;
 if(verify_pixels)for(size_t i=0;i<size;i+=4)result.changed_pixels+=std::memcmp(b+i,c+i,4)!=0;
  if(!defer_draw)std::memcpy(&result.passing_samples,visibility.contents,8);
 if (original_words) {
   for(const auto& orig: *original_words){
     std::memcpy(const_cast<uint8_t*>(shared_contents) + orig.first, orig.second.data(), orig.second.size());
     InvalidateTextureCacheRange(orig.first, orig.second.size());
   }
 }
 cleanup_timing.Stop();
 timing::Scope evidence_timing(timing::DrawEvidence);
 result.vertex_hash=vh;result.pixel_hash=ph;
 if(debug_evidence) {
   std::ofstream(dir/"target-before.rgba",std::ios::binary).write((const char*)b,size);
   std::ofstream(dir/"target-after.rgba",std::ios::binary).write((const char*)c,size);
   nlohmann::json inline_json;
   for (const auto& copy : copies) {
     inline_json.push_back({{"address", copy.address & 0x1fffffffu}, {"size", copy.size}});
   }
   std::ofstream(dir/"draw.json")<<nlohmann::json({{"vertex_hash",vh},{"pixel_hash",ph},{"texture_address",addr},{"texture_size",{w,h}},{"swizzle",sw},{"viewport",{vp.xy_offset[0],vp.xy_offset[1],vp.xy_extent[0],vp.xy_extent[1]}},{"scissor",{sc.offset[0],sc.offset[1],sc.extent[0],sc.extent[1]}},{"blend",blend.value},{"cull_front",uint32_t(mode.cull_front)},{"cull_back",uint32_t(mode.cull_back)},{"face_cw",uint32_t(mode.face)},{"changed_pixels",result.changed_pixels},{"passing_samples",result.passing_samples},{"gpu_completed",true},{"inline_copies",inline_json},{"guest_texture",guest_texture_json}}).dump(2);
 }
 return true;
 }
}  // namespace

bool ExecuteDraw(void* dp,void* qp,void* tp,const uint8_t* memory,const x::RegisterFile& regs,uint64_t vh,const std::vector<uint32_t>& vs,uint64_t ph,const std::vector<uint32_t>& ps,const std::vector<ResolvedTexture>& resolved,std::span<const InlineCopy> copies,const std::filesystem::path& dir,DrawResult& result,std::string& e,bool debug_evidence,bool verify_pixels,void* dt_ptr,uint32_t diagnostic_mode,uint32_t render_scale,bool downsample_gbuffer_linear){
  if(!RenderScale{render_scale}.Supported()){e="unsupported draw render scale";return false;}
  if (active_submission) {
    return ExecuteDrawImpl(dp,qp,tp,memory,regs,vh,vs,ph,ps,resolved,copies,dir,result,e,debug_evidence,verify_pixels,dt_ptr,diagnostic_mode,render_scale,downsample_gbuffer_linear);
  }
  @autoreleasepool {
    return ExecuteDrawImpl(dp,qp,tp,memory,regs,vh,vs,ph,ps,resolved,copies,dir,result,e,debug_evidence,verify_pixels,dt_ptr,diagnostic_mode,render_scale,downsample_gbuffer_linear);
  }
}
bool ExecuteStencilDraw(void* dp,void* qp,void* tp,const uint8_t* memory,const x::RegisterFile& regs,
    uint64_t vh,const std::vector<uint32_t>& vs,uint64_t ph,const std::vector<uint32_t>& ps,
    std::span<const InlineCopy> copies,const std::filesystem::path& dir,DrawResult& result,std::string& e,bool debug_evidence,uint32_t render_scale){
 if(!RenderScale{render_scale}.Supported()){e="unsupported stencil render scale";return false;}
 @autoreleasepool {
  for (const auto& copy : copies) {
    if (!copy.is_synthetic_inline) {
      RegisterGuestMemoryRange(copy.address, copy.size);
      InvalidateTextureCacheRange(copy.address & 0x1fffffff, copy.size);
    }
  }
  auto d=(__bridge id<MTLDevice>)dp;auto q=(__bridge id<MTLCommandQueue>)qp;auto target=(__bridge id<MTLTexture>)tp;
  auto depth=rg::draw_state::GetNormalizedDepthControl(regs);auto init=regs.Get<reg::VGT_DRAW_INITIATOR>();
  auto mode=regs.Get<reg::PA_SU_SC_MODE_CNTL>();auto masks=regs.Get<reg::RB_STENCILREFMASK>();
  auto color=regs.Get<reg::RB_COLORCONTROL>();
  if(!memory||!target||target.pixelFormat!=MTLPixelFormatDepth32Float_Stencil8||target.sampleCount!=1||
     regs.Get<reg::RB_DEPTH_INFO>().depth_format!=x::DepthRenderTargetFormat::kD24S8||
     regs.Get<reg::RB_SURFACE_INFO>().msaa_samples!=x::MSAASamples::k1X||
     regs.Get<reg::RB_MODECONTROL>().edram_mode!=x::EDRAMMode::kDepthOnly||regs[x::Register::RB_COLOR_MASK]||
     depth.z_enable||!depth.stencil_enable||depth.backface_enable||depth.stencilfunc!=x::CompareFunction::kAlways||
     depth.stencilzpass!=x::StencilOp::kReplace||masks.stencilmask!=255||masks.stencilwritemask!=255||
     init.source_select!=x::SourceSelect::kAutoIndex||
     init.prim_type!=x::PrimitiveType::kTriangleList||!init.num_indices||init.num_indices%3||
     init.major_mode!=x::MajorMode::kImplicit||color.alpha_test_enable||color.alpha_to_mask_enable||
     (mode.cull_front&&mode.cull_back)){
    e="draw outside observed untextured stencil-only Always/Replace contract";return false;
  }
  const TranslatedPair* shaders_ptr=FindOrTranslateGuestPair(regs,vh,vs,ph,ps,debug_evidence?(dir/"shaders"):std::filesystem::path{},e,debug_evidence,render_scale);
  if(!shaders_ptr)return false;
  const TranslatedPair& shaders=*shaders_ptr;
  if(shaders.pixel_present||!shaders.vertex_textures.empty()||!shaders.vertex_samplers.empty()||
     shaders.vertex_constants.float_count){e="stencil-only shader requires unsupported resources/constants or pixel stage";return false;}
  // Deferred stencil draws ride the shared async batch: same FIFO queue, same
  // completion fences as the color path. Vertex fetch slots are relocated into
  // the completion-fenced shared ring (exactly like ExecuteDraw), and inline
  // copies are overlaid there, so the GPU never depends on the 512 MiB guest
  // mapping being stable while a batch is in flight.
  bool defer_stencil = active_submission && !debug_evidence;
  std::array<size_t,96> vertex_ring_offsets;
  if(defer_stencil){
    size_t required=0;
    for (uint32_t slot : shaders.vertex_slots) {
      auto f = regs.GetVertexFetch(slot);
      const uint64_t address = uint64_t(f.address) * 4, bytes = uint64_t(f.size) * 4;
      if (f.type != x::FetchConstantType::kVertex || !bytes || address + bytes > (512ull << 20)) {
        e = "stencil deferred vertex fetch bounds invalid";
        return false;
      }
      if (!active_submission->EnsureGuestMemoryReady(address, bytes, e)) return false;
      required += (bytes + 255) & ~size_t(255);
    }
    if(required>kVertexRingBytes)defer_stencil=false;
    else if(active_submission->vertex_offset+required>kVertexRingBytes){
      if(!active_submission->Flush(e, /*async=*/true))return false;
    }
  }
  if (defer_stencil && !active_submission->Prepare(e)) return false;
  const RenderScale rs{render_scale};
  const uint32_t int_scale = (render_scale == RenderScale::k1_5x) ? 1u : render_scale;
  rg::draw_state::HostViewport vp;rg::draw_state::GetHostViewport(GetXenosSettingsForMetal(),regs,int_scale,int_scale,true,16384,16384,true,depth,false,false,false,vp);
  if(render_scale == RenderScale::k1_5x){
    for(unsigned axis=0;axis<2;++axis){
      const int32_t x0=vp.xy_offset[axis];
      const int32_t x1=x0+int32_t(vp.xy_extent[axis]);
      const int32_t hx0=(x0>=0)?int32_t(rs.HostCoord(uint32_t(x0))):-int32_t(rs.HostCoord(uint32_t(-x0)));
      const int32_t hx1=(x1>=0)?int32_t(rs.HostCoord(uint32_t(x1))):-int32_t(rs.HostCoord(uint32_t(-x1)));
      vp.xy_offset[axis]=hx0;
      vp.xy_extent[axis]=uint32_t(std::max(hx1-hx0,1));
    }
  }
  rg::draw_state::Scissor sc;rg::draw_state::GetScissor(regs,sc);
  Rect host_sc{};
  if(!rs.Rectangle({sc.offset[0],sc.offset[1],sc.extent[0],sc.extent[1]},host_sc)){e="scaled scissor extent unsupported";return false;}
  sc.offset[0]=host_sc.x;sc.offset[1]=host_sc.y;sc.extent[0]=host_sc.width;sc.extent[1]=host_sc.height;
  if(!vp.xy_extent[0]||!vp.xy_extent[1]||!sc.extent[0]||!sc.extent[1]||
     uint64_t(sc.offset[0])+sc.extent[0]>target.width||uint64_t(sc.offset[1])+sc.extent[1]>target.height){e="stencil-only viewport/scissor outside target";return false;}
  MSLSystemConstants sys{};
  {
    const float sf = RenderScale{render_scale}.Factor();
    sys.shader_resolution_scale[0] = sf;
    sys.shader_resolution_scale[1] = sf;
  }
  auto vte=regs.Get<reg::PA_CL_VTE_CNTL>();
  if(vte.vtx_xy_fmt)sys.flags|=kSysFlagXYDividedByW;
  if(vte.vtx_z_fmt)sys.flags|=kSysFlagZDividedByW;
  if(vte.vtx_w0_fmt)sys.flags|=kSysFlagWNotReciprocal;
  sys.flags|=kSysFlagPrimitivePolygonal;
  sys.vertex_index_endian=uint32_t(x::Endian::kNone);
  sys.vertex_index_offset=regs.Get<reg::VGT_INDX_OFFSET>().indx_offset;
  sys.vertex_index_min=regs.Get<reg::VGT_MIN_VTX_INDX>().min_indx;
  sys.vertex_index_max=regs.Get<reg::VGT_MAX_VTX_INDX>().max_indx;
  for(int i=0;i<3;++i){sys.ndc_scale[i]=vp.ndc_scale[i];sys.ndc_offset[i]=vp.ndc_offset[i];}
  timing::Scope snapshot_timing(timing::GuestSnapshot);
  auto shared=GetSharedGuestMemoryBuffer(d, memory);
  snapshot_timing.Stop();timing::Snapshot(0);
  if(!shared){e="stencil shared-memory mapping failed";return false;}
  __unsafe_unretained id<MTLBuffer> draw_shared = shared;
  std::vector<std::pair<uint32_t, std::vector<uint8_t>>> original_words;
  for(const auto& copy:copies){
    if(defer_stencil) break;
    uint32_t physical=copy.address&0x1fffffff;
    if(copy.data && copy.size && uint64_t(physical)+copy.size <= shared.length){
      std::vector<uint8_t> orig(copy.size);
      std::memcpy(orig.data(), (uint8_t*)shared.contents + physical, copy.size);
      original_words.emplace_back(physical, std::move(orig));
      std::memcpy((uint8_t*)shared.contents + physical, copy.data, copy.size);
    }
  }
  if(defer_stencil){
    for (const auto& copy : copies) {
      if (!copy.data || !copy.size || uint64_t(copy.address & 0x1fffffffu) + copy.size > shared.length) {
        e = "stencil inline copy outside guest memory";
        return false;
      }
    }
    if (!UploadVertexStreams(d, static_cast<const uint8_t*>(shared.contents), regs, shaders.vertex_slots, copies,
                             vertex_ring_offsets, draw_shared, e)) return false;
  }
  static id<MTLBuffer> unused;
  if (!unused) unused = [d newBufferWithLength:4096 options:MTLResourceStorageModeShared];
  id<MTLBuffer> visibility = defer_stencil ? nil : [d newBufferWithLength:8 options:MTLResourceStorageModeShared];
  alignas(16) uint8_t msl_fetches_local[768];
  if (!unused || (!defer_stencil && !visibility)) {
    e = "stencil binding allocation failed";
    return false;
  }
  std::memcpy(msl_fetches_local, &regs[x::Register::SHADER_CONSTANT_FETCH_00_0], 768);
  if (defer_stencil) {
    for (uint32_t slot : shaders.vertex_slots) {
      auto f = regs.GetVertexFetch(slot);
      f.address = vertex_ring_offsets[slot] / 4;
      std::memcpy(msl_fetches_local + slot * sizeof(f), &f, sizeof(f));
    }
  }
  if (visibility) std::memset(visibility.contents,0,8);
  PipelineKey stencil_key{};
  stencil_key.device = (__bridge void*)d;
  stencil_key.vh = vh;
  stencil_key.vmod = shaders.vertex_modification;
  stencil_key.depth_fmt = uint32_t(target.pixelFormat);
  stencil_key.sample_count = uint32_t(target.sampleCount);
  stencil_key.render_scale = render_scale;
  stencil_key.flags = shaders.is_msl ? (1u << 16) : 0u;
  __unsafe_unretained id<MTLRenderPipelineState> pipeline =
      (__bridge id<MTLRenderPipelineState>)GetGuestPipeline(d, stencil_key, shaders, e);
  if (!pipeline) return false;
  static constexpr MTLStencilOperation ops[]={MTLStencilOperationKeep,MTLStencilOperationZero,MTLStencilOperationReplace,MTLStencilOperationIncrementClamp,MTLStencilOperationDecrementClamp,MTLStencilOperationInvert,MTLStencilOperationIncrementWrap,MTLStencilOperationDecrementWrap};
  static std::map<std::tuple<void*,uint32_t,uint32_t,uint32_t,uint32_t,uint32_t>,id<MTLDepthStencilState>> s_stencil_states;
  auto ds_idx=std::make_tuple((__bridge void*)d,uint32_t(masks.stencilmask),uint32_t(masks.stencilwritemask),uint32_t(depth.stencilfail),uint32_t(depth.stencilzfail),uint32_t(depth.stencilzpass));
  id<MTLDepthStencilState> ds = s_stencil_states[ds_idx];
  if(!ds) {
    auto sd=[MTLStencilDescriptor new];sd.stencilCompareFunction=MTLCompareFunctionAlways;
    sd.stencilFailureOperation=ops[uint32_t(depth.stencilfail)];sd.depthFailureOperation=ops[uint32_t(depth.stencilzfail)];sd.depthStencilPassOperation=ops[uint32_t(depth.stencilzpass)];
    sd.readMask=masks.stencilmask;sd.writeMask=masks.stencilwritemask;
    auto dd=[MTLDepthStencilDescriptor new];dd.depthCompareFunction=MTLCompareFunctionAlways;dd.depthWriteEnabled=NO;
    dd.frontFaceStencil=sd;dd.backFaceStencil=sd; ds=[d newDepthStencilStateWithDescriptor:dd];
    if(!ds){e="stencil state allocation failed";return false;}
    s_stencil_states[ds_idx] = ds;
  }
  std::vector<uint32_t> before,after;
  if(debug_evidence && !ReadDepthSample(dp,qp,tp,0,target.width,target.height,before,e))return false;
  id<MTLCommandBuffer> command=nil;
  id<MTLRenderCommandEncoder> enc=nil;
  if(defer_stencil){
    if(active_submission->current_render_target==nil && active_submission->current_depth_target==target) enc=active_submission->render_encoder;
    command=BatchCommand(q,/*keep_render=*/true);
  } else {
    if(active_submission)active_submission->EndRender();
    command=[q commandBuffer];
  }
  auto pass=[MTLRenderPassDescriptor renderPassDescriptor];
  pass.depthAttachment.texture=target;pass.depthAttachment.loadAction=MTLLoadActionLoad;pass.depthAttachment.storeAction=defer_stencil&&active_submission?MTLStoreActionUnknown:MTLStoreActionStore;
  pass.stencilAttachment.texture=target;pass.stencilAttachment.loadAction=MTLLoadActionLoad;pass.stencilAttachment.storeAction=defer_stencil&&active_submission?MTLStoreActionUnknown:MTLStoreActionStore;
  if(!defer_stencil)pass.visibilityResultBuffer=visibility;
  if(!enc){
    if(active_submission)active_submission->EndRender();
    ConsumedLoadClear color_clear{}, ds_clear{};
    auto* tracker = MetalDeferredClearTracker::GetActiveTracker();
    if(tracker && tracker->IsEnabled()){
      if(tracker->ConsumeForDrawPass(nil, target, color_clear, ds_clear)){
        if(ds_clear.use_clear_depth){
          pass.depthAttachment.loadAction = MTLLoadActionClear;
          pass.depthAttachment.clearDepth = ds_clear.clear_depth;
        }
        if(ds_clear.use_clear_stencil){
          pass.stencilAttachment.loadAction = MTLLoadActionClear;
          pass.stencilAttachment.clearStencil = ds_clear.clear_stencil;
        }
        auto census = MetalGpuCensus::GetGlobalInstance();
        if(census && census->IsEnabled()){
          census->NoteDeferredClearMergedIntoDraw(MetalGpuCensus::encoding_frame_id);
        }
      }
    }
    enc=[command renderCommandEncoderWithDescriptor:pass];
    if(!enc){e="stencil command/encoder allocation failed";return false;}
    auto census = MetalGpuCensus::GetGlobalInstance();
    if(census && census->IsEnabled()){
      AttachmentSignature sig{};
      sig.width = uint32_t(target.width); sig.height = uint32_t(target.height); sig.sample_count = uint8_t(target.sampleCount); sig.depth_pixel_format = uint32_t(target.pixelFormat);
      sig.color_load_action=pass.colorAttachments[0].loadAction;sig.color_store_action=pass.colorAttachments[0].storeAction;
     sig.depth_load_action=pass.depthAttachment.loadAction;sig.depth_store_action=pass.depthAttachment.storeAction;
     sig.stencil_load_action=pass.stencilAttachment.loadAction;sig.stencil_store_action=pass.stencilAttachment.storeAction;
     census->LabelEncoder(enc, EncoderRole::kDrawAttachmentGroup, sig);
      census->RecordEncoderStart(MetalGpuCensus::encoding_frame_id, EncoderKind::kRender, EncoderRole::kDrawAttachmentGroup,
                                EncoderBreakReason::kChangedAttachments, ClearEligibility::kNone, sig);
    }
    if(defer_stencil){
      active_submission->render_encoder=enc;
      active_submission->current_render_target=nil;
      active_submission->current_depth_target=target;
      active_submission->encoder_state.Reset();
    }
  }
  const bool can_dedup = active_submission && (active_submission->render_encoder == enc);
  if (can_dedup) {
    if (active_submission->encoder_state.pipeline != pipeline) {
      [enc setRenderPipelineState:pipeline];
      active_submission->encoder_state.pipeline = pipeline;
    } else {
      if (timing::active) ++timing::active->counters.pso_skips;
    }
    if (!active_submission->encoder_state.has_dss || active_submission->encoder_state.dss != ds) {
      [enc setDepthStencilState:ds];
      active_submission->encoder_state.dss = ds;
      active_submission->encoder_state.has_dss = true;
    } else {
      if (timing::active) ++timing::active->counters.dss_skips;
    }
    if (active_submission->encoder_state.stencil_ref_front != masks.stencilref ||
        active_submission->encoder_state.stencil_ref_back != masks.stencilref) {
      [enc setStencilReferenceValue:masks.stencilref];
      active_submission->encoder_state.stencil_ref_front = masks.stencilref;
      active_submission->encoder_state.stencil_ref_back = masks.stencilref;
    }
  } else {
    [enc setRenderPipelineState:pipeline];
    [enc setDepthStencilState:ds];
    [enc setStencilReferenceValue:masks.stencilref];
  }
  [enc setVertexBytes:&sys length:sizeof(sys) atIndex:0];
  [enc setVertexBytes:&regs[x::Register::SHADER_CONSTANT_BOOL_000_031] length:160 atIndex:1];
  [enc setVertexBuffer:unused offset:0 atIndex:2];
  [enc setVertexBytes:msl_fetches_local length:768 atIndex:3];
  if (can_dedup) {
    active_submission->encoder_state.has_vs_sys = false;
    active_submission->encoder_state.has_vs_bl = false;
    active_submission->encoder_state.bound_vfb_size = 0;
    active_submission->encoder_state.bound_vs_fetches_size = 0;
  }
  if (!can_dedup || active_submission->encoder_state.bound_views != draw_shared) {
    [enc setVertexBuffer:draw_shared offset:0 atIndex:4];
    if (can_dedup) active_submission->encoder_state.bound_views = draw_shared;
  }
  if (can_dedup) {
    const auto& es = active_submission->encoder_state;
    if (!es.has_viewport ||
        es.viewport.originX != double(vp.xy_offset[0]) || es.viewport.originY != double(vp.xy_offset[1]) ||
        es.viewport.width != double(vp.xy_extent[0]) || es.viewport.height != double(vp.xy_extent[1]) ||
        es.viewport.znear != vp.z_min || es.viewport.zfar != vp.z_max) {
      MTLViewport v = {double(vp.xy_offset[0]),double(vp.xy_offset[1]),double(vp.xy_extent[0]),double(vp.xy_extent[1]),vp.z_min,vp.z_max};
      [enc setViewport:v];
      active_submission->encoder_state.viewport = v;
      active_submission->encoder_state.has_viewport = true;
    } else {
      if (timing::active) ++timing::active->counters.viewport_skips;
    }
    if (!es.has_scissor ||
        es.scissor.x != sc.offset[0] || es.scissor.y != sc.offset[1] ||
        es.scissor.width != sc.extent[0] || es.scissor.height != sc.extent[1]) {
      MTLScissorRect r = {sc.offset[0],sc.offset[1],sc.extent[0],sc.extent[1]};
      [enc setScissorRect:r];
      active_submission->encoder_state.scissor = r;
      active_submission->encoder_state.has_scissor = true;
    } else {
      if (timing::active) ++timing::active->counters.scissor_skips;
    }
  } else {
    [enc setViewport:{double(vp.xy_offset[0]),double(vp.xy_offset[1]),double(vp.xy_extent[0]),double(vp.xy_extent[1]),vp.z_min,vp.z_max}];
    [enc setScissorRect:{sc.offset[0],sc.offset[1],sc.extent[0],sc.extent[1]}];
  }

  MTLWinding cur_winding = mode.face?MTLWindingClockwise:MTLWindingCounterClockwise;
  if (!can_dedup || !active_submission->encoder_state.has_winding || active_submission->encoder_state.winding != cur_winding) {
    [enc setFrontFacingWinding:cur_winding];
    if (can_dedup) {
      active_submission->encoder_state.winding = cur_winding;
      active_submission->encoder_state.has_winding = true;
    }
  }

  MTLCullMode cur_cull = mode.cull_front?MTLCullModeFront:mode.cull_back?MTLCullModeBack:MTLCullModeNone;
  if (!can_dedup || !active_submission->encoder_state.has_cull_mode || active_submission->encoder_state.cull_mode != cur_cull) {
    [enc setCullMode:cur_cull];
    if (can_dedup) {
      active_submission->encoder_state.cull_mode = cur_cull;
      active_submission->encoder_state.has_cull_mode = true;
    }
  }

  float depth_bias = 0.0f, depth_slope = 0.0f;
  if (mode.poly_offset_front_enable || mode.poly_offset_back_enable) {
    float front_scale = regs.Get<float>(x::Register::PA_SU_POLY_OFFSET_FRONT_SCALE);
    float front_offset = regs.Get<float>(x::Register::PA_SU_POLY_OFFSET_FRONT_OFFSET);
    depth_slope = front_scale * x::kPolygonOffsetScaleSubpixelUnit * RenderScale{render_scale}.Factor();
    depth_bias = front_offset * rg::draw_state::kD3D10PolygonOffsetFactorUnorm24;
  }
  if (!can_dedup || !active_submission->encoder_state.has_depth_bias ||
      active_submission->encoder_state.depth_bias.bias != depth_bias ||
      active_submission->encoder_state.depth_bias.slope != depth_slope) {
    [enc setDepthBias:depth_bias slopeScale:depth_slope clamp:0.0f];
    if (can_dedup) {
      active_submission->encoder_state.depth_bias = {depth_bias, depth_slope, 0.0f};
      active_submission->encoder_state.has_depth_bias = true;
    }
  }

  MTLTriangleFillMode cur_fill = (mode.poly_mode != x::PolygonModeEnable::kDisabled &&
      (mode.polymode_front_ptype == x::PolygonType::kLines || mode.polymode_back_ptype == x::PolygonType::kLines))
      ? MTLTriangleFillModeLines : MTLTriangleFillModeFill;
  if (!can_dedup || !active_submission->encoder_state.has_fill_mode || active_submission->encoder_state.fill_mode != cur_fill) {
    [enc setTriangleFillMode:cur_fill];
    if (can_dedup) {
      active_submission->encoder_state.fill_mode = cur_fill;
      active_submission->encoder_state.has_fill_mode = true;
    }
  }
  [enc setVisibilityResultMode:defer_stencil?MTLVisibilityResultModeDisabled:MTLVisibilityResultModeCounting offset:0];
  [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:init.num_indices];
  if(!defer_stencil)[enc endEncoding];
  if(!FinishBatchCommand(command,e,defer_stencil))return false;
  result.pending=defer_stencil;
  uint32_t changed_depth=0;
  if(!defer_stencil){
    // FinishBatchCommand committed and awaited this standalone buffer.
    if(command.status!=MTLCommandBufferStatusCompleted){e="stencil GPU execution failed: "+std::string(command.error.localizedDescription.UTF8String?:"unknown");return false;}
    if(debug_evidence && !ReadDepthSample(dp,qp,tp,0,target.width,target.height,after,e))return false;
    for(const auto& orig: original_words){
      std::memcpy((uint8_t*)shared.contents + orig.first, orig.second.data(), orig.second.size());
      InvalidateTextureCacheRange(orig.first, orig.second.size());
    }
    uint32_t changed=0;for(size_t i=0;i<after.size();++i){result.changed_pixels+=before[i]!=after[i];changed+=((before[i]^after[i])&0xffffff00u)!=0;}
    changed_depth=changed;
    std::memcpy(&result.passing_samples,visibility.contents,8);result.vertex_hash=vh;result.pixel_hash=ph;
    if(changed_depth){e="stencil-only draw unexpectedly modified guest depth";return false;}
  } else {
    result.vertex_hash=vh;result.pixel_hash=ph;
  }
  timing::Scope evidence_timing(timing::DrawEvidence);
  if(debug_evidence){auto save=[&](const char* name,const void* data,size_t size){std::ofstream f(dir/name,std::ios::binary);f.write(static_cast<const char*>(data),size);f.close();return bool(f);};
  auto metadata=nlohmann::json({{"vertex_hash",vh},{"bound_pixel_hash",ph},{"pixel_stage_executed",false},{"gpu_completed",true},{"passing_samples",result.passing_samples},{"changed_pixels",result.changed_pixels},{"changed_depth_pixels",changed_depth},{"effective_depth_write",false},{"raw_depth_write",uint32_t(depth.z_write_enable)},{"stencil_reference",uint32_t(masks.stencilref)},{"viewport",{vp.xy_offset[0],vp.xy_offset[1],vp.xy_extent[0],vp.xy_extent[1]}},{"scissor",{sc.offset[0],sc.offset[1],sc.extent[0],sc.extent[1]}}}).dump(2);
  if(!save("target-before.packed",before.data(),before.size()*4)||!save("target-after.packed",after.data(),after.size()*4)||!save("draw.json",metadata.data(),metadata.size())){e="stencil draw evidence write failed";return false;}}
  return true;
 }
}

void RecordRenderTargetAudit(const char* kind, uint32_t guest_addr, uint32_t guest_w,
                             uint32_t guest_h, uint32_t host_w, uint32_t host_h,
                             uint32_t scale, uint32_t sample_count,
                             const char* pixel_format, const char* note) {
  if (!UpscaleAuditState::Enabled()) return;
  auto& audit = UpscaleAuditState::Get();
  std::lock_guard<std::mutex> lock(audit.mutex);
  audit.targets.insert(UpscaleAuditState::TargetRecord{
      kind ? kind : "", guest_addr, guest_w, guest_h, host_w, host_h, scale, sample_count,
      pixel_format ? pixel_format : "", note ? note : ""});
}

void RecordPresentAudit(uint32_t src_w, uint32_t src_h, uint32_t sample_w,
                        uint32_t sample_h, uint32_t out_w, uint32_t out_h,
                        const char* upscaler, bool nearest) {
  if (!UpscaleAuditState::Enabled()) return;
  auto& audit = UpscaleAuditState::Get();
  UpscaleAuditState::PresentRecord rec{
      src_w, src_h, sample_w, sample_h, out_w, out_h, upscaler ? upscaler : "none", nearest};
  std::lock_guard<std::mutex> lock(audit.mutex);
  audit.presents.insert(rec);
  audit.latest_present = std::move(rec);
  audit.has_latest_present = true;
}

void FlushUpscaleAuditIfConfigured() {
  const std::string& path_str = GetNativeMetalSettings().upscale_audit_path.Get();
  if (path_str.empty()) return;
  auto& audit = UpscaleAuditState::Get();
  nlohmann::json j;
  {
    std::lock_guard<std::mutex> lock(audit.mutex);
    nlohmann::json targets = nlohmann::json::array();
    nlohmann::json unscaled = nlohmann::json::array();
    for (const auto& t : audit.targets) {
      nlohmann::json entry = {
          {"kind", t.kind},
          {"guest_addr", t.guest_addr},
          {"guest_w", t.guest_w},
          {"guest_h", t.guest_h},
          {"host_w", t.host_w},
          {"host_h", t.host_h},
          {"scale", t.scale},
          {"sample_count", t.sample_count},
          {"pixel_format", t.pixel_format},
          {"note", t.note},
      };
      targets.push_back(entry);
      if (t.host_w == t.guest_w && t.host_h == t.guest_h) {
        unscaled.push_back(entry);
      }
    }
    nlohmann::json presents = nlohmann::json::array();
    for (const auto& p : audit.presents) {
      presents.push_back({
          {"src_w", p.src_w},
          {"src_h", p.src_h},
          {"sample_w", p.sample_w},
          {"sample_h", p.sample_h},
          {"out_w", p.out_w},
          {"out_h", p.out_h},
          {"upscaler", p.upscaler},
          {"nearest", p.nearest},
      });
    }
    nlohmann::json viewports = nlohmann::json::array();
    for (const auto& v : audit.viewports) {
      viewports.push_back({
          {"vp_w", v.vp_w},
          {"vp_h", v.vp_h},
          {"sc_x", v.sc_x},
          {"sc_y", v.sc_y},
          {"sc_w", v.sc_w},
          {"sc_h", v.sc_h},
          {"bound_w", v.bound_w},
          {"bound_h", v.bound_h},
      });
    }
    nlohmann::json samplers = nlohmann::json::array();
    for (const auto& s : audit.samplers) {
      samplers.push_back({
          {"mip_min_level", s.mip_min_level},
          {"mip_max_level", s.mip_max_level},
          {"lod_bias", s.lod_bias},
          {"max_aniso", s.max_aniso},
          {"base_map", s.base_map},
          {"hd_replaced", s.hd_replaced},
      });
    }
    nlohmann::json extra_hits = nlohmann::json::object();
    for (const auto& [h, info] : audit.extra_hits_info) {
      extra_hits[h] = {{"guest_w", info.w}, {"guest_h", info.h}, {"format", info.format},
                       {"host_w", info.host_w}, {"host_h", info.host_h}, {"mips", info.mips}};
    }
    nlohmann::json missed = nlohmann::json::object();
    for (const auto& [h, info] : audit.missed_hashes_info) {
      missed[h] = {{"guest_w", info.w}, {"guest_h", info.h}, {"format", info.format}};
    }
    j = {
        {"render_targets", targets},
        {"unscaled_targets", unscaled},
        {"presents", presents},
        {"latest_present", audit.has_latest_present
                               ? nlohmann::json{{"src_w", audit.latest_present.src_w},
                                                {"src_h", audit.latest_present.src_h},
                                                {"sample_w", audit.latest_present.sample_w},
                                                {"sample_h", audit.latest_present.sample_h},
                                                {"out_w", audit.latest_present.out_w},
                                                {"out_h", audit.latest_present.out_h},
                                                {"upscaler", audit.latest_present.upscaler},
                                                {"nearest", audit.latest_present.nearest}}
                               : nlohmann::json(nullptr)},
        {"viewports_scissors", viewports},
        {"textures",
         {
             {"hd_primary_hits", audit.hd_primary_hits.load(std::memory_order_relaxed)},
             {"hd_extra_hits", audit.hd_extra_hits.load(std::memory_order_relaxed)},
             {"hd_async_pending", audit.hd_async_pending.load(std::memory_order_relaxed)},
             {"hd_hash_misses", audit.hd_hash_misses.load(std::memory_order_relaxed)},
             {"r8_upscaled_hits", audit.r8_upscaled_hits.load(std::memory_order_relaxed)},
             {"r8_skipped_hits", audit.r8_skipped_hits.load(std::memory_order_relaxed)},
             {"resolved_samples_scaled", audit.resolved_samples_scaled.load(std::memory_order_relaxed)},
             {"resolved_samples_1x", audit.resolved_samples_1x.load(std::memory_order_relaxed)},
             {"extra_hits_hashes", extra_hits},
             {"missed_hashes", missed},
         }},
        {"samplers",
         {
             {"hd_sampled_draws", audit.hd_sampled_draws.load(std::memory_order_relaxed)},
             {"hd_mip0_allowed_draws", audit.hd_mip0_allowed_draws.load(std::memory_order_relaxed)},
             {"hd_lod_min_nonzero_draws", audit.hd_lod_min_nonzero_draws.load(std::memory_order_relaxed)},
             {"min_lod_bias", audit.has_lod_bias ? audit.min_lod_bias : 0.0},
             {"max_lod_bias", audit.has_lod_bias ? audit.max_lod_bias : 0.0},
             {"unique", samplers},
         }},
    };
  }
  const std::filesystem::path out_path(path_str);
  std::error_code ec;
  if (out_path.has_parent_path()) {
    std::filesystem::create_directories(out_path.parent_path(), ec);
  }
  const std::filesystem::path tmp_path = out_path.string() + ".tmp";
  std::ofstream out(tmp_path);
  out << j.dump(2) << '\n';
  out.close();
  if (out) {
    std::filesystem::rename(tmp_path, out_path, ec);
  }
}
}

#include "native_metal_warmup_impl.h"
