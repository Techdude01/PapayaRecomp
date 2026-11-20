// Raw guest DMA bytes must receive exactly the SDK's configured GPU swap.
#include "native_metal_draw.h"
#include <rex/graphics/registers.h>
#import <Metal/Metal.h>
#include <fstream>
#include <iostream>
#include <cstring>
#include <stdexcept>
namespace rg=rex::graphics;
namespace x=rg::xenos;
static void Check(bool b,const std::string& e){if(!b)throw std::runtime_error(e);}
int main(int argc,char** argv)try{@autoreleasepool{
  Check(argc==2,"usage: native_metal_index_test <captured 504-index indices.bin>");
  std::ifstream f(argv[1],std::ios::binary);Check(bool(f),"captured indices missing");
  std::vector<uint8_t> raw{std::istreambuf_iterator<char>(f),{}};
  Check(raw.size()==504*2,"unexpected captured index extent");
  auto d=MTLCreateSystemDefaultDevice();Check(d!=nil,"Metal unavailable");
  auto regs=std::make_unique<rg::RegisterFile>();
  std::vector<uint8_t> memory(512u<<20);
  constexpr uint32_t base=0x1000;
  std::memcpy(memory.data()+base,raw.data(),raw.size());
  regs->values[rg::XE_GPU_REG_VGT_DMA_BASE]=base;
  auto& init=*reinterpret_cast<rg::reg::VGT_DRAW_INITIATOR*>(&regs->values[rg::XE_GPU_REG_VGT_DRAW_INITIATOR]);
  init.num_indices=504;init.index_size=x::IndexFormat::kInt16;
  auto& dma=*reinterpret_cast<rg::reg::VGT_DMA_SIZE*>(&regs->values[rg::XE_GPU_REG_VGT_DMA_SIZE]);
  dma.swap_mode=x::Endian::k8in16;
  std::string error;auto decoded=cosmic::metal::DecodeDmaIndices(d,memory.data(),*regs,error);
  Check(decoded!=nil,error);
  auto* actual=static_cast<const uint16_t*>(decoded.contents);
  const uint16_t first[]={150,151,144,144,145,150};
  for(size_t i=0;i<504;++i){
    uint16_t word;std::memcpy(&word,raw.data()+i*2,2);
    Check(actual[i]==x::GpuSwap(word,x::Endian::k8in16),"captured index "+std::to_string(i)+": actual="+std::to_string(actual[i])+" expected="+std::to_string(x::GpuSwap(word,x::Endian::k8in16)));
    Check(actual[i]<168,"captured index escaped its 168-vertex stream");
    if(i<6)Check(actual[i]==first[i],"captured first index identity");
  }
  // No-swap means preserving the byte sequence in host little-endian order.
  dma.swap_mode=x::Endian::kNone;decoded=cosmic::metal::DecodeDmaIndices(d,memory.data(),*regs,error);Check(decoded!=nil,error);
  uint16_t unchanged;std::memcpy(&unchanged,raw.data(),2);
  Check(static_cast<const uint16_t*>(decoded.contents)[0]==unchanged,"16-bit no-swap changed raw bytes");
  const uint8_t bytes[]={0x01,0x23,0x45,0x67};std::memcpy(memory.data()+base,bytes,4);
  init.num_indices=1;init.index_size=x::IndexFormat::kInt32;
  uint32_t word;std::memcpy(&word,bytes,4);
  for(auto endian:{x::Endian::kNone,x::Endian::k8in16,x::Endian::k8in32,x::Endian::k16in32}){
    dma.swap_mode=endian;decoded=cosmic::metal::DecodeDmaIndices(d,memory.data(),*regs,error);Check(decoded!=nil,error);
    Check(static_cast<const uint32_t*>(decoded.contents)[0]==(x::GpuSwap(word,endian)&x::kVertexIndexMask),"32-bit raw bytes/swap mismatch");
  }
  std::cout<<"504 authentic indices stay within 168 vertices; 16/32-bit raw-byte endian contracts pass\n";
  return 0;
}}catch(const std::exception& e){std::cerr<<e.what()<<'\n';return 1;}
