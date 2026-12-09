#include <cstdio>
#include <cstdlib>
#include <iostream>
#include <string>
#include <vector>

#import <Metal/Metal.h>

#include "native_metal_msl_translator.h"
#include "native_metal_recipes.h"
#include "native_metal_shader.h"
#include "native_metal_settings.h"

namespace {

using namespace cosmic::metal;
namespace rg = rex::gpu;
namespace x = rex::xenos;

bool TestRecipeReplay(id<MTLDevice> device) {
  auto snapshot = recipes::Load();
  if (snapshot.pairs.empty() || snapshot.blobs.empty()) {
    std::printf("[msl-test] No cached shader_recipes.bin pairs found; skipping corpus replay.\n");
    return true;
  }
  std::printf("[msl-test] Loaded %zu shader blobs and %zu recipe pairs from shader_recipes.bin\n",
              snapshot.blobs.size(), snapshot.pairs.size());

  (void)GetNativeMetalSettings().direct_msl_shaders.Set(true);

  size_t translated = 0;
  size_t compiled_vs = 0;
  size_t compiled_ps = 0;
  size_t pso_ok = 0;
  size_t translate_failures = 0;
  size_t compile_failures = 0;
  size_t pso_failures = 0;

  for (const auto& pair : snapshot.pairs) {
    auto v_it = snapshot.blobs.find(pair.vh);
    auto p_it = snapshot.blobs.find(pair.ph);
    if (v_it == snapshot.blobs.end() || (pair.has_ps && p_it == snapshot.blobs.end())) {
      continue;
    }

    const TranslatedPair* tp = ReplayShaderPair(pair, snapshot);
    if (!tp || !tp->is_msl) {
      ++translate_failures;
      if (translate_failures <= 10) {
        std::fprintf(stderr, "[msl-test] FAIL translate pair vh=%016llx ph=%016llx\n",
                     (unsigned long long)pair.vh, (unsigned long long)pair.ph);
      }
      continue;
    }
    ++translated;

    auto compile_fn = [&](const std::string& src, const char* entry, std::string& err) -> id<MTLFunction> {
      NSString* ns_src = [[NSString alloc] initWithBytes:src.data()
                                                  length:src.size()
                                                encoding:NSUTF8StringEncoding];
      NSError* nserr = nil;
      id<MTLLibrary> lib = [device newLibraryWithSource:ns_src options:nil error:&nserr];
      if (!lib) {
        err = nserr.localizedDescription.UTF8String ?: "unknown Metal compile error";
        return nil;
      }
      id<MTLFunction> fn = [lib newFunctionWithName:[NSString stringWithUTF8String:entry]];
      if (!fn) err = std::string("missing entry point ") + entry;
      return fn;
    };

    std::string err;
    id<MTLFunction> vf = compile_fn(tp->vertex_msl, "xe_vs", err);
    if (!vf) {
      ++compile_failures;
      if (compile_failures <= 5) {
        std::fprintf(stderr, "[msl-test] FAIL compile VS %016llx: %s\n",
                     (unsigned long long)pair.vh, err.c_str());
      }
      continue;
    }
    ++compiled_vs;

    id<MTLFunction> pf = nil;
    if (tp->pixel_present) {
      pf = compile_fn(tp->pixel_msl, "xe_ps", err);
      if (!pf) {
        ++compile_failures;
        if (compile_failures <= 5) {
          std::fprintf(stderr, "[msl-test] FAIL compile PS %016llx: %s\n",
                       (unsigned long long)pair.ph, err.c_str());
        }
        continue;
      }
      ++compiled_ps;
    }

    auto pd = [MTLRenderPipelineDescriptor new];
    pd.vertexFunction = vf;
    if (pf) {
      pd.fragmentFunction = pf;
      pd.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
    }
    pd.depthAttachmentPixelFormat = MTLPixelFormatDepth32Float_Stencil8;
    pd.stencilAttachmentPixelFormat = MTLPixelFormatDepth32Float_Stencil8;
    NSError* pso_err = nil;
    id<MTLRenderPipelineState> pso = [device newRenderPipelineStateWithDescriptor:pd error:&pso_err];
    if (!pso) {
      ++pso_failures;
      if (pso_failures <= 5) {
        std::fprintf(stderr, "[msl-test] FAIL PSO link vh=%016llx ph=%016llx: %s\n",
                     (unsigned long long)pair.vh, (unsigned long long)pair.ph,
                     pso_err.localizedDescription.UTF8String ?: "unknown");
      }
    } else {
      ++pso_ok;
    }
  }

  std::printf("[msl-test] Corpus summary: translated=%zu/%zu vs_ok=%zu ps_ok=%zu pso_ok=%zu "
              "translate_fail=%zu compile_fail=%zu pso_fail=%zu\n",
              translated, snapshot.pairs.size(), compiled_vs, compiled_ps, pso_ok,
              translate_failures, compile_failures, pso_failures);
  return translate_failures == 0 && compile_failures == 0 && pso_failures == 0;
}

}  // namespace

int main() {
  @autoreleasepool {
    id<MTLDevice> device = MTLCreateSystemDefaultDevice();
    if (!device) {
      std::fprintf(stderr, "[msl-test] No Metal device available\n");
      return 1;
    }
    std::printf("[msl-test] Using Metal device: %s\n", device.name.UTF8String);

    if (!TestRecipeReplay(device)) {
      return 1;
    }
    std::printf("[msl-test] ALL PASSED\n");
    return 0;
  }
}
