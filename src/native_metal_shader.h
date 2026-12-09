#pragma once
#include <cstdint>
#include <vector>
#include <string>
#include <filesystem>
#include <rex/xenos/register.h>
#include "gpu/xenos/pipeline/shader/dxbc.h"
#include "gpu/xenos/pipeline/shader/dxbc_translator.h"
namespace cosmic::metal {
struct TranslatedPair {
 std::vector<uint8_t> vertex_metallib, pixel_metallib;
 std::string vertex_msl, pixel_msl;
 bool is_msl = false;
 rex::gpu::Shader::ConstantRegisterMap vertex_constants{}, pixel_constants{};
 std::vector<rex::gpu::DXBCShader::TextureBinding> vertex_textures, pixel_textures;
 std::vector<rex::gpu::DXBCShader::SamplerBinding> vertex_samplers, pixel_samplers;
 uint32_t interpolators=0; bool pixel_present=false; bool pixel_writes_depth=false; bool pixel_early_z_safe=false; uint64_t vertex_modification=0,pixel_modification=0;
};
// Returns a borrowed pointer to an immutable TranslatedPair whose address and contents
// remain stable across cache growth for the lifetime of the application. Returns nullptr on error.
const TranslatedPair* FindOrTranslateGuestPair(const rex::xenos::RegisterFile& regs,uint64_t vertex_hash,
  const std::vector<uint32_t>& vertex_be,uint64_t pixel_hash,const std::vector<uint32_t>& pixel_be,
  const std::filesystem::path& dir,std::string& e,bool evidence=true,uint32_t render_scale=1);

namespace recipes { struct Pair; struct Snapshot; }
// Called by the startup worker. Returns the number of pixel libraries loaded.
size_t PreloadMetalShaderLibraries();
void FlushMetalShaderWrites();
bool HasPretranslatedPixelShaders(uint32_t scale, uint64_t program_set);
void SavePretranslatedPixelShaders(uint32_t scale, uint64_t program_set,
                                   const std::vector<uint64_t>& library_keys);
bool PretranslatePixelShader(const std::vector<uint32_t>& words, uint32_t scale,
                             std::vector<uint64_t>& library_keys);
const TranslatedPair* ReplayShaderPair(const recipes::Pair& recipe, const recipes::Snapshot& snapshot);

// Uses current guest registers. Copies the cached TranslatedPair into the caller-owned out parameter.
bool TranslateGuestPair(const rex::xenos::RegisterFile& regs,uint64_t vertex_hash,
  const std::vector<uint32_t>& vertex_be,uint64_t pixel_hash,const std::vector<uint32_t>& pixel_be,
  const std::filesystem::path& dir,TranslatedPair& out,std::string& e,bool evidence=true,uint32_t render_scale=1);
}
