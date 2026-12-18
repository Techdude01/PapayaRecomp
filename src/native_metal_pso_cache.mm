#include "native_metal_pso_cache.h"
#include "native_metal_draw.h"
#include "native_metal_msl_translator.h"

#include <cstdlib>
#include <string>

namespace cosmic::metal {

PsoBinaryArchiveCache::PsoBinaryArchiveCache() {
  dispatch_queue_attr_t attr =
      dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_UTILITY, 0);
  io_queue = dispatch_queue_create("com.papaya.metal.pso_archive_msl", attr);
}

PsoBinaryArchiveCache& PsoBinaryArchiveCache::Instance(bool /*msl*/) {
  static PsoBinaryArchiveCache msl_instance;
  return msl_instance;
}

void PsoBinaryArchiveCache::Flush() {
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

void PsoBinaryArchiveCache::AtExitFlush() {
  auto& inst = Instance();
  if (!inst.io_queue || !inst.initialized.load(std::memory_order_acquire)) return;
  dispatch_sync(inst.io_queue, ^{
    inst.Flush();
  });
}

id<MTLBinaryArchive> PsoBinaryArchiveCache::EnsureArchive(id<MTLDevice> d) {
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

id<MTLRenderPipelineState> PsoBinaryArchiveCache::CreatePipeline(id<MTLDevice> d,
                                                                 MTLRenderPipelineDescriptor* pd,
                                                                 recipes::Pipeline key,
                                                                 NSError** error) {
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

void PsoBinaryArchiveCache::RecordPipeline(MTLRenderPipelineDescriptor* pd,
                                           recipes::Pipeline key) {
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

}  // namespace cosmic::metal
