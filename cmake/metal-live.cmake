# Native Metal DXBC -> DXIL -> Metal AIR shader converter wiring.
# Override COSMICR_MACXENOS, COSMICR_DXILCONV_LIB, or COSMICR_METAL_IRCONVERTER_LIB
# via CMake cache variables if your local checkouts live outside the default paths.
set(COSMICR_MACXENOS "${CMAKE_SOURCE_DIR}/out/research/macXenos" CACHE PATH
    "Path to macXenos checkout providing DXBC->DXIL->Metal wrapper sources and dxilconv")
set(COSMICR_DXILCONV_LIB
    "${COSMICR_MACXENOS}/third_party/DirectXShaderCompiler/build_dxilconv_macos/lib/libdxilconv.dylib"
    CACHE FILEPATH "Path to libdxilconv.dylib")
if(EXISTS "/usr/local/lib/libmetalirconverter.dylib")
    set(_default_msc_lib "/usr/local/lib/libmetalirconverter.dylib")
    set(_default_msc_inc "/usr/local/include")
else()
    set(_default_msc_lib "${COSMICR_MACXENOS}/third_party/metal-shader-converter/lib/libmetalirconverter.dylib")
    set(_default_msc_inc "${COSMICR_MACXENOS}/third_party/metal-shader-converter/include")
endif()
set(COSMICR_METAL_IRCONVERTER_LIB "${_default_msc_lib}" CACHE FILEPATH
    "Path to Apple libmetalirconverter.dylib (install from developer.apple.com/metal/shader-converter)")
set(COSMICR_METAL_IRCONVERTER_INC "${_default_msc_inc}" CACHE PATH
    "Include directory containing metal_irconverter headers")
if(NOT EXISTS "${COSMICR_DXILCONV_LIB}" OR NOT EXISTS "${COSMICR_METAL_IRCONVERTER_LIB}")
    message(FATAL_ERROR
        "Native Metal shader converter libraries not found:\n"
        "  dxilconv:          ${COSMICR_DXILCONV_LIB}\n"
        "  metalirconverter:  ${COSMICR_METAL_IRCONVERTER_LIB}\n"
        "Install Apple Metal Shader Converter (developer.apple.com/metal/shader-converter) "
        "and set -DCOSMICR_MACXENOS=... or override the cache variables above.")
endif()
set(live_dxil "${COSMICR_DXILCONV_LIB}")
set(live_msc "${COSMICR_METAL_IRCONVERTER_LIB}")
add_library(cosmic_metal_shader STATIC src/native_metal_shader.cpp src/native_metal_msl_translator.cpp src/native_metal_logging.cpp
    "${COSMICR_MACXENOS}/src/xenia/gpu/metal/dxbc_to_dxil_converter.cc"
    "${COSMICR_MACXENOS}/src/xenia/gpu/metal/metal_shader_converter.cc")
foreach(part dxbc dxbc_translator dxbc_translator_alu dxbc_translator_fetch dxbc_translator_memexport dxbc_translator_om)
    target_sources(cosmic_metal_shader PRIVATE "${REXSDK_DIR}/src/gpu/xenos/pipeline/shader/${part}.cpp")
endforeach()
target_sources(cosmic_metal_shader PRIVATE "${REXSDK_DIR}/thirdparty/dxbc/DXBCChecksum.cpp")
target_include_directories(cosmic_metal_shader PUBLIC "${REXSDK_DIR}/src"
    PRIVATE "${REXSDK_DIR}" "${COSMICR_MACXENOS}" "${COSMICR_MACXENOS}/src"
    "${COSMICR_MACXENOS}/third_party/DirectXShaderCompiler/projects/dxilconv/include"
    "${COSMICR_MACXENOS}/third_party/fmt/include" "${COSMICR_MACXENOS}/third_party/DirectXShaderCompiler/include"
    "${COSMICR_MACXENOS}/third_party/DirectX-Headers/include" "${COSMICR_MACXENOS}/third_party/DirectX-Headers/include/wsl"
    "${COSMICR_METAL_IRCONVERTER_INC}")
target_link_libraries(cosmic_metal_shader PUBLIC rex::sdk native_x_renderer_sdk PRIVATE xxHash::xxhash "${live_dxil}" "${live_msc}")
target_precompile_headers(cosmic_metal_shader PRIVATE <rex/logging/log_category.h>)
target_compile_features(cosmic_metal_shader PUBLIC cxx_std_23)
target_compile_definitions(cosmic_metal_shader PRIVATE FMT_HEADER_ONLY=1)
target_sources(cosmic_metal_shader PRIVATE src/native_metal_draw.mm src/native_metal_census.mm src/native_metal_deferred_clear.mm)
set_source_files_properties(src/native_metal_draw.mm src/native_metal_census.mm src/native_metal_deferred_clear.mm PROPERTIES COMPILE_OPTIONS "-fobjc-arc" SKIP_PRECOMPILE_HEADERS ON)
target_include_directories(cosmic_metal_shader PRIVATE "${REXSDK_DIR}/thirdparty/inja/third_party/include")
target_link_libraries(cosmic_metal_shader PRIVATE "-framework Metal" "-framework Foundation" "-framework ImageIO" "-framework CoreGraphics")
