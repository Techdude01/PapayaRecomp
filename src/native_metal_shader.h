#pragma once

#include <cstdint>
#include <filesystem>
#include <string>
#include <vector>

#include <rex/xenos/register.h>
#include "native_metal_msl_translator.h"
#include "native_metal_draw_layout.h"

namespace cosmic::metal {

struct TranslatedPair {
  ConstantLayout vertex_layout, pixel_layout;
  std::vector<uint8_t> vertex_slots;
  bool pixel_uses_fetches = false;
  uint32_t vertex_fetches_bytes = 0;
  std::string vertex_msl, pixel_msl;
  bool is_msl = true;
  rex::gpu::Shader::ConstantRegisterMap vertex_constants{}, pixel_constants{};
  std::vector<MslTextureBinding> vertex_textures, pixel_textures;
  std::vector<MslSamplerBinding> vertex_samplers, pixel_samplers;
  uint32_t interpolators = 0;
  bool pixel_present = false;
  bool pixel_writes_depth = false;
  bool pixel_early_z_safe = false;
  uint64_t vertex_modification = 0, pixel_modification = 0;
};

// Returns a borrowed pointer to an immutable TranslatedPair whose address and contents
// remain stable across cache growth for the lifetime of the application. Returns nullptr on error.
const TranslatedPair* FindOrTranslateGuestPair(
    const rex::xenos::RegisterFile& regs, uint64_t vertex_hash,
    const std::vector<uint32_t>& vertex_be, uint64_t pixel_hash,
    const std::vector<uint32_t>& pixel_be, const std::filesystem::path& dir, std::string& e,
    bool evidence = true, uint32_t render_scale = 1);

namespace recipes {
struct Pair;
struct Snapshot;
}  // namespace recipes

// Called by the startup worker.
size_t PreloadMetalShaderLibraries();
void FlushMetalShaderWrites();
bool HasPretranslatedPixelShaders(uint32_t scale, uint64_t program_set);
void SavePretranslatedPixelShaders(uint32_t scale, uint64_t program_set,
                                   const std::vector<uint64_t>& library_keys);
bool PretranslatePixelShader(const std::vector<uint32_t>& words, uint32_t scale,
                             std::vector<uint64_t>& library_keys);
bool PretranslatePixelShaderMsl(const std::vector<uint32_t>& words, uint32_t scale,
                                std::vector<std::string>& msl_sources);
const TranslatedPair* ReplayShaderPair(const recipes::Pair& recipe,
                                       const recipes::Snapshot& snapshot);

// Uses current guest registers. Copies the cached TranslatedPair into the caller-owned out parameter.
bool TranslateGuestPair(const rex::xenos::RegisterFile& regs, uint64_t vertex_hash,
                        const std::vector<uint32_t>& vertex_be, uint64_t pixel_hash,
                        const std::vector<uint32_t>& pixel_be, const std::filesystem::path& dir,
                        TranslatedPair& out, std::string& e, bool evidence = true,
                        uint32_t render_scale = 1);

}  // namespace cosmic::metal
