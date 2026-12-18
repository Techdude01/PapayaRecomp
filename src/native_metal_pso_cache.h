#pragma once

#include <filesystem>
#include "native_metal_recipes.h"

#if defined(__OBJC__)
#import <Metal/Metal.h>
#include <atomic>
#include <cstdint>
#include <mutex>
#include <set>

namespace cosmic::metal {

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

  PsoBinaryArchiveCache();

  static PsoBinaryArchiveCache& Instance(bool /*msl*/ = true);

  dispatch_queue_t Queue() const { return io_queue; }

  void Flush();
  static void AtExitFlush();
  id<MTLBinaryArchive> EnsureArchive(id<MTLDevice> d);
  id<MTLRenderPipelineState> CreatePipeline(id<MTLDevice> d, MTLRenderPipelineDescriptor* pd,
                                            recipes::Pipeline key, NSError** error);
  void RecordPipeline(MTLRenderPipelineDescriptor* pd, recipes::Pipeline key);
};

}  // namespace cosmic::metal
#endif
