#include "replay-io.h"
#include <array>
#include <chrono>
#include <iostream>
#include <limits>

using namespace native_x_renderer::offline_draw;
struct TextureBinding {
  uint32_t fetch_constant, dimension;
  bool is_signed;
  uint32_t bindless_descriptor_index;
};
struct SamplerBinding {
  uint32_t fetch_constant, mag_filter, min_filter, mip_filter, aniso_filter, bindless_descriptor_index;
};
static void Require(bool value) {
  if (!value) throw std::runtime_error("fixture contract failed");
}
template <typename F> static void Reject(F&& f) {
  bool rejected = false;
  try { f(); } catch (const std::runtime_error&) { rejected = true; }
  Require(rejected);
}
int main() try {
  Resources r;
  for (uint32_t i = 0; i < 2; ++i)
    r.textures[i] = Texture{0, 1, i, 71, 8, 4, 2, 2, 0, 2, 0, 2, {0, 0, 0, 0}};
  r.sampler = Sampler{};
  r.sampler.mag_override = r.sampler.min_override = r.sampler.mip_override = 3;
  r.sampler.aniso_override = 7;
  r.sampler.max_lod = 1000;
  std::array<TextureBinding, 2> textures{{{0, 1, false, 2}, {0, 1, true, 3}}};
  std::array<SamplerBinding, 1> samplers{{{0, 3, 3, 3, 7, 1}}};
  Require(fixture::DescriptorIndices(r, textures, samplers) == std::vector<uint32_t>({0, 0, 0, 1}));
  auto sparse = textures;
  sparse[1].bindless_descriptor_index = 7;
  auto indices = fixture::DescriptorIndices(r, sparse, samplers);
  Require(indices.size() == 8 && indices[7] == 1 && indices[3] == 0);
  auto bad = textures;
  bad[1].bindless_descriptor_index = 1;
  Reject([&] { fixture::DescriptorIndices(r, bad, samplers); });
  bad = textures; bad[1].bindless_descriptor_index = 32;
  Reject([&] { fixture::DescriptorIndices(r, bad, samplers); });
  bad = textures; bad[1].is_signed = false;
  Reject([&] { fixture::DescriptorIndices(r, bad, samplers); });
  auto wrong_sampler = samplers;
  wrong_sampler[0].mip_filter = 0;
  Reject([&] { fixture::DescriptorIndices(r, textures, wrong_sampler); });
  const auto dir = std::filesystem::temp_directory_path() /
      ("msc-fixture-contract-" + std::to_string(std::chrono::steady_clock::now().time_since_epoch().count()));
  Require(std::filesystem::create_directory(dir));
  struct Cleanup {
    std::filesystem::path path;
    ~Cleanup() { std::error_code ec; std::filesystem::remove_all(path, ec); }
  } cleanup{dir};
  auto save = [&] { fixture::Write(dir / "resources.bin", &r, sizeof(r)); };
  save();
  for (uint32_t i = 0; i < 2; ++i) for (uint32_t slice = 0; slice < 2; ++slice)
    for (uint32_t mip = 0; mip < 2; ++mip) {
      std::vector<uint8_t> bytes(mip ? 8 : 16, uint8_t(i * 10 + slice * 2 + mip));
      fixture::Write(dir / fixture::TextureName(i, slice, mip), bytes.data(), bytes.size());
    }
  std::vector<uint8_t> constants(768, 0);
  fixture::Write(dir / "fetch.bin", constants.data(), constants.size());
  fixture::Write(dir / "bool-loop.bin", constants.data(), 160);
  Require(fixture::LoadResources(dir).textures[1].slices == 2);
  Require(fixture::Read(dir / fixture::TextureName(1, 1, 1)) == std::vector<uint8_t>(8, 13));
  Require(fixture::TextureRowBytes(r.textures[0], 1) == 8 && fixture::TextureRows(r.textures[0], 1) == 1);
  fixture::Write(dir / fixture::TextureName(1, 1, 1), constants.data(), 7);
  Reject([&] { fixture::LoadResources(dir); });
  fixture::Write(dir / fixture::TextureName(1, 1, 1), constants.data(), 8);
  r.textures[0].format = 77; save();
  Reject([&] { fixture::LoadResources(dir); });
  r.textures[0].format = 71; r.textures[0].first_mip = 1; save();
  Reject([&] { fixture::LoadResources(dir); });
  r.textures[0].first_mip = 0; r.sampler.bias = std::numeric_limits<float>::quiet_NaN(); save();
  Reject([&] { fixture::LoadResources(dir); });
  State state{}; state.version = 3; state.width = state.height = 1;
  state.topology = 1; state.format = 28;
  state.vertex_count = 504; state.pixel_hash = kTexturedShader; state.vertex_hash = kVertexShader;
  fixture::Write(dir / "state.bin", &state, sizeof(state));
  std::vector<Vertex> vertices(504);
  fixture::Write(dir / "vertices.bin", vertices.data(), vertices.size() * sizeof(Vertex));
  fixture::Write(dir / "initial.rgba", constants.data(), 4);
  fixture::Write(dir / "vertex.ucode.le", constants.data(), 4);
  fixture::Write(dir / "vertex.spv", constants.data(), 4);
  fixture::Write(dir / "vertex-floats.bin", constants.data(), 16);
  VertexInputs input; input.float_count = 1; input.float_bitmap[0] = 1;
  input.indexed = 1; input.index_source = 1; input.max_index = 503;
  input.ranges[0] = {95, 4096, 504 * 20};
  input.ranges[1] = {94, 16384, 504 * 4};
  std::vector<uint16_t> vertex_indices(504);
  for (uint32_t i = 0; i < vertex_indices.size(); ++i) vertex_indices[i] = uint16_t(i);
  fixture::Write(dir / "indices.bin", vertex_indices.data(), vertex_indices.size() * 2);
  for (uint32_t i = 0; i < 2; ++i) {
    const auto& range = input.ranges[i];
    const uint32_t descriptor[] = {range.address | 3, (range.size / 4) << 2};
    std::memcpy(constants.data() + range.fetch * 8, descriptor, sizeof(descriptor));
    std::vector<uint8_t> payload(range.size, uint8_t(10 + i));
    fixture::Write(dir / ("vertex-range-" + std::to_string(i) + ".bin"), payload.data(), payload.size());
  }
  fixture::Write(dir / "fetch.bin", constants.data(), constants.size());
  auto save_input = [&] { fixture::Write(dir / "vertex-inputs.bin", &input, sizeof(input)); };
  save_input();
  Require(fixture::LoadVertexInputs(dir).ranges[0].fetch == 95);
  auto shared = fixture::VertexSharedMemory(dir, fixture::LoadVertexInputs(dir));
  Require(shared[4096] == 10 && shared[16384] == 11 && shared[0] == 0);
  input.float_bitmap[0] = 3; save_input();
  Reject([&] { fixture::LoadVertexInputs(dir); });
  input.float_bitmap[0] = 1; input.base_index = input.min_index = 1000; input.max_index = 2000; save_input();
  Reject([&] { fixture::LoadVertexInputs(dir); });
  input.base_index = input.min_index = 0; input.max_index = 503; save_input();
  fixture::Write(dir / "vertex-range-1.bin", constants.data(), 4);
  Reject([&] { fixture::LoadVertexInputs(dir); });
  std::cout << "fixture resource, descriptor and vertex contracts passed\n";
  return 0;
} catch (const std::exception& e) { std::cerr << e.what() << '\n'; return 1; }
