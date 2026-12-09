#pragma once

#include <cstdint>
#include <string>
#include <vector>

#include <rex/xenos/fetch.h>
#include <rex/xenos/state.h>
#include "gpu/xenos/pipeline/shader/shader.h"
#include "gpu/xenos/pipeline/shader/translator.h"

namespace cosmic::metal {

// Bump whenever emitted MSL source layout or semantics change to invalidate
// cached MSL libraries and MTLBinaryArchive pipelines.
inline constexpr uint32_t kMslTranslatorVersion = 4;

inline constexpr uint32_t kMslMaxTextureBindings = 32;
inline constexpr uint32_t kMslMaxSamplerBindings = 16;

// System constant flag bit positions (layout-compatible with Xenos draw state).
enum MslSysFlag : uint32_t {
  kSysFlagSharedMemoryIsUAVShift = 0,
  kSysFlagXYDividedByWShift = 1,
  kSysFlagZDividedByWShift = 2,
  kSysFlagWNotReciprocalShift = 3,
  kSysFlagPrimitivePolygonalShift = 4,
  kSysFlagPrimitiveLineShift = 5,
  kSysFlagDepthFloat24Shift = 6,
  kSysFlagAlphaPassIfLessShift = 7,
  kSysFlagAlphaPassIfEqualShift = 8,
  kSysFlagAlphaPassIfGreaterShift = 9,
  kSysFlagConvertColor0ToGammaShift = 10,
  kSysFlagConvertColor1ToGammaShift = 11,
  kSysFlagConvertColor2ToGammaShift = 12,
  kSysFlagConvertColor3ToGammaShift = 13,

  kSysFlagXYDividedByW = 1u << kSysFlagXYDividedByWShift,
  kSysFlagZDividedByW = 1u << kSysFlagZDividedByWShift,
  kSysFlagWNotReciprocal = 1u << kSysFlagWNotReciprocalShift,
  kSysFlagPrimitivePolygonal = 1u << kSysFlagPrimitivePolygonalShift,
  kSysFlagPrimitiveLine = 1u << kSysFlagPrimitiveLineShift,
  kSysFlagDepthFloat24 = 1u << kSysFlagDepthFloat24Shift,
  kSysFlagConvertColor0ToGamma = 1u << kSysFlagConvertColor0ToGammaShift,
};

struct MslTextureBinding {
  uint32_t bindless_descriptor_index = 0;  // Metal [[texture(N)]] slot index [0..31]
  uint32_t fetch_constant = 0;
  rex::xenos::FetchOpDimension dimension = rex::xenos::FetchOpDimension::k2D;
  bool is_signed = false;
};

struct MslSamplerBinding {
  uint32_t bindless_descriptor_index = 0;  // Metal [[sampler(N)]] slot index [0..15]
  uint32_t fetch_constant = 0;
  rex::xenos::TextureFilter mag_filter = rex::xenos::TextureFilter::kUseFetchConst;
  rex::xenos::TextureFilter min_filter = rex::xenos::TextureFilter::kUseFetchConst;
  rex::xenos::TextureFilter mip_filter = rex::xenos::TextureFilter::kUseFetchConst;
  rex::xenos::AnisoFilter aniso_filter = rex::xenos::AnisoFilter::kUseFetchConst;
};

// Bit-compatible with persisted shader_recipes.bin modification keys.
union MslModification {
  enum class DepthStencilMode : uint32_t {
    kNoModifiers = 0,
    kEarlyHint = 1,
    kFloat24Truncating = 2,
    kFloat24Rounding = 3,
  };

  uint64_t value = 0;
  struct VertexShaderModification {
    uint32_t interpolator_mask : rex::xenos::kMaxInterpolators;
    uint32_t user_clip_plane_count : 3;
    uint32_t user_clip_plane_cull : 1;
    uint32_t vertex_kill_and : 1;
    uint32_t output_point_size : 1;
    uint32_t dynamic_addressable_register_count : 8;
    uint32_t point_ps_ucp_mode : 2;
    rex::gpu::Shader::HostVertexShaderType host_vertex_shader_type
        : rex::gpu::Shader::kHostVertexShaderTypeBitCount;
  } vertex;
  struct PixelShaderModification {
    uint32_t interpolator_mask : rex::xenos::kMaxInterpolators;
    uint32_t interpolators_centroid : rex::xenos::kMaxInterpolators;
    uint32_t param_gen_enable : 1;
    uint32_t param_gen_interpolator : 4;
    uint32_t param_gen_point : 1;
    uint32_t dynamic_addressable_register_count : 8;
    DepthStencilMode depth_stencil_mode : 2;
  } pixel;

  explicit MslModification(uint64_t modification_value = 0) : value(modification_value) {}

  uint32_t GetVertexClipDistanceCount() const {
    return vertex.user_clip_plane_cull ? 0 : vertex.user_clip_plane_count;
  }
  uint32_t GetVertexCullDistanceCount() const {
    return (vertex.user_clip_plane_cull ? vertex.user_clip_plane_count : 0) +
           vertex.vertex_kill_and;
  }
};
static_assert(sizeof(MslModification) == sizeof(uint64_t));

// Compact system constant block bound at [[buffer(0)]] for both VS and PS.
// Must match the MSL struct definition emitted by MSLShaderTranslator.
struct alignas(16) MSLSystemConstants {
  uint32_t flags = 0;
  uint32_t vertex_index_offset = 0;
  uint32_t vertex_index_min = 0;
  uint32_t vertex_index_max = 0;

  float user_clip_planes[6][4] = {};

  float ndc_scale[3] = {1.0f, 1.0f, 1.0f};
  float point_vertex_diameter_min = 0.0f;

  float ndc_offset[3] = {0.0f, 0.0f, 0.0f};
  float point_vertex_diameter_max = 0.0f;

  float point_constant_diameter[2] = {0.0f, 0.0f};
  float point_screen_diameter_to_ndc_radius[2] = {0.0f, 0.0f};

  uint32_t textures_resolution_scaled = 0;
  uint32_t sample_count_log2[2] = {0, 0};
  float alpha_test_reference = 0.0f;

  uint32_t alpha_to_mask = 0;
  float shader_resolution_scale[2] = {1.0f, 1.0f};
  uint32_t vertex_index_endian = 0;

  float color_exp_bias[4] = {1.0f, 1.0f, 1.0f, 1.0f};

  // Indexed by compacted Metal sampler binding index [0..15].
  float lod_bias[kMslMaxSamplerBindings] = {};

  // Post-swizzle TextureSign bytes (1 byte per fetch constant [0..31]).
  uint32_t texture_swizzled_signs[8] = {};
  uint32_t texture_exp_adjust[8] = {};
};
static_assert(sizeof(MSLSystemConstants) == 336, "MSLSystemConstants layout mismatch");

class MSLShader : public rex::gpu::Shader {
 public:
  class MSLTranslation : public Translation {
   public:
    MSLTranslation(MSLShader& shader, uint64_t modification)
        : Translation(shader, modification) {}
    bool uses_texture_fetch_words = false;
    uint32_t max_vertex_fetch_slot = UINT32_MAX;
    const std::string& GetMslSource() const { return msl_source_; }
    void SetMslSource(std::string source) { msl_source_ = std::move(source); }

   private:
    std::string msl_source_;
  };

  MSLShader(rex::xenos::ShaderType shader_type, uint64_t ucode_data_hash,
            const uint32_t* ucode_dwords, size_t ucode_dword_count,
            std::endian ucode_source_endian = std::endian::big);

  // Optional [[stage_in]] fast-path descriptor for native-endian vertex streams.
  struct StageInAttribute {
    uint32_t attr_index = 0;
    uint32_t fetch_constant = 0;
    uint32_t offset_bytes = 0;
    uint32_t stride_bytes = 0;
    rex::xenos::VertexFormat format = rex::xenos::VertexFormat::kUndefined;
    bool is_signed = false;
    bool is_integer = false;
  };
  static bool IsFormatStageInEligible(rex::xenos::VertexFormat fmt) {
    switch (fmt) {
      case rex::xenos::VertexFormat::k_8_8_8_8:
      case rex::xenos::VertexFormat::k_16_16:
      case rex::xenos::VertexFormat::k_16_16_16_16:
      case rex::xenos::VertexFormat::k_16_16_FLOAT:
      case rex::xenos::VertexFormat::k_16_16_16_16_FLOAT:
      case rex::xenos::VertexFormat::k_32_FLOAT:
      case rex::xenos::VertexFormat::k_32_32_FLOAT:
      case rex::xenos::VertexFormat::k_32_32_32_FLOAT:
      case rex::xenos::VertexFormat::k_32_32_32_32_FLOAT:
        return true;
      default:
        return false;
    }
  }
  const std::vector<StageInAttribute>& GetStageInAttributes() const { return stage_in_attributes_; }
  void SetStageInAttributes(std::vector<StageInAttribute> attrs) {
    stage_in_attributes_ = std::move(attrs);
  }

  const std::vector<rex::gpu::Shader::VertexBinding>& GetVertexBindings() const {
    return vertex_bindings_;
  }
  const std::vector<MslTextureBinding>& GetTextureBindingsAfterTranslation() const {
    return translated_texture_bindings_;
  }
  const std::vector<MslSamplerBinding>& GetSamplerBindingsAfterTranslation() const {
    return translated_sampler_bindings_;
  }

  void SetTranslatedBindings(std::vector<MslTextureBinding> textures,
                             std::vector<MslSamplerBinding> samplers) {
    translated_texture_bindings_ = std::move(textures);
    translated_sampler_bindings_ = std::move(samplers);
  }

 protected:
  std::unique_ptr<Translation> CreateTranslationInstance(uint64_t modification) override {
    return std::make_unique<MSLTranslation>(*this, modification);
  }

 private:
  std::vector<StageInAttribute> stage_in_attributes_;
  std::vector<MslTextureBinding> translated_texture_bindings_;
  std::vector<MslSamplerBinding> translated_sampler_bindings_;
};

class MSLShaderTranslator final : public rex::gpu::ShaderTranslator {
 public:
  using Modification = MslModification;

  MSLShaderTranslator();
  ~MSLShaderTranslator() override = default;

  void SetShaderResolutionScale(float scale_x, float scale_y) {
    shader_resolution_scale_x_ = scale_x > 1.0f ? scale_x : 1.0f;
    shader_resolution_scale_y_ = scale_y > 1.0f ? scale_y : 1.0f;
  }

  const std::string& GetLastEmittedSource() const { return emitted_source_; }

 protected:
  void Reset() override;
  rex::u32 GetModificationRegisterCount() const override;
  void StartTranslation() override;
  std::vector<rex::u8> CompleteTranslation() override;

  void ProcessLabel(rex::u32 cf_index) override;
  void ProcessControlFlowNopInstruction(rex::u32 cf_index) override;
  void ProcessControlFlowInstructionBegin(rex::u32 cf_index) override;
  void ProcessControlFlowInstructionEnd(rex::u32 cf_index) override;
  void ProcessExecInstructionBegin(const rex::gpu::ParsedExecInstruction& instr) override;
  void ProcessExecInstructionEnd(const rex::gpu::ParsedExecInstruction& instr) override;
  void ProcessLoopStartInstruction(const rex::gpu::ParsedLoopStartInstruction& instr) override;
  void ProcessLoopEndInstruction(const rex::gpu::ParsedLoopEndInstruction& instr) override;
  void ProcessCallInstruction(const rex::gpu::ParsedCallInstruction& instr) override;
  void ProcessReturnInstruction(const rex::gpu::ParsedReturnInstruction& instr) override;
  void ProcessJumpInstruction(const rex::gpu::ParsedJumpInstruction& instr) override;
  void ProcessAllocInstruction(const rex::gpu::ParsedAllocInstruction& instr,
                               rex::u8 export_em) override;

  void ProcessVertexFetchInstruction(
      const rex::gpu::ParsedVertexFetchInstruction& instr) override;
  void ProcessTextureFetchInstruction(
      const rex::gpu::ParsedTextureFetchInstruction& instr) override;
  void ProcessALUInstruction(const rex::gpu::ParsedALUInstruction& instr,
                             rex::u8 memexport_em_potentially_written_before) override;

 private:
  Modification GetModification() const {
    return Modification(GetCurrentTranslation().GetModification());
  }
  uint32_t GetInterpolatorMask() const {
    auto mod = GetModification();
    return IsVertexShader() ? mod.vertex.interpolator_mask : mod.pixel.interpolator_mask;
  }

  void AnalyzeControlFlow();
  void CloseExecConditionals();
  void UpdateExecConditionals(rex::gpu::ParsedExecInstruction::Type type,
                              uint32_t bool_constant_index, bool condition);
  void UpdateInstructionPredication(bool is_predicated, bool predicate_condition);
  void CloseInstructionPredication();

  std::string FormatOperand(const rex::gpu::InstructionOperand& op, uint32_t component_count = 4);
  std::string FormatOperandComponent(const rex::gpu::InstructionOperand& op, uint32_t comp);
  void EmitStoreResult(const rex::gpu::InstructionResult& res, const std::string& value_expr,
                       bool is_scalar_source);

  uint32_t FindOrAddTextureBinding(uint32_t fetch_constant,
                                   rex::xenos::FetchOpDimension dimension, bool is_signed);
  uint32_t FindOrAddSamplerBinding(uint32_t fetch_constant, rex::xenos::TextureFilter mag_filter,
                                   rex::xenos::TextureFilter min_filter,
                                   rex::xenos::TextureFilter mip_filter,
                                   rex::xenos::AnisoFilter aniso_filter);

  void EmitPreamble(std::string& out) const;
  void EmitVertexPrologue(std::string& out) const;
  void EmitVertexEpilogue(std::string& out) const;
  void EmitPixelPrologue(std::string& out) const;
  void EmitPixelEpilogue(std::string& out) const;

  void AppendLine(const std::string& line);
  bool uses_texture_fetch_words_ = false;
  uint32_t max_vertex_fetch_slot_ = UINT32_MAX;
  std::string Indent() const;

  float shader_resolution_scale_x_ = 1.0f;
  float shader_resolution_scale_y_ = 1.0f;

  bool uses_switch_cf_ = false;
  bool uses_predication_ = false;
  bool uses_vfetch_ = false;
  bool uses_tfetch_ = false;
  bool uses_kill_ = false;
  bool uses_grad_ = false;
  bool uses_lod_reg_ = false;
  bool uses_cube_ = false;
  bool uses_cube_fetch_ = false;

  int indent_level_ = 1;
  bool in_exec_conditional_ = false;
  rex::gpu::ParsedExecInstruction::Type exec_cond_type_ =
      rex::gpu::ParsedExecInstruction::Type::kUnconditional;
  uint32_t exec_cond_bool_ = UINT32_MAX;
  bool exec_cond_val_ = false;
  bool in_instr_pred_ = false;
  bool instr_pred_val_ = false;
  uint32_t current_cf_index_ = 0;

  std::string body_;
  std::string emitted_source_;
  std::vector<MslTextureBinding> texture_bindings_;
  std::vector<MslSamplerBinding> sampler_bindings_;
};

}  // namespace cosmic::metal
