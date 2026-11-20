#pragma once

// Diagnostic-only SM 5.1 rewrite. Keep the original DXBC authoritative and
// separate. The caller owns exact guest shader identity, no-memexport checks,
// and keeping SharedMemoryIsUAV clear. u0 is NOT the shared-memory SRV.
#include <rex/graphics/format/dxbc.h>
#include <thirdparty/dxbc/DXBCChecksum.h>

#include <algorithm>
#include <array>
#include <cstring>
#include <stdexcept>
#include <string>
#include <vector>

namespace fixture {
inline constexpr uint32_t kVertexCaptureCapacity = 4096;
inline constexpr uint32_t kVertexCaptureHeaderBytes = 16;
inline constexpr uint32_t kVertexCaptureRecordBytes = 96;
inline constexpr uint32_t kVertexCaptureBufferBytes =
    kVertexCaptureHeaderBytes + kVertexCaptureCapacity * kVertexCaptureRecordBytes;

namespace vertex_instrument_detail {
namespace d = rex::graphics::dxbc;
using Words = std::vector<uint32_t>;
constexpr uint32_t FourCC(char a, char b, char c, char e) {
  return d::MakeFourCC(a, b, c, e);
}
// Absent from the SDK's Opcode subset. Verified against pinned DXILConv's
// projects/dxilconv/include/D3D12TokenizedProgramFormat.hpp and its four-operand
// ShaderBinary table. All operands use the pinned ReXGlue encoder below.
constexpr d::Opcode kImmAtomicIAdd = static_cast<d::Opcode>(180);
constexpr size_t kMaxContainerBytes = 16 * 1024 * 1024;
inline void Check(bool condition, const char* why) {
  if (!condition) throw std::runtime_error(std::string("vertex instrumentation: ") + why);
}
inline void Range(size_t offset, size_t count, size_t size) {
  Check(offset <= size && count <= size - offset, "out-of-bounds DXBC range");
}
template <class T> inline T Get(const Words& words, size_t byte_offset) {
  Range(byte_offset, sizeof(T), words.size() * 4);
  T value;
  std::memcpy(&value, reinterpret_cast<const uint8_t*>(words.data()) + byte_offset, sizeof(T));
  return value;
}
template <class T> inline void Put(Words& words, size_t byte_offset, const T& value) {
  Range(byte_offset, sizeof(T), words.size() * 4);
  std::memcpy(reinterpret_cast<uint8_t*>(words.data()) + byte_offset, &value, sizeof(T));
}
inline Words ToWords(const std::vector<uint8_t>& bytes) {
  Check(bytes.size() % 4 == 0, "unaligned container");
  Words words(bytes.size() / 4);
  if (!bytes.empty()) std::memcpy(words.data(), bytes.data(), bytes.size());
  return words;
}
struct Chunk { uint32_t tag; Words data; };
inline std::vector<Chunk> ParseContainer(const std::vector<uint8_t>& bytes) {
  Check(bytes.size() >= sizeof(d::ContainerHeader) && bytes.size() <= kMaxContainerBytes,
        "container size outside diagnostic bound");
  auto words = ToWords(bytes);
  const auto h = Get<d::ContainerHeader>(words, 0);
  Check(h.fourcc == d::ContainerHeader::kFourCC && h.version_major == 1 && h.version_minor == 0 &&
        h.size_bytes == bytes.size() && h.blob_count > 0 && h.blob_count <= 16,
        "invalid container header");
  Range(sizeof(h), size_t(h.blob_count) * 4, bytes.size());
  const size_t table_end = sizeof(h) + size_t(h.blob_count) * 4;
  std::vector<std::pair<size_t, size_t>> ranges;
  std::vector<Chunk> chunks;
  bool shader_seen = false;
  for (uint32_t i = 0; i < h.blob_count; ++i) {
    const size_t offset = words[sizeof(h) / 4 + i];
    Check(offset % 4 == 0 && offset >= table_end, "invalid chunk offset");
    const auto bh = Get<d::BlobHeader>(words, offset);
    Check(bh.size_bytes % 4 == 0, "unaligned chunk");
    Range(offset + sizeof(bh), bh.size_bytes, bytes.size());
    const size_t end = offset + sizeof(bh) + bh.size_bytes;
    for (auto [begin, previous_end] : ranges)
      Check(end <= begin || offset >= previous_end, "overlapping chunks");
    ranges.emplace_back(offset, end);
    const uint32_t tag = uint32_t(bh.fourcc);
    Check(tag == FourCC('R','D','E','F') || tag == FourCC('I','S','G','N') ||
          tag == FourCC('O','S','G','N') || tag == FourCC('S','H','E','X') ||
          tag == FourCC('S','H','D','R') || tag == FourCC('S','F','I','0') ||
          tag == FourCC('S','T','A','T'), "unsupported chunk kind");
    for (const auto& previous : chunks) Check(previous.tag != tag, "duplicate chunk");
    if (tag == FourCC('S','H','E','X') || tag == FourCC('S','H','D','R')) {
      Check(!shader_seen, "multiple shader chunks");
      shader_seen = true;
    }
    const size_t first = (offset + sizeof(bh)) / 4;
    chunks.push_back({tag, Words(words.begin() + first, words.begin() + end / 4)});
  }
  Check(shader_seen, "missing shader chunk");
  unsigned int hash[4];
  CalculateDXBCChecksum(reinterpret_cast<unsigned char*>(words.data()),
                        static_cast<unsigned int>(bytes.size()), hash);
  Check(std::memcmp(h.hash, hash, sizeof(hash)) == 0, "invalid checksum");
  return chunks;
}
inline std::vector<uint8_t> MakeContainer(const std::vector<Chunk>& chunks) {
  Words words(sizeof(d::ContainerHeader) / 4 + chunks.size(), 0);
  d::ContainerHeader h{};
  h.InitializeIdentification();
  h.blob_count = uint32_t(chunks.size());
  for (size_t i = 0; i < chunks.size(); ++i) {
    words[sizeof(h) / 4 + i] = uint32_t(words.size() * 4);
    words.push_back(chunks[i].tag);
    words.push_back(uint32_t(chunks[i].data.size() * 4));
    words.insert(words.end(), chunks[i].data.begin(), chunks[i].data.end());
  }
  Check(words.size() * 4 <= kMaxContainerBytes, "instrumented container exceeds bound");
  h.size_bytes = uint32_t(words.size() * 4);
  Put(words, 0, h);
  CalculateDXBCChecksum(reinterpret_cast<unsigned char*>(words.data()), h.size_bytes, h.hash);
  Put(words, 0, h);
  std::vector<uint8_t> bytes(words.size() * 4);
  std::memcpy(bytes.data(), words.data(), bytes.size());
  return bytes;
}
inline std::string StringAt(const Words& words, uint32_t offset, size_t minimum) {
  Check(offset >= minimum && offset < words.size() * 4, "invalid semantic/name pointer");
  const char* first = reinterpret_cast<const char*>(words.data()) + offset;
  const void* end = std::memchr(first, 0, words.size() * 4 - offset);
  Check(end != nullptr, "unterminated semantic/name");
  Check(static_cast<const char*>(end) - first <= 128, "name outside diagnostic bound");
  return std::string(first, static_cast<const char*>(end));
}
inline std::vector<d::SignatureParameter> Signature(const Words& words) {
  const auto h = Get<d::Signature>(words, 0);
  Check(h.parameter_count <= 5 && h.parameter_info_ptr >= sizeof(h) &&
        h.parameter_info_ptr % 4 == 0, "unsupported signature layout");
  Range(h.parameter_info_ptr, size_t(h.parameter_count) * sizeof(d::SignatureParameter),
        words.size() * 4);
  std::vector<d::SignatureParameter> result;
  for (uint32_t i = 0; i < h.parameter_count; ++i) {
    auto p = Get<d::SignatureParameter>(words, h.parameter_info_ptr + i * sizeof(d::SignatureParameter));
    StringAt(words, p.semantic_name_ptr,
             h.parameter_info_ptr + size_t(h.parameter_count) * sizeof(p));
    result.push_back(p);
  }
  return result;
}
// Slot zero is final clip position, slots 1..4 are TEXCOORD0..3.
inline std::array<uint32_t, 5> OutputRegisters(const Words& words) {
  std::array<uint32_t, 5> regs;
  regs.fill(UINT32_MAX);
  for (auto p : Signature(words)) {
    const auto name = StringAt(words, p.semantic_name_ptr, sizeof(d::Signature));
    size_t slot;
    if (name == "SV_Position" && p.system_value == d::Name::kPosition && p.semantic_index == 0)
      slot = 0;
    else {
      Check(name == "TEXCOORD" && p.system_value == d::Name::kUndefined && p.semantic_index < 4,
            "unsupported output semantic");
      slot = 1 + p.semantic_index;
    }
    Check(p.component_type == d::SignatureRegisterComponentType::kFloat32 && p.mask == 15 &&
          (p.never_writes_mask & p.mask) == 0 && p.register_index < 32 && regs[slot] == UINT32_MAX,
          "incomplete or duplicate output signature");
    for (auto reg : regs) Check(reg != p.register_index, "aliased output signature");
    regs[slot] = p.register_index;
  }
  for (size_t slot = 0; slot < 4; ++slot)
    Check(regs[slot] != UINT32_MAX, "missing position or TEXCOORD0..2");
  return regs;
}
inline void InputSignature(const Words& words) {
  const auto sig = Signature(words);
  Check(sig.size() == 1, "expected only host SV_VertexID");
  const auto& p = sig[0];
  Check(StringAt(words, p.semantic_name_ptr, sizeof(d::Signature)) == "SV_VertexID" &&
        p.semantic_index == 0 && p.system_value == d::Name::kVertexID && p.register_index == 0 &&
        p.component_type == d::SignatureRegisterComponentType::kUInt32 && p.mask == 1 &&
        (p.always_reads_mask & ~1u) == 0, "expected raw host SV_VertexID at v0.x");
}
struct Operand {
  size_t token = 0, end = 0;
  d::OperandType type{};
  uint32_t dimensions = 0, mask = 0;
  std::array<uint32_t, 3> index{};
  std::array<uint32_t, 3> representation{};
};
inline Operand ParseOperand(const Words& code, size_t& cursor, size_t end, uint32_t temps,
                            bool declaration = false, unsigned depth = 0) {
  Check(cursor < end && depth <= 3, "truncated or nested operand");
  Operand o;
  o.token = cursor;
  const uint32_t token = code[cursor++];
  o.type = static_cast<d::OperandType>((token >> 12) & 255);
  o.dimensions = (token >> 20) & 3;
  const uint32_t components = token & 3, selection = (token >> 2) & 3;
  Check(components != 3 && (components != 2 || selection <= 2), "invalid component selection");
  o.mask = components == 2 && selection == 0 ? (token >> 4) & 15 : 0;
  if (token & (1u << 31)) {
    Check(cursor < end, "truncated operand extension");
    const uint32_t extension = code[cursor++];
    Check((extension & 63) == uint32_t(d::ExtendedOperandType::kModifier) &&
          (extension & ~uint32_t(1 | (3 << 6))) == 0 && !declaration,
          "unsupported operand extension");
  }
  Check(o.type == d::OperandType::kTemp || o.type == d::OperandType::kInput ||
        o.type == d::OperandType::kOutput || o.type == d::OperandType::kIndexableTemp ||
        o.type == d::OperandType::kImmediate32 || o.type == d::OperandType::kConstantBuffer ||
        o.type == d::OperandType::kResource || o.type == d::OperandType::kNull ||
        o.type == d::OperandType::kUnorderedAccessView,
        ("unsupported operand type " + std::to_string(uint32_t(o.type)) +
         " at word " + std::to_string(o.token)).c_str());
  for (uint32_t i = 0; i < o.dimensions; ++i) {
    const uint32_t r = (token >> (22 + 3 * i)) & 7;
    o.representation[i] = r;
    Check(r == uint32_t(d::Index::Representation::kImmediate32) ||
          r == uint32_t(d::Index::Representation::kRelative) ||
          r == uint32_t(d::Index::Representation::kImmediate32PlusRelative), "unsupported index encoding");
    if (r != uint32_t(d::Index::Representation::kRelative)) {
      Check(cursor < end, "truncated immediate index");
      o.index[i] = code[cursor++];
    }
    if (r != uint32_t(d::Index::Representation::kImmediate32)) {
      Check(!declaration && (o.type == d::OperandType::kConstantBuffer ||
                            o.type == d::OperandType::kIndexableTemp), "unsupported relative indexing");
      const auto relative = ParseOperand(code, cursor, end, temps, false, depth + 1);
      Check(relative.type == d::OperandType::kTemp && relative.dimensions == 1 &&
            relative.representation[0] == 0 && ((code[relative.token] >> 2) & 3) == 2,
            "relative index must select an absolute temp component");
    }
  }
  if (o.type == d::OperandType::kImmediate32) {
    Check(o.dimensions == 0 && (components == 1 || components == 2), "invalid immediate operand");
    const size_t count = components == 1 ? 1 : 4;
    Check(count <= end - cursor, "truncated immediate values");
    cursor += count;
  } else if (o.type == d::OperandType::kNull) {
    Check(o.dimensions == 0 && components == 0, "invalid null operand");
  } else {
    const uint32_t expected = o.type == d::OperandType::kConstantBuffer ? 3 :
        (o.type == d::OperandType::kResource || o.type == d::OperandType::kUnorderedAccessView) ?
            (declaration ? 3 : 2) : o.type == d::OperandType::kIndexableTemp ? 2 : 1;
    Check(o.dimensions == expected, "unsupported operand dimensions");
    if (o.type == d::OperandType::kTemp)
      Check(o.representation[0] == 0 && o.index[0] < temps, "undeclared temp register");
    if (o.type == d::OperandType::kInput)
      Check(o.representation[0] == 0 && o.index[0] == 0 &&
            (declaration ? o.mask == 1 : components == 2 && selection == 2 && ((token >> 4) & 3) == 0),
            "unsupported input access");
    if (o.type == d::OperandType::kOutput)
      Check(o.representation[0] == 0 && components == 2 && selection == 0 && o.mask,
            "unsupported output addressing/mask");
  }
  o.end = cursor;
  return o;
}
struct Instruction {
  size_t begin, end;
  d::Opcode op;
  bool declaration;
  std::vector<Operand> operands;
  uint32_t destinations;
};
inline std::pair<uint32_t, uint32_t> AluShape(d::Opcode op) {
  using O = d::Opcode;
  switch (op) {
    case O::kMov: case O::kExp: case O::kFrc: case O::kFToI: case O::kFToU:
    case O::kIToF: case O::kLog: case O::kNot: case O::kRoundNE: case O::kRoundNI:
    case O::kRoundZ: case O::kRSq: case O::kSqRt: case O::kUToF: case O::kRcp:
    case O::kF32ToF16: case O::kF16ToF32: case O::kFirstBitHi: case O::kFirstBitLo:
    case O::kBFRev: return {1, 1};
    case O::kAdd: case O::kAnd: case O::kDiv: case O::kDP2: case O::kDP3: case O::kDP4:
    case O::kEq: case O::kGE: case O::kIAdd: case O::kIEq: case O::kIGE: case O::kILT:
    case O::kIMax: case O::kIMin: case O::kINE: case O::kIShL: case O::kLT:
    case O::kMin: case O::kMax: case O::kMul: case O::kNE: case O::kOr: case O::kULT:
    case O::kUGE: case O::kUMax: case O::kUMin: case O::kUShR: case O::kXOr:
    case O::kLdRaw: return {1, 2};
    case O::kIMAd: case O::kMAd: case O::kMovC: case O::kUMAd: case O::kUBFE:
    case O::kIBFE: return {1, 3};
    case O::kBFI: return {1, 4};
    case O::kIMul: case O::kUMul: case O::kUDiv: return {2, 2};
    case O::kSinCos: return {2, 1};
    default: throw std::runtime_error("vertex instrumentation: unsupported opcode / store / return");
  }
}
inline std::vector<Instruction> ParseProgram(const Words& code, uint32_t& temps) {
  using O = d::Opcode;
  Check(code.size() >= 3 && code[0] == d::VersionToken(d::ProgramType::kVertexShader, 5, 1) &&
        code[1] == code.size(), "expected bounded SM 5.1 vertex program");
  // Find the temp declaration before decoding register references.
  temps = 0;
  bool temp_seen = false;
  for (size_t at = 2; at < code.size();) {
    const size_t length = d::GetOpcodeTokenInstructionLength(code[at]);
    Check(length && length <= code.size() - at && !(code[at] & (1u << 31)),
          "invalid instruction length/extension");
    if ((code[at] & 2047) == uint32_t(O::kDclTemps)) {
      Check(!temp_seen && length == 2 && code[at + 1] <= 4096 - 9, "invalid temp declaration");
      temp_seen = true;
      temps = code[at + 1];
    }
    at += length;
  }
  std::vector<Instruction> instructions;
  bool body = false;
  for (size_t at = 2; at < code.size();) {
    const size_t end = at + d::GetOpcodeTokenInstructionLength(code[at]);
    const auto op = static_cast<O>(code[at] & 2047);
    Instruction in{at, end, op, false, {}, 0};
    size_t cursor = at + 1;
    uint32_t sources = 0, trailing = 0;
    switch (op) {
      case O::kDclGlobalFlags: in.declaration = true; break;
      case O::kDclTemps: in.declaration = true; trailing = 1; break;
      case O::kDclIndexableTemp: in.declaration = true; trailing = 3; break;
      case O::kDclInputSGV: case O::kDclOutputSIV:
        in.declaration = true; in.destinations = 1; trailing = 1; break;
      case O::kDclOutput: in.declaration = true; in.destinations = 1; break;
      case O::kDclConstantBuffer: in.declaration = true; sources = 1; trailing = 2; break;
      case O::kDclResourceRaw: case O::kDclUnorderedAccessViewRaw:
        in.declaration = true; sources = 1; trailing = 1; break;
      case O::kIf: case O::kSwitch: case O::kCase: sources = 1; break;
      case O::kElse: case O::kEndIf: case O::kLoop: case O::kEndLoop: case O::kEndSwitch:
      case O::kBreak: case O::kContinue: case O::kDefault: case O::kRet: break;
      default: {
        auto shape = AluShape(op); in.destinations = shape.first; sources = shape.second;
      } break;
    }
    Check(!in.declaration || !body, "declaration after executable code");
    if (!in.declaration) body = true;
    uint32_t allowed_controls = 0;
    if (op == O::kDclGlobalFlags) allowed_controls = d::kGlobalFlagRefactoringAllowed |
        d::kGlobalFlagEnableRawAndStructuredBuffers | d::kGlobalFlagSkipOptimization |
        d::kGlobalFlagAllResourcesBound;
    else if (op == O::kDclConstantBuffer) allowed_controls = 1 << 11;
    else if (op == O::kDclUnorderedAccessViewRaw) allowed_controls = d::kUAVFlagGloballyCoherentAccess;
    else if (op == O::kIf) allowed_controls = 1 << 18;
    else if (in.destinations && !in.declaration) allowed_controls = (1 << 13) | (15 << 19);
    Check((code[at] & 0x00FFF800u & ~allowed_controls) == 0, "unsupported instruction controls");
    for (uint32_t i = 0; i < in.destinations + sources; ++i)
      in.operands.push_back(ParseOperand(code, cursor, end, temps, in.declaration));
    Check(trailing <= end - cursor && cursor + trailing == end, "instruction operand length mismatch");
    if (!in.declaration) {
      for (size_t i = 0; i < in.operands.size(); ++i) {
        const auto& o = in.operands[i];
        if (i < in.destinations) {
          Check(o.type == d::OperandType::kTemp || o.type == d::OperandType::kIndexableTemp ||
                o.type == d::OperandType::kNull || o.type == d::OperandType::kOutput,
                "unsupported destination");
          if (o.type != d::OperandType::kNull)
            Check(o.mask && !(code[o.token] & (1u << 31)), "unsupported destination encoding");
          if (o.type == d::OperandType::kOutput) Check(op == O::kMov, "non-MOV output write");
        } else {
          Check(o.type != d::OperandType::kOutput && o.type != d::OperandType::kNull,
                "output/null source");
          const uint32_t source_token = code[o.token];
          Check(o.type == d::OperandType::kImmediate32 ||
                ((source_token & 3) == 2 && (((source_token >> 2) & 3) == 1 ||
                                            ((source_token >> 2) & 3) == 2)),
                "unsupported source component encoding");
          if (o.type == d::OperandType::kResource || o.type == d::OperandType::kUnorderedAccessView)
            Check(op == O::kLdRaw && i == 2, "unexpected resource access");
        }
        if (o.type == d::OperandType::kIndexableTemp) Check(op == O::kMov, "non-MOV indexable temp");
      }
      if (op == O::kLdRaw)
        Check(in.operands[2].type == d::OperandType::kResource ||
              in.operands[2].type == d::OperandType::kUnorderedAccessView, "raw load resource required");
    }
    Check(instructions.size() < 65536, "instruction count exceeds diagnostic bound");
    instructions.push_back(std::move(in));
    at = end;
  }
  Check(body, "missing executable code");
  return instructions;
}
inline void Reflect(Words& words, bool existing_uav) {
  auto h = Get<d::RdefHeader>(words, 0);
  Check(h.shader_model == d::RdefShaderModel::kVertexShader5_1 &&
        h.fourcc == d::RdefHeader::FourCC::k5_1 && h.sizeof_header_bytes == sizeof(h) &&
        h.sizeof_input_bind_bytes == sizeof(d::RdefInputBind) && h.input_bind_count <= 256 &&
        h.input_binds_ptr % 4 == 0 && h.input_binds_ptr >= sizeof(h), "unsupported RDEF layout");
  Range(h.input_binds_ptr, size_t(h.input_bind_count) * sizeof(d::RdefInputBind), words.size() * 4);
  Range(h.cbuffers_ptr, size_t(h.cbuffer_count) * sizeof(d::RdefCbuffer), words.size() * 4);
  std::vector<d::RdefInputBind> bindings;
  bool found = false;
  for (uint32_t i = 0; i < h.input_bind_count; ++i) {
    auto b = Get<d::RdefInputBind>(words, h.input_binds_ptr + i * sizeof(d::RdefInputBind));
    StringAt(words, b.name_ptr, sizeof(h));
    Check(b.type == d::RdefInputType::kCbuffer || b.type == d::RdefInputType::kByteAddress ||
          b.type == d::RdefInputType::kUAVRWByteAddress, "unsupported reflected resource / VS texture");
    if (b.type == d::RdefInputType::kUAVRWByteAddress) {
      Check(existing_uav && !found && b.id == 0 && b.bind_point == 0 && b.bind_point_space == 0 &&
            b.bind_count == 1 && b.dimension == d::RdefDimension::kUAVBuffer,
            "existing reflected UAV conflicts with diagnostic u0");
      found = true;
    } else bindings.push_back(b);
  }
  Check(found == existing_uav, "UAV declaration/reflection mismatch");
  d::RdefInputBind capture{};
  capture.name_ptr = uint32_t(words.size() * 4);
  d::AppendAlignedString(words, "fixture_vertex_capture");
  capture.type = d::RdefInputType::kUAVRWByteAddress;
  capture.return_type = d::ResourceReturnType::kMixed;
  capture.dimension = d::RdefDimension::kUAVBuffer;
  capture.bind_count = 1;
  // Retain all original offsets (including cbuffer variable/type offsets) by
  // appending a relocated binding table, not inserting into the original one.
  auto cb = std::find_if(bindings.begin(), bindings.end(), [](const auto& b) {
    return b.type == d::RdefInputType::kCbuffer;
  });
  bindings.insert(cb, capture);
  h.input_binds_ptr = uint32_t(words.size() * 4);
  h.input_bind_count = uint32_t(bindings.size());
  for (const auto& b : bindings) {
    const size_t offset = words.size() * 4;
    words.resize(words.size() + sizeof(b) / 4);
    Put(words, offset, b);
  }
  Put(words, 0, h);
}
inline void AtomicAppend(Words& code, d::Statistics& stat, uint32_t index) {
  Words operands;
  d::Dest::R(index, 1).Write(operands);
  d::Dest::U(0, 0, 0).Write(operands);
  d::Src::LU(0).Write(operands, true, 1);
  d::Src::LU(1).Write(operands, true, 1);
  code.push_back(d::OpcodeToken(kImmAtomicIAdd, uint32_t(operands.size())));
  code.insert(code.end(), operands.begin(), operands.end());
  ++stat.instruction_count;
  ++stat.c_interlocked_instructions;
}
}  // namespace vertex_instrument_detail

// Throws runtime_error rather than approximating unsupported signatures, output
// writes, return paths or token formats. Buffer initialization is a host contract:
// {count=0, overflow=0, capacity=4096, reserved=0}; allocate at least 393232 bytes.
// Count includes overflow attempts; records are append-ordered, NOT vertex-ID
// ordered. Read only after GPU completion. Never bind this UAV over guest memory.
inline std::vector<uint8_t> InstrumentVertex(const std::vector<uint8_t>& dxbc) {
  namespace v = vertex_instrument_detail;
  namespace d = rex::graphics::dxbc;
  using O = d::Opcode;
  auto chunks = v::ParseContainer(dxbc);
  size_t input = SIZE_MAX, output = SIZE_MAX, shader = SIZE_MAX, reflection = SIZE_MAX;
  size_t statistics = SIZE_MAX, features = SIZE_MAX;
  for (size_t i = 0; i < chunks.size(); ++i) {
    switch (chunks[i].tag) {
      case v::FourCC('I','S','G','N'): input = i; break;
      case v::FourCC('O','S','G','N'): output = i; break;
      case v::FourCC('S','H','D','R'): case v::FourCC('S','H','E','X'): shader = i; break;
      case v::FourCC('R','D','E','F'): reflection = i; break;
      case v::FourCC('S','T','A','T'): statistics = i; break;
      case v::FourCC('S','F','I','0'): features = i; break;
    }
  }
  v::Check(input != SIZE_MAX && output != SIZE_MAX && reflection != SIZE_MAX,
           "missing input/output signature or RDEF");
  v::InputSignature(chunks[input].data);
  const auto regs = v::OutputRegisters(chunks[output].data);
  const auto original = chunks[shader].data;
  uint32_t temps;
  const auto instructions = v::ParseProgram(original, temps);
  const uint32_t metadata = temps + 5, index = temps + 6, predicate = temps + 7, address = temps + 8;
  std::array<uint32_t, 5> declared{}, written{};
  bool input_declared = false, uav_declared = false, globals = false;
  struct Flow {
    O kind; std::array<uint32_t, 5> entry, then_state;
    bool has_else = false, shared_srv_guard = false;
  };
  std::vector<Flow> flow;
  const v::Instruction* previous = nullptr;
  auto slot_for = [&](uint32_t reg) {
    auto it = std::find(regs.begin(), regs.end(), reg);
    v::Check(it != regs.end() && reg != UINT32_MAX, "write/declaration to unsupported output");
    return size_t(it - regs.begin());
  };
  for (const auto& in : instructions) {
    if (in.op == O::kDclGlobalFlags) { v::Check(!globals, "duplicate global flags"); globals = true; }
    if (in.op == O::kDclInputSGV) {
      v::Check(!input_declared && in.operands[0].type == d::OperandType::kInput &&
               original[in.end - 1] == uint32_t(d::Name::kVertexID), "invalid vertex-ID declaration");
      input_declared = true;
    }
    if (in.op == O::kDclOutput || in.op == O::kDclOutputSIV) {
      const auto& dst = in.operands[0];
      v::Check(dst.type == d::OperandType::kOutput, "invalid output declaration");
      const size_t slot = slot_for(dst.index[0]);
      v::Check(!declared[slot] && dst.mask == 15 &&
               (slot == 0 ? in.op == O::kDclOutputSIV &&
                            original[in.end - 1] == uint32_t(d::Name::kPosition) : in.op == O::kDclOutput),
               "incomplete output declaration");
      declared[slot] = 15;
    }
    if (in.op == O::kDclResourceRaw || in.op == O::kDclConstantBuffer ||
        in.op == O::kDclUnorderedAccessViewRaw) {
      const auto& operand = in.operands[0];
      const auto expected = in.op == O::kDclResourceRaw ? d::OperandType::kResource :
          in.op == O::kDclConstantBuffer ? d::OperandType::kConstantBuffer : d::OperandType::kUnorderedAccessView;
      v::Check(operand.type == expected, "invalid resource declaration");
      if (in.op == O::kDclUnorderedAccessViewRaw) {
        v::Check(!uav_declared && operand.index == std::array<uint32_t, 3>{0, 0, 0} &&
                 original[in.end - 1] == 0, "existing UAV conflicts with diagnostic u0");
        uav_declared = true;
      }
    }
    if (in.declaration) continue;
    if (in.op == O::kIf || in.op == O::kLoop || in.op == O::kSwitch) {
      v::Check(flow.size() < 64, "control-flow nesting exceeds bound");
      bool shared_srv_guard = false;
      if (in.op == O::kIf && previous && previous->op == O::kAnd &&
          in.operands[0].type == d::OperandType::kTemp) {
        const uint32_t flag_temp = in.operands[0].index[0];
        v::Words expected;
        d::Statistics unused{}; d::Assembler guard(expected, unused);
        guard.OpAnd(d::Dest::R(flag_temp, 1), d::Src::CB(0, 0, 0, d::Src::kXXXX), d::Src::LU(1));
        guard.OpIf(false, d::Src::R(flag_temp, d::Src::kXXXX));
        shared_srv_guard = expected == v::Words(original.begin() + previous->begin, original.begin() + in.end);
      }
      flow.push_back({in.op, written, {}, false, shared_srv_guard});
    } else if (in.op == O::kElse) {
      v::Check(!flow.empty() && flow.back().kind == O::kIf && !flow.back().has_else, "unmatched else");
      flow.back().then_state = written;
      written = flow.back().entry;
      flow.back().has_else = true;
    } else if (in.op == O::kEndIf || in.op == O::kEndLoop || in.op == O::kEndSwitch) {
      const O expected = in.op == O::kEndIf ? O::kIf : in.op == O::kEndLoop ? O::kLoop : O::kSwitch;
      v::Check(!flow.empty() && flow.back().kind == expected, "unmatched control-flow end");
      const auto f = flow.back(); flow.pop_back();
      // Conservative definite-write analysis: loops and switches may bypass
      // writes. Never zero-fill a missing write to a declared output.
      if (expected == O::kIf)
        for (size_t s = 0; s < 5; ++s) written[s] &= f.has_else ? f.then_state[s] : f.entry[s];
      else written = f.entry;
    } else if (in.op == O::kCase || in.op == O::kDefault) {
      v::Check(!flow.empty() && flow.back().kind == O::kSwitch, "case/default outside switch");
      if (in.op == O::kCase)
        v::Check(in.operands[0].type == d::OperandType::kImmediate32, "non-immediate case");
      else { v::Check(!flow.back().has_else, "duplicate default"); flow.back().has_else = true; }
      written = flow.back().entry;
    } else if (in.op == O::kBreak || in.op == O::kContinue) {
      v::Check(std::any_of(flow.begin(), flow.end(), [&](const auto& f) {
        return f.kind == O::kLoop || (in.op == O::kBreak && f.kind == O::kSwitch);
      }), "break/continue outside enclosing block");
    } else if (in.op == O::kRet) {
      v::Check(flow.empty() && in.end == original.size(), "non-terminal or conditional return");
    }
    if (in.op == O::kLdRaw && in.operands[2].type == d::OperandType::kUnorderedAccessView) {
      const auto& resource = in.operands[2];
      v::Check(uav_declared && resource.index[0] == 0 && resource.index[1] == 0 &&
               !flow.empty() && flow.back().kind == O::kIf && flow.back().has_else &&
               flow.back().shared_srv_guard, "UAV read not guarded by SharedMemoryIsUAV");
    }
    for (uint32_t i = 0; i < in.destinations; ++i)
      if (in.operands[i].type == d::OperandType::kOutput)
        written[slot_for(in.operands[i].index[0])] |= in.operands[i].mask;
    previous = &in;
  }
  v::Check(input_declared && flow.empty() && instructions.back().op == O::kRet, "missing terminal return/input");
  for (size_t s = 0; s < 5; ++s) if (regs[s] != UINT32_MAX)
    v::Check(declared[s] == 15 && written[s] == 15, "output not completely written on every path");

  d::Statistics delta{};
  v::Words code{original[0], 0};
  d::Assembler a(code, delta);
  bool started = false, temps_emitted = false;
  for (const auto& in : instructions) {
    if (!in.declaration && !started) {
      if (!globals) a.OpDclGlobalFlags(0);
      if (!uav_declared) a.OpDclUnorderedAccessViewRaw(0, d::Src::U(d::Src::Dcl, 0, 0, 0));
      if (!temps_emitted) a.OpDclTemps(temps + 9);
      a.OpMov(d::Dest::R(metadata), d::Src::LU(0, 1, 0, 0));
      a.OpMov(d::Dest::R(metadata, 1), d::Src::V1D(0, d::Src::kXXXX));
      if (regs[4] == UINT32_MAX) a.OpMov(d::Dest::R(temps + 4), d::Src::LU(0));
      started = true;
    }
    if (in.op == O::kRet) {
      v::AtomicAppend(code, delta, index);
      a.OpULT(d::Dest::R(predicate, 1), d::Src::R(index, d::Src::kXXXX), d::Src::LU(kVertexCaptureCapacity));
      a.OpIf(true, d::Src::R(predicate, d::Src::kXXXX));
      a.OpUMAd(d::Dest::R(address, 1), d::Src::R(index, d::Src::kXXXX),
               d::Src::LU(kVertexCaptureRecordBytes), d::Src::LU(kVertexCaptureHeaderBytes));
      a.OpStoreRaw(d::Dest::U(0, 0), d::Src::R(address, d::Src::kXXXX), d::Src::R(metadata));
      for (uint32_t s = 0; s < 5; ++s) {
        a.OpIAdd(d::Dest::R(address, 1), d::Src::R(address, d::Src::kXXXX), d::Src::LU(16));
        a.OpStoreRaw(d::Dest::U(0, 0), d::Src::R(address, d::Src::kXXXX), d::Src::R(temps + s));
      }
      a.OpElse();
      a.OpAtomicOr(d::Dest::U(0, 0, 0), d::Src::LU(4), 1, d::Src::LU(1));
      a.OpEndIf();
      // The original terminal return is copied below, not counted twice.
    }
    const size_t copy = code.size();
    code.insert(code.end(), original.begin() + in.begin, original.begin() + in.end);
    if (in.op == O::kDclGlobalFlags) code[copy] &= ~uint32_t(d::kGlobalFlagRefactoringAllowed);
    if (in.op == O::kDclTemps) { code[copy + 1] = temps + 9; temps_emitted = true; }
    if (!in.declaration && in.op == O::kMov && in.operands[0].type == d::OperandType::kOutput) {
      const auto& dst = in.operands[0];
      const size_t shadow = code.size();
      code.insert(code.end(), original.begin() + in.begin, original.begin() + in.end);
      const size_t operand = shadow + dst.token - in.begin;
      code[operand] = (code[operand] & ~(255u << 12)) | (uint32_t(d::OperandType::kTemp) << 12);
      code[operand + 1] = temps + uint32_t(slot_for(dst.index[0]));
      ++delta.instruction_count;
      if (in.operands[1].type == d::OperandType::kIndexableTemp) ++delta.array_instruction_count;
      else ++delta.mov_instruction_count;
    }
  }
  code[1] = uint32_t(code.size());
  chunks[shader].data = std::move(code);
  v::Reflect(chunks[reflection].data, uav_declared);
  if (statistics != SIZE_MAX) {
    v::Check(chunks[statistics].data.size() * 4 == sizeof(d::Statistics), "unsupported STAT size");
    auto stat = v::Get<d::Statistics>(chunks[statistics].data, 0);
    stat.temp_register_count = temps + 9;
    stat.instruction_count += delta.instruction_count;
    stat.mov_instruction_count += delta.mov_instruction_count;
    stat.array_instruction_count += delta.array_instruction_count;
    stat.uint_instruction_count += delta.uint_instruction_count;
    stat.int_instruction_count += delta.int_instruction_count;
    stat.dynamic_flow_control_count += delta.dynamic_flow_control_count;
    stat.static_flow_control_count += delta.static_flow_control_count;
    stat.c_interlocked_instructions += delta.c_interlocked_instructions;
    stat.c_texture_store_instructions += delta.c_texture_store_instructions;
    v::Put(chunks[statistics].data, 0, stat);
  }
  if (features == SIZE_MAX) {
    features = chunks.size();
    chunks.push_back({v::FourCC('S','F','I','0'), v::Words(sizeof(d::ShaderFeatureInfo) / 4, 0)});
  }
  v::Check(chunks[features].data.size() * 4 == sizeof(d::ShaderFeatureInfo), "unsupported SFI0 size");
  chunks[features].data[0] |= d::kShaderFeature0_UAVsAtEveryStage;
  return v::MakeContainer(chunks);
}
}  // namespace fixture
