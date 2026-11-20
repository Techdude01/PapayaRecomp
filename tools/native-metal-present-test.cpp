#include "native_metal_present.h"
#include "internal.h"
#include <rex/system/xmemory.h>
#include <rex/graphics/pipeline/texture/util.h>
#include <rex/graphics/xenos.h>
#include <filesystem>
#include <fstream>
#include <iostream>
#include <cstring>
#include <stdexcept>
using namespace cosmic::metal;
static void Check(bool ok,const std::string& e){if(!ok)throw std::runtime_error(e);}
int main(int argc,char** argv)try{
  Check(argc==2,"usage: native_metal_present_test <new directory>");
  std::filesystem::path dir=argv[1];Check(std::filesystem::create_directory(dir),"new directory required");
  rex::memory::Memory memory;Check(memory.Initialize(),"SDK memory init");
  std::array<uint32_t,6> fetch={2315255810u,4009848838u,5891327u,3092u,0u,512u};
  uint32_t virt=fetch[1]&0xfffff000u;
  Check(virt==0xef017000u,"authentic Present virtual base");
  Check(memory.GetPhysicalAddress(virt)==0x0f018000u,"SDK E-view page mapping");
  Check(native_x_renderer::internal::GpuAddress(virt)==memory.GetPhysicalAddress(virt),"active Vulkan mapping differs");
  for(uint32_t v:{0xa0010000u,0xc0010000u,0xe0010000u,0xee8e7000u})
    Check(native_x_renderer::internal::GpuAddress(v)==memory.GetPhysicalAddress(v),"SDK/NativeX physical mapping disagreement");
  FrontBuffer f;std::string error;Check(DecodeFrontBuffer(fetch,memory.GetPhysicalAddress(virt),f,error),error);
  Check(f.width==1280&&f.height==720&&f.pitch==1280&&f.tiled&&f.endian==0&&f.swizzle==0x60a,"authentic fetch layout");
  std::vector<uint32_t> addresses;Check(FrontBufferAddresses(f,0x20000000u,addresses,error),error);
  Check(addresses[0]==0xf018000u&&addresses[1]==0xf018004u,"resolve/Present base relationship");
  // Distinct texels, padding sentinels, both supported layouts, all endian modes.
  f.width=8;f.height=8;f.pitch=64;f.physical_address=0x1000;
  std::vector<uint8_t> guest(0x10000,0xcd),rgba;std::vector<bool> written(guest.size()/4,false);
  std::vector<uint8_t> expected(8*8*4);
  for(size_t i=0;i<64;++i){expected[i*4]=i*3;expected[i*4+1]=i*2;expected[i*4+2]=i;expected[i*4+3]=i+71;}
  for(bool tiled:{false,true})for(uint32_t endian=0;endian<4;++endian){
    f.tiled=tiled;f.endian=endian;std::fill(written.begin(),written.end(),false);
    Check(FrontBufferAddresses(f,guest.size(),addresses,error),error);
    for(size_t i=0;i<64;++i){uint32_t word;std::memcpy(&word,expected.data()+i*4,4);word=rex::graphics::xenos::GpuSwap(word,rex::graphics::xenos::Endian(endian));std::memcpy(guest.data()+addresses[i],&word,4);written[addresses[i]/4]=true;}
    Check(ReadFrontBuffer(f,guest,written,rgba,error),error);Check(rgba==expected,"layout/endian conversion");
    written[addresses.back()/4]=false;Check(!ReadFrontBuffer(f,guest,written,rgba,error),"missing write accepted");
    Check(!FrontBufferAddresses(f,addresses.back()+3,addresses,error),"truncated destination accepted");
  }
  f.physical_address=0x1ffff000;f.width=1280;f.height=720;f.pitch=1280;
  Check(!FrontBufferAddresses(f,0x20000000u,addresses,error),"physical overflow accepted");
  auto bad=fetch;bad[1]=(bad[1]&~63u)|22;Check(!DecodeFrontBuffer(bad,0xf018000,f,error),"depth Present accepted");
  Check(!DecodeFrontBuffer(fetch,UINT32_MAX,f,error),"missing physical mapping accepted");
  f={0,0,8,8,64,0,0x60a,true};std::array<uint32_t,256> gamma;
  for(unsigned i=0;i<256;++i){uint32_t v=(i*1023+127)/255;gamma[i]=(v<<20)|(v<<10)|v;}
  std::vector<uint8_t> bgra;Check(ComposeFrontBuffer(f,expected,gamma,8,8,bgra,error),error);
  // NativeX gamma pass forces opaque alpha; raw guest alpha stays in source evidence.
  for(size_t i=0;i<64;++i)Check(bgra[i*4]==expected[i*4]&&bgra[i*4+1]==expected[i*4+1]&&bgra[i*4+2]==expected[i*4+2]&&bgra[i*4+3]==255,"swizzle/gamma/alpha contract");
  std::ofstream(dir/"source.rgba",std::ios::binary).write(reinterpret_cast<const char*>(expected.data()),expected.size());
  std::ofstream(dir/"gamma.bin",std::ios::binary).write(reinterpret_cast<const char*>(gamma.data()),sizeof(gamma));
  for(auto [w,h]:{std::pair{8u,8u},{19u,13u}}){Check(ComposeFrontBuffer(f,expected,gamma,w,h,bgra,error),error);std::ofstream(dir/(std::to_string(w)+"x"+std::to_string(h)+".bgra"),std::ios::binary).write(reinterpret_cast<const char*>(bgra.data()),bgra.size());}
  // A changed interior LUT entry must invalidate the cached table even when
  // the endpoints and midpoint remain identical.
  std::vector<uint8_t> solid(8*8*4,42), changed;
  auto modified_gamma=gamma;modified_gamma[42]=0;
  Check(ComposeFrontBuffer(f,solid,modified_gamma,8,8,changed,error),error);
  Check(changed[0]==0&&changed[1]==0&&changed[2]==0,"interior gamma change ignored");
  // Same output width, different input width must rebuild horizontal samples.
  Check(ComposeFrontBuffer(f,expected,gamma,19,13,bgra,error),error);
  FrontBuffer small=f;small.width=4;small.height=4;
  std::vector<uint8_t> small_rgba(expected.begin(),expected.begin()+4*4*4), reused, fresh;
  Check(ComposeFrontBuffer(small,small_rgba,gamma,19,13,reused,error),error);
  Check(ComposeFrontBuffer(small,small_rgba,gamma,20,14,fresh,error),error);
  Check(ComposeFrontBuffer(small,small_rgba,gamma,19,13,fresh,error),error);
  Check(reused==fresh,"horizontal samples reused across source sizes");
  Check(!ComposeFrontBuffer(f,expected,gamma,0,8,bgra,error),"zero area accepted");
  std::cout<<"Present mapping, layout, endian, missing writes, bounds and composition passed\n";return 0;
}catch(const std::exception& e){std::cerr<<e.what()<<'\n';return 1;}
