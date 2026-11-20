#pragma once
#include <array>
#include <cstdint>
#include <span>
#include <string>
#include <vector>

namespace cosmic::metal {
struct FrontBuffer {
  uint32_t virtual_address = 0, physical_address = 0;
  uint32_t width = 0, height = 0, pitch = 0, endian = 0, swizzle = 0;
  bool tiled = false;
};
// physical_address comes from Memory::GetPhysicalAddress, as in VdSwap.
bool DecodeFrontBuffer(const std::array<uint32_t,6>& fetch, uint32_t physical_address,
                       FrontBuffer& out, std::string& error);
bool FrontBufferAddresses(const FrontBuffer&, size_t memory_size,
                          std::vector<uint32_t>& addresses, std::string& error);
// Every texel must have a demonstrated guest color write. Padding is not read.
bool ReadFrontBuffer(const FrontBuffer&, std::span<const uint8_t> memory,
                     const std::vector<bool>& written, std::vector<uint8_t>& rgba,
                     std::string& error);
bool ValidateFrontBufferWrites(const FrontBuffer&,size_t memory_size,const std::vector<bool>& written,std::string& error);
bool ReadFrontBufferPixels(const FrontBuffer&,std::span<const uint8_t> memory,std::vector<uint8_t>& rgba,std::string& error);
// NativeX ComposePicture: swizzle, 8-bit display table, RGBA16F intermediate,
// bilinear stretch into an aspect-preserving integer rectangle, opaque black bars.
bool ComposeFrontBuffer(const FrontBuffer&, std::span<const uint8_t> rgba,
                        const std::array<uint32_t,256>& gamma, uint32_t width,
                        uint32_t height, std::vector<uint8_t>& bgra, std::string& error);
}
