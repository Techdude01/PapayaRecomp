#include "native_metal_guest.h"
#include "native_metal_draw.h"
#include "native_metal_submission.h"
#include "commands.h"
#include <rex/graphics/pipeline/texture/util.h>
#include <rex/memory.h>
#include <rex/logging.h>
#import <Metal/Metal.h>
#include <stdexcept>
#include <iostream>
static void Check(bool b,const std::string& s){if(!b)throw std::runtime_error(s);}
int main(int argc,char** argv)try{@autoreleasepool{
  Check(argc==2,"usage: native_metal_write_watch_test <new output>");rex::InitLogging();
  rex::memory::Memory memory;Check(memory.Initialize(),"SDK memory initialization");
  auto heap=memory.LookupHeap(0xA0100000u);
  Check(heap&&heap->AllocFixed(0xA0100000u,131072,65536,
    rex::memory::kMemoryAllocationReserve|rex::memory::kMemoryAllocationCommit,
    rex::memory::kMemoryProtectRead|rex::memory::kMemoryProtectWrite),"physical allocation");
  auto d=MTLCreateSystemDefaultDevice();auto q=[d newCommandQueue];std::string error;
  cosmic::metal::GuestExecutor e;Check(e.Initialize((__bridge void*)d,(__bridge void*)q,argv[1],error),error);
  e.SetFastPath(true);e.SetDeferColorResolve(true);e.SetGuestMemory(memory.physical_membase());
  e.SetGuestDirectWriter([](uint32_t,uint32_t){return true;});
  unsigned notifications=0;
  std::pair<cosmic::metal::GuestExecutor*,unsigned*> context{&e,&notifications};
  auto handle=memory.RegisterPhysicalMemoryInvalidationCallback(
    [](void* p,uint32_t a,uint32_t n,bool)->std::pair<uint32_t,uint32_t>{
      auto c=static_cast<decltype(context)*>(p);++*c->second;c->first->NotifyCpuWrite(a,n);return {a,n};
    },&context);
  cosmic::metal::GuestExecutor::CpuWriteWatch arm_watch = [&](uint32_t a,uint32_t n) {
    memory.EnablePhysicalMemoryAccessCallbacks(a,n,true,false);
  };
  e.SetCpuWriteWatch(arm_watch);
  native_x_renderer::Command clear;clear.type=native_x_renderer::Command::Type::kClear;
  clear.r[1]=0x30;clear.r[5]=0x42;clear.f1=0.5;clear.surfaces[4]={1,64,768,64,32,true};
  Check(e.Execute(clear,error),error);
  native_x_renderer::Command resolve;resolve.type=native_x_renderer::Command::Type::kResolve;
  resolve.surfaces[0]=clear.surfaces[4];resolve.fetch[1]=22;resolve.has_dest_packet=true;
  resolve.dest_base=0x100000;resolve.dest_info=0x302;resolve.dest_pitch=64|(32u<<16);
  Check(e.Execute(resolve,error),error);Check(e.Synchronize(error),error);
  Check(e.GetResolvedTexture(0x100000,22)->HasCompleteCoverage(64,32),"producer not reusable");
  // An actual guest alias store, without manually calling InvalidateRange.
  *memory.TranslateVirtual<volatile uint32_t*>(0xA0100000u)=0x12345678u;
  native_x_renderer::Command nop;nop.type=native_x_renderer::Command::Type::kNone;
  Check(e.Execute(nop,error),error);Check(notifications>0,"SDK write watch did not fire");
  Check(e.GetResolvedTexture(0x100000,22)->dirty_by_cpu,"unnotified CPU alias store reused stale producer");

  // Check 7: Tiled lower-row virtual alias mutation and producer invalidation
  native_x_renderer::Command begin_tiling;
  begin_tiling.type = native_x_renderer::Command::Type::kBeginTiling;
  begin_tiling.count = 2; begin_tiling.width = 64; begin_tiling.height = 64;
  Check(e.Execute(begin_tiling, error), error);

  native_x_renderer::Command clear_tiled;
  clear_tiled.type = native_x_renderer::Command::Type::kClear;
  clear_tiled.r[1] = 0x30; clear_tiled.r[5] = 0x77; clear_tiled.f1 = 0.75f;
  clear_tiled.surfaces[4] = {1, 64, 768, 64, 32, true}; // captured 64x32, active tiling 64x64
  Check(e.Execute(clear_tiled, error), error);

  native_x_renderer::Command resolve_tiled;
  resolve_tiled.type = native_x_renderer::Command::Type::kResolve;
  resolve_tiled.surfaces[0] = clear_tiled.surfaces[4];
  resolve_tiled.fetch[1] = 22; resolve_tiled.has_dest_packet = true;
  resolve_tiled.dest_base = 0x110000; resolve_tiled.dest_info = 0x302;
  resolve_tiled.dest_pitch = 64 | (64u << 16);
  Check(e.Execute(resolve_tiled, error), error);
  Check(e.Synchronize(error), error);

  auto r_tiled = e.GetResolvedTexture(0x110000, 22);
  Check(r_tiled && r_tiled->HasCompleteCoverage(64, 64), "tiled resolve full coverage");

  // Mutate a lower-row address (y = 48 > 32, x = 16) through the virtual alias
  uint32_t lower_offset = rex::graphics::texture_util::GetTiledOffset2D(16, 48, 64, 2);
  Check(lower_offset < 65536, "offset within heap");
  unsigned prev_notifications = notifications;
  *memory.TranslateVirtual<volatile uint32_t*>(0xA0110000u + lower_offset) = 0xDEADBEEFu;
  Check(e.Execute(nop, error), error);
  Check(notifications > prev_notifications, "SDK write watch did not fire on lower-row alias store");
  Check(r_tiled->dirty_by_cpu, "lower-row CPU alias store did not mark producer dirty");

  native_x_renderer::Command end_tiling;
  end_tiling.type = native_x_renderer::Command::Type::kEndTiling;
  Check(e.Execute(end_tiling, error), error);

  // Controlled guest-writer-only allocation with separate base and mip pages.
  namespace x = rex::graphics::xenos;
  constexpr uint32_t texture_base = 0x120000;
  constexpr uint32_t texture_mip = 0x130000;
  constexpr uint32_t alias = 0xA0000000u;
  Check(heap->AllocFixed(alias + texture_base,131072,65536,
    rex::memory::kMemoryAllocationReserve|rex::memory::kMemoryAllocationCommit,
    rex::memory::kMemoryProtectRead|rex::memory::kMemoryProtectWrite),"texture watch physical allocation");
  x::xe_gpu_texture_fetch_t fetch{};
  fetch.type = x::FetchConstantType::kTexture;
  fetch.dimension = x::DataDimension::k2DOrStacked;
  fetch.format = x::TextureFormat::k_8_8_8_8;
  fetch.pitch = 1;
  fetch.base_address = texture_base >> 12;
  fetch.mip_address = texture_mip >> 12;
  fetch.size_2d.width = fetch.size_2d.height = 31;
  fetch.mip_max_level = 1;
  auto guest_store = [&](uint32_t address, uint32_t value) {
    *memory.TranslateVirtual<volatile uint32_t*>(alias + address) = value;
  };
  guest_store(texture_base, 0x11223344);
  guest_store(texture_mip, 0x55667788);
  cosmic::metal::SubmissionBatch texture_batch;
  texture_batch.texture_write_watch = &arm_watch;
  texture_batch.texture_write_coverage = [](uint32_t address, uint32_t size) {
    return address >= texture_base && uint64_t(address) + size <= texture_mip + 0x10000;
  };
  cosmic::metal::timing::Frame texture_timing{};
  auto load_texture = [&]() -> id<MTLTexture> {
    cosmic::metal::SubmissionScope submission(&texture_batch);
    cosmic::metal::timing::Activate activate(texture_timing);
    void* texture = nullptr;
    uint32_t levels = 0;
    Check(cosmic::metal::LoadGuestTexture((__bridge void*)d,memory.physical_membase(),
          fetch,{}, {},texture,levels,error),error);
    Check(levels==2,"texture watch test requires two levels");
    return (__bridge id<MTLTexture>)texture;
  };
  auto texel = [](id<MTLTexture> texture, NSUInteger level) {
    uint32_t word;
    [texture getBytes:&word bytesPerRow:sizeof(word) fromRegion:MTLRegionMake2D(0,0,1,1) mipmapLevel:level];
    return word;
  };
  id<MTLTexture> first = load_texture();
  Check(texel(first,0)==0x11223344 && texel(first,1)==0x55667788,"watched texture base/mip upload");
  ++texture_batch.batch_id;
  Check(load_texture()==first && texture_timing.counters.guest_texture_hash_calls==1,
        "fully watched texture rehashed across batches");
  guest_store(texture_mip,0xAABBCCDD);
  Check(e.Execute(nop,error),error);
  id<MTLTexture> second = load_texture();
  Check(second!=first && texel(second,1)==0xAABBCCDD && texel(first,1)==0x55667788,
        "mip watch failed or modified the earlier draw's texture");
  guest_store(texture_mip,0x12345678);
  Check(e.Execute(nop,error),error);
  Check(texel(load_texture(),1)==0x12345678,"one-shot watch was not rearmed after the first store");
  guest_store(texture_base,0xDEADBEEF);
  Check(e.Execute(nop,error),error);
  Check(texel(load_texture(),0)==0xDEADBEEF,"base-level watch failed within one batch");

  texture_batch.texture_write_coverage = {};
  ++texture_batch.texture_cache_session;
  Check(texel(load_texture(),0)==0xDEADBEEF,"fallback initial texture");
  *memory.TranslatePhysical<uint32_t*>(texture_base) = 0xCAFEBABE;
  ++texture_batch.batch_id;
  Check(texel(load_texture(),0)==0xCAFEBABE,"unwatched physical write did not fall back to hashing");

  memory.UnregisterPhysicalMemoryInvalidationCallback(handle);e.SetCpuWriteWatch({});

  // N03: Comprehensive ownership interval registration tests
  {
    using namespace cosmic::metal;
    ClearGuestMemoryOwnership();
    Check(!HasGuestMemoryOwnership(0x1000, 0x1000), "unregistered ownership check");

    // Zero size
    RegisterGuestMemoryRange(0x1000, 0);
    Check(HasGuestMemoryOwnership(0x1000, 0), "zero size ownership");
    Check(!HasGuestMemoryOwnership(0x1000, 4), "zero size must not register extent");

    // Base registration
    RegisterGuestMemoryRange(0x10000, 0x4000); // [0x10000, 0x14000)
    Check(HasGuestMemoryOwnership(0x10000, 0x4000), "exact range ownership");
    Check(HasGuestMemoryOwnership(0x11000, 0x1000), "subrange ownership");

    // Duplicate registration (fast path)
    RegisterGuestMemoryRange(0x10000, 0x4000);
    Check(HasGuestMemoryOwnership(0x10000, 0x4000), "duplicate range ownership");

    // Nested registration (fast path)
    RegisterGuestMemoryRange(0x11000, 0x2000);
    Check(HasGuestMemoryOwnership(0x10000, 0x4000), "nested range ownership");

    // Touching / adjacent registration
    RegisterGuestMemoryRange(0x14000, 0x2000); // merges to [0x10000, 0x16000)
    Check(HasGuestMemoryOwnership(0x10000, 0x6000), "touching range ownership");

    // Disjoint insert
    RegisterGuestMemoryRange(0x20000, 0x4000); // [0x20000, 0x24000)
    RegisterGuestMemoryRange(0x30000, 0x4000); // [0x30000, 0x34000)
    Check(HasGuestMemoryOwnership(0x20000, 0x4000), "disjoint range 1");
    Check(HasGuestMemoryOwnership(0x30000, 0x4000), "disjoint range 2");
    Check(!HasGuestMemoryOwnership(0x24000, 0x1000), "gap between disjoint ranges");

    // Bridging several intervals
    RegisterGuestMemoryRange(0x15000, 0x17000); // merges first two
    Check(HasGuestMemoryOwnership(0x10000, 0x1c000), "partially bridged intervals");
    RegisterGuestMemoryRange(0x2b000, 0x10000); // bridges into third -> [0x10000, 0x3b000)
    Check(HasGuestMemoryOwnership(0x10000, 0x2b000), "fully bridged intervals");

    // Unregister and re-register
    UnregisterGuestMemoryRange(0x20000, 0x4000); // splits
    Check(HasGuestMemoryOwnership(0x10000, 0x10000), "pre-split interval");
    Check(!HasGuestMemoryOwnership(0x20000, 0x4000), "unregistered hole");
    Check(HasGuestMemoryOwnership(0x24000, 0x17000), "post-split interval");
    RegisterGuestMemoryRange(0x20000, 0x4000); // re-register hole, reconnects
    Check(HasGuestMemoryOwnership(0x10000, 0x2b000), "reconnected interval");

    // Upper physical boundary clipping at 512 MiB
    uint32_t top = (512u << 20) - 0x1000;
    RegisterGuestMemoryRange(top, 0x10000); // exceeds 512 MB
    Check(HasGuestMemoryOwnership(top, 0x1000), "clipped upper boundary owned");
    Check(!HasGuestMemoryOwnership(512u << 20, 0x1000), "beyond 512 MB not owned");
    ClearGuestMemoryOwnership();
  }

  std::cout<<"Actual SDK physical write watch invalidates retained GPU depth through guest alias store\n";return 0;
}}catch(const std::exception& e){std::cerr<<e.what()<<'\n';return 1;}
