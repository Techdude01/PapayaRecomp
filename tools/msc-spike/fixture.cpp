// Offline fixture compiler. Guest microcode and derived binaries stay in ignored out/.
#include <filesystem>
#include <fstream>
#include <iostream>
#include <stdexcept>
#include <rex/graphics/pipeline/shader/dxbc_translator.h>
#include <rex/graphics/pipeline/shader/dxbc.h>
#include <rex/graphics/pipeline/shader/spirv.h>
#include <rex/graphics/pipeline/shader/spirv_translator.h>
#include <rex/string/buffer.h>
#include "spirv_patch.h"
#include <rex/cvar.h>
#include <xxhash.h>
#include "replay-io.h"
#include "vertex-instrument.h"

// This D3D12-only cvar is absent from NativeX's SPIR-V cvar shim. Preserve
// the SDK default for the offline DXBC frontend.
REXCVAR_DEFINE_BOOL(use_fuzzy_alpha_epsilon, false, "GPU", "Offline SDK DXBC default");

namespace rg = rex::graphics;
static void Write(const std::filesystem::path& path, const void* data, size_t size) {
  std::ofstream f(path, std::ios::binary);
  f.write(static_cast<const char*>(data), size);
  if (!f) throw std::runtime_error("write failed: " + path.string());
}
static void CompileVertex(const std::filesystem::path& dir, const std::filesystem::path& out) {
  using S = rg::SpirvShaderTranslator;
  using D = rg::DxbcShaderTranslator;
  const auto inputs = fixture::LoadVertexInputs(dir);
  const auto bytes = fixture::Read(dir / "vertex.ucode.le");
  std::vector<uint32_t> words(bytes.size() / 4);
  std::memcpy(words.data(), bytes.data(), bytes.size());
  auto guest = words;
  for (auto& word : guest) word = __builtin_bswap32(word);
  const auto hash = XXH3_64bits(guest.data(), bytes.size());
  if (hash != native_x_renderer::offline_draw::kVertexShader) throw std::runtime_error("vertex microcode identity mismatch");
  S::Modification modification(inputs.modification);
  if (modification.vertex.host_vertex_shader_type != rg::Shader::HostVertexShaderType::kVertex ||
      modification.vertex.interpolator_mask != 7 || modification.vertex.diagnostic_storage_version != 0 ||
      modification.vertex.user_clip_plane_count || modification.vertex.user_clip_plane_cull ||
      modification.vertex.vertex_kill_and || modification.vertex.output_point_parameters || modification.vertex.tessellation_mode)
    throw std::runtime_error("unsupported captured vertex modification");
  rex::string::StringBuffer disasm;
  auto validate = [&](const rg::Shader& shader) {
    const auto& map = shader.constant_register_map();
    if (shader.memexport_eM_written() || map.float_count != inputs.float_count ||
        std::memcmp(map.float_bitmap, inputs.float_bitmap, sizeof(inputs.float_bitmap)) ||
        map.vertex_fetch_bitmap[0] || map.vertex_fetch_bitmap[1] || map.vertex_fetch_bitmap[2] != 0xC0000000)
      throw std::runtime_error("vertex translator register contract mismatch");
  };
  rg::DxbcShader shader(rg::xenos::ShaderType::kVertex, hash, words.data(), words.size(), std::endian::little);
  shader.AnalyzeUcode(disasm); validate(shader);
  rg::DxbcShaderTranslator dxbc(rex::ui::GraphicsProvider::GpuVendorID(0), true, false);
  D::Modification dxbc_mod(dxbc.GetDefaultVertexShaderModification(modification.vertex.dynamic_addressable_register_count));
  dxbc_mod.vertex.interpolator_mask = modification.vertex.interpolator_mask;
  dxbc_mod.vertex.point_ps_ucp_mode = modification.vertex.point_ps_ucp_mode;
  auto* translated = shader.GetOrCreateTranslation(dxbc_mod.value);
  if (!dxbc.TranslateAnalyzedShader(*translated) || !translated->is_valid() ||
      !shader.GetTextureBindingsAfterTranslation().empty() || !shader.GetSamplerBindingsAfterTranslation().empty())
    throw std::runtime_error("vertex DXBC translation failed or uses unsupported textures");
  Write(out / "vertex.ucode.le", bytes.data(), bytes.size());
  Write(out / "vertex.ucode.txt", shader.ucode_disassembly().data(), shader.ucode_disassembly().size());
  const auto& binary = translated->translated_binary();
  Write(out / "vertex.dxbc", binary.data(), binary.size());
  const auto diagnostic = fixture::InstrumentVertex(binary);
  Write(out / "vertex-diagnostic.dxbc", diagnostic.data(), diagnostic.size());
  rg::SpirvShader spirv_shader(rg::xenos::ShaderType::kVertex, hash, words.data(), words.size(), std::endian::little);
  spirv_shader.AnalyzeUcode(disasm); validate(spirv_shader);
  S::Features features(false);
  features.spirv_version = spv::Spv_1_5;
  features.max_storage_buffer_range = UINT32_MAX;
  features.full_draw_index_uint32 = true;
  features.vertex_pipeline_stores_and_atomics = true;
  S spirv(features, true, true, false);
  spirv.SetFractionalResolutionScale(1, 1);
  S::Modification oracle_modification(inputs.modification);
  oracle_modification.vertex.diagnostic_storage_version = 15;
  auto* reference = spirv_shader.GetOrCreateTranslation(oracle_modification.value);
  if (!spirv.TranslateAnalyzedShader(*reference) || !reference->is_valid())
    throw std::runtime_error("vertex SPIR-V translation failed");
  const auto& raw = reference->translated_binary();
  const auto prepared = native_x_renderer::spirv::PrepareForDiligent(reinterpret_cast<const uint32_t*>(raw.data()), raw.size() / 4);
  Write(out / "vertex.raw.spv", raw.data(), raw.size());
  Write(out / "vertex.spv", prepared.data(), prepared.size() * 4);
  if (fixture::Read(out / "vertex.spv") != fixture::Read(dir / "vertex.spv"))
    throw std::runtime_error("regenerated vertex SPIR-V differs from authentic capture");
  std::ofstream options(out / "vertex-frontend-options.txt");
  options << "stage=vertex\ninput_endian=little\nscale=1x\ndxbc_bindless=true\ndxbc_rov=false\ndxbc_modification="
          << std::hex << dxbc_mod.value << "\nspirv_modification=" << inputs.modification
          << "\nvertex_inputs=authentic_gpu_mirror\ndiagnostic=separate_output_shadow_uav\n";
}
int main(int argc, char** argv) try {
  if (argc != 3) throw std::runtime_error("usage: msc_fixture <little-endian pixel ucode> <new output dir>");
  std::filesystem::path input = argv[1], out = argv[2];
  const auto size = std::filesystem::file_size(input);
  if (!size || size % 4) throw std::runtime_error("microcode size must be nonzero and divisible by 4");
  std::vector<uint32_t> words(size / 4);
  std::ifstream f(input, std::ios::binary);
  f.read(reinterpret_cast<char*>(words.data()), size);
  if (!f) throw std::runtime_error("microcode read failed");
  // NativeX hashes the guest-endian input before Shader stores host-endian words.
  auto guest_words = words;
  for (auto& word : guest_words) word = __builtin_bswap32(word);
  const auto hash = XXH3_64bits(guest_words.data(), size);
  const bool captured_draw = std::filesystem::exists(input.parent_path() / "state.bin");
  if (hash != native_x_renderer::offline_draw::kTexturedShader && hash != native_x_renderer::offline_draw::kPixelShader)
    throw std::runtime_error("unsupported captured pixel shader");
  fixture::State state{};
  if(captured_draw) {
    state=fixture::Load(input.parent_path());
    if (state.pixel_hash != hash) throw std::runtime_error("fixture shader identity mismatch");
  }
  const bool textured = captured_draw && state.version >= 2;
  native_x_renderer::offline_draw::Resources resources;
  if (textured) resources = fixture::LoadResources(input.parent_path());
  if (!std::filesystem::create_directory(out)) throw std::runtime_error("output must be a new directory");
  rg::DxbcShader shader(rg::xenos::ShaderType::kPixel, hash, words.data(), words.size(), std::endian::little);
  rex::string::StringBuffer disasm;
  shader.AnalyzeUcode(disasm);
  const auto& text = shader.ucode_disassembly();
  Write(out / "guest.ucode.txt", text.data(), text.size());
  Write(out / "guest.ucode.le", words.data(), size);
  rg::DxbcShaderTranslator dxbc(rex::ui::GraphicsProvider::GpuVendorID(0), true, false);
  rg::DxbcShaderTranslator::Modification dxbc_mod(dxbc.GetDefaultPixelShaderModification(rg::xenos::kMaxShaderTempRegisters));
  if(captured_draw){
    rg::SpirvShaderTranslator::Modification m(state.pixel_modification);
    dxbc_mod.pixel.interpolator_mask=m.pixel.interpolator_mask;
    dxbc_mod.pixel.interpolators_centroid=m.pixel.interpolators_centroid;
    dxbc_mod.pixel.dynamic_addressable_register_count=m.pixel.dynamic_addressable_register_count;
    dxbc_mod.pixel.depth_stencil_mode=rg::DxbcShaderTranslator::Modification::DepthStencilMode::kNoModifiers;
    auto raw=fixture::Read(input.parent_path()/"system.spirv.bin");
    rg::SpirvShaderTranslator::SystemConstants s;
    if(raw.size()!=sizeof(s))throw std::runtime_error("system constants ABI mismatch");
    std::memcpy(&s,raw.data(),sizeof(s));
    rg::DxbcShaderTranslator::SystemConstants t{};
    using S=rg::SpirvShaderTranslator;using D=rg::DxbcShaderTranslator;
    auto flag=[&](uint32_t a,uint32_t b){if(s.flags&a)t.flags|=b;};
    flag(S::kSysFlag_XYDividedByW,D::kSysFlag_XYDividedByW);
    flag(S::kSysFlag_ZDividedByW,D::kSysFlag_ZDividedByW);
    flag(S::kSysFlag_WNotReciprocal,D::kSysFlag_WNotReciprocal);
    flag(S::kSysFlag_PrimitivePolygonal,D::kSysFlag_PrimitivePolygonal);
    flag(S::kSysFlag_PrimitiveLine,D::kSysFlag_PrimitiveLine);
    flag(S::kSysFlag_DepthFloat24,D::kSysFlag_DepthFloat24);
    flag(S::kSysFlag_AlphaPassIfLess,D::kSysFlag_AlphaPassIfLess);
    flag(S::kSysFlag_AlphaPassIfEqual,D::kSysFlag_AlphaPassIfEqual);
    flag(S::kSysFlag_AlphaPassIfGreater,D::kSysFlag_AlphaPassIfGreater);
    flag(S::kSysFlag_ConvertColor0ToGamma,D::kSysFlag_ConvertColor0ToGamma);
    flag(S::kSysFlag_ConvertColor1ToGamma,D::kSysFlag_ConvertColor1ToGamma);
    flag(S::kSysFlag_ConvertColor2ToGamma,D::kSysFlag_ConvertColor2ToGamma);
    flag(S::kSysFlag_ConvertColor3ToGamma,D::kSysFlag_ConvertColor3ToGamma);
    t.vertex_index_endian = s.vertex_index_endian;
    t.vertex_index_offset = uint32_t(s.vertex_base_index);
    t.vertex_index_min = s.vertex_index_min; t.vertex_index_max = s.vertex_index_max;
    t.line_loop_closing_index = s.line_loop_closing_index;
    std::memcpy(t.ndc_scale, s.ndc_scale, sizeof(t.ndc_scale));
    std::memcpy(t.ndc_offset, s.ndc_offset, sizeof(t.ndc_offset));
    if (state.version == 3) {
      const auto inputs = fixture::LoadVertexInputs(input.parent_path());
      if (s.flags & (S::kSysFlag_VertexIndexLoad | S::kSysFlag_ComputeOrPrimitiveVertexIndexReset) ||
          s.compute_memexport_vertex_count || (s.line_loop_closing_index && s.line_loop_closing_index != UINT32_MAX) ||
          uint32_t(s.vertex_index_endian) != inputs.index_endian ||
          uint32_t(s.vertex_base_index) != inputs.base_index || s.vertex_index_min != inputs.min_index ||
          s.vertex_index_max != inputs.max_index)
        throw std::runtime_error("unsupported or inconsistent vertex index system constants");
    }
    t.alpha_test_reference=s.alpha_test_reference;t.alpha_to_mask=s.alpha_to_mask;
    std::memcpy(t.texture_swizzled_signs, s.texture_swizzled_signs, sizeof(t.texture_swizzled_signs));
    t.textures_resolution_scaled = s.textures_resolution_scaled;
    if (textured) {
      uint32_t swizzles[8];
      for (uint32_t i = 0; i < 2; ++i) for (uint32_t c = 0; c < 4; ++c) {
        const uint32_t selected = (s.texture_swizzles[0] >> (c * 3)) & 7;
        if (selected < 4) {
          auto mapping = resources.textures[i].swizzle[selected];
          swizzles[i * 4 + c] = mapping ? mapping : selected + 3;
        } else if (selected < 6) swizzles[i * 4 + c] = selected - 3;
        else throw std::runtime_error("unsupported shader texture swizzle");
      }
      Write(out / "metal-swizzle.bin", swizzles, sizeof(swizzles));
    }
    std::memcpy(t.color_exp_bias,s.color_exp_bias,sizeof(t.color_exp_bias));
    Write(out/"system.dxbc.bin",&t,sizeof(t));
  }
  auto* d = shader.GetOrCreateTranslation(dxbc_mod.value);
  if (!dxbc.TranslateAnalyzedShader(*d) || !d->is_valid()) throw std::runtime_error("DXBC translation failed");
  Write(out / "shader.dxbc", d->translated_binary().data(), d->translated_binary().size());
  if (textured) {
    const auto indices = fixture::DescriptorIndices(resources, shader.GetTextureBindingsAfterTranslation(),
                                                   shader.GetSamplerBindingsAfterTranslation());
    Write(out / "descriptor-indices.bin", indices.data(), indices.size() * sizeof(uint32_t));
  }
  // Separate shader: translation keys belong to each backend's modification ABI.
  rg::SpirvShader spirv_shader(rg::xenos::ShaderType::kPixel, hash, words.data(), words.size(), std::endian::little);
  spirv_shader.AnalyzeUcode(disasm);
  rg::SpirvShaderTranslator::Features features(false);
  features.spirv_version = spv::Spv_1_5;
  features.max_storage_buffer_range = UINT32_MAX;
  features.full_draw_index_uint32 = true;
  features.image_view_format_swizzle = false;
  rg::SpirvShaderTranslator spirv(features, true, true, false);
  spirv.SetFractionalResolutionScale(1, 1);
  // Captured NativeX variant: interpolator mask=7, unsigned texture signs.
  const uint64_t spirv_mod = captured_draw ? state.pixel_modification : 0x800000000007ull;
  auto* s = spirv_shader.GetOrCreateTranslation(spirv_mod);
  if (!spirv.TranslateAnalyzedShader(*s) || !s->is_valid()) throw std::runtime_error("SPIR-V translation failed");
  const auto& binary = s->translated_binary();
  Write(out / "shader.raw.spv", binary.data(), binary.size());
  auto prepared = native_x_renderer::spirv::PrepareForDiligent(
      reinterpret_cast<const uint32_t*>(binary.data()), binary.size() / 4);
  Write(out / "shader.spv", prepared.data(), prepared.size() * 4);
  std::ofstream options(out / "frontend-options.txt");
  options << "stage=pixel\ninput_endian=little\nscale=1x\ndxbc_bindless=true\ndxbc_rov=false\ndxbc_modification="
          << std::hex << dxbc_mod.value << "\nspirv_modification=" << spirv_mod << "\n";
  if (captured_draw && state.version == 3) CompileVertex(input.parent_path(), out);
  std::cout << "DXBC=" << d->translated_binary().size() << " SPIR-V=" << prepared.size()*4 << " bytes\n";
  return 0;
} catch (const std::exception& e) { std::cerr << e.what() << '\n'; return 1; }
