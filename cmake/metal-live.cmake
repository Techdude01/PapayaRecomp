# Reuse already-built, pinned milestone-1 converter libraries. No fetch/build
# recipes or dependency checkout mutations in the live renderer build.
set(COSMICR_MACXENOS "${CMAKE_SOURCE_DIR}/out/research/macXenos")
execute_process(COMMAND git -C "${COSMICR_MACXENOS}" rev-parse HEAD
    OUTPUT_VARIABLE live_msc_revision OUTPUT_STRIP_TRAILING_WHITESPACE)
if(NOT live_msc_revision STREQUAL "ba46014b86c4184d55a3d7da626ba855e4f4c80d")
    message(FATAL_ERROR "Live MSC requires the already-pinned milestone-1 checkout")
endif()
set(live_dxil "${COSMICR_MACXENOS}/third_party/DirectXShaderCompiler/build_dxilconv_macos/lib/libdxilconv.dylib")
set(live_msc "${COSMICR_MACXENOS}/third_party/metal-shader-converter/lib/libmetalirconverter.dylib")
if(NOT EXISTS "${live_dxil}" OR NOT EXISTS "${live_msc}")
    message(FATAL_ERROR "Existing milestone-1 converter libraries missing; no dependency changes permitted")
endif()
add_library(cosmic_metal_shader STATIC src/native_metal_shader.cpp src/native_metal_logging.cpp
    "${COSMICR_MACXENOS}/src/xenia/gpu/metal/dxbc_to_dxil_converter.cc"
    "${COSMICR_MACXENOS}/src/xenia/gpu/metal/metal_shader_converter.cc")
foreach(part dxbc dxbc_translator dxbc_translator_alu dxbc_translator_fetch dxbc_translator_memexport dxbc_translator_om)
    target_sources(cosmic_metal_shader PRIVATE "${REXSDK_DIR}/src/graphics/pipeline/shader/${part}.cpp")
endforeach()
target_sources(cosmic_metal_shader PRIVATE "${REXSDK_DIR}/thirdparty/dxbc/DXBCChecksum.cpp")
target_include_directories(cosmic_metal_shader PRIVATE "${REXSDK_DIR}" "${COSMICR_MACXENOS}" "${COSMICR_MACXENOS}/src"
    "${COSMICR_MACXENOS}/third_party/DirectXShaderCompiler/projects/dxilconv/include"
    "${COSMICR_MACXENOS}/third_party/fmt/include" "${COSMICR_MACXENOS}/third_party/DirectXShaderCompiler/include"
    "${COSMICR_MACXENOS}/third_party/DirectX-Headers/include" "${COSMICR_MACXENOS}/third_party/DirectX-Headers/include/wsl"
    "${COSMICR_MACXENOS}/third_party/metal-shader-converter/include")
target_link_libraries(cosmic_metal_shader PUBLIC native_x_renderer_sdk PRIVATE xxHash::xxhash "${live_dxil}" "${live_msc}")
target_precompile_headers(cosmic_metal_shader PRIVATE <rex/logging.h>)
target_compile_features(cosmic_metal_shader PUBLIC cxx_std_23)
target_sources(cosmic_metal_shader PRIVATE src/native_metal_draw.mm src/native_metal_census.mm src/native_metal_deferred_clear.mm)
set_source_files_properties(src/native_metal_draw.mm src/native_metal_census.mm src/native_metal_deferred_clear.mm PROPERTIES COMPILE_OPTIONS "-fobjc-arc" SKIP_PRECOMPILE_HEADERS ON)
target_include_directories(cosmic_metal_shader PRIVATE "${REXSDK_DIR}/thirdparty/inja/third_party/include")
target_link_libraries(cosmic_metal_shader PRIVATE "-framework Metal" "-framework Foundation")
