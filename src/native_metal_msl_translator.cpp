#include "native_metal_msl_translator.h"

#include <algorithm>
#include <bit>
#include <cmath>
#include <cstdio>
#include <cstring>
#include <iomanip>
#include <sstream>

#include <rex/xenos/ucode.h>

namespace cosmic::metal {

namespace rg = rex::gpu;
namespace x = rex::xenos;
namespace ucode = rex::xenos::ucode;

namespace {

std::string FormatFloat(float v) {
  if (std::isnan(v)) return "NAN";
  if (std::isinf(v)) return v < 0.0f ? "-INFINITY" : "INFINITY";
  char buf[64];
  std::snprintf(buf, sizeof(buf), "%.9g", double(v));
  std::string s(buf);
  if (s.find('.') == std::string::npos && s.find('e') == std::string::npos &&
      s.find('E') == std::string::npos) {
    s += ".0";
  }
  s += "f";
  return s;
}

char CompChar(uint32_t i) {
  static constexpr char kChars[4] = {'x', 'y', 'z', 'w'};
  return kChars[i & 3];
}

std::string WriteMaskStr(uint32_t mask) {
  std::string s;
  for (uint32_t i = 0; i < 4; ++i) {
    if (mask & (1u << i)) s.push_back(CompChar(i));
  }
  return s;
}

}  // namespace

MSLShader::MSLShader(x::ShaderType shader_type, uint64_t ucode_data_hash,
                     const uint32_t* ucode_dwords, size_t ucode_dword_count,
                     std::endian ucode_source_endian)
    : rex::gpu::Shader(shader_type, ucode_data_hash, ucode_dwords, ucode_dword_count,
                       ucode_source_endian) {}

MSLShaderTranslator::MSLShaderTranslator() = default;

void MSLShaderTranslator::Reset() {
  ShaderTranslator::Reset();
  uses_texture_fetch_words_ = false;
  max_vertex_fetch_slot_ = UINT32_MAX;
  uses_switch_cf_ = false;
  uses_predication_ = false;
  uses_vfetch_ = false;
  uses_tfetch_ = false;
  uses_kill_ = false;
  uses_grad_ = false;
  uses_lod_reg_ = false;
  uses_cube_ = false;
  uses_cube_fetch_ = false;
  indent_level_ = 1;
  in_exec_conditional_ = false;
  exec_cond_type_ = rg::ParsedExecInstruction::Type::kUnconditional;
  exec_cond_bool_ = UINT32_MAX;
  exec_cond_val_ = false;
  in_instr_pred_ = false;
  instr_pred_val_ = false;
  current_cf_index_ = 0;
  body_.clear();
  emitted_source_.clear();
  texture_bindings_.clear();
  sampler_bindings_.clear();
}

rex::u32 MSLShaderTranslator::GetModificationRegisterCount() const {
  auto mod = GetModification();
  uint32_t dyn = IsVertexShader() ? mod.vertex.dynamic_addressable_register_count
                                  : mod.pixel.dynamic_addressable_register_count;
  return dyn ? dyn : GetCurrentShader().GetRegisterStaticAddressBound();
}

std::string MSLShaderTranslator::Indent() const {
  return std::string(static_cast<size_t>(std::max(indent_level_, 0)) * 2, ' ');
}

void MSLShaderTranslator::AppendLine(const std::string& line) {
  body_ += Indent();
  body_ += line;
  body_ += '\n';
}

void MSLShaderTranslator::AnalyzeControlFlow() {
  const auto& shader = GetCurrentShader();
  // Use switch(pc) control flow whenever the shader has any labels (jumps, loops, calls).
  uses_switch_cf_ = !shader.GetLabelAddresses().empty();
  uses_kill_ = shader.DoesKillPixels();
}

void MSLShaderTranslator::StartTranslation() {
  AnalyzeControlFlow();
  if (uses_switch_cf_) {
    AppendLine("uint pc = 0u;");
    AppendLine("uint call_stack[8] = {0u, 0u, 0u, 0u, 0u, 0u, 0u, 0u};");
    AppendLine("uint call_depth = 0u;");
    AppendLine("int loop_al_stack[4] = {0, 0, 0, 0};");
    AppendLine("uint loop_count_stack[4] = {0u, 0u, 0u, 0u};");
    AppendLine("uint loop_depth = 0u;");
    AppendLine("for (uint xe_cf_iter = 0u; xe_cf_iter < 65536u; ++xe_cf_iter) {");
    ++indent_level_;
    AppendLine("switch (pc) {");
    ++indent_level_;
    AppendLine("case 0u: {");
    ++indent_level_;
  }
}

void MSLShaderTranslator::CloseInstructionPredication() {
  if (in_instr_pred_) {
    --indent_level_;
    AppendLine("}");
    in_instr_pred_ = false;
  }
}

void MSLShaderTranslator::UpdateInstructionPredication(bool is_predicated,
                                                       bool predicate_condition) {
  if (!is_predicated) {
    CloseInstructionPredication();
    return;
  }
  uses_predication_ = true;
  if (in_instr_pred_ && instr_pred_val_ == predicate_condition) {
    return;
  }
  CloseInstructionPredication();
  AppendLine(predicate_condition ? "if (p0) {" : "if (!p0) {");
  ++indent_level_;
  in_instr_pred_ = true;
  instr_pred_val_ = predicate_condition;
}

void MSLShaderTranslator::CloseExecConditionals() {
  CloseInstructionPredication();
  if (in_exec_conditional_) {
    --indent_level_;
    AppendLine("}");
    in_exec_conditional_ = false;
    exec_cond_type_ = rg::ParsedExecInstruction::Type::kUnconditional;
    exec_cond_bool_ = UINT32_MAX;
  }
}

void MSLShaderTranslator::UpdateExecConditionals(rg::ParsedExecInstruction::Type type,
                                                 uint32_t bool_constant_index, bool condition) {
  CloseInstructionPredication();
  if (type == rg::ParsedExecInstruction::Type::kUnconditional) {
    CloseExecConditionals();
    return;
  }
  if (in_exec_conditional_ && exec_cond_type_ == type &&
      exec_cond_val_ == condition &&
      (type != rg::ParsedExecInstruction::Type::kConditional ||
       exec_cond_bool_ == bool_constant_index)) {
    return;
  }
  CloseExecConditionals();
  if (type == rg::ParsedExecInstruction::Type::kConditional) {
    uint32_t word = bool_constant_index >> 5;
    uint32_t bit = bool_constant_index & 31u;
    AppendLine("if (((bl.b[" + std::to_string(word) + "u] >> " + std::to_string(bit) +
               "u) & 1u) " + (condition ? "!= 0u" : "== 0u") + ") {");
  } else {
    uses_predication_ = true;
    AppendLine(condition ? "if (p0) {" : "if (!p0) {");
  }
  ++indent_level_;
  in_exec_conditional_ = true;
  exec_cond_type_ = type;
  exec_cond_bool_ = bool_constant_index;
  exec_cond_val_ = condition;
}

void MSLShaderTranslator::ProcessLabel(rex::u32 cf_index) {
  if (!uses_switch_cf_ || cf_index == 0) return;
  CloseExecConditionals();
  AppendLine("pc = " + std::to_string(cf_index) + "u; break;");
  --indent_level_;
  AppendLine("}");
  AppendLine("case " + std::to_string(cf_index) + "u: {");
  ++indent_level_;
}

void MSLShaderTranslator::ProcessControlFlowNopInstruction(rex::u32 /*cf_index*/) {}

void MSLShaderTranslator::ProcessControlFlowInstructionBegin(rex::u32 cf_index) {
  current_cf_index_ = cf_index;
}

void MSLShaderTranslator::ProcessControlFlowInstructionEnd(rex::u32 /*cf_index*/) {}

void MSLShaderTranslator::ProcessExecInstructionBegin(const rg::ParsedExecInstruction& instr) {
  UpdateExecConditionals(instr.type, instr.bool_constant_index, instr.condition);
}

void MSLShaderTranslator::ProcessExecInstructionEnd(const rg::ParsedExecInstruction& instr) {
  CloseInstructionPredication();
  if (instr.is_end) {
    if (uses_switch_cf_) {
      AppendLine("pc = 0xFFFFFFFFu; break;");
    }
  }
}

void MSLShaderTranslator::ProcessLoopStartInstruction(
    const rg::ParsedLoopStartInstruction& instr) {
  CloseExecConditionals();
  uint32_t idx = instr.loop_constant_index & 31u;
  AppendLine("{");
  ++indent_level_;
  AppendLine("uint lc = bl.l[" + std::to_string(idx) + "u];");
  AppendLine("uint lcnt = lc & 0xFFu;");
  AppendLine("if (lcnt == 0u) {");
  ++indent_level_;
  AppendLine("pc = " + std::to_string(instr.loop_skip_address) + "u; break;");
  --indent_level_;
  AppendLine("} else {");
  ++indent_level_;
  AppendLine("if (loop_depth < 4u) {");
  ++indent_level_;
  AppendLine("loop_al_stack[loop_depth] = aL;");
  AppendLine("loop_count_stack[loop_depth] = lcnt;");
  AppendLine("++loop_depth;");
  --indent_level_;
  AppendLine("}");
  if (!instr.is_repeat) {
    AppendLine("aL = int((lc >> 8u) & 0xFFu);");
  }
  --indent_level_;
  AppendLine("}");
  --indent_level_;
  AppendLine("}");
}

void MSLShaderTranslator::ProcessLoopEndInstruction(const rg::ParsedLoopEndInstruction& instr) {
  CloseExecConditionals();
  uint32_t idx = instr.loop_constant_index & 31u;
  AppendLine("{");
  ++indent_level_;
  AppendLine("uint lc = bl.l[" + std::to_string(idx) + "u];");
  AppendLine("int lstep = int(lc << 8u) >> 24;");
  AppendLine("bool do_break = false;");
  if (instr.is_predicated_break) {
    uses_predication_ = true;
    AppendLine(instr.predicate_condition ? "if (p0) do_break = true;"
                                         : "if (!p0) do_break = true;");
  }
  AppendLine("if (!do_break && loop_depth > 0u && loop_count_stack[loop_depth - 1u] > 1u) {");
  ++indent_level_;
  AppendLine("--loop_count_stack[loop_depth - 1u];");
  AppendLine("aL += lstep;");
  AppendLine("pc = " + std::to_string(instr.loop_body_address) + "u; break;");
  --indent_level_;
  AppendLine("} else if (loop_depth > 0u) {");
  ++indent_level_;
  AppendLine("--loop_depth;");
  AppendLine("aL = loop_al_stack[loop_depth];");
  --indent_level_;
  AppendLine("}");
  --indent_level_;
  AppendLine("}");
}

void MSLShaderTranslator::ProcessCallInstruction(const rg::ParsedCallInstruction& instr) {
  CloseExecConditionals();
  auto cond_type = instr.type == rg::ParsedCallInstruction::Type::kConditional
                       ? rg::ParsedExecInstruction::Type::kConditional
                   : instr.type == rg::ParsedCallInstruction::Type::kPredicated
                       ? rg::ParsedExecInstruction::Type::kPredicated
                       : rg::ParsedExecInstruction::Type::kUnconditional;
  UpdateExecConditionals(cond_type, instr.bool_constant_index, instr.condition);
  AppendLine("if (call_depth < 8u) call_stack[call_depth++] = " +
             std::to_string(current_cf_index_ + 1u) + "u;");
  AppendLine("pc = " + std::to_string(instr.target_address) + "u; break;");
  CloseExecConditionals();
}

void MSLShaderTranslator::ProcessReturnInstruction(const rg::ParsedReturnInstruction& /*instr*/) {
  CloseExecConditionals();
  AppendLine("if (call_depth > 0u) { pc = call_stack[--call_depth]; break; }");
  AppendLine("else { pc = 0xFFFFFFFFu; break; }");
}

void MSLShaderTranslator::ProcessJumpInstruction(const rg::ParsedJumpInstruction& instr) {
  CloseExecConditionals();
  auto cond_type = instr.type == rg::ParsedJumpInstruction::Type::kConditional
                       ? rg::ParsedExecInstruction::Type::kConditional
                   : instr.type == rg::ParsedJumpInstruction::Type::kPredicated
                       ? rg::ParsedExecInstruction::Type::kPredicated
                       : rg::ParsedExecInstruction::Type::kUnconditional;
  UpdateExecConditionals(cond_type, instr.bool_constant_index, instr.condition);
  AppendLine("pc = " + std::to_string(instr.target_address) + "u; break;");
  CloseExecConditionals();
}

void MSLShaderTranslator::ProcessAllocInstruction(const rg::ParsedAllocInstruction& /*instr*/,
                                                  rex::u8 /*export_em*/) {}

std::string MSLShaderTranslator::FormatOperandComponent(const rg::InstructionOperand& op,
                                                        uint32_t comp) {
  auto swz = op.GetComponent(comp);
  if (swz == rg::SwizzleSource::k0) {
    return op.is_negated ? "-0.0f" : "0.0f";
  }
  if (swz == rg::SwizzleSource::k1) {
    return op.is_negated ? "-1.0f" : "1.0f";
  }
  std::string base;
  const auto& cmap = GetCurrentShader().GetConstantRegisterMap();
  const uint32_t reg_count = std::max(1u, GetRegisterCount());
  if (op.storage_source == rg::InstructionStorageSource::kRegister) {
    if (GetCurrentShader().HasRegisterDynamicAddressing()) {
      if (op.storage_addressing_mode == rg::InstructionStorageAddressingMode::kLoopRelative) {
        base = "r[min(uint(" + std::to_string(op.storage_index) + " + aL), " +
               std::to_string(reg_count - 1u) + "u)]";
      } else {
        uint32_t idx = std::min(op.storage_index, reg_count - 1u);
        base = "r[" + std::to_string(idx) + "u]";
      }
    } else {
      uint32_t idx = std::min(op.storage_index, reg_count - 1u);
      base = "r" + std::to_string(idx);
    }
  } else if (op.storage_source == rg::InstructionStorageSource::kConstantFloat) {
    if (op.storage_addressing_mode == rg::InstructionStorageAddressingMode::kAbsolute &&
        !cmap.float_dynamic_addressing) {
      uint32_t packed = cmap.GetPackedFloatConstantIndex(op.storage_index);
      if (packed == UINT32_MAX) {
        return "0.0f";
      }
      base = "fc[" + std::to_string(packed) + "u]";
    } else if (op.storage_addressing_mode ==
               rg::InstructionStorageAddressingMode::kAddressRegisterRelative) {
      base = "fc[uint(" + std::to_string(op.storage_index) + " + a0) & 255u]";
    } else if (op.storage_addressing_mode ==
               rg::InstructionStorageAddressingMode::kLoopRelative) {
      base = "fc[uint(" + std::to_string(op.storage_index) + " + aL) & 255u]";
    } else {
      base = "fc[" + std::to_string(op.storage_index & 255u) + "u]";
    }
  } else {
    return "0.0f";
  }

  std::string expr = base + "." + CompChar(static_cast<uint32_t>(swz));
  if (op.is_absolute_value) expr = "abs(" + expr + ")";
  if (op.is_negated) expr = "(-" + expr + ")";
  return expr;
}

std::string MSLShaderTranslator::FormatOperand(const rg::InstructionOperand& op,
                                               uint32_t component_count) {
  if (component_count == 1) {
    return FormatOperandComponent(op, 0);
  }
  bool has_const = false;
  for (uint32_t i = 0; i < component_count; ++i) {
    auto swz = op.GetComponent(i);
    if (swz == rg::SwizzleSource::k0 || swz == rg::SwizzleSource::k1) {
      has_const = true;
      break;
    }
  }
  if (!has_const && (op.storage_source == rg::InstructionStorageSource::kRegister ||
                     op.storage_source == rg::InstructionStorageSource::kConstantFloat)) {
    std::string base;
    const auto& cmap = GetCurrentShader().GetConstantRegisterMap();
    const uint32_t reg_count = std::max(1u, GetRegisterCount());
    if (op.storage_source == rg::InstructionStorageSource::kRegister) {
      if (GetCurrentShader().HasRegisterDynamicAddressing()) {
        if (op.storage_addressing_mode == rg::InstructionStorageAddressingMode::kLoopRelative) {
          base = "r[min(uint(" + std::to_string(op.storage_index) + " + aL), " +
                 std::to_string(reg_count - 1u) + "u)]";
        } else {
          base = "r[" + std::to_string(std::min(op.storage_index, reg_count - 1u)) + "u]";
        }
      } else {
        base = "r" + std::to_string(std::min(op.storage_index, reg_count - 1u));
      }
    } else {
      if (op.storage_addressing_mode == rg::InstructionStorageAddressingMode::kAbsolute &&
          !cmap.float_dynamic_addressing) {
        uint32_t packed = cmap.GetPackedFloatConstantIndex(op.storage_index);
        if (packed == UINT32_MAX) {
          return "float" + std::to_string(component_count) + "(0.0f)";
        }
        base = "fc[" + std::to_string(packed) + "u]";
      } else if (op.storage_addressing_mode ==
                 rg::InstructionStorageAddressingMode::kAddressRegisterRelative) {
        base = "fc[uint(" + std::to_string(op.storage_index) + " + a0) & 255u]";
      } else if (op.storage_addressing_mode ==
                 rg::InstructionStorageAddressingMode::kLoopRelative) {
        base = "fc[uint(" + std::to_string(op.storage_index) + " + aL) & 255u]";
      } else {
        base = "fc[" + std::to_string(op.storage_index & 255u) + "u]";
      }
    }
    std::string swz_str;
    for (uint32_t i = 0; i < component_count; ++i) {
      swz_str.push_back(CompChar(static_cast<uint32_t>(op.GetComponent(i))));
    }
    std::string expr = (swz_str == "xyzw" && component_count == 4) ? base : (base + "." + swz_str);
    if (op.is_absolute_value) expr = "abs(" + expr + ")";
    if (op.is_negated) expr = "(-" + expr + ")";
    return expr;
  }

  std::string out = "float" + std::to_string(component_count) + "(";
  for (uint32_t i = 0; i < component_count; ++i) {
    if (i > 0) out += ", ";
    out += FormatOperandComponent(op, i);
  }
  out += ")";
  return out;
}

void MSLShaderTranslator::EmitStoreResult(const rg::InstructionResult& res,
                                          const std::string& value_expr, bool is_scalar_source) {
  uint32_t mask = res.GetUsedWriteMask();
  if (!mask || res.storage_target == rg::InstructionStorageTarget::kNone) {
    return;
  }
  const uint32_t reg_count = std::max(1u, GetRegisterCount());
  std::string dst_base;
  bool is_scalar_dest = false;
  switch (res.storage_target) {
    case rg::InstructionStorageTarget::kRegister:
      if (GetCurrentShader().HasRegisterDynamicAddressing()) {
        if (res.storage_addressing_mode == rg::InstructionStorageAddressingMode::kLoopRelative) {
          dst_base = "r[min(uint(" + std::to_string(res.storage_index) + " + aL), " +
                     std::to_string(reg_count - 1u) + "u)]";
        } else {
          if (res.storage_index >= reg_count) return;
          dst_base = "r[" + std::to_string(res.storage_index) + "u]";
        }
      } else {
        if (res.storage_index >= reg_count) return;
        dst_base = "r" + std::to_string(res.storage_index);
      }
      break;
    case rg::InstructionStorageTarget::kInterpolator:
      if (res.storage_index >= x::kMaxInterpolators ||
          !(GetInterpolatorMask() & (1u << res.storage_index))) {
        return;
      }
      dst_base = "oInterp_" + std::to_string(res.storage_index);
      break;
    case rg::InstructionStorageTarget::kPosition:
      dst_base = "oPos";
      break;
    case rg::InstructionStorageTarget::kPointSizeEdgeFlagKillVertex:
      dst_base = "oMisc";
      break;
    case rg::InstructionStorageTarget::kColor:
      if (res.storage_index >= 4 || !(GetCurrentShader().GetWritesColorTargets() & (1u << res.storage_index))) {
        return;
      }
      dst_base = "oC" + std::to_string(res.storage_index);
      break;
    case rg::InstructionStorageTarget::kDepth:
      dst_base = "oDepth";
      is_scalar_dest = true;
      break;
    default:
      return;
  }

  auto get_comp = [&](uint32_t c) -> std::string {
    auto swz = res.components[c];
    if (swz == rg::SwizzleSource::k0) return "0.0f";
    if (swz == rg::SwizzleSource::k1) return "1.0f";
    std::string v = is_scalar_source ? value_expr : (value_expr + "." + CompChar(static_cast<uint32_t>(swz)));
    if (res.is_clamped) v = "saturate(" + v + ")";
    return v;
  };

  if (is_scalar_dest) {
    if (mask & 1u) {
      AppendLine(dst_base + " = " + get_comp(0) + ";");
    }
    return;
  }

  if (mask == 0b1111 && res.IsStandardSwizzle()) {
    std::string v = is_scalar_source ? ("float4(" + value_expr + ")") : value_expr;
    if (res.is_clamped) v = "saturate(" + v + ")";
    AppendLine(dst_base + " = " + v + ";");
    return;
  }

  uint32_t count = std::popcount(mask);
  if (count == 1) {
    uint32_t c = std::countr_zero(mask);
    AppendLine(dst_base + "." + CompChar(c) + " = " + get_comp(c) + ";");
    return;
  }

  std::string rhs = "float" + std::to_string(count) + "(";
  bool first = true;
  for (uint32_t i = 0; i < 4; ++i) {
    if (!(mask & (1u << i))) continue;
    if (!first) rhs += ", ";
    first = false;
    rhs += get_comp(i);
  }
  rhs += ")";
  AppendLine(dst_base + "." + WriteMaskStr(mask) + " = " + rhs + ";");
}

void MSLShaderTranslator::ProcessVertexFetchInstruction(
    const rg::ParsedVertexFetchInstruction& instr) {
  uses_vfetch_ = true;
  UpdateInstructionPredication(instr.is_predicated, instr.predicate_condition);

  uint32_t used = instr.result.GetUsedResultComponents();
  uint32_t needed_words = x::GetVertexFormatNeededWords(instr.attributes.data_format, used);

  if (!instr.is_mini_fetch) {
    uint32_t fc = instr.operands[1].storage_index;
    AppendLine("{");
    ++indent_level_;
    max_vertex_fetch_slot_ = max_vertex_fetch_slot_ == UINT32_MAX
        ? fc : std::max(max_vertex_fetch_slot_, fc);
    AppendLine("uint vf_base = (fetches[" + std::to_string(fc * 2u) + "u] & ~3u) >> 2u;");
    if (instr.attributes.stride) {
      std::string idx_expr = FormatOperandComponent(instr.operands[0], 0);
      if (instr.attributes.is_index_rounded) {
        AppendLine("int vf_idx = int(floor(" + idx_expr + " + 0.5f));");
      } else {
        AppendLine("int vf_idx = int(floor(" + idx_expr + "));");
      }
      AppendLine("vfetch_addr = vf_base + uint(vf_idx) * " +
                 std::to_string(instr.attributes.stride) + "u;");
    } else {
      AppendLine("vfetch_addr = vf_base;");
    }
    --indent_level_;
    AppendLine("}");
  }

  if (!needed_words) {
    EmitStoreResult(instr.result, "float4(0.0f)", false);
    return;
  }

  uint32_t fc = instr.operands[1].storage_index;
  AppendLine("{");
  ++indent_level_;
  max_vertex_fetch_slot_ = max_vertex_fetch_slot_ == UINT32_MAX
      ? fc : std::max(max_vertex_fetch_slot_, fc);
  AppendLine("uint vf_end = fetches[" + std::to_string(fc * 2u + 1u) + "u] & 3u;");
  // Vectorized coalesced loads when needed_words is contiguous from word 0.
  int32_t base_off = instr.attributes.offset;
  std::string base_addr = base_off == 0
                              ? "vfetch_addr"
                              : ("uint(int(vfetch_addr) + " + std::to_string(base_off) + ")");
  if (needed_words == 0b1111u) {
    AppendLine("uint4 vf_w = uint4(vmem[" + base_addr + "], vmem[" + base_addr + " + 1u], vmem[" +
               base_addr + " + 2u], vmem[" + base_addr + " + 3u]);");
    AppendLine("if (vf_end != 0u) vf_w = uint4(xe_swap_word(vf_w.x, vf_end), "
               "xe_swap_word(vf_w.y, vf_end), xe_swap_word(vf_w.z, vf_end), "
               "xe_swap_word(vf_w.w, vf_end));");
  } else if (needed_words == 0b0111u) {
    AppendLine("uint4 vf_w = uint4(vmem[" + base_addr + "], vmem[" + base_addr + " + 1u], vmem[" +
               base_addr + " + 2u], 0u);");
    AppendLine("if (vf_end != 0u) vf_w.xyz = uint3(xe_swap_word(vf_w.x, vf_end), "
               "xe_swap_word(vf_w.y, vf_end), xe_swap_word(vf_w.z, vf_end));");
  } else if (needed_words == 0b0011u) {
    AppendLine("uint4 vf_w = uint4(vmem[" + base_addr + "], vmem[" + base_addr + " + 1u], 0u, 0u);");
    AppendLine("if (vf_end != 0u) vf_w.xy = uint2(xe_swap_word(vf_w.x, vf_end), "
               "xe_swap_word(vf_w.y, vf_end));");
  } else {
    AppendLine("uint4 vf_w = uint4(0u);");
    for (uint32_t w = 0; w < 4; ++w) {
      if (!(needed_words & (1u << w))) continue;
      int32_t word_off = instr.attributes.offset + static_cast<int32_t>(w);
      std::string addr = word_off == 0
                             ? "vfetch_addr"
                             : ("uint(int(vfetch_addr) + " + std::to_string(word_off) + ")");
      AppendLine(std::string("vf_w.") + CompChar(w) + " = xe_swap_word(vmem[" + addr + "], vf_end);");
    }
  }

  AppendLine("float4 vf_val = float4(0.0f);");
  const bool is_signed = instr.attributes.is_signed;
  const bool is_int = instr.attributes.is_integer;
  const bool no_zero =
      instr.attributes.signed_rf_mode == x::SignedRepeatingFractionMode::kNoZero;

  auto emit_packed_field = [&](uint32_t comp, uint32_t word_idx, uint32_t shift, uint32_t width) {
    std::string src = std::string("vf_w.") + CompChar(word_idx);
    std::string extracted;
    if (is_signed) {
      uint32_t lshift = 32u - shift - width;
      uint32_t rshift = 32u - width;
      extracted = "float(int(" + src + " << " + std::to_string(lshift) + "u) >> " +
                  std::to_string(rshift) + ")";
      if (!is_int) {
        if (no_zero) {
          float z = 1.0f / float((1u << width) - 1u);
          extracted = "(" + extracted + " * " + FormatFloat(2.0f * z) + " + " + FormatFloat(z) + ")";
        } else {
          if (width > 2) {
            float sc = 1.0f / float((1u << (width - 1u)) - 1u);
            extracted = "max(" + extracted + " * " + FormatFloat(sc) + ", -1.0f)";
          } else {
            extracted = "max(" + extracted + ", -1.0f)";
          }
        }
      }
    } else {
      uint32_t mask = (width == 32u) ? 0xFFFFFFFFu : ((1u << width) - 1u);
      extracted = "float((" + src + " >> " + std::to_string(shift) + "u) & " +
                  std::to_string(mask) + "u)";
      if (!is_int && width > 1) {
        float sc = 1.0f / float((1u << width) - 1u);
        extracted = "(" + extracted + " * " + FormatFloat(sc) + ")";
      }
    }
    AppendLine(std::string("vf_val.") + CompChar(comp) + " = " + extracted + ";");
  };

  switch (instr.attributes.data_format) {
    case x::VertexFormat::k_8_8_8_8:
      for (uint32_t c = 0; c < 4; ++c) {
        if (used & (1u << c)) emit_packed_field(c, 0, c * 8u, 8u);
      }
      break;
    case x::VertexFormat::k_2_10_10_10:
      if (used & 1u) emit_packed_field(0, 0, 0, 10);
      if (used & 2u) emit_packed_field(1, 0, 10, 10);
      if (used & 4u) emit_packed_field(2, 0, 20, 10);
      if (used & 8u) emit_packed_field(3, 0, 30, 2);
      break;
    case x::VertexFormat::k_10_11_11:
      if (used & 1u) emit_packed_field(0, 0, 0, 11);
      if (used & 2u) emit_packed_field(1, 0, 11, 11);
      if (used & 4u) emit_packed_field(2, 0, 22, 10);
      break;
    case x::VertexFormat::k_11_11_10:
      if (used & 1u) emit_packed_field(0, 0, 0, 10);
      if (used & 2u) emit_packed_field(1, 0, 10, 11);
      if (used & 4u) emit_packed_field(2, 0, 21, 11);
      break;
    case x::VertexFormat::k_16_16:
      if (used & 1u) emit_packed_field(0, 0, 0, 16);
      if (used & 2u) emit_packed_field(1, 0, 16, 16);
      break;
    case x::VertexFormat::k_16_16_16_16:
      if (used & 1u) emit_packed_field(0, 0, 0, 16);
      if (used & 2u) emit_packed_field(1, 0, 16, 16);
      if (used & 4u) emit_packed_field(2, 1, 0, 16);
      if (used & 8u) emit_packed_field(3, 1, 16, 16);
      break;
    case x::VertexFormat::k_16_16_FLOAT:
      if (used & 1u) AppendLine("vf_val.x = float(as_type<half>(ushort(vf_w.x & 0xFFFFu)));");
      if (used & 2u) AppendLine("vf_val.y = float(as_type<half>(ushort(vf_w.x >> 16u)));");
      break;
    case x::VertexFormat::k_16_16_16_16_FLOAT:
      if (used & 1u) AppendLine("vf_val.x = float(as_type<half>(ushort(vf_w.x & 0xFFFFu)));");
      if (used & 2u) AppendLine("vf_val.y = float(as_type<half>(ushort(vf_w.x >> 16u)));");
      if (used & 4u) AppendLine("vf_val.z = float(as_type<half>(ushort(vf_w.y & 0xFFFFu)));");
      if (used & 8u) AppendLine("vf_val.w = float(as_type<half>(ushort(vf_w.y >> 16u)));");
      break;
    case x::VertexFormat::k_32:
    case x::VertexFormat::k_32_32:
    case x::VertexFormat::k_32_32_32_32: {
      uint32_t comps = x::GetVertexFormatComponentCount(instr.attributes.data_format);
      for (uint32_t c = 0; c < comps; ++c) {
        if (!(used & (1u << c))) continue;
        std::string wexpr = std::string("vf_w.") + CompChar(c);
        std::string expr = is_signed ? ("float(int(" + wexpr + "))") : ("float(" + wexpr + ")");
        if (!is_int) {
          if (is_signed) {
            if (no_zero) {
              expr = "(" + expr + " * " + FormatFloat(1.0f / 2147483647.5f) + " + " +
                     FormatFloat(0.5f / 2147483647.5f) + ")";
            } else {
              expr = "(" + expr + " * " + FormatFloat(1.0f / 2147483647.0f) + ")";
            }
          } else {
            expr = "(" + expr + " * " + FormatFloat(1.0f / 4294967295.0f) + ")";
          }
        }
        AppendLine(std::string("vf_val.") + CompChar(c) + " = " + expr + ";");
      }
    } break;
    case x::VertexFormat::k_32_FLOAT:
    case x::VertexFormat::k_32_32_FLOAT:
    case x::VertexFormat::k_32_32_32_FLOAT:
    case x::VertexFormat::k_32_32_32_32_FLOAT: {
      uint32_t comps = x::GetVertexFormatComponentCount(instr.attributes.data_format);
      for (uint32_t c = 0; c < comps; ++c) {
        if (used & (1u << c)) {
          AppendLine(std::string("vf_val.") + CompChar(c) + " = as_type<float>(vf_w." + CompChar(c) +
                     ");");
        }
      }
    } break;
    default:
      EmitTranslationError("Unsupported vertex format in MSLShaderTranslator");
      break;
  }

  if (instr.attributes.exp_adjust != 0) {
    float scale = std::ldexp(1.0f, instr.attributes.exp_adjust);
    AppendLine("vf_val *= " + FormatFloat(scale) + ";");
  }

  EmitStoreResult(instr.result, "vf_val", false);
  --indent_level_;
  AppendLine("}");
}

uint32_t MSLShaderTranslator::FindOrAddTextureBinding(uint32_t fetch_constant,
                                                      x::FetchOpDimension dimension,
                                                      bool is_signed) {
  for (const auto& b : texture_bindings_) {
    if (b.fetch_constant == fetch_constant && b.dimension == dimension &&
        b.is_signed == is_signed) {
      return b.bindless_descriptor_index;
    }
  }
  uint32_t idx = static_cast<uint32_t>(texture_bindings_.size());
  if (idx >= kMslMaxTextureBindings) {
    EmitTranslationError("Exceeded Metal per-stage texture binding limit (32)");
    return 0;
  }
  texture_bindings_.push_back({idx, fetch_constant, dimension, is_signed});
  return idx;
}

uint32_t MSLShaderTranslator::FindOrAddSamplerBinding(uint32_t fetch_constant,
                                                      x::TextureFilter mag_filter,
                                                      x::TextureFilter min_filter,
                                                      x::TextureFilter mip_filter,
                                                      x::AnisoFilter aniso_filter) {
  for (const auto& b : sampler_bindings_) {
    if (b.fetch_constant == fetch_constant && b.mag_filter == mag_filter &&
        b.min_filter == min_filter && b.mip_filter == mip_filter &&
        b.aniso_filter == aniso_filter) {
      return b.bindless_descriptor_index;
    }
  }
  uint32_t idx = static_cast<uint32_t>(sampler_bindings_.size());
  if (idx >= kMslMaxSamplerBindings) {
    EmitTranslationError("Exceeded Metal per-stage sampler binding limit (16)");
    return 0;
  }
  sampler_bindings_.push_back(
      {idx, fetch_constant, mag_filter, min_filter, mip_filter, aniso_filter});
  return idx;
}

void MSLShaderTranslator::ProcessTextureFetchInstruction(
    const rg::ParsedTextureFetchInstruction& instr) {
  UpdateInstructionPredication(instr.is_predicated, instr.predicate_condition);

  if (instr.opcode == ucode::FetchOpcode::kSetTextureLOD) {
    uses_lod_reg_ = true;
    AppendLine("xe_lod = " + FormatOperandComponent(instr.operands[0], 0) + ";");
    return;
  }
  if (instr.opcode == ucode::FetchOpcode::kSetTextureGradientsHorz) {
    uses_grad_ = true;
    AppendLine("xe_grad_h = " + FormatOperand(instr.operands[0], 3) + ";");
    return;
  }
  if (instr.opcode == ucode::FetchOpcode::kSetTextureGradientsVert) {
    uses_grad_ = true;
    AppendLine("xe_grad_v = " + FormatOperand(instr.operands[0], 3) + ";");
    return;
  }

  if (instr.opcode == ucode::FetchOpcode::kGetTextureBorderColorFrac) {
    EmitStoreResult(instr.result, "float4(0.0f)", false);
    return;
  }
  if (instr.opcode == ucode::FetchOpcode::kGetTextureGradients) {
    uint32_t used = instr.result.GetUsedResultComponents();
    if (!used) {
      EmitStoreResult(instr.result, "float4(0.0f)", false);
      return;
    }
    AppendLine("{");
    ++indent_level_;
    AppendLine("float2 _gc = " + FormatOperand(instr.operands[0], 2) + ";");
    if (IsPixelShader()) {
      AppendLine("float2 _gx = dfdx(_gc), _gy = dfdy(_gc);");
      AppendLine("float4 tf_val = float4(_gx.x, _gx.y, _gy.x, _gy.y);");
    } else {
      AppendLine("float4 tf_val = float4(0.0f);");
    }
    EmitStoreResult(instr.result, "tf_val", false);
    --indent_level_;
    AppendLine("}");
    return;
  }
  if (instr.opcode == ucode::FetchOpcode::kGetTextureWeights) {
    uint32_t used = instr.result.GetUsedResultComponents();
    if (!used) {
      EmitStoreResult(instr.result, "float4(0.0f)", false);
      return;
    }
    uint32_t fc = instr.operands[1].storage_index;
    AppendLine("{");
    ++indent_level_;
    AppendLine("float3 _wc = " + FormatOperand(instr.operands[0], 3) + ";");
    if (!instr.attributes.unnormalized_coordinates) {
      uses_texture_fetch_words_ = true;
      AppendLine("uint tf_w2 = fetches[" + std::to_string(fc * 6u + 2u) + "u];");
      if (instr.dimension == x::FetchOpDimension::k1D) {
        AppendLine("_wc.x *= float((tf_w2 & 0xFFFFFFu) + 1u);");
      } else if (instr.dimension == x::FetchOpDimension::k3DOrStacked) {
        AppendLine("_wc *= float3(float((tf_w2 & 0x7FFu) + 1u), float(((tf_w2 >> 11u) & 0x7FFu) + 1u), float(((tf_w2 >> 22u) & 0x3FFu) + 1u));");
      } else {
        AppendLine("_wc.xy *= float2(float((tf_w2 & 0x1FFFu) + 1u), float(((tf_w2 >> 13u) & 0x1FFFu) + 1u));");
      }
    }
    AppendLine("float4 tf_val = float4(fract(_wc - 0.5f), 0.0f);");
    EmitStoreResult(instr.result, "tf_val", false);
    --indent_level_;
    AppendLine("}");
    return;
  }
  if (instr.opcode == ucode::FetchOpcode::kGetTextureComputedLOD) {
    uint32_t used = instr.result.GetUsedResultComponents();
    if (!used) {
      EmitStoreResult(instr.result, "float4(0.0f)", false);
      return;
    }
    uint32_t fc = instr.operands[1].storage_index;
    AppendLine("{");
    ++indent_level_;
    if (IsPixelShader()) {
      AppendLine("float2 _lc = " + FormatOperand(instr.operands[0], 2) + ";");
      uses_texture_fetch_words_ = true;
      AppendLine("uint tf_w2 = fetches[" + std::to_string(fc * 6u + 2u) + "u];");
      AppendLine("float2 _lsz = float2(float((tf_w2 & 0x1FFFu) + 1u), float(((tf_w2 >> 13u) & 0x1FFFu) + 1u));");
      AppendLine("float2 _dx = dfdx(_lc * _lsz), _dy = dfdy(_lc * _lsz);");
      AppendLine("float _lod = 0.5f * log2(max(dot(_dx, _dx), dot(_dy, _dy)));");
      AppendLine("float4 tf_val = float4(_lod, 0.0f, 0.0f, 0.0f);");
    } else {
      AppendLine("float4 tf_val = float4(0.0f);");
    }
    EmitStoreResult(instr.result, "tf_val", false);
    --indent_level_;
    AppendLine("}");
    return;
  }

  if (instr.opcode != ucode::FetchOpcode::kTextureFetch) {
    EmitTranslationError("Unsupported texture fetch opcode in MSLShaderTranslator");
    return;
  }

  uint32_t used = instr.result.GetUsedResultComponents();
  if (!used) {
    EmitStoreResult(instr.result, "float4(0.0f)", false);
    return;
  }

  uses_tfetch_ = true;
  uint32_t fc = instr.operands[1].storage_index;
  uint32_t tex_idx = FindOrAddTextureBinding(fc, instr.dimension, false);
  uint32_t samp_idx = FindOrAddSamplerBinding(
      fc, instr.attributes.mag_filter, instr.attributes.min_filter,
      instr.attributes.mip_filter, instr.attributes.aniso_filter);

  std::string tex_name = "tex_" + std::to_string(tex_idx);
  std::string samp_name = "samp_" + std::to_string(samp_idx);
  std::string bias_expr = "sys.lod_bias[" + std::to_string(samp_idx) + "u]";
  if (instr.attributes.lod_bias != 0.0f) {
    bias_expr = "(" + bias_expr + " + " + FormatFloat(instr.attributes.lod_bias) + ")";
  }

  AppendLine("{");
  ++indent_level_;
  std::string sample_call;
  if (instr.dimension == x::FetchOpDimension::k1D) {
    AppendLine("float tf_u = " + FormatOperandComponent(instr.operands[0], 0) + ";");
    bool has_offset = (instr.attributes.offset_x != 0.0f);
    if (instr.attributes.unnormalized_coordinates || has_offset) {
      uses_texture_fetch_words_ = true;
      AppendLine("float tf_w = float((fetches[" + std::to_string(fc * 6u + 2u) + "u] & 0xFFFFFFu) + 1u);");
      if (instr.attributes.unnormalized_coordinates) AppendLine("tf_u /= tf_w;");
      if (has_offset) AppendLine("tf_u += " + FormatFloat(instr.attributes.offset_x) + " / tf_w;");
    }
    sample_call = tex_name + ".sample(" + samp_name + ", tf_u)";
  } else if (instr.dimension == x::FetchOpDimension::kCube) {
    uses_cube_fetch_ = true;
    AppendLine("float3 tf_stf = " + FormatOperand(instr.operands[0], 3) + ";");
    bool has_offset = (instr.attributes.offset_x != 0.0f || instr.attributes.offset_y != 0.0f);
    if (instr.attributes.unnormalized_coordinates || has_offset) {
      uses_texture_fetch_words_ = true;
      AppendLine("uint tf_w2 = fetches[" + std::to_string(fc * 6u + 2u) + "u];");
      AppendLine("float2 tf_size = float2(float((tf_w2 & 0x1FFFu) + 1u), float(((tf_w2 >> 13u) & 0x1FFFu) + 1u));");
      if (instr.attributes.unnormalized_coordinates) AppendLine("tf_stf.xy /= tf_size;");
      if (has_offset) {
        AppendLine("tf_stf.xy += float2(" + FormatFloat(instr.attributes.offset_x) + ", " +
                   FormatFloat(instr.attributes.offset_y) + ") / tf_size;");
      }
    }
    AppendLine("float3 tf_dir = xe_cube_dir(tf_stf);");
    if (instr.attributes.use_register_gradients) {
      uses_grad_ = true;
      sample_call = tex_name + ".sample(" + samp_name + ", tf_dir, gradientcube(xe_grad_h, xe_grad_v))";
    } else if (IsVertexShader() || !instr.attributes.use_computed_lod) {
      sample_call = tex_name + ".sample(" + samp_name + ", tf_dir, level(" +
                    (instr.attributes.use_register_lod ? ("xe_lod + " + FormatFloat(instr.attributes.lod_bias)) : "0.0f") + "))";
    } else if (instr.attributes.use_register_lod) {
      uses_lod_reg_ = true;
      sample_call = tex_name + ".sample(" + samp_name + ", tf_dir, level(xe_lod + " +
                    FormatFloat(instr.attributes.lod_bias) + "))";
    } else {
      sample_call = tex_name + ".sample(" + samp_name + ", tf_dir, bias(" + bias_expr + "))";
    }
  } else if (instr.dimension == x::FetchOpDimension::k3DOrStacked) {
    AppendLine("float3 tf_uvw = " + FormatOperand(instr.operands[0], 3) + ";");
    bool has_offset = (instr.attributes.offset_x != 0.0f || instr.attributes.offset_y != 0.0f ||
                       instr.attributes.offset_z != 0.0f);
    if (instr.attributes.unnormalized_coordinates || has_offset) {
      uses_texture_fetch_words_ = true;
      AppendLine("uint tf_w2 = fetches[" + std::to_string(fc * 6u + 2u) + "u];");
      AppendLine("float3 tf_size = float3(float((tf_w2 & 0x7FFu) + 1u), float(((tf_w2 >> 11u) & 0x7FFu) + 1u), float(((tf_w2 >> 22u) & 0x3FFu) + 1u));");
      if (instr.attributes.unnormalized_coordinates) AppendLine("tf_uvw /= tf_size;");
      if (has_offset) {
        AppendLine("tf_uvw += float3(" + FormatFloat(instr.attributes.offset_x) + ", " +
                   FormatFloat(instr.attributes.offset_y) + ", " +
                   FormatFloat(instr.attributes.offset_z) + ") / tf_size;");
      }
    }
    if (instr.attributes.use_register_gradients) {
      uses_grad_ = true;
      sample_call = tex_name + ".sample(" + samp_name + ", tf_uvw, gradient3d(xe_grad_h, xe_grad_v))";
    } else if (IsVertexShader() || !instr.attributes.use_computed_lod) {
      sample_call = tex_name + ".sample(" + samp_name + ", tf_uvw, level(" +
                    (instr.attributes.use_register_lod ? ("xe_lod + " + FormatFloat(instr.attributes.lod_bias)) : "0.0f") + "))";
    } else if (instr.attributes.use_register_lod) {
      uses_lod_reg_ = true;
      sample_call = tex_name + ".sample(" + samp_name + ", tf_uvw, level(xe_lod + " +
                    FormatFloat(instr.attributes.lod_bias) + "))";
    } else {
      sample_call = tex_name + ".sample(" + samp_name + ", tf_uvw, bias(" + bias_expr + "))";
    }
  } else {
    // k2D
    AppendLine("float2 tf_uv = " + FormatOperand(instr.operands[0], 2) + ";");
    bool has_offset = (instr.attributes.offset_x != 0.0f || instr.attributes.offset_y != 0.0f);
    if (instr.attributes.unnormalized_coordinates || has_offset) {
      uses_texture_fetch_words_ = true;
      AppendLine("uint tf_w2 = fetches[" + std::to_string(fc * 6u + 2u) + "u];");
      AppendLine("float2 tf_size = float2(float((tf_w2 & 0x1FFFu) + 1u), float(((tf_w2 >> 13u) & 0x1FFFu) + 1u));");
      if (instr.attributes.unnormalized_coordinates) {
        AppendLine("tf_uv /= tf_size;");
      }
      if (has_offset) {
        AppendLine("tf_uv += float2(" + FormatFloat(instr.attributes.offset_x) + ", " +
                   FormatFloat(instr.attributes.offset_y) + ") / tf_size;");
      }
    }
    if (instr.attributes.use_register_gradients) {
      uses_grad_ = true;
      sample_call = tex_name + ".sample(" + samp_name + ", tf_uv, gradient2d(xe_grad_h.xy, xe_grad_v.xy))";
    } else if (IsVertexShader()) {
      if (instr.attributes.use_register_lod) {
        uses_lod_reg_ = true;
        sample_call = tex_name + ".sample(" + samp_name + ", tf_uv, level(xe_lod + " +
                      FormatFloat(instr.attributes.lod_bias) + "))";
      } else {
        sample_call = tex_name + ".sample(" + samp_name + ", tf_uv, level(0.0f))";
      }
    } else if (instr.attributes.use_register_lod) {
      uses_lod_reg_ = true;
      sample_call = tex_name + ".sample(" + samp_name + ", tf_uv, level(xe_lod + " +
                    FormatFloat(instr.attributes.lod_bias) + "))";
    } else if (!instr.attributes.use_computed_lod) {
      sample_call = tex_name + ".sample(" + samp_name + ", tf_uv, level(0.0f))";
    } else {
      sample_call = tex_name + ".sample(" + samp_name + ", tf_uv, bias(" + bias_expr + "))";
    }
  }

  AppendLine("float4 tf_val = " + sample_call + ";");
  AppendLine("uint tf_signs = (sys.texture_swizzled_signs[" + std::to_string(fc >> 2) + "u] >> " +
             std::to_string((fc & 3u) * 8u) + "u) & 0xFFu;");
  AppendLine("if (tf_signs != 0u) tf_val = xe_apply_tex_signs(tf_val, tf_signs);");
  AppendLine("int tf_ea = int(sys.texture_exp_adjust[" + std::to_string(fc >> 2) +
             "u] << " + std::to_string(24u - (fc & 3u) * 8u) + "u) >> 24;");
  AppendLine("if (tf_ea != 0) tf_val *= exp2(float(tf_ea));");
  EmitStoreResult(instr.result, "tf_val", false);
  --indent_level_;
  AppendLine("}");
}

void MSLShaderTranslator::ProcessALUInstruction(
    const rg::ParsedALUInstruction& instr,
    rex::u8 /*memexport_em_potentially_written_before*/) {
  if (instr.IsNop()) return;
  UpdateInstructionPredication(instr.is_predicated, instr.predicate_condition);

  const uint32_t v_used = instr.vector_and_constant_result.GetUsedResultComponents();
  const auto v_traits = ucode::GetAluVectorOpcodeTraits(instr.vector_opcode);
  const bool run_vector = (v_used != 0) || (v_traits.changed_state != 0);

  const uint32_t s_used = instr.scalar_result.GetUsedResultComponents();
  const auto s_traits = ucode::GetAluScalarOpcodeTraits(instr.scalar_opcode);
  const bool run_scalar = (instr.scalar_opcode != ucode::AluScalarOpcode::kRetainPrev) &&
                          ((s_used != 0) || (s_traits.changed_state != 0) || true);
  // Note: scalar ops always update `ps` (except kRetainPrev) because a later instruction
  // may read `ps` via kAddsPrev / kMulsPrev / kRetainPrev!

  AppendLine("{");
  ++indent_level_;

  // 1. Evaluate vector op into `vres` (reading all operands before any destination writes).
  if (run_vector) {
    std::string op0 = instr.vector_operand_count >= 1 ? FormatOperand(instr.vector_operands[0], 4) : "float4(0.0f)";
    std::string op1 = instr.vector_operand_count >= 2 ? FormatOperand(instr.vector_operands[1], 4) : "float4(0.0f)";
    std::string op2 = instr.vector_operand_count >= 3 ? FormatOperand(instr.vector_operands[2], 4) : "float4(0.0f)";
    switch (instr.vector_opcode) {
      case ucode::AluVectorOpcode::kAdd:
        AppendLine("float4 vres = " + op0 + " + " + op1 + ";");
        break;
      case ucode::AluVectorOpcode::kMul:
        AppendLine("float4 vres = (" + op0 + ") * (" + op1 + ");");
        break;
      case ucode::AluVectorOpcode::kMad:
        AppendLine("float4 vres = fma(" + op0 + ", " + op1 + ", " + op2 + ");");
        break;
      case ucode::AluVectorOpcode::kMax:
        AppendLine("float4 vres = fmax(" + op0 + ", " + op1 + ");");
        break;
      case ucode::AluVectorOpcode::kMin:
        AppendLine("float4 vres = fmin(" + op0 + ", " + op1 + ");");
        break;
      case ucode::AluVectorOpcode::kSeq:
        AppendLine("float4 vres = select(float4(0.0f), float4(1.0f), " + op0 + " == " + op1 + ");");
        break;
      case ucode::AluVectorOpcode::kSgt:
        AppendLine("float4 vres = select(float4(0.0f), float4(1.0f), " + op0 + " > " + op1 + ");");
        break;
      case ucode::AluVectorOpcode::kSge:
        AppendLine("float4 vres = select(float4(0.0f), float4(1.0f), " + op0 + " >= " + op1 + ");");
        break;
      case ucode::AluVectorOpcode::kSne:
        AppendLine("float4 vres = select(float4(0.0f), float4(1.0f), " + op0 + " != " + op1 + ");");
        break;
      case ucode::AluVectorOpcode::kFrc:
        AppendLine("float4 vres = fract(" + op0 + ");");
        break;
      case ucode::AluVectorOpcode::kTrunc:
        AppendLine("float4 vres = trunc(" + op0 + ");");
        break;
      case ucode::AluVectorOpcode::kFloor:
        AppendLine("float4 vres = floor(" + op0 + ");");
        break;
      case ucode::AluVectorOpcode::kCndEq:
        AppendLine("float4 vres = select(" + op2 + ", " + op1 + ", " + op0 + " == 0.0f);");
        break;
      case ucode::AluVectorOpcode::kCndGe:
        AppendLine("float4 vres = select(" + op2 + ", " + op1 + ", " + op0 + " >= 0.0f);");
        break;
      case ucode::AluVectorOpcode::kCndGt:
        AppendLine("float4 vres = select(" + op2 + ", " + op1 + ", " + op0 + " > 0.0f);");
        break;
      case ucode::AluVectorOpcode::kDp4:
        AppendLine("float4 vres = float4(dot(" + op0 + ", " + op1 + "));");
        break;
      case ucode::AluVectorOpcode::kDp3:
        AppendLine("float4 vres = float4(dot((" + op0 + ").xyz, (" + op1 + ").xyz));");
        break;
      case ucode::AluVectorOpcode::kDp2Add:
        AppendLine("float4 vres = float4(dot((" + op0 + ").xy, (" + op1 + ").xy) + " +
                   FormatOperandComponent(instr.vector_operands[2], 0) + ");");
        break;
      case ucode::AluVectorOpcode::kCube:
        uses_cube_ = true;
        AppendLine("float4 _cu = " + op0 + ";");
        AppendLine("float4 vres = xe_cube(float3(_cu.z, _cu.w, _cu.x));");
        break;
      case ucode::AluVectorOpcode::kMax4:
        AppendLine("float4 _m4 = " + op0 + ";");
        AppendLine("float4 vres = float4(fmax(fmax(_m4.x, _m4.y), fmax(_m4.z, _m4.w)));");
        break;
      case ucode::AluVectorOpcode::kSetpEqPush:
      case ucode::AluVectorOpcode::kSetpNePush:
      case ucode::AluVectorOpcode::kSetpGtPush:
      case ucode::AluVectorOpcode::kSetpGePush: {
        uses_predication_ = true;
        const char* cmp = instr.vector_opcode == ucode::AluVectorOpcode::kSetpEqPush   ? "=="
                          : instr.vector_opcode == ucode::AluVectorOpcode::kSetpNePush ? "!="
                          : instr.vector_opcode == ucode::AluVectorOpcode::kSetpGtPush ? ">"
                                                                                       : ">=";
        AppendLine("float4 _pa = " + op0 + ", _pb = " + op1 + ";");
        AppendLine(std::string("p0 = (_pa.w == 0.0f) && (_pb.w ") + cmp + " 0.0f);");
        AppendLine(std::string("float4 vres = float4(((_pa.x == 0.0f) && (_pb.x ") + cmp +
                   " 0.0f)) ? 0.0f : (_pa.x + 1.0f));");
      } break;
      case ucode::AluVectorOpcode::kKillEq:
      case ucode::AluVectorOpcode::kKillGt:
      case ucode::AluVectorOpcode::kKillGe:
      case ucode::AluVectorOpcode::kKillNe: {
        uses_kill_ = true;
        const char* cmp = instr.vector_opcode == ucode::AluVectorOpcode::kKillEq   ? "=="
                          : instr.vector_opcode == ucode::AluVectorOpcode::kKillGt ? ">"
                          : instr.vector_opcode == ucode::AluVectorOpcode::kKillGe ? ">="
                                                                                   : "!=";
        AppendLine(std::string("bool _k = any(") + op0 + " " + cmp + " " + op1 + ");");
        AppendLine("if (_k) killed = true;");
        AppendLine("float4 vres = float4(_k ? 1.0f : 0.0f);");
      } break;
      case ucode::AluVectorOpcode::kDst:
        AppendLine("float4 _da = " + op0 + ", _db = " + op1 + ";");
        AppendLine("float4 vres = float4(1.0f, xe_mul(_da.y, _db.y), _da.z, _db.w);");
        break;
      case ucode::AluVectorOpcode::kMaxA:
        AppendLine("float4 _ma = " + op0 + ", _mb = " + op1 + ";");
        AppendLine("a0 = int(clamp(floor(_ma.w + 0.5f), -256.0f, 255.0f));");
        AppendLine("float4 vres = xe_max(_ma, _mb);");
        break;
      default:
        EmitTranslationError("Unknown ALU vector opcode in MSLShaderTranslator");
        AppendLine("float4 vres = float4(0.0f);");
        break;
    }
  }

  // 2. Evaluate scalar op into `sres` (reading operands BEFORE vector result is stored!).
  if (run_scalar) {
    std::string sa = instr.scalar_operand_count >= 1 ? FormatOperandComponent(instr.scalar_operands[0], 0) : "0.0f";
    std::string sb = instr.scalar_operand_count >= 1 ? FormatOperandComponent(instr.scalar_operands[0], 1) : "0.0f";
    std::string s1 = instr.scalar_operand_count >= 2 ? FormatOperandComponent(instr.scalar_operands[1], 0) : "0.0f";
    switch (instr.scalar_opcode) {
      case ucode::AluScalarOpcode::kAdds:
        AppendLine("float sres = " + sa + " + " + sb + ";");
        break;
      case ucode::AluScalarOpcode::kAddsPrev:
        AppendLine("float sres = " + sa + " + ps;");
        break;
      case ucode::AluScalarOpcode::kMuls:
        AppendLine("float sres = xe_mul(" + sa + ", " + sb + ");");
        break;
      case ucode::AluScalarOpcode::kMulsPrev:
        AppendLine("float sres = xe_mul(" + sa + ", ps);");
        break;
      case ucode::AluScalarOpcode::kMulsPrev2:
        AppendLine("float _sb2 = " + sb + ";");
        AppendLine("float sres = (ps != -FLT_MAX && isfinite(ps) && isfinite(_sb2) && _sb2 > 0.0f) ? xe_mul(" + sa + ", ps) : -FLT_MAX;");
        break;
      case ucode::AluScalarOpcode::kMaxs:
        AppendLine("float sres = xe_max(" + sa + ", " + sb + ");");
        break;
      case ucode::AluScalarOpcode::kMins:
        AppendLine("float sres = xe_min(" + sa + ", " + sb + ");");
        break;
      case ucode::AluScalarOpcode::kSeqs:
        AppendLine("float sres = (" + sa + " == 0.0f) ? 1.0f : 0.0f;");
        break;
      case ucode::AluScalarOpcode::kSgts:
        AppendLine("float sres = (" + sa + " > 0.0f) ? 1.0f : 0.0f;");
        break;
      case ucode::AluScalarOpcode::kSges:
        AppendLine("float sres = (" + sa + " >= 0.0f) ? 1.0f : 0.0f;");
        break;
      case ucode::AluScalarOpcode::kSnes:
        AppendLine("float sres = (" + sa + " != 0.0f) ? 1.0f : 0.0f;");
        break;
      case ucode::AluScalarOpcode::kFrcs:
        AppendLine("float sres = fract(" + sa + ");");
        break;
      case ucode::AluScalarOpcode::kTruncs:
        AppendLine("float sres = trunc(" + sa + ");");
        break;
      case ucode::AluScalarOpcode::kFloors:
        AppendLine("float sres = floor(" + sa + ");");
        break;
      case ucode::AluScalarOpcode::kExp:
        AppendLine("float sres = exp2(" + sa + ");");
        break;
      case ucode::AluScalarOpcode::kLogc:
        AppendLine("float _lg = log2(abs(" + sa + "));");
        AppendLine("float sres = isinf(_lg) ? -FLT_MAX : _lg;");
        break;
      case ucode::AluScalarOpcode::kLog:
        AppendLine("float sres = log2(abs(" + sa + "));");
        break;
      case ucode::AluScalarOpcode::kRcpc:
        AppendLine("float _rc = 1.0f / (" + sa + ");");
        AppendLine("float sres = clamp(_rc, -FLT_MAX, FLT_MAX);");
        break;
      case ucode::AluScalarOpcode::kRsqc:
        AppendLine("float _rq = rsqrt(abs(" + sa + "));");
        AppendLine("float sres = min(_rq, FLT_MAX);");
        break;
      case ucode::AluScalarOpcode::kRcpf:
        AppendLine("float _rf = 1.0f / (" + sa + ");");
        AppendLine("float sres = isinf(_rf) ? 0.0f : _rf;");
        break;
      case ucode::AluScalarOpcode::kRsqf:
        AppendLine("float _qf = rsqrt(abs(" + sa + "));");
        AppendLine("float sres = isinf(_qf) ? 0.0f : _qf;");
        break;
      case ucode::AluScalarOpcode::kRcp:
        AppendLine("float sres = 1.0f / (" + sa + ");");
        break;
      case ucode::AluScalarOpcode::kRsq:
        AppendLine("float sres = rsqrt(abs(" + sa + "));");
        break;
      case ucode::AluScalarOpcode::kMaxAs:
        AppendLine("float _sa = " + sa + ";");
        AppendLine("a0 = int(clamp(floor(_sa + 0.5f), -256.0f, 255.0f));");
        AppendLine("float sres = xe_max(_sa, " + sb + ");");
        break;
      case ucode::AluScalarOpcode::kMaxAsf:
        AppendLine("float _sa = " + sa + ";");
        AppendLine("a0 = int(clamp(floor(_sa), -256.0f, 255.0f));");
        AppendLine("float sres = xe_max(_sa, " + sb + ");");
        break;
      case ucode::AluScalarOpcode::kSubs:
        AppendLine("float sres = " + sa + " - " + sb + ";");
        break;
      case ucode::AluScalarOpcode::kSubsPrev:
        AppendLine("float sres = " + sa + " - ps;");
        break;
      case ucode::AluScalarOpcode::kSetpEq:
        uses_predication_ = true;
        AppendLine("p0 = (" + sa + " == 0.0f); float sres = p0 ? 0.0f : 1.0f;");
        break;
      case ucode::AluScalarOpcode::kSetpNe:
        uses_predication_ = true;
        AppendLine("p0 = (" + sa + " != 0.0f); float sres = p0 ? 0.0f : 1.0f;");
        break;
      case ucode::AluScalarOpcode::kSetpGt:
        uses_predication_ = true;
        AppendLine("p0 = (" + sa + " > 0.0f); float sres = p0 ? 0.0f : 1.0f;");
        break;
      case ucode::AluScalarOpcode::kSetpGe:
        uses_predication_ = true;
        AppendLine("p0 = (" + sa + " >= 0.0f); float sres = p0 ? 0.0f : 1.0f;");
        break;
      case ucode::AluScalarOpcode::kSetpInv:
        uses_predication_ = true;
        AppendLine("float _si = " + sa + ";");
        AppendLine("p0 = (_si == 1.0f);");
        AppendLine("float sres = (_si == 1.0f) ? 0.0f : ((_si == 0.0f) ? 1.0f : _si);");
        break;
      case ucode::AluScalarOpcode::kSetpPop:
        uses_predication_ = true;
        AppendLine("float _sp = " + sa + " - 1.0f;");
        AppendLine("p0 = (_sp <= 0.0f);");
        AppendLine("float sres = p0 ? 0.0f : _sp;");
        break;
      case ucode::AluScalarOpcode::kSetpClr:
        uses_predication_ = true;
        AppendLine("p0 = false; float sres = FLT_MAX;");
        break;
      case ucode::AluScalarOpcode::kSetpRstr:
        uses_predication_ = true;
        AppendLine("float _sr = " + sa + ";");
        AppendLine("p0 = (_sr == 0.0f); float sres = p0 ? 0.0f : _sr;");
        break;
      case ucode::AluScalarOpcode::kKillsEq:
      case ucode::AluScalarOpcode::kKillsGt:
      case ucode::AluScalarOpcode::kKillsGe:
      case ucode::AluScalarOpcode::kKillsNe:
      case ucode::AluScalarOpcode::kKillsOne: {
        uses_kill_ = true;
        std::string cond;
        if (instr.scalar_opcode == ucode::AluScalarOpcode::kKillsEq) cond = "(" + sa + " == 0.0f)";
        else if (instr.scalar_opcode == ucode::AluScalarOpcode::kKillsGt) cond = "(" + sa + " > 0.0f)";
        else if (instr.scalar_opcode == ucode::AluScalarOpcode::kKillsGe) cond = "(" + sa + " >= 0.0f)";
        else if (instr.scalar_opcode == ucode::AluScalarOpcode::kKillsNe) cond = "(" + sa + " != 0.0f)";
        else cond = "(" + sa + " == 1.0f)";
        AppendLine("bool _ks = " + cond + ";");
        AppendLine("if (_ks) killed = true;");
        AppendLine("float sres = _ks ? 1.0f : 0.0f;");
      } break;
      case ucode::AluScalarOpcode::kSqrt:
        AppendLine("float sres = sqrt(" + sa + ");");
        break;
      case ucode::AluScalarOpcode::kMulsc0:
      case ucode::AluScalarOpcode::kMulsc1:
        AppendLine("float sres = xe_mul(" + sa + ", " + s1 + ");");
        break;
      case ucode::AluScalarOpcode::kAddsc0:
      case ucode::AluScalarOpcode::kAddsc1:
        AppendLine("float sres = " + sa + " + " + s1 + ";");
        break;
      case ucode::AluScalarOpcode::kSubsc0:
      case ucode::AluScalarOpcode::kSubsc1:
        AppendLine("float sres = " + sa + " - " + s1 + ";");
        break;
      case ucode::AluScalarOpcode::kSin:
        AppendLine("float sres = sin(" + sa + ");");
        break;
      case ucode::AluScalarOpcode::kCos:
        AppendLine("float sres = cos(" + sa + ");");
        break;
      default:
        EmitTranslationError("Unknown ALU scalar opcode in MSLShaderTranslator");
        AppendLine("float sres = 0.0f;");
        break;
    }
    AppendLine("ps = sres;");
  }

  // 3. Commit vector and scalar results after both ops have read their inputs.
  if (instr.vector_and_constant_result.GetUsedWriteMask()) {
    EmitStoreResult(instr.vector_and_constant_result, run_vector ? "vres" : "float4(0.0f)", false);
  }
  if (instr.scalar_result.GetUsedWriteMask()) {
    EmitStoreResult(instr.scalar_result, "ps", true);
  }

  --indent_level_;
  AppendLine("}");
}

void MSLShaderTranslator::EmitPreamble(std::string& out) const {
  out += R"MSL(#include <metal_stdlib>
using namespace metal;

struct MSLSystemConstants {
  uint flags;
  uint vertex_index_offset;
  uint vertex_index_min;
  uint vertex_index_max;
  float4 user_clip_planes[6];
  packed_float3 ndc_scale;
  float point_vertex_diameter_min;
  packed_float3 ndc_offset;
  float point_vertex_diameter_max;
  float2 point_constant_diameter;
  float2 point_screen_diameter_to_ndc_radius;
  uint textures_resolution_scaled;
  uint sample_count_log2_0;
  uint sample_count_log2_1;
  float alpha_test_reference;
  uint alpha_to_mask;
  float shader_resolution_scale_x;
  float shader_resolution_scale_y;
  uint vertex_index_endian;
  float4 color_exp_bias;
  float lod_bias[16];
  uint texture_swizzled_signs[8];
  uint texture_exp_adjust[8];
};

struct MSLBoolLoopConstants {
  uint b[8];
  uint l[32];
};

static inline float xe_mul(float a, float b) {
  return (a == 0.0f || b == 0.0f) ? 0.0f : (a * b);
}
static inline float2 xe_mul(float2 a, float2 b) {
  return select(a * b, float2(0.0f), (a == 0.0f) | (b == 0.0f));
}
static inline float3 xe_mul(float3 a, float3 b) {
  return select(a * b, float3(0.0f), (a == 0.0f) | (b == 0.0f));
}
static inline float4 xe_mul(float4 a, float4 b) {
  return select(a * b, float4(0.0f), (a == 0.0f) | (b == 0.0f));
}
static inline float xe_min(float a, float b) { return a < b ? a : b; }
static inline float4 xe_min(float4 a, float4 b) { return select(b, a, a < b); }
static inline float xe_max(float a, float b) { return a >= b ? a : b; }
static inline float4 xe_max(float4 a, float4 b) { return select(b, a, a >= b); }

static inline uint xe_swap_word(uint w, uint endian) {
  if (endian == 2u) {
    return as_type<uint>(as_type<uchar4>(w).wzyx);
  } else if (endian == 1u) {
    return as_type<uint>(as_type<uchar4>(w).yxwz);
  } else if (endian == 3u) {
    return as_type<uint>(as_type<ushort2>(w).yx);
  }
  return w;
}
)MSL";

  if (uses_tfetch_) {
    out += R"MSL(
static inline float xe_pwl_gamma_to_linear(float x) {
  x = saturate(x);
  if (x < (64.0f / 255.0f)) return x * (255.0f / 1023.0f);
  if (x < (96.0f / 255.0f)) return (x - 32.0f / 255.0f) * (510.0f / 1023.0f);
  if (x < (192.0f / 255.0f)) return (x - 64.0f / 255.0f) * (1020.0f / 1023.0f);
  return (x - 128.0f / 255.0f) * (2040.0f / 1023.0f);
}
static inline float xe_apply_tex_sign_ch(float v, uint s) {
  if (s == 2u) return v * 2.0f - 1.0f;
  if (s == 3u) return xe_pwl_gamma_to_linear(v);
  return v;
}
static inline float4 xe_apply_tex_signs(float4 v, uint signs) {
  return float4(xe_apply_tex_sign_ch(v.x, signs & 3u),
                xe_apply_tex_sign_ch(v.y, (signs >> 2u) & 3u),
                xe_apply_tex_sign_ch(v.z, (signs >> 4u) & 3u),
                xe_apply_tex_sign_ch(v.w, (signs >> 6u) & 3u));
}
)MSL";
  }

  if (uses_cube_fetch_) {
    out += R"MSL(
static inline float3 xe_cube_dir(float3 stf) {
  float2 tc = stf.xy * 2.0f - 1.0f;
  uint face = min(uint(floor(stf.z)), 5u);
  switch (face) {
    case 0u: return float3( 1.0f, -tc.y, -tc.x);
    case 1u: return float3(-1.0f, -tc.y,  tc.x);
    case 2u: return float3( tc.x,  1.0f,  tc.y);
    case 3u: return float3( tc.x, -1.0f, -tc.y);
    case 4u: return float3( tc.x, -tc.y,  1.0f);
    default: return float3(-tc.x, -tc.y, -1.0f);
  }
}
)MSL";
  }

  if (uses_cube_) {
    out += R"MSL(
static inline float4 xe_cube(float3 v) {
  float3 av = abs(v);
  if (av.z >= av.x && av.z >= av.y) {
    bool neg = v.z < 0.0f;
    return float4(-v.y, neg ? -v.x : v.x, 2.0f * v.z, neg ? 5.0f : 4.0f);
  } else if (av.y >= av.x) {
    bool neg = v.y < 0.0f;
    return float4(neg ? -v.z : v.z, v.x, 2.0f * v.y, neg ? 3.0f : 2.0f);
  } else {
    bool neg = v.x < 0.0f;
    return float4(-v.y, neg ? v.z : -v.z, 2.0f * v.x, neg ? 1.0f : 0.0f);
  }
}
)MSL";
  }

  if (IsPixelShader()) {
    out += R"MSL(
static inline half xe_pwl_gamma_ch(half x) {
  half scale, bias;
  if (x >= half(128.0f / 1023.0f)) {
    bool hi = x >= half(512.0f / 1023.0f);
    scale = hi ? half(1023.0f / 8.0f) : half(1023.0f / 4.0f);
    bias = hi ? half(128.0f / 255.0f) : half(64.0f / 255.0f);
  } else {
    bool mid = x >= half(64.0f / 1023.0f);
    scale = mid ? half(1023.0f / 2.0f) : half(1023.0f);
    bias = mid ? half(32.0f / 255.0f) : half(0.0f);
  }
  return trunc(x * scale) * half(1.0f / 255.0f) + bias;
}
static inline half3 xe_pwl_gamma(half3 c) {
  c = saturate(c);
  return half3(xe_pwl_gamma_ch(c.x), xe_pwl_gamma_ch(c.y), xe_pwl_gamma_ch(c.z));
}
static inline float xe_depth24_trunc(float d) {
  uint u = as_type<uint>(d);
  if (u < 0x2E800000u) return 0.0f;
  int shift = max(116 - int((u >> 23u) & 0xFFu), 3);
  uint mask = ~((1u << uint(shift)) - 1u);
  return as_type<float>(u & mask) * 0.5f;
}
)MSL";
  }

  // Shared stage interface struct matching interpolator_mask.
  const uint32_t interp_mask = GetInterpolatorMask();
  const auto mod = GetModification();
  const uint32_t centroid_mask = IsPixelShader() ? mod.pixel.interpolators_centroid : 0u;
  out += "\nstruct XeStageIO {\n";
  out += "  float4 position [[position]];\n";
  for (uint32_t i = 0; i < x::kMaxInterpolators; ++i) {
    if (!(interp_mask & (1u << i))) continue;
    out += "  float4 interp_" + std::to_string(i) + " [[user(loc" + std::to_string(i) + ")]]";
    if (IsPixelShader() && (centroid_mask & (1u << i))) {
      out += " [[centroid_perspective]]";
    }
    out += ";\n";
  }
  if (IsVertexShader()) {
    uint32_t clip_cnt = mod.GetVertexClipDistanceCount();
    if (clip_cnt > 0) {
      out += "  float clip_dist [[clip_distance]] [" + std::to_string(clip_cnt) + "];\n";
    }
    if (mod.vertex.output_point_size) {
      out += "  float point_size [[point_size]];\n";
    }
  }
  out += "};\n\n";
}

void MSLShaderTranslator::EmitVertexPrologue(std::string& out) const {
  const uint32_t reg_count = std::max(1u, GetRegisterCount());
  const uint32_t interp_mask = GetInterpolatorMask();

  out += "vertex XeStageIO xe_vs(\n";
  out += "    uint vid [[vertex_id]],\n";
  out += "    constant MSLSystemConstants& sys [[buffer(0)]],\n";
  out += "    constant MSLBoolLoopConstants& bl [[buffer(1)]],\n";
  out += "    constant float4* fc [[buffer(2)]],\n";
  out += "    constant uint* fetches [[buffer(3)]],\n";
  out += "    device const uint* vmem [[buffer(4)]]";
  for (const auto& tb : texture_bindings_) {
    const char* tex_type = tb.dimension == x::FetchOpDimension::k1D            ? "texture1d<float>"
                           : tb.dimension == x::FetchOpDimension::kCube        ? "texturecube<float>"
                           : tb.dimension == x::FetchOpDimension::k3DOrStacked ? "texture3d<float>"
                                                                               : "texture2d<float>";
    out += std::string(",\n    ") + tex_type + " tex_" + std::to_string(tb.bindless_descriptor_index) +
           " [[texture(" + std::to_string(tb.bindless_descriptor_index) + ")]]";
  }
  for (const auto& sb : sampler_bindings_) {
    out += ",\n    sampler samp_" + std::to_string(sb.bindless_descriptor_index) +
           " [[sampler(" + std::to_string(sb.bindless_descriptor_index) + ")]]";
  }
  out += ") {\n";
  if (GetCurrentShader().HasRegisterDynamicAddressing()) {
    out += "  float4 r[" + std::to_string(reg_count) + "];\n";
    out += "  for (uint i = 0u; i < " + std::to_string(reg_count) + "u; ++i) r[i] = float4(0.0f);\n";
  } else {
    for (uint32_t i = 0; i < reg_count; ++i) {
      out += "  float4 r" + std::to_string(i) + " = float4(0.0f);\n";
    }
  }
  out += "  uint vi = xe_swap_word(vid, sys.vertex_index_endian);\n";
  out += "  vi = (vi + sys.vertex_index_offset) & 0x00FFFFFFu;\n";
  out += "  vi = clamp(vi, sys.vertex_index_min, sys.vertex_index_max);\n";
  out += GetCurrentShader().HasRegisterDynamicAddressing() ? "  r[0].x = float(vi);\n"
                                                           : "  r0.x = float(vi);\n";
  out += "  float4 oPos = float4(0.0f);\n";
  out += "  float4 oMisc = float4(-1.0f, 0.0f, 0.0f, 0.0f);\n";
  for (uint32_t i = 0; i < x::kMaxInterpolators; ++i) {
    if (interp_mask & (1u << i)) {
      out += "  float4 oInterp_" + std::to_string(i) + " = float4(0.0f);\n";
    }
  }
  out += "  int a0 = 0, aL = 0;\n";
  out += "  float ps = 0.0f;\n";
  out += "  bool p0 = false;\n";
  out += "  uint vfetch_addr = 0u;\n";
  if (uses_lod_reg_) out += "  float xe_lod = 0.0f;\n";
  if (uses_grad_) out += "  float3 xe_grad_h = float3(0.0f), xe_grad_v = float3(0.0f);\n";
}

void MSLShaderTranslator::EmitVertexEpilogue(std::string& out) const {
  const auto mod = GetModification();
  const uint32_t interp_mask = GetInterpolatorMask();

  out += "  if ((sys.flags & " + std::to_string(kSysFlagWNotReciprocal) +
         "u) == 0u) oPos.w = 1.0f / oPos.w;\n";
  out += "  if ((sys.flags & " + std::to_string(kSysFlagXYDividedByW) +
         "u) != 0u) oPos.xy *= oPos.w;\n";
  out += "  if ((sys.flags & " + std::to_string(kSysFlagZDividedByW) +
         "u) != 0u) oPos.z *= oPos.w;\n";

  out += "  XeStageIO out{};\n";
  uint32_t clip_cnt = mod.GetVertexClipDistanceCount();
  for (uint32_t i = 0; i < clip_cnt; ++i) {
    out += "  out.clip_dist[" + std::to_string(i) + "] = dot(oPos, sys.user_clip_planes[" +
           std::to_string(i) + "]);\n";
  }
  out += "  oPos.xyz = oPos.xyz * float3(sys.ndc_scale) + float3(sys.ndc_offset) * oPos.w;\n";
  if (GetCurrentShader().GetWritesPointSizeEdgeFlagKillVertex() & 0b100u) {
    out += "  if ((as_type<uint>(oMisc.z) & 0x7FFFFFFFu) != 0u) oPos.w = NAN;\n";
  }
  out += "  out.position = oPos;\n";
  for (uint32_t i = 0; i < x::kMaxInterpolators; ++i) {
    if (interp_mask & (1u << i)) {
      out += "  out.interp_" + std::to_string(i) + " = oInterp_" + std::to_string(i) + ";\n";
    }
  }
  if (mod.vertex.output_point_size) {
    out += "  float pt = (oMisc.x >= 0.0f) ? clamp(oMisc.x, sys.point_vertex_diameter_min, "
           "sys.point_vertex_diameter_max) : sys.point_constant_diameter.x;\n";
    out += "  out.point_size = pt * sys.shader_resolution_scale_x;\n";
  }
  out += "  return out;\n}\n";
}

void MSLShaderTranslator::EmitPixelPrologue(std::string& out) const {
  const auto mod = GetModification();
  const uint32_t reg_count = std::max(1u, GetRegisterCount());
  const uint32_t interp_mask = GetInterpolatorMask();
  const uint32_t color_mask = GetCurrentShader().GetWritesColorTargets();
  const bool writes_depth = GetCurrentShader().IsDepthWritten();

  out += "struct XePSOut {\n";
  for (uint32_t i = 0; i < 4; ++i) {
    if (color_mask & (1u << i)) {
      out += "  half4 color" + std::to_string(i) + " [[color(" + std::to_string(i) + ")]];\n";
    }
  }
  if (writes_depth) {
    out += "  float depth [[depth(any)]];\n";
  }
  out += "};\n\n";

  if (mod.pixel.depth_stencil_mode == Modification::DepthStencilMode::kEarlyHint) {
    out += "[[early_fragment_tests]]\n";
  }
  out += "fragment XePSOut xe_ps(\n";
  out += "    XeStageIO in [[stage_in]],\n";
  out += "    bool front_facing [[front_facing]],\n";
  if (mod.pixel.param_gen_enable && mod.pixel.param_gen_point) {
    out += "    float2 point_coord [[point_coord]],\n";
  }
  out += "    constant MSLSystemConstants& sys [[buffer(0)]],\n";
  out += "    constant MSLBoolLoopConstants& bl [[buffer(1)]],\n";
  out += "    constant float4* fc [[buffer(2)]],\n";
  out += "    constant uint* fetches [[buffer(3)]]";
  for (const auto& tb : texture_bindings_) {
    const char* tex_type = tb.dimension == x::FetchOpDimension::k1D            ? "texture1d<float>"
                           : tb.dimension == x::FetchOpDimension::kCube        ? "texturecube<float>"
                           : tb.dimension == x::FetchOpDimension::k3DOrStacked ? "texture3d<float>"
                                                                               : "texture2d<float>";
    out += std::string(",\n    ") + tex_type + " tex_" + std::to_string(tb.bindless_descriptor_index) +
           " [[texture(" + std::to_string(tb.bindless_descriptor_index) + ")]]";
  }
  for (const auto& sb : sampler_bindings_) {
    out += ",\n    sampler samp_" + std::to_string(sb.bindless_descriptor_index) +
           " [[sampler(" + std::to_string(sb.bindless_descriptor_index) + ")]]";
  }
  out += ") {\n";
  const bool dyn_regs = GetCurrentShader().HasRegisterDynamicAddressing();
  if (dyn_regs) {
    out += "  float4 r[" + std::to_string(reg_count) + "];\n";
    for (uint32_t i = 0; i < reg_count; ++i) {
      if (i < x::kMaxInterpolators && (interp_mask & (1u << i))) {
        out += "  r[" + std::to_string(i) + "] = in.interp_" + std::to_string(i) + ";\n";
      } else {
        out += "  r[" + std::to_string(i) + "] = float4(0.0f);\n";
      }
    }
  } else {
    for (uint32_t i = 0; i < reg_count; ++i) {
      if (i < x::kMaxInterpolators && (interp_mask & (1u << i))) {
        out += "  float4 r" + std::to_string(i) + " = in.interp_" + std::to_string(i) + ";\n";
      } else {
        out += "  float4 r" + std::to_string(i) + " = float4(0.0f);\n";
      }
    }
  }
  if (mod.pixel.param_gen_enable && mod.pixel.param_gen_interpolator < reg_count) {
    std::string pgr = dyn_regs
                          ? ("r[" + std::to_string(mod.pixel.param_gen_interpolator) + "]")
                          : ("r" + std::to_string(mod.pixel.param_gen_interpolator));
    out += "  float2 pg_xy = floor(in.position.xy) / float2(sys.shader_resolution_scale_x, sys.shader_resolution_scale_y);\n";
    if (mod.pixel.param_gen_point) {
      out += "  " + pgr + " = float4(abs(pg_xy.x), -abs(pg_xy.y), saturate(point_coord.x), saturate(point_coord.y));\n";
    } else {
      out += "  float pg_x = abs(pg_xy.x);\n";
      out += "  if ((sys.flags & " +
             std::to_string(kSysFlagPrimitivePolygonal) +
             "u) != 0u && !front_facing) pg_x = -pg_x;\n";
      out += "  float pg_z = as_type<float>(((sys.flags >> " +
             std::to_string(kSysFlagPrimitiveLineShift) +
             "u) & 1u) << 31u);\n";
      out += "  " + pgr + " = float4(pg_x, abs(pg_xy.y), pg_z, 0.0f);\n";
    }
  }
  for (uint32_t i = 0; i < 4; ++i) {
    if (color_mask & (1u << i)) {
      out += "  float4 oC" + std::to_string(i) + " = float4(0.0f);\n";
    }
  }
  if (writes_depth) {
    out += "  float oDepth = 0.0f;\n";
  }
  out += "  int a0 = 0, aL = 0;\n";
  out += "  float ps = 0.0f;\n";
  out += "  bool p0 = false;\n";
  out += "  bool killed = false;\n";
  if (uses_lod_reg_) out += "  float xe_lod = 0.0f;\n";
  if (uses_grad_) out += "  float3 xe_grad_h = float3(0.0f), xe_grad_v = float3(0.0f);\n";
}

void MSLShaderTranslator::EmitPixelEpilogue(std::string& out) const {
  const auto mod = GetModification();
  const uint32_t color_mask = GetCurrentShader().GetWritesColorTargets();
  const bool writes_depth = GetCurrentShader().IsDepthWritten();

  if (uses_kill_) {
    out += "  if (killed) discard_fragment();\n";
  }
  if ((color_mask & 1u) &&
      mod.pixel.depth_stencil_mode != Modification::DepthStencilMode::kEarlyHint) {
    out += "  {\n";
    out += "    uint af = (sys.flags >> " +
           std::to_string(kSysFlagAlphaPassIfLessShift) + "u) & 7u;\n";
    out += "    if (af != 7u) {\n";
    out += "      float a = oC0.w, ref = sys.alpha_test_reference;\n";
    out += "      bool pass = (af == 5u) ? (a != ref) : ((((af & 1u) != 0u) && (a < ref)) || "
           "(((af & 2u) != 0u) && (a == ref)) || (((af & 4u) != 0u) && (a > ref)));\n";
    out += "      if (!pass) discard_fragment();\n";
    out += "    }\n";
    out += "  }\n";
  }
  out += "  XePSOut out{};\n";
  for (uint32_t i = 0; i < 4; ++i) {
    if (!(color_mask & (1u << i))) continue;
    std::string ci = "oC" + std::to_string(i);
    out += "  half4 _hc" + std::to_string(i) + " = half4(" + ci + " * sys.color_exp_bias[" +
           std::to_string(i) + "]);\n";
    out += "  if ((sys.flags & " +
           std::to_string(kSysFlagConvertColor0ToGamma << i) +
           "u) != 0u) _hc" + std::to_string(i) + ".rgb = xe_pwl_gamma(_hc" + std::to_string(i) +
           ".rgb);\n";
    out += "  out.color" + std::to_string(i) + " = _hc" + std::to_string(i) + ";\n";
  }
  if (writes_depth) {
    if (mod.pixel.depth_stencil_mode == Modification::DepthStencilMode::kFloat24Truncating) {
      out += "  out.depth = xe_depth24_trunc(oDepth);\n";
    } else {
      out += "  out.depth = ((sys.flags & " +
             std::to_string(kSysFlagDepthFloat24) +
             "u) != 0u) ? (oDepth * 0.5f) : oDepth;\n";
    }
  }
  out += "  return out;\n}\n";
}

std::vector<rex::u8> MSLShaderTranslator::CompleteTranslation() {
  CloseExecConditionals();
  if (uses_switch_cf_) {
    AppendLine("pc = 0xFFFFFFFFu; break;");
    --indent_level_;
    AppendLine("}");
    AppendLine("default: pc = 0xFFFFFFFFu; break;");
    --indent_level_;
    AppendLine("}");
    AppendLine("if (pc == 0xFFFFFFFFu) break;");
    --indent_level_;
    AppendLine("}");
  }

  emitted_source_.clear();
  emitted_source_.reserve(body_.size() + 4096);
  EmitPreamble(emitted_source_);
  if (IsVertexShader()) {
    EmitVertexPrologue(emitted_source_);
    emitted_source_ += body_;
    EmitVertexEpilogue(emitted_source_);
  } else {
    EmitPixelPrologue(emitted_source_);
    emitted_source_ += body_;
    EmitPixelEpilogue(emitted_source_);
  }

  auto& msl_shader = static_cast<MSLShader&>(GetCurrentShader());
  auto& stage = static_cast<MSLShader::MSLTranslation&>(GetCurrentTranslation());
  stage.uses_texture_fetch_words = uses_texture_fetch_words_;
  stage.max_vertex_fetch_slot = max_vertex_fetch_slot_;
  msl_shader.SetTranslatedBindings(texture_bindings_, sampler_bindings_);
  stage.SetMslSource(emitted_source_);

  std::vector<rex::u8> bytes(emitted_source_.size());
  if (!emitted_source_.empty()) {
    std::memcpy(bytes.data(), emitted_source_.data(), emitted_source_.size());
  }
  return bytes;
}

}  // namespace cosmic::metal
