#include "vertex-instrument.h"

#include <functional>
#include <iostream>

namespace v = fixture::vertex_instrument_detail;
namespace d = rex::graphics::dxbc;
using O = d::Opcode;
using Words = std::vector<uint32_t>;

static void Require(bool condition, const char* message) {
  if (!condition) throw std::runtime_error(message);
}
template <class F> static void Reject(F&& f, const char* message) {
  try { f(); } catch (const std::runtime_error&) { return; }
  throw std::runtime_error(message);
}
struct Op { size_t begin, end; O kind; };
// Deliberately independent of the instrumenter's operand/flow validator.
static std::vector<Op> Scan(const Words& code) {
  Require(code.size() >= 2 && code[1] == code.size(), "shader length");
  std::vector<Op> ops;
  for (size_t p = 2; p < code.size();) {
    size_t n = (code[p] >> 24) & 127;
    Require(n && n <= code.size() - p, "instruction length");
    ops.push_back({p, p + n, static_cast<O>(code[p] & 2047)});
    p += n;
  }
  return ops;
}
static Words Slice(const Words& words, Op op) {
  return Words(words.begin() + op.begin, words.begin() + op.end);
}
static Words& Find(std::vector<v::Chunk>& chunks, uint32_t tag) {
  for (auto& c : chunks) if (c.tag == tag) return c.data;
  throw std::runtime_error("test chunk missing");
}
static Words Signature(bool input, bool fourth) {
  const uint32_t count = input ? 1 : fourth ? 5 : 4;
  Words words((sizeof(d::Signature) + count * sizeof(d::SignatureParameter)) / 4, 0);
  d::Signature h{count, sizeof(d::Signature)};
  v::Put(words, 0, h);
  // Non-consecutive, non-ordinal registers ensure OSGN drives the mapping.
  constexpr std::array<uint32_t, 5> regs{7, 2, 4, 1, 9};
  for (uint32_t i = 0; i < count; ++i) {
    d::SignatureParameter p{};
    p.semantic_name_ptr = uint32_t(words.size() * 4);
    if (input) {
      d::AppendAlignedString(words, "SV_VertexID");
      p.system_value = d::Name::kVertexID;
      p.component_type = d::SignatureRegisterComponentType::kUInt32;
      p.mask = p.always_reads_mask = 1;
    } else {
      d::AppendAlignedString(words, i == 0 ? "SV_Position" : "TEXCOORD");
      p.system_value = i == 0 ? d::Name::kPosition : d::Name::kUndefined;
      p.semantic_index = i == 0 ? 0 : i - 1;
      p.component_type = d::SignatureRegisterComponentType::kFloat32;
      p.register_index = regs[i];
      p.mask = 15;
    }
    v::Put(words, sizeof(h) + i * sizeof(p), p);
  }
  return words;
}
static Words Reflection(bool existing_uav) {
  Words words(sizeof(d::RdefHeader) / 4, 0);
  d::RdefHeader h{};
  h.shader_model = d::RdefShaderModel::kVertexShader5_1;
  h.fourcc = d::RdefHeader::FourCC::k5_1;
  h.InitializeSizes();
  h.generator_name_ptr = uint32_t(words.size() * 4);
  d::AppendAlignedString(words, "synthetic ReXGlue assembler VS");
  d::RdefInputBind raw{}, cb{}, uav{};
  raw.name_ptr = uint32_t(words.size() * 4);
  d::AppendAlignedString(words, "xe_shared_memory_srv");
  raw.type = d::RdefInputType::kByteAddress;
  raw.return_type = d::ResourceReturnType::kMixed;
  raw.dimension = d::RdefDimension::kSRVBuffer;
  raw.bind_count = 1;
  cb.name_ptr = uint32_t(words.size() * 4);
  d::AppendAlignedString(words, "synthetic_constants");
  cb.type = d::RdefInputType::kCbuffer;
  cb.bind_count = 1;
  uav.name_ptr = uint32_t(words.size() * 4);
  d::AppendAlignedString(words, "unused_raw_uav");
  uav.type = d::RdefInputType::kUAVRWByteAddress;
  uav.return_type = d::ResourceReturnType::kMixed;
  uav.dimension = d::RdefDimension::kUAVBuffer;
  uav.bind_count = 1;
  h.cbuffers_ptr = uint32_t(words.size() * 4);
  h.cbuffer_count = 1;
  d::RdefCbuffer cbuffer{};
  cbuffer.name_ptr = cb.name_ptr;
  cbuffer.size_vector_aligned_bytes = 16;
  cbuffer.variables_ptr = h.cbuffers_ptr + sizeof(cbuffer);
  size_t at = words.size() * 4;
  words.resize(words.size() + sizeof(cbuffer) / 4);
  v::Put(words, at, cbuffer);
  h.input_binds_ptr = uint32_t(words.size() * 4);
  h.input_bind_count = existing_uav ? 3 : 2;
  std::vector<d::RdefInputBind> bindings{raw};
  if (existing_uav) bindings.push_back(uav);
  bindings.push_back(cb);
  for (auto b : bindings) {
    at = words.size() * 4;
    words.resize(words.size() + sizeof(b) / 4);
    v::Put(words, at, b);
  }
  v::Put(words, 0, h);
  return words;
}
static std::vector<v::Chunk> Shader(bool fourth = false, bool existing_uav = false,
                                    bool conditional = true) {
  Words code{d::VersionToken(d::ProgramType::kVertexShader, 5, 1), 0};
  d::Statistics stat{};
  d::Assembler a(code, stat);
  a.OpDclGlobalFlags(d::kGlobalFlagRefactoringAllowed);
  a.OpDclResourceRaw(d::Src::T(d::Src::Dcl, 0, 0, 0));
  a.OpDclConstantBuffer(d::Src::CB(d::Src::Dcl, 0, 0, 0), 1);
  if (existing_uav) a.OpDclUnorderedAccessViewRaw(0, d::Src::U(d::Src::Dcl, 0, 0, 0));
  a.OpDclInputSGV(d::Dest::V1D(0, 1), d::Name::kVertexID);
  a.OpDclOutputSIV(d::Dest::O(7), d::Name::kPosition);
  a.OpDclOutput(d::Dest::O(2));
  a.OpDclOutput(d::Dest::O(4));
  a.OpDclOutput(d::Dest::O(1));
  if (fourth) a.OpDclOutput(d::Dest::O(9));
  a.OpDclTemps(2);
  a.OpMov(d::Dest::R(0), d::Src::LF(1, 2, 3, 4));
  // This deliberately changes the guest-facing ID. Capture must read v0.x,
  // before this instruction, never r0.x after the base adjustment.
  a.OpIAdd(d::Dest::R(0, 1), d::Src::V1D(0, d::Src::kXXXX), d::Src::LU(123));
  a.OpMov(d::Dest::O(2), d::Src::LF(0));
  a.OpMov(d::Dest::O(4, 3), d::Src::R(0, d::Src::kWWWW));
  a.OpMov(d::Dest::O(4, 12), -d::Src::R(0, d::Src::kYYYY), true);
  a.OpMov(d::Dest::O(1), d::Src::LF(5, 6, 7, 8));
  if (fourth) a.OpMov(d::Dest::O(9), d::Src::LF(9, 10, 11, 12));
  if (conditional) {
    a.OpIf(true, d::Src::V1D(0, d::Src::kXXXX));
    a.OpMov(d::Dest::O(2, 5), d::Src::R(0, d::Src::kWWWW), true);
    a.OpElse();
    a.OpMov(d::Dest::O(2, 10), d::Src::R(0, d::Src::kZZZZ));
    a.OpEndIf();
  }
  a.OpMov(d::Dest::O(7), d::Src::R(0));
  // Synthetic clip-space epilogue adjustment, followed by the final output MOV.
  a.OpMul(d::Dest::R(0, 7), d::Src::R(0), d::Src::LF(0.5f));
  a.OpMov(d::Dest::O(7, 7), d::Src::R(0));
  a.OpRet();
  code[1] = uint32_t(code.size());
  Words stat_words(sizeof(stat) / 4, 0);
  v::Put(stat_words, 0, stat);
  return {{v::FourCC('R','D','E','F'), Reflection(existing_uav)},
          {v::FourCC('I','S','G','N'), Signature(true, false)},
          {v::FourCC('O','S','G','N'), Signature(false, fourth)},
          {v::FourCC('S','H','E','X'), code},
          {v::FourCC('S','F','I','0'), {0, 0}},
          {v::FourCC('S','T','A','T'), stat_words}};
}
static void BeforeRet(Words& code, const std::function<void(d::Assembler&)>& emit) {
  Require(Scan(code).back().kind == O::kRet, "test requires terminal ret");
  code.pop_back();
  d::Statistics unused{};
  d::Assembler a(code, unused);
  emit(a);
  a.OpRet();
  code[1] = uint32_t(code.size());
}
static void TestValid(bool fourth, bool existing_uav, bool conditional) {
  auto source = Shader(fourth, existing_uav, conditional);
  const auto bytes = v::MakeContainer(source);
  const auto saved = bytes;
  auto result = v::ParseContainer(fixture::InstrumentVertex(bytes));
  Require(bytes == saved, "authoritative input mutated");
  Require(Find(source, v::FourCC('I','S','G','N')) == Find(result, v::FourCC('I','S','G','N')) &&
          Find(source, v::FourCC('O','S','G','N')) == Find(result, v::FourCC('O','S','G','N')),
          "signatures must be byte-identical");
  const auto& original = Find(source, v::FourCC('S','H','E','X'));
  const auto& code = Find(result, v::FourCC('S','H','E','X'));
  auto old_ops = Scan(original), ops = Scan(code);
  const std::array<uint32_t, 5> registers{7, 2, 4, 1, 9};
  size_t cursor = 0, output_movs = 0, last_position_shadow = 0, id_capture = SIZE_MAX;
  for (auto old : old_ops) {
    Words expected = Slice(original, old);
    if (old.kind == O::kDclTemps) expected[1] = 11;
    if (old.kind == O::kDclGlobalFlags) expected[0] &= ~uint32_t(d::kGlobalFlagRefactoringAllowed);
    while (cursor < ops.size() && Slice(code, ops[cursor]) != expected) ++cursor;
    Require(cursor < ops.size(), "guest instruction changed or reordered");
    if (old.kind == O::kMov && ((original[old.begin + 1] >> 12) & 255) == uint32_t(d::OperandType::kOutput)) {
      const uint32_t reg = original[old.begin + 2];
      const auto slot = std::find(registers.begin(), registers.end(), reg) - registers.begin();
      auto shadow = expected;
      shadow[1] &= ~(255u << 12);
      shadow[2] = 2 + uint32_t(slot);
      Require(cursor + 1 < ops.size() && Slice(code, ops[cursor + 1]) == shadow,
              "MOV shadow must preserve mask, saturate, source swizzle/modifiers and flow location");
      if (slot == 0) last_position_shadow = ops[cursor + 1].end;
      ++output_movs;
    }
    ++cursor;
  }
  Words expected_id;
  d::Statistics unused{};
  d::Assembler id_a(expected_id, unused);
  id_a.OpMov(d::Dest::R(7, 1), d::Src::V1D(0, d::Src::kXXXX));
  for (auto op : ops) if (Slice(code, op) == expected_id) id_capture = op.begin;
  Require(id_capture != SIZE_MAX, "raw host vertex ID capture missing");
  const auto first_guest = std::find_if(ops.begin(), ops.end(), [&](auto op) {
    return Slice(code, op) == Slice(original, *std::find_if(old_ops.begin(), old_ops.end(),
      [](auto old) { return old.kind == O::kMov; }));
  });
  Require(first_guest != ops.end() && id_capture < first_guest->begin, "ID capture must precede guest code");

  auto atomic = std::find_if(ops.begin(), ops.end(), [](auto op) { return op.kind == v::kImmAtomicIAdd; });
  Require(atomic != ops.end() && atomic->begin >= last_position_shadow, "append must follow final clip epilogue");
  // Independent expected encoding: four operands, returning old count in r8.x.
  Words operands;
  d::Dest::R(8, 1).Write(operands);
  d::Dest::U(0, 0, 0).Write(operands);
  d::Src::LU(0).Write(operands, true, 1);
  d::Src::LU(1).Write(operands, true, 1);
  Words expected_atomic{180u | ((1u + uint32_t(operands.size())) << 24)};
  expected_atomic.insert(expected_atomic.end(), operands.begin(), operands.end());
  Require(Slice(code, *atomic) == expected_atomic, "atomic immediate-return IADD encoding");

  Words expected_tail;
  d::Statistics tail_stat{};
  d::Assembler t(expected_tail, tail_stat);
  t.OpULT(d::Dest::R(9, 1), d::Src::R(8, d::Src::kXXXX), d::Src::LU(4096));
  t.OpIf(true, d::Src::R(9, d::Src::kXXXX));
  t.OpUMAd(d::Dest::R(10, 1), d::Src::R(8, d::Src::kXXXX), d::Src::LU(96), d::Src::LU(16));
  t.OpStoreRaw(d::Dest::U(0, 0), d::Src::R(10, d::Src::kXXXX), d::Src::R(7));
  for (uint32_t slot = 0; slot < 5; ++slot) {
    t.OpIAdd(d::Dest::R(10, 1), d::Src::R(10, d::Src::kXXXX), d::Src::LU(16));
    t.OpStoreRaw(d::Dest::U(0, 0), d::Src::R(10, d::Src::kXXXX), d::Src::R(2 + slot));
  }
  t.OpElse();
  t.OpAtomicOr(d::Dest::U(0, 0, 0), d::Src::LU(4), 1, d::Src::LU(1));
  t.OpEndIf();
  t.OpRet();
  Require(Words(code.begin() + atomic->end, code.end()) == expected_tail,
          "bounded append/store/overflow sequence must be exact");
  Require(16 + uint64_t(4095) * 96 + 96 == fixture::kVertexCaptureBufferBytes &&
          !(4096u < fixture::kVertexCaptureCapacity), "last record/capacity boundary");
  Words metadata_init;
  d::Assembler meta(metadata_init, unused);
  meta.OpMov(d::Dest::R(7), d::Src::LU(0, 1, 0, 0));
  Require(std::any_of(ops.begin(), ops.end(), [&](auto op) { return Slice(code, op) == metadata_init; }),
          "valid and reserved metadata initialization");
  Words zero;
  d::Assembler z(zero, unused);
  z.OpMov(d::Dest::R(6), d::Src::LU(0));
  Require(std::any_of(ops.begin(), ops.end(), [&](auto op) { return Slice(code, op) == zero; }) == !fourth,
          "only absent TEXCOORD3 is zero filled");
  Require(std::count_if(ops.begin(), ops.end(), [](auto op) { return op.kind == O::kDclUnorderedAccessViewRaw; }) == 1,
          "exactly one raw UAV declaration");
  Require(Find(result, v::FourCC('S','F','I','0'))[0] & d::kShaderFeature0_UAVsAtEveryStage,
          "vertex UAV feature flag");
  const auto old_stat = v::Get<d::Statistics>(Find(source, v::FourCC('S','T','A','T')), 0);
  const auto stat = v::Get<d::Statistics>(Find(result, v::FourCC('S','T','A','T')), 0);
  Require(stat.temp_register_count == 11 && stat.c_interlocked_instructions == 2 &&
          stat.c_texture_store_instructions == 6 && stat.dcl_count == old_stat.dcl_count &&
          stat.mov_instruction_count == old_stat.mov_instruction_count + output_movs + 2 + !fourth,
          "STAT diagnostic deltas");
  auto& old_ref = Find(source, v::FourCC('R','D','E','F'));
  auto& ref = Find(result, v::FourCC('R','D','E','F'));
  const auto old_h = v::Get<d::RdefHeader>(old_ref, 0), h = v::Get<d::RdefHeader>(ref, 0);
  Require(h.input_bind_count == 3 && h.cbuffers_ptr == old_h.cbuffers_ptr &&
          v::Get<d::RdefCbuffer>(ref, h.cbuffers_ptr).name_ptr ==
              v::Get<d::RdefCbuffer>(old_ref, old_h.cbuffers_ptr).name_ptr,
          "RDEF cbuffer offsets preserved");
  const auto raw = v::Get<d::RdefInputBind>(ref, h.input_binds_ptr);
  const auto capture = v::Get<d::RdefInputBind>(ref, h.input_binds_ptr + sizeof(raw));
  Require(raw.type == d::RdefInputType::kByteAddress &&
          capture.type == d::RdefInputType::kUAVRWByteAddress && capture.id == 0 &&
          capture.bind_point == 0 && capture.bind_point_space == 0 && capture.bind_count == 1 &&
          v::StringAt(ref, capture.name_ptr, sizeof(h)) == "fixture_vertex_capture", "distinct diagnostic UAV reflection");
}
static void TestRejects() {
  auto valid = Shader();
  auto bad_shader = [&](const std::function<void(Words&)>& edit) {
    auto chunks = valid;
    edit(Find(chunks, v::FourCC('S','H','E','X')));
    Reject([&] { fixture::InstrumentVertex(v::MakeContainer(chunks)); }, "invalid shader accepted");
  };
  bad_shader([](auto& code) { code[1]--; });
  bad_shader([](auto& code) { code[0] = d::VersionToken(d::ProgramType::kPixelShader, 5, 1); });
  bad_shader([](auto& code) { code[0] = d::VersionToken(d::ProgramType::kVertexShader, 5, 0); });
  bad_shader([](auto& code) { code.back() = uint32_t(O::kRet); }); // zero token length
  bad_shader([](auto& code) { code.back() |= 1u << 31; });
  bad_shader([](auto& code) { code.back() = d::OpcodeToken(O::kRet, 1); });
  bad_shader([](auto& code) { code.pop_back(); code[1] = uint32_t(code.size()); });
  bad_shader([](auto& code) { BeforeRet(code, [](auto& a) { a.OpRet(); }); });
  bad_shader([](auto& code) { BeforeRet(code, [](auto& a) { a.OpIf(true, d::Src::LU(1)); a.OpRet(); a.OpEndIf(); }); });
  bad_shader([](auto& code) { BeforeRet(code, [](auto& a) { a.OpRetC(true, d::Src::LU(1)); }); });
  bad_shader([](auto& code) { BeforeRet(code, [](auto& a) { a.OpElse(); }); });
  bad_shader([](auto& code) { BeforeRet(code, [](auto& a) { a.OpEndLoop(); }); });
  bad_shader([](auto& code) { BeforeRet(code, [](auto& a) { a.OpBreak(); }); });
  bad_shader([](auto& code) { BeforeRet(code, [](auto& a) { a.OpContinue(); }); });
  bad_shader([](auto& code) { BeforeRet(code, [](auto& a) { a.OpCall(d::Src::Label(0)); }); });
  bad_shader([](auto& code) { BeforeRet(code, [](auto& a) { a.OpAdd(d::Dest::O(7), d::Src::LF(0), d::Src::LF(1)); }); });
  bad_shader([](auto& code) { BeforeRet(code, [](auto& a) { a.OpMovC(d::Dest::O(7), d::Src::LU(1), d::Src::LF(0), d::Src::LF(1)); }); });
  bad_shader([](auto& code) { BeforeRet(code, [](auto& a) { a.OpMov(d::Dest::O(31), d::Src::LF(0)); }); });
  bad_shader([](auto& code) { BeforeRet(code, [](auto& a) { a.OpMov(d::Dest::O(d::Index(0, 0)), d::Src::LF(0)); }); });
  bad_shader([](auto& code) { BeforeRet(code, [](auto& a) { a.OpMov(d::Dest::R(2), d::Src::LF(0)); }); });
  bad_shader([](auto& code) { BeforeRet(code, [](auto& a) { a.OpStoreRaw(d::Dest::U(0, 0), d::Src::LU(0), d::Src::LU(0)); }); });
  bad_shader([](auto& code) { BeforeRet(code, [](auto& a) { a.OpLdRaw(d::Dest::R(0), d::Src::LU(0), d::Src::U(0, 0)); }); });
  // Remove an unconditional TEXCOORD1 half-write; conditional assignments must
  // not be mistaken for complete output initialization.
  bad_shader([](auto& code) {
    for (auto op : Scan(code)) if (op.kind == O::kMov && code[op.begin + 2] == 4 &&
        ((code[op.begin + 1] >> 12) & 255) == uint32_t(d::OperandType::kOutput)) {
      code.erase(code.begin() + op.begin, code.begin() + op.end); break;
    }
    code[1] = uint32_t(code.size());
  });
  // Output only written inside if (without else) remains incomplete.
  bad_shader([](auto& code) {
    for (auto op : Scan(code)) if (op.kind == O::kMov && code[op.begin + 2] == 1 &&
        ((code[op.begin + 1] >> 12) & 255) == uint32_t(d::OperandType::kOutput)) {
      Words replacement;
      d::Statistics s{}; d::Assembler a(replacement, s);
      a.OpIf(true, d::Src::LU(1)); a.OpMov(d::Dest::O(1), d::Src::LF(0)); a.OpEndIf();
      code.erase(code.begin() + op.begin, code.begin() + op.end);
      code.insert(code.begin() + op.begin, replacement.begin(), replacement.end()); break;
    }
    code[1] = uint32_t(code.size());
  });
  auto bad_chunk = [&](uint32_t tag, const std::function<void(Words&)>& edit) {
    auto chunks = valid; edit(Find(chunks, tag));
    Reject([&] { fixture::InstrumentVertex(v::MakeContainer(chunks)); }, "invalid chunk accepted");
  };
  const auto output = v::FourCC('O','S','G','N');
  bad_chunk(output, [](auto& w) { w[0] = 3; });
  bad_chunk(output, [](auto& w) { w[1] = UINT32_MAX; });
  bad_chunk(output, [](auto& w) { w[2] = UINT32_MAX; });
  bad_chunk(output, [](auto& w) { auto p = v::Get<d::SignatureParameter>(w, 8); p.mask = 7; v::Put(w, 8, p); });
  bad_chunk(output, [](auto& w) { auto p = v::Get<d::SignatureParameter>(w, 8); p.system_value = d::Name::kClipDistance; v::Put(w, 8, p); });
  bad_chunk(output, [](auto& w) { auto p = v::Get<d::SignatureParameter>(w, 32); p.semantic_index = 4; v::Put(w, 32, p); });
  bad_chunk(output, [](auto& w) { auto p = v::Get<d::SignatureParameter>(w, 32); p.register_index = 7; v::Put(w, 32, p); });
  bad_chunk(v::FourCC('I','S','G','N'), [](auto& w) { auto p = v::Get<d::SignatureParameter>(w, 8); p.register_index = 1; v::Put(w, 8, p); });
  bad_chunk(v::FourCC('R','D','E','F'), [](auto& w) { w[3] = UINT32_MAX; });
  bad_chunk(v::FourCC('S','T','A','T'), [](auto& w) { w.pop_back(); });
  auto bytes = v::MakeContainer(valid);
  for (size_t length : {size_t(0), size_t(31), bytes.size() - 1}) {
    auto truncated = bytes; truncated.resize(length);
    Reject([&] { fixture::InstrumentVertex(truncated); }, "truncated container accepted");
  }
  auto bad_container = [&](const std::function<void(Words&)>& edit) {
    auto words = v::ToWords(bytes); edit(words);
    std::vector<uint8_t> bad(words.size() * 4);
    std::memcpy(bad.data(), words.data(), bad.size());
    Reject([&] { fixture::InstrumentVertex(bad); }, "malformed container accepted");
  };
  bad_container([](auto& w) { w[0] = 0; });
  bad_container([](auto& w) { w[6]--; });
  bad_container([](auto& w) { w[7] = UINT32_MAX; });
  bad_container([](auto& w) { w[8] = 4; });
  bad_container([](auto& w) { w[8] = UINT32_MAX; });
  bad_container([](auto& w) { w[9] = w[8]; });
  bad_container([](auto& w) { w[w[8] / 4 + 1] = UINT32_MAX - 3; });
  bad_container([](auto& w) { w[1] ^= 1; });
  auto duplicate = valid; duplicate.push_back(valid[3]);
  Reject([&] { fixture::InstrumentVertex(v::MakeContainer(duplicate)); }, "duplicate SHEX accepted");
  auto dual = valid; dual.push_back({v::FourCC('S','H','D','R'), valid[3].data});
  Reject([&] { fixture::InstrumentVertex(v::MakeContainer(dual)); }, "SHDR plus SHEX accepted");
  auto missing = valid; missing.erase(missing.begin());
  Reject([&] { fixture::InstrumentVertex(v::MakeContainer(missing)); }, "missing reflection accepted");
}
int main() try {
  TestValid(false, false, false);
  TestValid(false, false, true);
  TestValid(true, false, true);
  TestValid(false, true, true);
  // SHDR tokens get the same bounded parsing; absent optional SFI0 is added.
  auto shdr = Shader(); shdr[3].tag = v::FourCC('S','H','D','R'); shdr.erase(shdr.begin() + 4);
  auto result = v::ParseContainer(fixture::InstrumentVertex(v::MakeContainer(shdr)));
  Require(!Find(result, v::FourCC('S','H','D','R')).empty(), "SHDR rewrite missing");
  Require(Find(result, v::FourCC('S','F','I','0'))[0] & d::kShaderFeature0_UAVsAtEveryStage,
          "missing SFI0 was not added");
  auto guarded = Shader(false, true, true);
  BeforeRet(Find(guarded, v::FourCC('S','H','E','X')), [](auto& a) {
    a.OpAnd(d::Dest::R(1, 1), d::Src::CB(0, 0, 0, d::Src::kXXXX), d::Src::LU(1));
    a.OpIf(false, d::Src::R(1, d::Src::kXXXX));
    a.OpLdRaw(d::Dest::R(1), d::Src::LU(0), d::Src::T(0, 0));
    a.OpElse();
    a.OpLdRaw(d::Dest::R(1), d::Src::LU(0), d::Src::U(0, 0));
    a.OpEndIf();
  });
  fixture::InstrumentVertex(v::MakeContainer(guarded));
  auto unguarded = guarded;
  for (auto op : Scan(Find(unguarded, v::FourCC('S','H','E','X'))))
    if (op.kind == O::kAnd) {
      auto& code = Find(unguarded, v::FourCC('S','H','E','X'));
      code[op.end - 1] = 2;
      break;
    }
  Reject([&] { fixture::InstrumentVertex(v::MakeContainer(unguarded)); }, "wrong UAV guard accepted");
  TestRejects();
  std::cout << "vertex diagnostic DXBC contracts passed (no guest/converter/visual claim)\n";
  return 0;
} catch (const std::exception& e) {
  std::cerr << e.what() << '\n';
  return 1;
}
