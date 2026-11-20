#pragma once
#include <algorithm>
#include <bit>
#include <cmath>
#include <filesystem>
#include <fstream>
#include <stdexcept>
#include <vector>
#include <cstring>
#include "offline_draw_fixture.h"
namespace fixture {
using native_x_renderer::offline_draw::State;
using native_x_renderer::offline_draw::Vertex;
inline std::vector<uint8_t> Read(const std::filesystem::path& p) {
  std::ifstream f(p,std::ios::binary);
  if(!f) throw std::runtime_error("cannot read "+p.string());
  return {std::istreambuf_iterator<char>(f),{}};
}
inline void Write(const std::filesystem::path& p,const void* data,size_t size) {
  std::ofstream f(p,std::ios::binary);f.write(static_cast<const char*>(data),size);
  if(!f)throw std::runtime_error("cannot write "+p.string());
}
inline State Load(const std::filesystem::path& dir) {
  auto bytes=Read(dir/"state.bin"); State s;
  if(bytes.size()!=sizeof(s))throw std::runtime_error("state ABI size mismatch");
  std::memcpy(&s,bytes.data(),sizeof(s));
  if(s.magic!=0x3243534D || (s.version!=1 && s.version!=2 && s.version!=3) || !s.width || !s.height ||
     s.vertex_count>(s.version >= 2 ? 512u : 64u) || s.vertex_count<3 || s.format!=28 ||
     (s.topology!=1 && s.topology!=2) ||
     (s.version == 1 ? s.pixel_hash!=native_x_renderer::offline_draw::kPixelShader : s.pixel_hash!=native_x_renderer::offline_draw::kTexturedShader))
    throw std::runtime_error("unsupported fixture state");
  if(Read(dir/"vertices.bin").size()!=s.vertex_count*sizeof(Vertex) ||
     Read(dir/"initial.rgba").size()!=size_t(s.width)*s.height*4)
    throw std::runtime_error("incomplete fixture inputs");
  return s;
}
inline std::string TextureName(uint32_t binding, uint32_t slice, uint32_t mip) {
  return "texture-" + std::to_string(binding) + "-" + std::to_string(slice) + "-" + std::to_string(mip) + ".bin";
}
inline uint32_t TextureRowBytes(const native_x_renderer::offline_draw::Texture& t, uint32_t mip) {
  return ((std::max(1u, t.width >> mip) + 3) / 4) * 8;
}
inline uint32_t TextureRows(const native_x_renderer::offline_draw::Texture& t, uint32_t mip) {
  return (std::max(1u, t.height >> mip) + 3) / 4;
}
inline native_x_renderer::offline_draw::Resources LoadResources(const std::filesystem::path& dir) {
  using namespace native_x_renderer::offline_draw;
  auto bytes = Read(dir / "resources.bin"); Resources r;
  if (bytes.size() != sizeof(r)) throw std::runtime_error("resource ABI size mismatch");
  std::memcpy(&r, bytes.data(), sizeof(r));
  if (r.magic != 0x5253434D || r.version != 1 || r.texture_count != 2 || r.sampler_count != 1)
    throw std::runtime_error("unsupported resource ABI");
  for (uint32_t i = 0; i < 2; ++i) {
    const auto& t = r.textures[i];
    if (t.fetch != 0 || t.dimension != 1 || t.is_signed != i || t.format != 71 ||
        !t.width || !t.height || t.width > 16384 || t.height > 16384 ||
        !t.slices || t.slices > 16 || !t.mips || t.mips > 15 || t.first_mip || t.first_slice ||
        t.mip_count != t.mips || t.slice_count != t.slices)
      throw std::runtime_error("unsupported captured texture view");
    for (uint32_t swizzle : t.swizzle) if (swizzle > 6) throw std::runtime_error("invalid texture swizzle");
    for (uint32_t slice = 0; slice < t.slices; ++slice)
      for (uint32_t mip = 0; mip < t.mips; ++mip)
        if (Read(dir / TextureName(i, slice, mip)).size() != size_t(TextureRowBytes(t, mip)) * TextureRows(t, mip))
          throw std::runtime_error("texture subresource size mismatch");
  }
  if (Read(dir / "fetch.bin").size() != 768 || Read(dir / "bool-loop.bin").size() != 160)
    throw std::runtime_error("captured constant ABI mismatch");
  if (!std::isfinite(r.sampler.bias) || !std::isfinite(r.sampler.min_lod) || !std::isfinite(r.sampler.max_lod))
    throw std::runtime_error("nonfinite captured sampler");
  for (float channel : r.sampler.border) if (!std::isfinite(channel)) throw std::runtime_error("nonfinite captured sampler");
  return r;
}
inline native_x_renderer::offline_draw::VertexInputs LoadVertexInputs(const std::filesystem::path& dir) {
  using namespace native_x_renderer::offline_draw;
  const auto state = Load(dir);
  const auto raw = Read(dir / "vertex-inputs.bin");
  VertexInputs inputs;
  if (raw.size() != sizeof(inputs)) throw std::runtime_error("vertex input ABI mismatch");
  std::memcpy(&inputs, raw.data(), sizeof(inputs));
  if (state.version != 3 || state.vertex_hash != kVertexShader || state.vertex_count != 504 ||
      inputs.magic != 0x3356534D || inputs.version != 1 || inputs.range_count != 2 ||
      !inputs.float_count || inputs.float_count > 256 || inputs.indexed > 1 || inputs.index32 > 1 ||
      inputs.index_source > 4 || bool(inputs.index_source) != bool(inputs.indexed) ||
      inputs.index_endian > 3 || inputs.min_index > inputs.max_index || inputs.max_index > 0xFFFFFF || inputs.reserved)
    throw std::runtime_error("unsupported vertex input metadata");
  uint32_t count = 0;
  for (uint64_t bits : inputs.float_bitmap) count += std::popcount(bits);
  if (count != inputs.float_count || Read(dir / "vertex-floats.bin").size() != count * 16)
    throw std::runtime_error("vertex float constant map mismatch");
  const auto ucode = Read(dir / "vertex.ucode.le");
  if (ucode.empty() || ucode.size() % 4 || ucode.size() > 65536 || Read(dir / "vertex.spv").empty())
    throw std::runtime_error("missing authentic vertex shader");
  const auto fetch = Read(dir / "fetch.bin");
  if (fetch.size() != 768) throw std::runtime_error("vertex fetch ABI mismatch");
  std::vector<uint32_t> submitted(state.vertex_count);
  if (inputs.indexed) {
    const auto bytes = Read(dir / "indices.bin");
    if (bytes.size() != submitted.size() * (inputs.index32 ? 4 : 2))
      throw std::runtime_error("processed index payload size mismatch");
    for (size_t i = 0; i < submitted.size(); ++i) {
      if (inputs.index32) std::memcpy(&submitted[i], bytes.data() + i * 4, 4);
      else { uint16_t index; std::memcpy(&index, bytes.data() + i * 2, 2); submitted[i] = index; }
    }
  } else {
    if (inputs.index32 || inputs.index_source_offset) throw std::runtime_error("invalid nonindexed metadata");
    for (size_t i = 0; i < submitted.size(); ++i) submitted[i] = uint32_t(i);
  }
  for (uint32_t i = 0; i < 2; ++i) {
    const auto& range = inputs.ranges[i];
    uint32_t descriptor[2]; std::memcpy(descriptor, fetch.data() + size_t(range.fetch < 96 ? range.fetch : 0) * 8, 8);
    if (range.fetch != 95 - i || !range.size || range.size > 32 * 1024 * 1024 ||
        uint64_t(range.address) + range.size > 512ull * 1024 * 1024 || (range.address | range.size) % 4 ||
        (descriptor[0] & 3) != 3 || (descriptor[0] & ~3u) != range.address ||
        ((descriptor[1] >> 2) & 0xFFFFFF) * 4 != range.size ||
        Read(dir / ("vertex-range-" + std::to_string(i) + ".bin")).size() != range.size)
      throw std::runtime_error("invalid captured vertex range");
    const uint32_t stride = i == 0 ? 20 : 4;
    for (uint32_t index : submitted) {
      if (inputs.index_endian == 1 || inputs.index_endian == 2)
        index = ((index & 0x00FF00FF) << 8) | ((index >> 8) & 0x00FF00FF);
      if (inputs.index_endian == 2 || inputs.index_endian == 3) index = (index << 16) | (index >> 16);
      index = std::clamp((index + inputs.base_index) & 0xFFFFFF, inputs.min_index, inputs.max_index);
      if ((uint64_t(index) + 1) * stride > range.size)
        throw std::runtime_error("vertex fetch reads uncaptured bytes");
    }
  }
  const auto& a = inputs.ranges[0]; const auto& b = inputs.ranges[1];
  if (uint64_t(a.address) < uint64_t(b.address) + b.size && uint64_t(b.address) < uint64_t(a.address) + a.size)
    throw std::runtime_error("overlapping captured vertex ranges");
  return inputs;
}
inline std::vector<uint8_t> VertexSharedMemory(const std::filesystem::path& dir,
    const native_x_renderer::offline_draw::VertexInputs& inputs) {
  uint64_t extent = 0;
  for (const auto& range : inputs.ranges) extent = std::max(extent, uint64_t(range.address) + range.size);
  if (!extent || extent > 512ull * 1024 * 1024) throw std::runtime_error("invalid shared memory extent");
  std::vector<uint8_t> shared(extent, 0);
  for (uint32_t i = 0; i < inputs.range_count; ++i) {
    const auto bytes = Read(dir / ("vertex-range-" + std::to_string(i) + ".bin"));
    const auto& range = inputs.ranges[i];
    if (bytes.size() != range.size) throw std::runtime_error("truncated vertex shared memory");
    std::memcpy(shared.data() + range.address, bytes.data(), bytes.size());
  }
  return shared;
}
template <typename TextureBindings, typename SamplerBindings>
inline std::vector<uint32_t> DescriptorIndices(const native_x_renderer::offline_draw::Resources& resources,
                                             const TextureBindings& textures, const SamplerBindings& samplers) {
  if (textures.size() != 2 || samplers.size() != 1) throw std::runtime_error("DXBC binding count mismatch");
  uint32_t maximum = samplers[0].bindless_descriptor_index;
  for (const auto& binding : textures) maximum = std::max(maximum, uint32_t(binding.bindless_descriptor_index));
  if (maximum >= 32) throw std::runtime_error("unexpected descriptor index range");
  std::vector<uint32_t> indices(((maximum + 4) / 4) * 4, 0);
  std::vector<bool> used(indices.size(), false);
  bool bound[2]{};
  for (const auto& binding : textures) {
    uint32_t matched = 2;
    for (uint32_t i = 0; i < 2; ++i) if (binding.fetch_constant == resources.textures[i].fetch &&
        uint32_t(binding.dimension) == resources.textures[i].dimension && binding.is_signed == bool(resources.textures[i].is_signed)) matched = i;
    if (matched == 2 || bound[matched] || used[binding.bindless_descriptor_index]) throw std::runtime_error("DXBC texture binding identity mismatch");
    bound[matched] = true;
    used[binding.bindless_descriptor_index] = true;
    indices[binding.bindless_descriptor_index] = matched;
  }
  const auto& binding = samplers[0]; const auto& sampler = resources.sampler;
  if (binding.fetch_constant != sampler.fetch || uint32_t(binding.mag_filter) != sampler.mag_override ||
      uint32_t(binding.min_filter) != sampler.min_override || uint32_t(binding.mip_filter) != sampler.mip_override ||
      uint32_t(binding.aniso_filter) != sampler.aniso_override || used[binding.bindless_descriptor_index])
    throw std::runtime_error("DXBC sampler binding identity mismatch");
  indices[binding.bindless_descriptor_index] = 0;
  return indices;
}
// The SDK declares these buffers for every shader. This fixture must not read
// them: placeholders are allowed only after checking the actual SPIR-V.
inline void VerifyUnusedBuffers(const std::vector<uint8_t>& bytes, bool textured = false) {
  if(bytes.size()%4 || bytes.size()<20)throw std::runtime_error("invalid SPIR-V size");
  std::vector<uint32_t> words(bytes.size()/4);std::memcpy(words.data(),bytes.data(),bytes.size());
  std::vector<uint32_t> ids;bool function=false;
  for(size_t i=5;i<words.size();) {
    uint32_t n=words[i]>>16,op=words[i]&65535;
    if(!n || i+n>words.size())throw std::runtime_error("invalid SPIR-V instruction");
    if(op==5 && n>=3) {
      const char* name=reinterpret_cast<const char*>(words.data()+i+2);
      const size_t limit=(n-2)*4;
      if(!std::memchr(name,0,limit))throw std::runtime_error("invalid SPIR-V name");
      if(std::strcmp(name,"xe_shared_memory")==0 || (!textured &&
         (std::strcmp(name,"xe_uniform_bool_loop_constants")==0 ||
          std::strcmp(name,"xe_uniform_fetch_constants")==0)))ids.push_back(words[i+1]);
    }
    if(op==54)function=true;
    if(function)for(size_t j=i+1;j<i+n;++j)for(uint32_t id:ids)
      if(words[j]==id)throw std::runtime_error("fixture reads an unsupported resource");
    i+=n;
  }
}
}
