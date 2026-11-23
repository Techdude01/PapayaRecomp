#include "native_metal_classifier.h"
#include <rex/xenos/register.h>
#include <rex/xenos/texture.h>
#include "gpu/xenos/draw_state.h"
#include <fstream>

namespace cosmic::metal {

namespace reg = rex::xenos::reg;
namespace x = rex::xenos;
namespace tu = rex::xenos;

std::vector<std::string> ClassifyCommand(
    const native_x_renderer::Command& c,
    const rex::xenos::RegisterFile& regs,
    const uint8_t* /*guest_memory*/,
    const std::vector<ResolvedTexture>& /*resolved*/) {
  std::vector<std::string> errors;

  switch (c.type) {
    case native_x_renderer::Command::Type::kDraw: {
      auto init = regs.Get<reg::VGT_DRAW_INITIATOR>();
      const auto prim = init.prim_type;
      const bool valid_prim = prim == x::PrimitiveType::kTriangleStrip ||
                              prim == x::PrimitiveType::kTriangleList ||
                              prim == x::PrimitiveType::kQuadList ||
                              prim == x::PrimitiveType::kTriangleFan ||
                              prim == x::PrimitiveType::kLineList ||
                              prim == x::PrimitiveType::kLineStrip ||
                              prim == x::PrimitiveType::kPointList ||
                              prim == x::PrimitiveType::kRectangleList ||
                              prim == x::PrimitiveType::kLineLoop;

      if (!valid_prim) {
        errors.push_back("Primitive type " + std::to_string(unsigned(prim)) + " unsupported");
      }
      if (init.major_mode != x::MajorMode::kImplicit) {
        errors.push_back("Major mode explicit/tessellation unsupported (implicit only)");
      }
      if (prim == x::PrimitiveType::kTriangleStrip && init.num_indices > 0 && init.num_indices < 3) {
        errors.push_back("Triangle strip index count " + std::to_string(init.num_indices) + " < 3");
      }
      if (prim == x::PrimitiveType::kTriangleList && (init.num_indices % 3 != 0)) {
        errors.push_back("Triangle list index count " + std::to_string(init.num_indices) + " not a multiple of 3");
      }
      if (prim == x::PrimitiveType::kQuadList && (init.num_indices % 4 != 0)) {
        errors.push_back("Quad list index count " + std::to_string(init.num_indices) + " not a multiple of 4");
      }
      if (prim == x::PrimitiveType::kTriangleFan && init.num_indices > 0 && init.num_indices < 3) {
        errors.push_back("Triangle fan index count " + std::to_string(init.num_indices) + " < 3");
      }
      if (prim == x::PrimitiveType::kLineList && (init.num_indices % 2 != 0)) {
        errors.push_back("Line list index count " + std::to_string(init.num_indices) + " not a multiple of 2");
      }

      // Check attachments
      for (uint32_t i = 1; i < 4; ++i) {
        if (c.surfaces[i]) {
          errors.push_back("Multiple render targets (slot " + std::to_string(i) + ") unsupported");
        }
      }
      if (c.surfaces[0]) {
        if (c.surfaces[0].depth) {
          errors.push_back("Surface 0 is depth; expected color");
        }
        if (c.surfaces[0].format() != 0) {
          errors.push_back("Surface 0 format " + std::to_string(c.surfaces[0].format()) + " unsupported (k_8_8_8_8 expected)");
        }
        if (c.surfaces[0].msaa() > 4) {
          errors.push_back("Surface 0 MSAA " + std::to_string(c.surfaces[0].msaa()) + " > 4 unsupported");
        }
      }
      if (c.surfaces[4]) {
        if (c.surfaces[4].format() != 0) {
          errors.push_back("Depth attachment format " + std::to_string(c.surfaces[4].format()) + " unsupported (D24S8 expected)");
        }
        if (c.surfaces[4].msaa() > 4) {
          errors.push_back("Depth attachment MSAA " + std::to_string(c.surfaces[4].msaa()) + " > 4 unsupported");
        }
      }

      // Check DMA index buffer if applicable
      if (init.source_select == x::SourceSelect::kDMA) {
        const bool is16 = init.index_size == x::IndexFormat::kInt16;
        const size_t byte_count = init.num_indices * (is16 ? 2 : 4);
        const auto swap = regs.Get<reg::VGT_DMA_SIZE>().swap_mode;
        if (byte_count > (16u << 20)) {
          errors.push_back("DMA index buffer byte count " + std::to_string(byte_count) + " exceeds 16MB bound");
        }
        if (is16 && swap != x::Endian::kNone && swap != x::Endian::k8in16) {
          errors.push_back("DMA 16-bit index swap mode " + std::to_string(unsigned(swap)) + " unsupported");
        }
      }

      // Check inline copies
      for (uint32_t i = 0; i < c.copy_count; ++i) {
        if (uint64_t(c.copies[i].offset) + c.copies[i].size > c.data.size()) {
          errors.push_back("Inline copy " + std::to_string(i) + " offset " + std::to_string(c.copies[i].offset) +
                           " + size " + std::to_string(c.copies[i].size) + " exceeds command data size " + std::to_string(c.data.size()));
        }
      }

      // Check shaders
      if (!c.programs[0] || c.programs[0]->ucode.empty()) {
        errors.push_back("Missing vertex shader program");
      }
      if (!c.programs[1] || c.programs[1]->ucode.empty()) {
        errors.push_back("Missing pixel shader program");
      }

      // Check rasterizer registers
      if (regs[x::Register::PA_SC_WINDOW_OFFSET] != 0) {
        errors.push_back("Nonzero PA_SC_WINDOW_OFFSET unsupported: 0x" + std::to_string(regs[x::Register::PA_SC_WINDOW_OFFSET]));
      }

      // Check all active fetch textures
    for (uint32_t slot = 0; slot < 32; ++slot) {
        auto fetch = regs.GetTextureFetch(slot);
        if (fetch.type == x::FetchConstantType::kTexture) {
          const bool dxt1 = fetch.format == x::TextureFormat::k_DXT1;
          const bool dxt4_5 = fetch.format == x::TextureFormat::k_DXT4_5;
          const bool rgba8 = fetch.format == x::TextureFormat::k_8_8_8_8;
          const bool r8 = fetch.format == x::TextureFormat::k_8;
          const bool d24s8 = fetch.format == x::TextureFormat::k_24_8;
          const bool d24fs8 = fetch.format == x::TextureFormat::k_24_8_FLOAT;
          if (!dxt1 && !dxt4_5 && !rgba8 && !r8 && !d24s8 && !d24fs8) {
            errors.push_back("Texture format " + std::to_string(uint32_t(fetch.format)) + " at fetch slot " + std::to_string(slot) + " unsupported (RGBA8, DXT1, DXT4_5, R8, D24S8 only)");
          }
          if (tu::SwizzleSigns(fetch) != 0) {
            errors.push_back("Texture fetch slot " + std::to_string(slot) + " signs/gamma unsupported");
          }
          if (fetch.exp_adjust != 0) {
            errors.push_back("Texture fetch slot " + std::to_string(slot) + " exp_adjust unsupported");
          }
          uint64_t base_origin = uint64_t(fetch.base_address) << 12;
          if (base_origin >= (512ull << 20)) {
            errors.push_back("Texture fetch slot " + std::to_string(slot) + " base address 0x" + std::to_string(base_origin) + " outside 512MB physical memory");
          }
        }
      }

      break;
    }
    case native_x_renderer::Command::Type::kClear: {
      if (c.surfaces[0] && c.surfaces[0].msaa() > 2) {
        errors.push_back("Clear color target MSAA > 2x unsupported");
      }
      if (c.surfaces[4] && c.surfaces[4].msaa() > 2) {
        errors.push_back("Clear depth target MSAA > 2x unsupported");
      }
      break;
    }
    case native_x_renderer::Command::Type::kResolve: {
      const uint32_t endian = c.dest_info & 7;
      if (endian != 0 && endian != 2) {
        errors.push_back("Resolve destination endian " + std::to_string(endian) + " unsupported (0 or 2 only)");
      }
      if (!c.surfaces[0].depth) {
        if (((c.dest_info >> 7) & 0x3f) != 6) {
          errors.push_back("Color resolve destination format unsupported (k_8_8_8_8 expected)");
        }
      }
      break;
    }
    case native_x_renderer::Command::Type::kPresent: {
      if (!c.has_texture) {
        errors.push_back("Present command lacks texture fetch constant");
      }
      break;
    }
    case native_x_renderer::Command::Type::kBeginTiling:
    case native_x_renderer::Command::Type::kEndTiling:
    case native_x_renderer::Command::Type::kFrameEnd:
    case native_x_renderer::Command::Type::kBeginView:
    case native_x_renderer::Command::Type::kEndViewGeometry:
    case native_x_renderer::Command::Type::kAspectBox:
    case native_x_renderer::Command::Type::kNone:
      break;
    case native_x_renderer::Command::Type::kQuery: {
      const uint32_t flags = c.r[1];
      if (!(flags & 3)) {
        errors.push_back("Query flags unsupported (neither BEGIN nor END set): flags=" + std::to_string(flags));
      }
      if ((flags & 1) && uint64_t(c.address) + sizeof(rex::xenos::DepthSampleCounts) > (512u << 20)) {
        errors.push_back("Query result address outside 512MB physical memory: 0x" + std::to_string(c.address));
      } else if ((flags & 1) && c.address % alignof(rex::xenos::DepthSampleCounts)) {
        errors.push_back("Query result address is not dword aligned");
      }
      break;
    }
    default:
      errors.push_back("Command type " + std::to_string(unsigned(c.type)) + " unsupported");
      break;
  }

  return errors;
}

CommandSignature ExtractSignature(
    uint32_t sequence,
    const native_x_renderer::Command& c,
    const rex::xenos::RegisterFile& regs) {
  CommandSignature sig{};
  sig.sequence = sequence;
  sig.command_type = static_cast<uint8_t>(c.type);

  if (c.type == native_x_renderer::Command::Type::kDraw) {
    auto init = regs.Get<reg::VGT_DRAW_INITIATOR>();
    sig.prim_type = static_cast<uint8_t>(init.prim_type);
    sig.index_count = init.num_indices;
    if (c.programs[0]) sig.vs_hash = c.programs[0]->hash;
    if (c.programs[1]) sig.ps_hash = c.programs[1]->hash;
    if (c.surfaces[0]) {
      sig.target_w = c.surfaces[0].width;
      sig.target_h = c.surfaces[0].height;
      sig.msaa_enum = c.surfaces[0].msaa();
      sig.sample_count = 1 << std::min<uint8_t>(sig.msaa_enum, 2);
    }
    sig.textures.reserve(8);
    for (uint32_t slot = 0; slot < 32; ++slot) {
      auto f = regs.GetTextureFetch(slot);
      if (f.type == x::FetchConstantType::kTexture) {
        TextureSlotInfo ti{};
        ti.slot = slot;
        ti.format = static_cast<uint32_t>(f.format);
        ti.address = f.base_address << 12;
        ti.width = f.size_2d.width + 1;
        ti.height = f.size_2d.height + 1;
        ti.endian = static_cast<uint32_t>(f.endianness);
        ti.tiled = f.tiled != 0;
        sig.textures.push_back(ti);
      }
    }
    if (!sig.textures.empty()) {
      sig.tex_format = static_cast<uint8_t>(sig.textures[0].format);
      sig.tex_addr = sig.textures[0].address;
    }
  } else if (c.type == native_x_renderer::Command::Type::kPresent) {
    sig.tex_addr = c.fetch[1] & 0xFFFFF000u;
    sig.target_w = (c.fetch[2] & 0x1FFF) + 1;
    sig.target_h = ((c.fetch[2] >> 13) & 0x1FFF) + 1;
  }

  return sig;
}

bool WriteFailureReceipt(
    const std::filesystem::path& dir,
    uint32_t sequence,
    const native_x_renderer::Command& c,
    const rex::xenos::RegisterFile& regs,
    const uint8_t* guest_memory,
    const std::vector<std::string>& errors,
    std::string& write_error) {
  std::error_code ec;
  std::filesystem::create_directories(dir, ec);
  if (ec) {
    write_error = "cannot create failure directory: " + ec.message();
    return false;
  }

  // 1. Collect multi-slot texture info and missing inputs
  nlohmann::json err_json = nlohmann::json::array();
  for (const auto& err : errors) {
    err_json.push_back(err);
  }

  std::vector<std::string> missing_inputs;
  nlohmann::json active_textures = nlohmann::json::array();
  uint8_t msaa_enum = 0;
  uint8_t sample_count = 1;

  if (c.type == native_x_renderer::Command::Type::kDraw) {
    if (c.surfaces[0]) {
      msaa_enum = c.surfaces[0].msaa();
      sample_count = 1 << std::min<uint8_t>(msaa_enum, 2);
    }
    auto init = regs.Get<reg::VGT_DRAW_INITIATOR>();
    if (init.source_select == x::SourceSelect::kDMA) {
      uint32_t dma_base = regs[x::Register::VGT_DMA_BASE];
      size_t byte_count = init.num_indices * (init.index_size == x::IndexFormat::kInt16 ? 2 : 4);
      if (guest_memory && dma_base + byte_count <= (512u << 20)) {
        std::ofstream dma_file(dir / "dma-indices.bin", std::ios::binary);
        if (dma_file) {
          dma_file.write(reinterpret_cast<const char*>(guest_memory + dma_base), byte_count);
        }
      } else {
        char buf[32];
        std::snprintf(buf, sizeof(buf), "0x%08x", dma_base);
        missing_inputs.push_back(std::string("DMA index buffer at ") + buf);
      }
    }

    // Check inline copies
    for (uint32_t i = 0; i < c.copy_count; ++i) {
      if (uint64_t(c.copies[i].offset) + c.copies[i].size <= c.data.size()) {
        std::ofstream copy_file(dir / ("inline-" + std::to_string(c.copies[i].address) + ".bin"), std::ios::binary);
        if (copy_file) {
          copy_file.write(reinterpret_cast<const char*>(c.data.data() + c.copies[i].offset), c.copies[i].size);
        }
      } else {
        missing_inputs.push_back("inline copy " + std::to_string(i));
      }
    }

    // Check active textures across all 32 slots
    for (uint32_t slot = 0; slot < 32; ++slot) {
      auto f = regs.GetTextureFetch(slot);
      if (f.type == x::FetchConstantType::kTexture) {
        uint32_t addr = f.base_address << 12;
        uint32_t w = f.size_2d.width + 1;
        uint32_t h = f.size_2d.height + 1;
        active_textures.push_back({
          {"slot", slot},
          {"format", static_cast<uint32_t>(f.format)},
          {"address", addr},
          {"width", w},
          {"height", h},
          {"endian", static_cast<uint32_t>(f.endianness)},
          {"tiled", f.tiled != 0}
        });
        if (!guest_memory || addr >= (512u << 20)) {
          char buf[32];
          std::snprintf(buf, sizeof(buf), "0x%08x", addr);
          missing_inputs.push_back(std::string("texture slot ") + std::to_string(slot) + " memory at " + buf);
        }
      }
    }
  }

  nlohmann::json missing_json = nlohmann::json::array();
  for (const auto& mi : missing_inputs) {
    missing_json.push_back(mi);
  }

  nlohmann::json summary = {
    {"sequence", sequence},
    {"command_type", static_cast<unsigned>(c.type)},
    {"unmet_requirements", err_json},
    {"vertex_shader_present", c.programs[0] != nullptr},
    {"pixel_shader_present", c.programs[1] != nullptr},
    {"data_bytes", c.data.size()},
    {"copy_count", c.copy_count},
    {"msaa_enum", msaa_enum},
    {"sample_count", sample_count},
    {"active_textures", active_textures},
    {"missing_inputs", missing_json}
  };

  std::ofstream sum_file(dir / "failure-summary.json");
  if (sum_file) {
    sum_file << summary.dump(2) << '\n';
  } else {
    write_error = "failed writing failure-summary.json";
    return false;
  }

  // 2. Write registers.bin
  std::ofstream reg_file(dir / "registers.bin", std::ios::binary);
  if (reg_file) {
    reg_file.write(reinterpret_cast<const char*>(regs.values), sizeof(regs.values));
  }

  // 3. Write shaders if present
  for (uint32_t i = 0; i < 2; ++i) {
    if (c.programs[i] && !c.programs[i]->ucode.empty()) {
      std::ofstream shader_file(dir / (i ? "blocked-pixel.ucode.be" : "blocked-vertex.ucode.be"), std::ios::binary);
      if (shader_file) {
        shader_file.write(reinterpret_cast<const char*>(c.programs[i]->ucode.data()), c.programs[i]->ucode.size() * sizeof(uint32_t));
      }
    }
  }

  return true;
}

}  // namespace cosmic::metal
