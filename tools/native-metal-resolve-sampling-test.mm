#include "native_metal_draw.h"
#include "native_metal_scale.h"
#include "native_metal_guest.h"
#include "native_metal_depth_resolve.h"
#include "native_metal_submission.h"
#include "commands.h"
#include <rex/xenos/texture.h>
#include "native_metal_settings.h"
#import <Metal/Metal.h>
#include <cstring>
#include <cmath>
#include <bit>
#include <fstream>
#include <iostream>
#include <stdexcept>
using namespace cosmic::metal;
using native_x_renderer::Command;
static void Check(bool b,const std::string& s){if(!b)throw std::runtime_error(s);}
static std::vector<uint32_t> Read(id<MTLDevice> d,id<MTLCommandQueue> q,id<MTLTexture> t){
  auto b=[d newBufferWithLength:t.width*t.height*4 options:MTLResourceStorageModeShared];
  auto cmd=[q commandBuffer];auto blit=[cmd blitCommandEncoder];
  [blit copyFromTexture:t sourceSlice:0 sourceLevel:0 sourceOrigin:{} sourceSize:MTLSizeMake(t.width,t.height,1)
    toBuffer:b destinationOffset:0 destinationBytesPerRow:t.width*4 destinationBytesPerImage:t.width*t.height*4
    options:(t.pixelFormat == MTLPixelFormatDepth32Float_Stencil8
                 ? MTLBlitOptionDepthFromDepthStencil : MTLBlitOptionNone)];
  [blit endEncoding];[cmd commit];[cmd waitUntilCompleted];Check(cmd.status==MTLCommandBufferStatusCompleted,"readback");
  auto p=static_cast<const uint32_t*>(b.contents);return {p,p+t.width*t.height};
}

static void TestDxtCache(id<MTLDevice> device) {
  SubmissionBatch batch;
  void* dev = (__bridge void*)device;
  bool hit = false;
  std::array<uint32_t, 6> raw{};
  // Force collisions at the last slot, varying only the mip address.
  for (uint32_t i = 0; i < 8; ++i) {
    raw[5] = i << 12;
    auto& slot = batch.FindDxtSlot(511, raw, 1, dev, hit);
    Check(!hit, "DXT collision falsely matched");
    slot = {1, batch.texture_cache_session, dev, raw};
  }
  for (uint32_t i = 0; i < 8; ++i) {
    raw[5] = i << 12;
    batch.FindDxtSlot(511, raw, 1, dev, hit);
    Check(hit, "DXT entry lost on wrap");
  }
  raw[5] = 8 << 12;
  auto& victim = batch.FindDxtSlot(511, raw, 1, dev, hit);
  Check(!hit && &victim == &batch.dxt_slots[511], "DXT overflow did not fall back");
  raw[5] = 0;
  batch.FindDxtSlot(511, raw, 2, dev, hit);
  Check(!hit, "DXT stale epoch");
  batch.FindDxtSlot(511, raw, 1, nullptr, hit);
  Check(!hit, "DXT wrong device");
  ++batch.texture_cache_session;
  batch.FindDxtSlot(511, raw, 1, dev, hit);
  Check(!hit, "DXT stale session");
}

// Reproduce the partial RGBA8 route without a title, display, or guest capture.
static void TestPartialResolveWarmup(id<MTLDevice> d, id<MTLCommandQueue> q) {
  void* device = (__bridge void*)d;
  void* queue = (__bridge void*)q;
  std::string error;
  timing::Frame cold, warm;
  {
    timing::Activate active(cold);
    Check(WarmupColorResolvePipelines(device, error), error);
  }
  Check(cold.calls[timing::ShaderTranslateCompile] == 4, "missing cold resolve pipeline");
  timing::Activate active(warm);
  Check(WarmupColorResolvePipelines(device, error), error);

  constexpr unsigned side = 512;
  auto td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                                              width:side height:side mipmapped:NO];
  td.storageMode = MTLStorageModeShared;
  td.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite | MTLTextureUsageRenderTarget;
  auto src = [d newTextureWithDescriptor:td];
  auto resolved = [d newTextureWithDescriptor:td];
  auto detiled = [d newTextureWithDescriptor:td];
  auto seeded = [d newTextureWithDescriptor:td];
  std::vector<uint32_t> pixels(side * side), offsets(side * side);
  for (unsigned i = 0; i < pixels.size(); ++i) {
    pixels[i] = 0xff000000u | ((i * 193u) & 0xffffffu);
    offsets[i] = rex::xenos::GetTiledOffset2D(i % side, i / side, side, 2);
  }
  [src replaceRegion:MTLRegionMake2D(0,0,side,side) mipmapLevel:0
            withBytes:pixels.data() bytesPerRow:side * 4];
  auto guest = [d newBufferWithLength:pixels.size() * 4 options:MTLResourceStorageModeShared];

  // The untouched lower band must survive through guest memory, not come
  // from the source texture. Use a non-tile-aligned cutoff.
  std::memset(guest.contents, 0x5a, guest.length);
  const cosmic::metal::Rect rect{0, 0, side, side - 13};
  const size_t written = rect.width * rect.height;
  std::vector<uint32_t> scatter_offsets(offsets.begin(), offsets.begin() + written);
  std::fill(pixels.begin() + written, pixels.end(), 0x5a5a5a5au);
  Check(RenderResolveColorPrivate(device, queue, (__bridge void*)src, (__bridge void*)resolved,
                                  rect, 0, 0, true, error), error);
  Check(ScatterResolvedColorToGuestGpu(device, queue, (__bridge void*)resolved, (__bridge void*)guest,
                                       rect, 0, 0, false, 0, 2, scatter_offsets, error), error);
  // Scatter takes byte offsets. DetilePendingPartialResolve supplies word indices.
  for (auto& offset : offsets) offset /= sizeof(uint32_t);
  auto indices = [d newBufferWithBytes:offsets.data() length:offsets.size() * 4
                                options:MTLResourceStorageModeShared];
  {
    SubmissionBatch batch;
    SubmissionScope scope(&batch);
    Check(DetileGuestColor(device, queue, (__bridge void*)guest, 0, (__bridge void*)indices,
                           (__bridge void*)detiled, true, error), error);
    Check(SeedResolvedColorFromGuest(device, queue, (__bridge void*)detiled, (__bridge void*)seeded,
                                     side, side, true, error, true), error);
    Check(batch.Flush(error), error);
  }
  Check(warm.calls[timing::ShaderTranslateCompile] == 0, "hot partial resolve recompiled a shader");
  Check(Read(d, q, seeded) == pixels, "resolve/scatter/detile/seed changed RGBA8 pixels");
}

static void TestScaledColorScatter(id<MTLDevice> d,id<MTLCommandQueue> q){
  constexpr uint32_t hw=128,hh=64,base=0x1000;
  auto td=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:hw height:hh mipmapped:NO];
  td.storageMode=MTLStorageModeShared;td.usage=MTLTextureUsageShaderRead|MTLTextureUsageShaderWrite;
  auto source=[d newTextureWithDescriptor:td],target=[d newTextureWithDescriptor:td];
  std::vector<uint32_t> pixels(hw*hh);
  for(unsigned y=0;y<hh;++y)for(unsigned x=0;x<hw;++x)pixels[y*hw+x]=0xFF000000u|(y<<16)|(x<<8)|(x^y);
  [source replaceRegion:MTLRegionMake2D(0,0,hw,hh) mipmapLevel:0 withBytes:pixels.data() bytesPerRow:hw*4];
  auto guest=[d newBufferWithLength:1u<<20 options:MTLResourceStorageModeShared];
  std::memset(guest.contents,0xCD,guest.length);
  std::vector<uint32_t> offsets;
  for(unsigned y=0;y<9;++y)for(unsigned x=0;x<17;++x)
    offsets.push_back(rex::xenos::GetTiledOffset2D(x+4,y+7,64,2));
  std::string error;
  Check(ResolveColorGpu((__bridge void*)d,(__bridge void*)q,(__bridge void*)source,(__bridge void*)target,
    (__bridge void*)guest,{3,5,17,9},4,7,-1,false,base,2,offsets,error,nullptr,false,2),error);
  auto high=Read(d,q,target);auto expected=std::vector<uint32_t>(guest.length/4,0xCDCDCDCDu);
  for(unsigned y=0;y<18;++y)for(unsigned x=0;x<34;++x)
    Check(high[(14+y)*hw+8+x]==pixels[(10+y)*hw+6+x],"2x color GPU detail/crop mismatch");
  for(unsigned y=0;y<9;++y)for(unsigned x=0;x<17;++x)
    expected[(base+offsets[y*17+x])/4]=__builtin_bswap32(pixels[((5+y)*2+1)*hw+(3+x)*2+1]);
  Check(!std::memcmp(expected.data(),guest.contents,guest.length),"2x color guest scatter or guard bytes mismatch");
}

// Isolated GPU diagnostic: paired kernel throughput, not gameplay FPS.
static void BenchmarkSingleResolve(id<MTLDevice> d,id<MTLCommandQueue> q,const std::filesystem::path& out){
 constexpr uint32_t gw=1280,gh=720,hw=2560,hh=1440;
 auto td=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:hw height:hh mipmapped:NO];
 td.storageMode=MTLStorageModePrivate;td.usage=MTLTextureUsageShaderRead|MTLTextureUsageShaderWrite;
 auto source=[d newTextureWithDescriptor:td],target=[d newTextureWithDescriptor:td];
 auto upload=[d newBufferWithLength:size_t(hw)*hh*4 options:MTLResourceStorageModeShared];
 auto* pixels=static_cast<uint32_t*>(upload.contents);
 for(uint32_t y=0;y<hh;++y)for(uint32_t x=0;x<hw;++x)pixels[y*hw+x]=(x*13+y*7919)^0xA3792B1Du;
 auto command=[q commandBuffer];auto blit=[command blitCommandEncoder];
 [blit copyFromBuffer:upload sourceOffset:0 sourceBytesPerRow:hw*4 sourceBytesPerImage:hw*hh*4 sourceSize:MTLSizeMake(hw,hh,1) toTexture:source destinationSlice:0 destinationLevel:0 destinationOrigin:{}];
 [blit endEncoding];[command commit];[command waitUntilCompleted];
 auto guest=[d newBufferWithLength:16u<<20 options:MTLResourceStorageModeShared];
 std::vector<uint32_t> offsets(size_t(gw)*gh);
 for(uint32_t y=0;y<gh;++y)for(uint32_t x=0;x<gw;++x)offsets[y*gw+x]=rex::xenos::GetTiledOffset2D(x,y,gw,2);
 auto gpu_offsets=[d newBufferWithBytes:offsets.data() length:offsets.size()*4 options:MTLResourceStorageModeShared];
 std::ofstream log(out/"resolve-gpu-pairs.csv");log<<"round,direct,iterations,gpu_ms_per_resolve\n";
 std::string error;
 for(unsigned round=0;round<8;++round)for(unsigned arm=0;arm<2;++arm){
  bool direct=(arm^(round&1))!=0;SubmissionBatch batch;id<MTLCommandBuffer> submitted=nil;
  {
   SubmissionScope scope(&batch);
   for(unsigned iteration=0;iteration<24;++iteration){
    Check(ResolveColorGpu((__bridge void*)d,(__bridge void*)q,(__bridge void*)source,(__bridge void*)target,(__bridge void*)guest,
      {0,0,gw,gh},0,0,0,false,0,2,offsets,error,(__bridge void*)gpu_offsets,true,2,direct),error);
   }
   submitted=batch.command;Check(batch.Flush(error),error);
  }
  double ms=(submitted.GPUEndTime-submitted.GPUStartTime)*1000.0/24;
  Check(submitted.GPUStartTime>0&&ms>0,"GPU benchmark timestamps unavailable");
  log<<round<<','<<direct<<",24,"<<ms<<'\n';
 }
}

static void TestTiledDepthResolveChecks(id<MTLDevice> d, id<MTLCommandQueue> q, const std::filesystem::path& out_dir) {
  std::string error;
  std::vector<uint8_t> memory(512u << 20, 0xCC);
  GuestExecutor e;
  Check(e.Initialize((__bridge void*)d, (__bridge void*)q, out_dir / "tiled_depth", error), error);
  e.SetGuestMemory(memory.data());
  e.SetGuestDirectWriter([](uint32_t, uint32_t) { return true; });
  e.SetFastPath(true);
  e.SetDeferColorResolve(true);

  // 1 & 2: Tiled implicit depth resolve: captured 1280x384, active image 1280x720, 2x MSAA, sample 1, dest 1280x720.
  Command begin_tile;
  begin_tile.type = Command::Type::kBeginTiling;
  begin_tile.count = 2;
  begin_tile.width = 1280;
  begin_tile.height = 720;
  Check(e.Execute(begin_tile, error), error);

  Command clear_top;
  clear_top.type = Command::Type::kClear;
  clear_top.r[1] = 0x30;
  clear_top.r[5] = 0x11;
  clear_top.f1 = 0.25f;
  clear_top.has_rect = true;
  clear_top.rect = {0, 0, 1280, 360};
  clear_top.surfaces[4] = {2, 1280 | (1u << 16), 768, 1280, 384, true};
  Check(e.Execute(clear_top, error), error);

  Command clear_bottom;
  clear_bottom.type = Command::Type::kClear;
  clear_bottom.r[1] = 0x30;
  clear_bottom.r[5] = 0x99;
  clear_bottom.f1 = 0.75f;
  clear_bottom.has_rect = true;
  clear_bottom.rect = {0, 360, 1280, 720};
  clear_bottom.surfaces[4] = clear_top.surfaces[4];
  Check(e.Execute(clear_bottom, error), error);

  const uint32_t dest_base = 0x0e8e8000u;
  const uint32_t dest_pitch = 1280;
  const uint32_t dest_height = 720;

  Command resolve_implicit;
  resolve_implicit.type = Command::Type::kResolve;
  resolve_implicit.surfaces[0] = clear_top.surfaces[4];
  resolve_implicit.r[1] = 1;
  resolve_implicit.fetch[1] = 22;
  resolve_implicit.has_dest_packet = true;
  resolve_implicit.dest_info = 0x302;
  resolve_implicit.dest_pitch = dest_pitch | (dest_height << 16);
  resolve_implicit.dest_base = dest_base;
  resolve_implicit.has_source_rect = false;
  resolve_implicit.has_dest_point = false;

  Check(e.Execute(resolve_implicit, error), error);

  auto r = e.GetResolvedTexture(dest_base, 22);
  Check(r && r->texture, "fast depth producer missing for 0x0e8e8000");
  Check(r->HasCompleteCoverage(1280, 720), "tiled implicit depth resolve must have complete 1280x720 coverage");

  Check(e.Synchronize(error), error);
  Check(r->ram_scatter_pending, "GPU-only full resolve unexpectedly scattered to guest RAM");
  const auto retained_depth = Read(d,q,(__bridge id<MTLTexture>)r->texture);
  for (const auto& [row, expected_depth] : {std::pair{100u,0.25f},std::pair{500u,0.75f}}) {
    const auto offset = rex::xenos::GetTiledOffset2D(500,row,1280,2);
    uint32_t raw;
    std::memcpy(&raw,memory.data()+dest_base+offset,sizeof(raw));
    Check(raw==0xccccccccu,"deferred full resolve wrote the guest RAM sentinel");
    float z;
    std::memcpy(&z,&retained_depth[row*1280+500],sizeof(z));
    Check(std::fabs(z-expected_depth)<1e-5f,"retained tiled depth mismatch");
  }
  const uint32_t off_bottom = rex::xenos::GetTiledOffset2D(500,500,1280,2);

  // Check guard bytes outside tiled footprint (1280 * 736 * 4 = 3768320 bytes) remain untouched sentinel 0xCC
  uint32_t guard_off = 3768320;
  for (uint32_t g = 0; g < 64; ++g) {
    Check(memory[dest_base + guard_off + g] == 0xCC, "guard byte modified outside destination extent");
  }

  // 5: Exercise fast and diagnostic depth paths with non-zero source x/y and dest offsets
  auto source_tex = (__bridge id<MTLTexture>)e.GetExistingTexture(clear_top.surfaces[4]);
  std::vector<uint32_t> sub_words;
  Check(ReadDepthSample((__bridge void*)d, (__bridge void*)q, (__bridge void*)source_tex, 1, 30, 40, sub_words, error, 10, 20), error);
  Check(sub_words.size() == 30 * 40, "ReadDepthSample output size must equal width*height");
  for (uint32_t i = 0; i < sub_words.size(); ++i) {
    uint8_t s_diag = sub_words[i] & 0xFF;
    float z_diag = DepthUnorm24ToFloat(sub_words[i] >> 8);
    Check(s_diag == 0x11, "diagnostic ReadDepthSample stencil mismatch at top offset");
    Check(std::fabs(z_diag - 0.25f) < 1e-5f, "diagnostic ReadDepthSample depth mismatch at top offset");
  }
  std::vector<uint32_t> sub_words_bottom;
  Check(ReadDepthSample((__bridge void*)d, (__bridge void*)q, (__bridge void*)source_tex, 1, 30, 40, sub_words_bottom, error, 10, 400), error);
  Check(sub_words_bottom.size() == 30 * 40, "ReadDepthSample bottom output size must equal width*height");
  for (uint32_t i = 0; i < sub_words_bottom.size(); ++i) {
    uint8_t s_diag = sub_words_bottom[i] & 0xFF;
    float z_diag = DepthUnorm24ToFloat(sub_words_bottom[i] >> 8);
    Check(s_diag == 0x99, "diagnostic ReadDepthSample stencil mismatch at bottom offset");
    Check(std::fabs(z_diag - 0.75f) < 1e-5f, "diagnostic ReadDepthSample depth mismatch at bottom offset");
  }

  // 3: Explicit partial source rect, adjacent rects, and separated rects with a hole
  const uint32_t dest_base_part = 0x0e9e8000u;
  Command resolve_part = resolve_implicit;
  resolve_part.dest_base = dest_base_part;
  resolve_part.has_source_rect = true;
  resolve_part.source_rect = {0, 0, 1280, 360};
  resolve_part.has_dest_point = true;
  resolve_part.dest_point = {0, 0};
  Check(e.Execute(resolve_part, error), error);
  auto r_part = e.GetResolvedTexture(dest_base_part, 22);
  Check(r_part && !r_part->HasCompleteCoverage(1280, 720), "explicit partial rect must NOT have complete coverage");

  Command resolve_adj = resolve_implicit;
  resolve_adj.dest_base = dest_base_part;
  resolve_adj.has_source_rect = true;
  resolve_adj.source_rect = {0, 360, 1280, 720};
  resolve_adj.has_dest_point = true;
  resolve_adj.dest_point = {0, 360};
  Check(e.Execute(resolve_adj, error), error);
  Check(r_part->HasCompleteCoverage(1280, 720), "two adjacent matching rects must produce complete coverage");

  const uint32_t dest_base_hole = 0x0eae8000u;
  Command resolve_hole1 = resolve_implicit;
  resolve_hole1.dest_base = dest_base_hole;
  resolve_hole1.has_source_rect = true;
  resolve_hole1.source_rect = {0, 0, 1280, 200};
  resolve_hole1.has_dest_point = true;
  resolve_hole1.dest_point = {0, 0};
  Check(e.Execute(resolve_hole1, error), error);

  Command resolve_hole2 = resolve_implicit;
  resolve_hole2.dest_base = dest_base_hole;
  resolve_hole2.has_source_rect = true;
  resolve_hole2.source_rect = {0, 400, 1280, 720};
  resolve_hole2.has_dest_point = true;
  resolve_hole2.dest_point = {0, 400};
  Check(e.Execute(resolve_hole2, error), error);
  auto r_hole = e.GetResolvedTexture(dest_base_hole, 22);
  Check(r_hole && !r_hole->HasCompleteCoverage(1280, 720), "separated rectangles with a hole must NOT have complete coverage");

  Command end_tile;
  end_tile.type = Command::Type::kEndTiling;
  Check(e.Execute(end_tile, error), error);

  // 4: Non-tiled implicit resolve retains captured dimensions
  const uint32_t dest_nontiled = 0x0ebe8000u;
  Command clear_nontiled;
  clear_nontiled.type = Command::Type::kClear;
  clear_nontiled.r[1] = 0x30;
  clear_nontiled.r[5] = 0x55;
  clear_nontiled.f1 = 0.5f;
  clear_nontiled.surfaces[4] = {2, 1280 | (1u << 16), 768, 1280, 384, true};
  Check(e.Execute(clear_nontiled, error), error);

  Command resolve_nontiled = resolve_implicit;
  resolve_nontiled.dest_base = dest_nontiled;
  Check(e.Execute(resolve_nontiled, error), error);
  auto r_nontiled = e.GetResolvedTexture(dest_nontiled, 22);
  Check(r_nontiled && !r_nontiled->HasCompleteCoverage(1280, 720), "non-tiled implicit resolve must retain captured extent (384 < 720)");

  // Destination overflow rejection in a separate executor
  {
    GuestExecutor e_err;
    Check(e_err.Initialize((__bridge void*)d, (__bridge void*)q, out_dir / "err_overflow", error), error);
    e_err.SetGuestMemory(memory.data());
    e_err.SetGuestDirectWriter([](uint32_t, uint32_t) { return true; });
    e_err.SetFastPath(true);
    Check(e_err.Execute(clear_nontiled, error), error);
    Command resolve_overflow = resolve_implicit;
    resolve_overflow.dest_base = dest_nontiled;
    resolve_overflow.dest_pitch = 1280 | (300u << 16);
    Check(!e_err.Execute(resolve_overflow, error), "resolve destination overflow must fail");
  }

  // Invalid sample selection rejection in a separate executor
  {
    GuestExecutor e_err;
    Check(e_err.Initialize((__bridge void*)d, (__bridge void*)q, out_dir / "err_sample", error), error);
    e_err.SetGuestMemory(memory.data());
    e_err.SetGuestDirectWriter([](uint32_t, uint32_t) { return true; });
    e_err.SetFastPath(true);
    Check(e_err.Execute(clear_nontiled, error), error);
    Command resolve_bad_sample = resolve_implicit;
    resolve_bad_sample.r[1] = 4 << 4; // k01: multi-sample resolve unsupported for depth
    Check(!e_err.Execute(resolve_bad_sample, error), "invalid sample selection must fail");
  }

  // Near-end-of-memory rejection in a separate executor
  {
    GuestExecutor e_err;
    Check(e_err.Initialize((__bridge void*)d, (__bridge void*)q, out_dir / "err_mem_bound", error), error);
    e_err.SetGuestMemory(memory.data());
    e_err.SetGuestDirectWriter([](uint32_t, uint32_t) { return true; });
    e_err.SetFastPath(true);
    Check(e_err.Execute(clear_nontiled, error), error);
    Command resolve_near_end = resolve_implicit;
    resolve_near_end.dest_base = (512u << 20) - 1000u;
    Check(!e_err.Execute(resolve_near_end, error), "near-end-of-memory depth resolve destination must fail");
  }

  // Tiled implicit color resolve
  Check(e.Execute(begin_tile, error), error);
  Command clear_color;
  clear_color.type = Command::Type::kClear;
  clear_color.r[1] = 0x03;
  clear_color.surfaces[0] = {1, 1280, 0, 1280, 384, false};
  clear_color.has_color = true;
  clear_color.color[0] = 0.1f; clear_color.color[1] = 0.2f; clear_color.color[2] = 0.3f; clear_color.color[3] = 1.0f;
  Check(e.Execute(clear_color, error), error);

  const uint32_t dest_color = 0x0ece8000u;
  Command resolve_color;
  resolve_color.type = Command::Type::kResolve;
  resolve_color.surfaces[0] = clear_color.surfaces[0];
  resolve_color.r[1] = 0;
  resolve_color.fetch[1] = 6;
  resolve_color.has_dest_packet = true;
  resolve_color.dest_info = 0x302;
  resolve_color.dest_pitch = 1280 | (720u << 16);
  resolve_color.dest_base = dest_color;
  resolve_color.has_source_rect = false;
  resolve_color.has_dest_point = false;
  Check(e.Execute(resolve_color, error), error);
  auto r_color = e.GetResolvedTexture(dest_color, 6);
  Check(r_color && r_color->HasCompleteCoverage(1280, 720), "tiled implicit color resolve must have complete coverage");

  const uint32_t dest_color_part = 0x0ede8000u;
  Command resolve_color_part = resolve_color;
  resolve_color_part.dest_base = dest_color_part;
  resolve_color_part.has_source_rect = true;
  resolve_color_part.source_rect = {0, 0, 1280, 360};
  resolve_color_part.has_dest_point = true;
  resolve_color_part.dest_point = {0, 0};
  Check(e.Execute(resolve_color_part, error), error);
  auto r_color_part = e.GetResolvedTexture(dest_color_part, 6);
  Check(r_color_part && !r_color_part->HasCompleteCoverage(1280, 720), "explicit color subrectangle must NOT have complete coverage");

  Check(e.Execute(end_tile, error), error);

  // 6: Queue resolve then sample GPU producer without intermediate CPU wait
  auto r_fast = e.GetResolvedTexture(dest_base, 22);
  Check(r_fast && r_fast->texture, "GPU producer available before CPU wait");
  auto sampling_view = (__bridge id<MTLTexture>)PrepareResolvedSampling((__bridge void*)d, (__bridge void*)q, *r_fast, 1280, 720, error);
  Check(sampling_view && sampling_view.width == 1280 && sampling_view.height == 720, "prepared GPU sampling view valid without intermediate CPU wait");

  // Repeated resolve reuse (exercises cached stencil view + max_offset + ownership fast path)
  // followed by lower-row invalidation.
  Check(e.Execute(begin_tile, error), error);
  Check(e.Execute(clear_bottom, error), error);
  Check(e.Execute(resolve_implicit, error), error);
  Check(e.Synchronize(error), error);
  Check(e.GetResolvedTexture(dest_base, 22)->HasCompleteCoverage(1280, 720), "repeated tiled depth resolve lost coverage");
  e.InvalidateRange(dest_base + off_bottom, 4);
  Command nop;nop.type=Command::Type::kNone;
  Check(e.Execute(nop,error),error);
  Check(!e.GetResolvedTexture(dest_base, 22)->HasCompleteCoverage(1280, 720), "lower-row invalidation after repeated resolve failed");
  Check(e.Execute(end_tile, error), error);
}
static void TestCompactResolves(id<MTLDevice> d, id<MTLCommandQueue> q,
                                const uint8_t* memory, const std::filesystem::path& out) {
  std::string error;
  auto device = (__bridge void*)d;
  auto queue = (__bridge void*)q;
  GuestExecutor executor;
  Check(executor.Initialize(device,queue,out,error),error);
  executor.SetGuestMemory(memory);
  executor.SetGuestDirectWriter([](uint32_t,uint32_t){return true;});
  executor.SetFastPath(true);
  executor.SetDeferColorResolve(true);
  (void)GetNativeMetalSettings().compact_resolves.Set(true);
  (void)GetNativeMetalSettings().native_small_targets.Set(true);
  Check(executor.SetRenderScale(2,error),error);
  Command clear;
  clear.type=Command::Type::kClear;
  clear.r[1]=0x31;
  clear.has_color=true;
  clear.color={1,0,0,1};
  clear.f1=0.5f;
  clear.surfaces[0]={1,320,0,320,180,false};
  clear.surfaces[4]={2,320,768,320,180,true};
  Check(executor.Execute(clear,error),error);
  for (bool depth : {false,true}) {
    Command resolve;
    resolve.type=Command::Type::kResolve;
    resolve.surfaces[0]=clear.surfaces[depth?4:0];
    resolve.fetch[1]=depth?22:6;
    resolve.has_dest_packet=true;
    resolve.dest_base=depth?0x200000:0x100000;
    resolve.dest_info=0x302;
    resolve.dest_pitch=320|(192u<<16);
    auto source=(__bridge id<MTLTexture>)executor.GetExistingTexture(resolve.surfaces[0]);
    Check(source.width==320 && source.height==180,"the observed small attachment was supersampled");
    Check(executor.Execute(resolve,error),error);
    Check(executor.Synchronize(error),error);
    auto retained=executor.GetResolvedTexture(resolve.dest_base,resolve.fetch[1]);
    Check(retained && retained->height==192 && retained->backing_height==180 &&
          retained->HasCompleteCoverage(320,180) && !retained->logical_texture,
          "full-width resolve made a padded backing or an eager second copy");
    auto native=(__bridge id<MTLTexture>)PrepareResolvedSampling(device,queue,*retained,320,180,error);
    Check(native && (__bridge void*)native==retained->texture && native.width==320 && native.height==180,
          "exact-size consumer must use the compact backing directly");
    const auto first = Read(d,q,native);
    const auto matches = [depth](uint32_t pixel,uint32_t color,float expected_depth) {
      if (!depth) return pixel==color;
      float z;
      std::memcpy(&z,&pixel,sizeof(z));
      return std::fabs(z-expected_depth)<1e-6f;
    };
    Check(std::all_of(first.begin(),first.end(),[&](uint32_t p){return matches(p,0xff0000ff,0.5f);}),
          depth?"compact depth pixels differ from the original clear":"compact color pixels differ from the original clear");
    auto next_clear=clear;
    next_clear.r[1]=depth?0x30:1;
    next_clear.color={0,1,0,1};
    next_clear.f1=0.25f;
    Check(executor.Execute(next_clear,error),error);
    resolve.has_source_rect=resolve.has_dest_point=true;
    resolve.source_rect={0,0,320,12};
    resolve.dest_point={0,180};
    Check(executor.Execute(resolve,error),error);
    Check(executor.Synchronize(error),error);
    retained=executor.GetResolvedTexture(resolve.dest_base,resolve.fetch[1]);
    Check(retained && !retained->backing_height && retained->HasCompleteCoverage(320,192),
          "lower-band write did not expand coverage and backing");
    auto expanded=(__bridge id<MTLTexture>)retained->texture;
    const auto pixels=Read(d,q,expanded);
    // A partial resolve promotes a blitted depth/stencil backing to R32Float
    // through the guest D24 conversion. Compare in the destination format.
    const bool convert_depth = depth && native.pixelFormat == MTLPixelFormatDepth32Float_Stencil8 &&
                               expanded.pixelFormat == MTLPixelFormatR32Float;
    const auto preserved = [convert_depth](uint32_t before, uint32_t after) {
      if (!convert_depth) return before == after;
      const float z = std::bit_cast<float>(before);
      const auto z24 = std::min(uint32_t(z * 16777215.0f + 0.5f), 0xFFFFFFu);
      return std::bit_cast<uint32_t>(DepthUnorm24ToFloat(z24)) == after;
    };
    Check(expanded.height==192 && std::equal(first.begin(),first.end(),pixels.begin(),preserved),
          "lower-band write damaged previously retained contents");
    Check(std::all_of(pixels.begin()+first.size(),pixels.end(),[&](uint32_t p){return matches(p,0xff00ff00,0.25f);}),
          "expanded backing lost the new lower-band contents");
  }
  (void)GetNativeMetalSettings().native_small_targets.Set(false);
  (void)GetNativeMetalSettings().compact_resolves.Set(false);
}

int main(int argc,char** argv)try{@autoreleasepool{
  const bool compact_only = argc==3 && std::strcmp(argv[2],"--compact")==0;
  Check(argc==2||compact_only||(argc==3&&std::strcmp(argv[2],"--bench")==0),
        "usage: native_metal_resolve_sampling_test <new evidence directory> [--bench|--compact]");
  std::filesystem::path out=argv[1];Check(!std::filesystem::exists(out),"new output required");
  auto d=MTLCreateSystemDefaultDevice();auto q=[d newCommandQueue];Check(d&&q,"Metal unavailable");
  std::vector<uint8_t> memory(512u<<20,0);std::string error;
  if (compact_only) {
    TestCompactResolves(d,q,memory.data(),out/"compact");
    std::cout<<"Native 320x180 attachments, compact color/depth resolves, and backing growth passed\n";
    return 0;
  }
  TestDxtCache(d);
  TestPartialResolveWarmup(d,q);
  for(uint32_t scale:{1u,2u})for(uint32_t msaa=0;msaa<=2;++msaa){
    GuestExecutor e;Check(e.Initialize((__bridge void*)d,(__bridge void*)q,out/(std::to_string(scale)+"-"+std::to_string(msaa)),error),error);
    e.SetGuestMemory(memory.data());e.SetGuestDirectWriter([](uint32_t,uint32_t){return true;});
    e.SetFastPath(true);e.SetDeferColorResolve(true);Check(e.SetRenderScale(scale,error),error);
    Command clear;clear.type=Command::Type::kClear;clear.r[1]=0x30;clear.r[5]=0xA7;
    clear.f1=0.50000006f;clear.has_rect=true;clear.rect={0,0,64,32};
    clear.surfaces[4]={2,64|(msaa<<16),768,64,32,true};
    Check(e.Execute(clear,error),error);
    Check(e.Synchronize(error),error);
    auto source=(__bridge id<MTLTexture>)e.GetExistingTexture(clear.surfaces[4]);
    // Without MetalFX, auto MSAA caps guest samples at 2x at either scale.
    const uint32_t expected_msaa = std::min(msaa, 1u);
    Check(source.width==64*scale&&source.height==32*scale&&source.sampleCount==(1u<<expected_msaa),
          "scaled depth attachment and production auto MSAA");
    Check(FillRect((__bridge void*)d,(__bridge void*)q,(__bridge void*)source,{8,12,15,13},{},true,0.75f,true,0x3B,error),error);
    Command resolve;resolve.type=Command::Type::kResolve;resolve.surfaces[0]=clear.surfaces[4];
    resolve.r[1]=0;resolve.fetch[1]=22;resolve.has_dest_packet=true;
    resolve.dest_info=0x302;resolve.dest_pitch=64|(32u<<16);resolve.dest_base=0x10000;
    resolve.has_source_rect=true;resolve.source_rect={3,5,20,14};resolve.has_dest_point=true;resolve.dest_point={4,7};
    Check(e.Execute(resolve,error),error);
    auto r=e.GetResolvedTexture(0x10000,22);Check(r&&r->texture,"fast depth producer missing");
    Check(!r->HasCompleteCoverage(64,32),"partial coverage promoted");
    Check(e.Synchronize(error),error);
    std::vector<uint32_t> packed;Check(ReadDepthSample((__bridge void*)d,(__bridge void*)q,(__bridge void*)source,0,64*scale,32*scale,packed,error),error);
    auto raw=Read(d,q,(__bridge id<MTLTexture>)r->texture);
    for(unsigned y=0;y<9*scale;++y)for(unsigned x=0;x<17*scale;++x){
      auto word=packed[(y+5*scale)*64*scale+x+3*scale];
      float z=DepthUnorm24ToFloat(word>>8);uint32_t bits;std::memcpy(&bits,&z,4);
      Check(raw[(y+7*scale)*64*scale+x+4*scale]==bits,"scaled depth sampling lost native per-texel detail");
    }
    for(unsigned y=0;y<9;++y)for(unsigned x=0;x<17;++x){
      auto word=packed[((y+5)*scale+scale/2)*64*scale+(x+3)*scale+scale/2];float expected=DepthUnorm24ToFloat(word>>8);uint32_t bits;std::memcpy(&bits,&expected,4);
      Check(raw[((y+7)*scale+scale/2)*64*scale+(x+4)*scale+scale/2]==bits,"retained depth differs from quantized guest word");
      auto offset=rex::xenos::GetTiledOffset2D(x+4,y+7,64,2);uint32_t guest;
      std::memcpy(&guest,memory.data()+0x10000+offset,4);Check(__builtin_bswap32(guest)==word,"scatter endian/stencil/offset mismatch");
    }
    resolve.source_rect={0,0,64,32};resolve.dest_point={0,0};Check(e.Execute(resolve,error),error);
    r=e.GetResolvedTexture(0x10000,22);Check(r&&r->HasCompleteCoverage(64,32),"full coverage missing");
    Check(e.Synchronize(error),error);
    auto sample=(__bridge id<MTLTexture>)PrepareResolvedSampling((__bridge void*)d,(__bridge void*)q,*r,17,9,error);
    Check(sample&&sample.width==17*scale&&sample.height==9*scale,"logical depth extent wrong");
    auto bits=Read(d,q,sample);Check(bits.front()==raw[7*scale*64*scale+4*scale],"logical depth content");
    e.InvalidateRange(0x10000,4);
    Command nop;nop.type=Command::Type::kNone;
    Check(e.Execute(nop,error),error);
    Check(!e.GetResolvedTexture(0x10000,22)->HasCompleteCoverage(64,32),"CPU dirty producer reused");
  }
  TestCompactResolves(d,q,memory.data(),out/"compact");
  // Exact logical color cropping, with an asymmetric pattern and padded pitch.
  auto td=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:64 height:32 mipmapped:NO];
  td.storageMode=MTLStorageModeShared;td.usage=MTLTextureUsageShaderRead|MTLTextureUsagePixelFormatView;
  auto backing=[d newTextureWithDescriptor:td];std::vector<uint32_t> pattern(64*32);
  for(unsigned y=0;y<32;++y)for(unsigned x=0;x<64;++x)pattern[y*64+x]=0xff000000u|(y<<16)|(x<<8)|(x^y);
  [backing replaceRegion:MTLRegionMake2D(0,0,64,32) mipmapLevel:0 withBytes:pattern.data() bytesPerRow:256];
  ResolvedTexture r{0x20000,6,64,32,(__bridge void*)backing,2,0,0,64,32,1,false};
  auto cropped=(__bridge id<MTLTexture>)PrepareResolvedSampling((__bridge void*)d,(__bridge void*)q,r,17,9,error);
  Check(cropped&&cropped.width==17&&cropped.height==9,"color logical extent");auto pixels=Read(d,q,cropped);
  for(unsigned y=0;y<9;++y)for(unsigned x=0;x<17;++x)Check(pixels[y*17+x]==pattern[y*64+x],"padded pitch/UV extent crop");
  r.dirty_by_cpu=true;Check(!PrepareResolvedSampling((__bridge void*)d,(__bridge void*)q,r,17,9,error),"dirty producer accepted");
   // A 2x GPU producer must preserve sub-guest-pixel detail through sampling.
   // Enlarging a 1x crop would lose this alternating host-texel pattern.
   {
     auto td2=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:128 height:64 mipmapped:NO];
     td2.storageMode=MTLStorageModeShared;td2.usage=MTLTextureUsageShaderRead|MTLTextureUsagePixelFormatView;
     auto high=[d newTextureWithDescriptor:td2];std::vector<uint32_t> detail(128*64);
     for(unsigned y=0;y<64;++y)for(unsigned x=0;x<128;++x)
       detail[y*128+x]=0xff000000u|(y<<16)|(x<<8)|((x&1)?0xff:0);
     [high replaceRegion:MTLRegionMake2D(0,0,128,64) mipmapLevel:0 withBytes:detail.data() bytesPerRow:128*4];
     ResolvedTexture scaled{0x30000,6,64,32,(__bridge void*)high,2,0,0,64,32,1,false};
     scaled.render_scale=2;
     auto crop=(__bridge id<MTLTexture>)PrepareResolvedSampling((__bridge void*)d,(__bridge void*)q,scaled,17,9,error);
     Check(crop&&crop.width==34&&crop.height==18,"2x sampling crop lost native host extent");
     auto got=Read(d,q,crop);
     for(unsigned y=0;y<18;++y)for(unsigned x=0;x<34;++x)
       Check(got[y*34+x]==detail[y*128+x],"2x sampling crop lost subpixel detail");
     Check(PrepareResolvedSampling((__bridge void*)d,(__bridge void*)q,scaled,64,32,error)==(__bridge void*)high,
           "full 2x producer unexpectedly reduced or cropped");
     detail[1]=0xff654321;
     [high replaceRegion:MTLRegionMake2D(0,0,128,64) mipmapLevel:0 withBytes:detail.data() bytesPerRow:128*4];
     ++scaled.last_resolve_sequence;
     crop=(__bridge id<MTLTexture>)PrepareResolvedSampling((__bridge void*)d,(__bridge void*)q,scaled,17,9,error);
     Check(crop&&Read(d,q,crop)[1]==detail[1],"2x producer generation did not refresh crop");
     auto replacement=[d newTextureWithDescriptor:td2];detail[1]=0xff123456;
     [replacement replaceRegion:MTLRegionMake2D(0,0,128,64) mipmapLevel:0 withBytes:detail.data() bytesPerRow:128*4];
     scaled.texture=(__bridge void*)replacement; // Same sequence, different parent.
     crop=(__bridge id<MTLTexture>)PrepareResolvedSampling((__bridge void*)d,(__bridge void*)q,scaled,17,9,error);
     Check(crop&&Read(d,q,crop)[1]==detail[1],"replacement scaled backing left cached crop stale");
     scaled.dirty_by_cpu=true;
     Check(!PrepareResolvedSampling((__bridge void*)d,(__bridge void*)q,scaled,17,9,error),"dirty scaled producer accepted");
     scaled.dirty_by_cpu=false;scaled.covered_max_y=8;
     Check(!PrepareResolvedSampling((__bridge void*)d,(__bridge void*)q,scaled,17,9,error),"host size fabricated logical coverage");
     scaled.covered_max_y=32;scaled.render_scale=4;
     Check(!PrepareResolvedSampling((__bridge void*)d,(__bridge void*)q,scaled,17,9,error),"unsupported fractional/general scale accepted");
     scaled.render_scale=2;scaled.width=65;
     Check(!PrepareResolvedSampling((__bridge void*)d,(__bridge void*)q,scaled,17,9,error),"inconsistent logical/host backing accepted");
     RenderScale twice{2};cosmic::metal::Rect host{};
     Check(twice.Rectangle({3,5,17,9},host)&&host.x==6&&host.y==10&&host.width==34&&host.height==18,
           "2x explicit rectangle mapping");
     Check(twice.Rectangle({0,384,1280,336},host)&&host.y==768&&host.height==672,
           "2x tiled band mapping");
     Check(!twice.Rectangle({UINT32_MAX,0,1,1},host),"scaled edge overflow accepted");
     uint32_t width=0,height=0;
     Check(twice.Extent(1280,720,width,height)&&width==2560&&height==1440,"native scene extent mapping");
     Check(!twice.Extent(8193,720,width,height),"host maximum dimension overflow accepted");
     td2.pixelFormat=MTLPixelFormatR32Float;
     auto depth2=[d newTextureWithDescriptor:td2];
     for(unsigned y=0;y<64;++y)for(unsigned x=0;x<128;++x){
       float f=DepthUnorm24ToFloat((x*127+y*223)&0xffffff);
       std::memcpy(&detail[y*128+x],&f,4);
     }
     [depth2 replaceRegion:MTLRegionMake2D(0,0,128,64) mipmapLevel:0 withBytes:detail.data() bytesPerRow:128*4];
     ResolvedTexture depth_producer{0x40000,22,64,32,(__bridge void*)depth2,2,0,0,64,32,1,false};
     depth_producer.render_scale=2;
     auto depth_crop=(__bridge id<MTLTexture>)PrepareResolvedSampling((__bridge void*)d,(__bridge void*)q,depth_producer,17,9,error);
     Check(depth_crop&&depth_crop.width==34&&depth_crop.height==18,"scaled depth sampling extent");
     got=Read(d,q,depth_crop);
     for(unsigned y=0;y<18;++y)for(unsigned x=0;x<34;++x)
       Check(got[y*34+x]==detail[y*128+x],"scaled depth crop changed quantized values");
   }
   // Submitted writer persists even when the current command buffer is empty.
  SubmissionBatch batch;timing::Frame observed;{timing::Activate active(observed);SubmissionScope scope(&batch);auto cmd=BatchCommand(q);auto b=[d newBufferWithLength:256 options:MTLResourceStorageModeShared];
    auto blit=[cmd blitCommandEncoder];[blit fillBuffer:b range:NSMakeRange(0,256) value:0x5a];[blit endEncoding];
    batch.MarkGuestWrite(0x1000,256);Check(batch.Flush(error,true),error);Check(!batch.command,"async commit retained command");
    Check(batch.EnsureGuestMemoryReady(0x1080,4,error),error);Check(batch.guest_writes.empty(),"submitted writer not drained");
    Check(static_cast<const uint8_t*>(b.contents)[128]==0x5a,"CPU read before submitted GPU completion");}
  Check(observed.gpu_completed_buffers==1,"submitted fallback drain omitted GPU timing");
  if(argc==3)BenchmarkSingleResolve(d,q,out);
  TestScaledColorScatter(d,q);
  TestTiledDepthResolveChecks(d, q, out);
  std::cout<<"GPU depth sampling, quantization, subrect/MSAA scatter, logical crop and submitted-write fallback pass\n";
  return 0;
}}catch(const std::exception& e){std::cerr<<e.what()<<'\n';return 1;}
