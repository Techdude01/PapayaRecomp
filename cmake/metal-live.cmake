# Direct Xenos Microcode -> Native Metal MSL shader pipeline.
# Zero external shader converter dependencies (no libdxilconv / libmetalirconverter).
add_library(cosmic_metal_shader STATIC
    src/native_metal_shader.cpp
    src/native_metal_msl_translator.cpp
    src/native_metal_draw.mm
    src/native_metal_pso_cache.mm
    src/native_metal_upscale_audit.cpp
    src/native_metal_census.mm
    src/native_metal_deferred_clear.mm
    src/native_metal_hd_pack.mm
    src/native_metal_index_decode.cpp
    src/native_metal_tex_upscale.mm)
target_include_directories(cosmic_metal_shader
    PUBLIC "${REXSDK_DIR}/src"
    PRIVATE "${REXSDK_DIR}" "${REXSDK_DIR}/thirdparty/inja/third_party/include")
target_link_libraries(cosmic_metal_shader
    PUBLIC rex::sdk native_x_renderer_sdk
    PRIVATE xxHash::xxhash "-framework Metal" "-framework Foundation" "-framework ImageIO" "-framework CoreGraphics")
target_precompile_headers(cosmic_metal_shader PRIVATE <rex/logging/log_category.h>)
target_compile_features(cosmic_metal_shader PUBLIC cxx_std_23)
set_source_files_properties(
    src/native_metal_draw.mm
    src/native_metal_pso_cache.mm
    src/native_metal_census.mm
    src/native_metal_deferred_clear.mm
    src/native_metal_hd_pack.mm
    src/native_metal_tex_upscale.mm
    PROPERTIES COMPILE_OPTIONS "-fobjc-arc" SKIP_PRECOMPILE_HEADERS ON)
