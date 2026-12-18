# cosmic_destruct - ReXGlue Recompiled Project
#
# Recompiled PPC code is generated into generated/ by the codegen target
# (see the CODEGEN section below); it is never committed.

cmake_minimum_required(VERSION 3.25)
project(cosmic_destruct LANGUAGES CXX)
if(APPLE)
    enable_language(OBJCXX)
endif()

set(CMAKE_CXX_STANDARD 23)
set(CMAKE_CXX_STANDARD_REQUIRED ON)

set(NATIVEX_ROOT "${CMAKE_CURRENT_LIST_DIR}/external/nativex")
# cmake/rexglue.cmake consumes REXSDK_DIR; default it to the pinned submodule so
# a fresh clone configures without extra -D flags.
set(REXSDK_DIR "${CMAKE_CURRENT_LIST_DIR}/external/rexglue-sdk" CACHE PATH
    "Path to the rexglue-sdk source tree")
# The SDK sets REXGLUE_ROOT in its own directory scope; its PostBuild Vulkan
# staging helper runs in our scope and needs it to find MoltenVK_icd.json.
set(REXGLUE_ROOT "${REXSDK_DIR}")

# Game data is user-supplied and gitignored. Fail at configure time with an
# actionable message rather than letting codegen choke on a missing XEX.
set(COSMICR_GAME_DIR "${CMAKE_CURRENT_LIST_DIR}/game" CACHE PATH
    "Folder containing default.xex and the game's asset folders")
if(NOT EXISTS "${COSMICR_GAME_DIR}/default.xex")
    message(FATAL_ERROR
        "Game data not found: ${COSMICR_GAME_DIR}/default.xex\n"
        "You must supply your own copy of the game (none is included).\n"
        "  1. Place the disc contents so that default.xex sits at <root>/game/default.xex\n"
        "     (or pass -DCOSMICR_GAME_DIR=<path>).\n"
        "  2. Run tools/verify-game <root>/game to confirm it is a supported build.\n"
        "See docs/GAME-FILES.md.")
endif()

add_subdirectory("${REXSDK_DIR}" rexglue-sdk)
rexglue_project(cosmic_destruct
    OUTPUT_DIR generated/default
    MANIFEST "${CMAKE_CURRENT_LIST_DIR}/codegen/cosmic_destruct_manifest.toml")

find_package(Python3 COMPONENTS Interpreter REQUIRED)
add_custom_command(TARGET cosmic_destruct_codegen POST_BUILD
    COMMAND ${Python3_EXECUTABLE} "${CMAKE_CURRENT_LIST_DIR}/tools/postprocess_recomp_vmx.py"
            "${CMAKE_CURRENT_LIST_DIR}/generated/default"
    COMMENT "Keeping non-volatile VMX registers in ctx for WMV9/XMV compatibility"
)


# Sources
set(COSMICDESTRUCT_SOURCES
    src/main.cpp
    src/cosmic_destruct_app.cpp
    src/high_fps_fixes.cpp
    src/native_x_renderer_ben10.cpp
)

add_subdirectory("${NATIVEX_ROOT}/NativeXRenderer" "${CMAKE_BINARY_DIR}/native_x_renderer" EXCLUDE_FROM_ALL)
if(APPLE)
    target_sources(Diligent-GraphicsEngineVk-static PRIVATE
        "${NATIVEX_ROOT}/DiligentCore/Graphics/GraphicsEngineVulkan/src/AsyncSubmissionApple.mm")
endif()

if(WIN32)
    add_executable(cosmic_destruct WIN32 ${COSMICDESTRUCT_SOURCES})
else()
    add_executable(cosmic_destruct ${COSMICDESTRUCT_SOURCES})
endif()

rexglue_setup_target(cosmic_destruct)
target_link_libraries(cosmic_destruct PRIVATE native_x_renderer)

option(COSMIC_SHADER_UPLOAD_PROBE "Measure repeated guest shader constants" OFF)
if(COSMIC_SHADER_UPLOAD_PROBE)
    set_property(SOURCE src/native_x_renderer_ben10.cpp APPEND PROPERTY COMPILE_DEFINITIONS COSMIC_SHADER_UPLOAD_PROBE)
endif()

option(COSMIC_INDEXED_REGISTER_PROBE "Compare indexed register emissions against PM4 scans" OFF)
if(COSMIC_INDEXED_REGISTER_PROBE)
    target_sources(cosmic_destruct PRIVATE src/indexed_register_probe.cpp)
    set_property(SOURCE "${NATIVEX_ROOT}/NativeXRenderer/src/state.cpp"
        TARGET_DIRECTORY native_x_renderer APPEND PROPERTY COMPILE_DEFINITIONS NXR_REGISTER_PROBE)
endif()

if(APPLE)
    include(cmake/metal-live.cmake)
    target_sources(cosmic_metal_shader PRIVATE src/native_metal_depth_resolve.mm)
    set_source_files_properties(src/native_metal_depth_resolve.mm PROPERTIES COMPILE_OPTIONS "-fobjc-arc" SKIP_PRECOMPILE_HEADERS ON)
    add_library(cosmic_native_metal STATIC src/d3d9_direct.cpp src/d3d9_oracle.cpp src/native_metal_backend.mm src/native_metal_guest.mm src/native_metal_guest_helpers.mm src/native_metal_oracle.mm src/native_metal_color_ops.mm src/native_metal_present.cpp src/native_metal_classifier.mm src/macos_keyboard_ui.mm)
    target_include_directories(cosmic_native_metal PUBLIC "${CMAKE_CURRENT_SOURCE_DIR}/src")
    target_compile_options(cosmic_native_metal PRIVATE -fobjc-arc)
    target_include_directories(cosmic_native_metal PRIVATE
        "${NATIVEX_ROOT}/NativeXRenderer/src" "${REXSDK_DIR}/thirdparty/inja/third_party/include")
    target_compile_definitions(cosmic_native_metal PRIVATE PLATFORM_MACOS=1)
    target_link_libraries(cosmic_native_metal PRIVATE cosmic_metal_shader native_x_renderer native_x_renderer_sdk
        Diligent-Common Diligent-GraphicsEngineInterface Diligent-PlatformInterface
        "-framework Metal" "-framework MetalFX" "-framework AppKit" "-framework QuartzCore")
    set_target_properties(cosmic_native_metal PROPERTIES OBJCXX_STANDARD 23 OBJCXX_STANDARD_REQUIRED YES)
    target_link_libraries(cosmic_destruct PRIVATE cosmic_native_metal)

    option(COSMIC_ENABLE_THINLTO "Enable ThinLTO + hidden visibility on cosmic_destruct for maximum CPU performance" ON)
    set(COSMIC_PGO_MODE "OFF" CACHE STRING "PGO mode for cosmic_destruct: OFF, GENERATE, or USE")
    set(COSMIC_PGO_PROFILE "" CACHE FILEPATH "Path to merged .profdata when COSMIC_PGO_MODE=USE")
    if(COSMIC_ENABLE_THINLTO AND NOT CMAKE_BUILD_TYPE STREQUAL "Debug")
        foreach(_lto_target IN ITEMS cosmic_destruct cosmic_destruct_recompiled native_x_renderer cosmic_metal_shader cosmic_native_metal)
            if(TARGET ${_lto_target})
                target_compile_options(${_lto_target} PRIVATE -flto=thin -fvisibility=hidden)
            endif()
        endforeach()
        if(TARGET cosmic_destruct_recompiled)
            target_compile_options(cosmic_destruct_recompiled PRIVATE
                -include "${CMAKE_CURRENT_SOURCE_DIR}/src/thinlto_rex_func.h")
        endif()
        target_link_options(cosmic_destruct PRIVATE -flto=thin "-Wl,-cache_path_lto,${CMAKE_BINARY_DIR}/lto-cache")
    endif()
    # Recheck the trained paths on incremental builds, including when the
    # merged profile is replaced at the same path.
    if(COSMIC_PGO_MODE STREQUAL "USE" AND COSMIC_PGO_PROFILE)
        set(_pgo_inputs
            "${CMAKE_CURRENT_SOURCE_DIR}/src/shader_direct_upload.h"
            "${CMAKE_CURRENT_SOURCE_DIR}/src/shader_upload.h"
            "${CMAKE_CURRENT_SOURCE_DIR}/src/native_x_renderer_ben10.cpp"
            "${CMAKE_CURRENT_SOURCE_DIR}/src/native_metal_backend.mm")
        set_property(DIRECTORY APPEND PROPERTY CMAKE_CONFIGURE_DEPENDS
            ${_pgo_inputs} "${COSMIC_PGO_PROFILE}")
        foreach(_input IN LISTS _pgo_inputs)
            if("${_input}" IS_NEWER_THAN "${COSMIC_PGO_PROFILE}")
                message(WARNING
                    "Skipping stale PGO profile ${COSMIC_PGO_PROFILE} for this build. "
                    "Retrain with the current ${_input} and intended runtime flags.")
                set(COSMIC_PGO_MODE "OFF")
                break()
            endif()
        endforeach()
    endif()
    if(COSMIC_PGO_MODE STREQUAL "GENERATE")
        foreach(_pgo_target IN ITEMS cosmic_destruct cosmic_destruct_recompiled native_x_renderer cosmic_metal_shader cosmic_native_metal)
            if(TARGET ${_pgo_target})
                target_compile_options(${_pgo_target} PRIVATE -fprofile-instr-generate)
            endif()
        endforeach()
        target_link_options(cosmic_destruct PRIVATE -fprofile-instr-generate)
    elseif(COSMIC_PGO_MODE STREQUAL "USE" AND COSMIC_PGO_PROFILE)
        foreach(_pgo_target IN ITEMS cosmic_destruct cosmic_destruct_recompiled native_x_renderer cosmic_metal_shader cosmic_native_metal)
            if(TARGET ${_pgo_target})
                target_compile_options(${_pgo_target} PRIVATE "-fprofile-instr-use=${COSMIC_PGO_PROFILE}" -Wno-profile-instr-unprofiled -Wprofile-instr-out-of-date)
            endif()
        endforeach()
        target_link_options(cosmic_destruct PRIVATE "-fprofile-instr-use=${COSMIC_PGO_PROFILE}")
    endif()
    add_executable(native_metal_draw_test EXCLUDE_FROM_ALL tools/native-metal-draw-test.mm)
    target_compile_options(native_metal_draw_test PRIVATE -fobjc-arc)
    target_include_directories(native_metal_draw_test PRIVATE "${CMAKE_CURRENT_SOURCE_DIR}/src" "${REXSDK_DIR}" "${NATIVEX_ROOT}/NativeXRenderer/src" "${REXSDK_DIR}/thirdparty/inja/third_party/include")
    target_link_libraries(native_metal_draw_test PRIVATE cosmic_metal_shader native_x_renderer "-framework Metal")
    set_target_properties(native_metal_draw_test PROPERTIES OBJCXX_STANDARD 23 OBJCXX_STANDARD_REQUIRED YES)
    add_executable(msl_shader_translator_test EXCLUDE_FROM_ALL tools/msl-shader-translator-test.mm)
    target_compile_options(msl_shader_translator_test PRIVATE -fobjc-arc)
    target_include_directories(msl_shader_translator_test PRIVATE "${CMAKE_CURRENT_SOURCE_DIR}/src" "${REXSDK_DIR}" "${NATIVEX_ROOT}/NativeXRenderer/src" "${REXSDK_DIR}/thirdparty/inja/third_party/include")
    target_link_libraries(msl_shader_translator_test PRIVATE cosmic_metal_shader native_x_renderer "-framework Metal")
    set_target_properties(msl_shader_translator_test PROPERTIES OBJCXX_STANDARD 23 OBJCXX_STANDARD_REQUIRED YES)
    add_executable(native_metal_timing_test EXCLUDE_FROM_ALL tools/native-metal-timing-test.cpp)
    target_include_directories(native_metal_timing_test PRIVATE "${CMAKE_CURRENT_SOURCE_DIR}/src")
    target_compile_features(native_metal_timing_test PRIVATE cxx_std_23)
    add_executable(native_metal_edram_test EXCLUDE_FROM_ALL tools/native-metal-edram-test.cpp)
    target_include_directories(native_metal_edram_test PRIVATE "${CMAKE_CURRENT_SOURCE_DIR}/src")
    target_compile_features(native_metal_edram_test PRIVATE cxx_std_23)
    add_executable(native_metal_gpu_census_test EXCLUDE_FROM_ALL tools/native-metal-gpu-census-test.mm)
    target_compile_options(native_metal_gpu_census_test PRIVATE -fobjc-arc)
    target_include_directories(native_metal_gpu_census_test PRIVATE "${CMAKE_CURRENT_SOURCE_DIR}/src" "${NATIVEX_ROOT}/NativeXRenderer/src")
    target_compile_definitions(native_metal_gpu_census_test PRIVATE PLATFORM_MACOS=1)
    target_link_libraries(native_metal_gpu_census_test PRIVATE cosmic_native_metal native_x_renderer
        Diligent-Common Diligent-GraphicsEngineInterface Diligent-PlatformInterface "-framework Metal")
    set_target_properties(native_metal_gpu_census_test PROPERTIES OBJCXX_STANDARD 23 OBJCXX_STANDARD_REQUIRED YES)
    add_executable(native_metal_texture_replay_test EXCLUDE_FROM_ALL tools/native-metal-texture-replay-test.mm)
    target_compile_options(native_metal_texture_replay_test PRIVATE -fobjc-arc)
    target_include_directories(native_metal_texture_replay_test PRIVATE "${CMAKE_CURRENT_SOURCE_DIR}/src" "${REXSDK_DIR}/thirdparty/inja/third_party/include")
    target_link_libraries(native_metal_texture_replay_test PRIVATE cosmic_metal_shader native_x_renderer "-framework Metal")
    set_target_properties(native_metal_texture_replay_test PROPERTIES OBJCXX_STANDARD 23 OBJCXX_STANDARD_REQUIRED YES)
    add_executable(native_metal_scene_coverage_test EXCLUDE_FROM_ALL tools/native-metal-scene-coverage-test.mm)
    target_compile_options(native_metal_scene_coverage_test PRIVATE -fobjc-arc)
    target_include_directories(native_metal_scene_coverage_test PRIVATE "${CMAKE_CURRENT_SOURCE_DIR}/src" "${REXSDK_DIR}/thirdparty/inja/third_party/include")
    target_link_libraries(native_metal_scene_coverage_test PRIVATE cosmic_native_metal native_x_renderer "-framework Metal")
    set_target_properties(native_metal_scene_coverage_test PROPERTIES OBJCXX_STANDARD 23 OBJCXX_STANDARD_REQUIRED YES)
    add_executable(native_metal_index_test EXCLUDE_FROM_ALL tools/native-metal-index-test.mm)
    target_compile_options(native_metal_index_test PRIVATE -fobjc-arc)
    target_include_directories(native_metal_index_test PRIVATE "${CMAKE_CURRENT_SOURCE_DIR}/src" "${REXSDK_DIR}/thirdparty/inja/third_party/include")
    target_link_libraries(native_metal_index_test PRIVATE cosmic_metal_shader native_x_renderer "-framework Metal")
    set_target_properties(native_metal_index_test PROPERTIES OBJCXX_STANDARD 23 OBJCXX_STANDARD_REQUIRED YES)
    add_executable(native_metal_rgba8_guest_test EXCLUDE_FROM_ALL tools/native-metal-rgba8-guest-test.mm)
    target_compile_options(native_metal_rgba8_guest_test PRIVATE -fobjc-arc)
    target_include_directories(native_metal_rgba8_guest_test PRIVATE "${CMAKE_CURRENT_SOURCE_DIR}/src" "${REXSDK_DIR}/thirdparty/inja/third_party/include")
    target_link_libraries(native_metal_rgba8_guest_test PRIVATE cosmic_metal_shader native_x_renderer "-framework Metal")
    set_target_properties(native_metal_rgba8_guest_test PROPERTIES OBJCXX_STANDARD 23 OBJCXX_STANDARD_REQUIRED YES)
    add_executable(native_metal_hd_ui_test EXCLUDE_FROM_ALL tools/native-metal-hd-ui-test.mm)
    target_compile_options(native_metal_hd_ui_test PRIVATE -fobjc-arc)
    target_include_directories(native_metal_hd_ui_test PRIVATE "${CMAKE_CURRENT_SOURCE_DIR}/src" "${REXSDK_DIR}/thirdparty/inja/third_party/include")
    target_link_libraries(native_metal_hd_ui_test PRIVATE cosmic_native_metal cosmic_metal_shader native_x_renderer "-framework Metal")
    set_target_properties(native_metal_hd_ui_test PROPERTIES OBJCXX_STANDARD 23 OBJCXX_STANDARD_REQUIRED YES)
    add_executable(native_metal_state_test EXCLUDE_FROM_ALL tools/native-metal-state-test.mm)
    target_compile_options(native_metal_state_test PRIVATE -fobjc-arc)
    target_include_directories(native_metal_state_test PRIVATE "${CMAKE_CURRENT_SOURCE_DIR}/src" "${REXSDK_DIR}/thirdparty/inja/third_party/include")
    target_link_libraries(native_metal_state_test PRIVATE cosmic_metal_shader native_x_renderer "-framework Metal")
    set_target_properties(native_metal_state_test PROPERTIES OBJCXX_STANDARD 23 OBJCXX_STANDARD_REQUIRED YES)
    add_executable(native_metal_topology_binding_test EXCLUDE_FROM_ALL tools/native-metal-topology-binding-test.mm)
    target_compile_options(native_metal_topology_binding_test PRIVATE -fobjc-arc)
    target_include_directories(native_metal_topology_binding_test PRIVATE "${CMAKE_CURRENT_SOURCE_DIR}/src" "${NATIVEX_ROOT}/NativeXRenderer/src" "${REXSDK_DIR}/thirdparty/inja/third_party/include")
    target_compile_definitions(native_metal_topology_binding_test PRIVATE PLATFORM_MACOS=1)
    target_link_libraries(native_metal_topology_binding_test PRIVATE cosmic_metal_shader cosmic_native_metal native_x_renderer native_x_renderer_sdk
        Diligent-Common Diligent-GraphicsEngineInterface Diligent-PlatformInterface "-framework Metal")
    set_target_properties(native_metal_topology_binding_test PROPERTIES OBJCXX_STANDARD 23 OBJCXX_STANDARD_REQUIRED YES)
    add_executable(native_metal_query_test EXCLUDE_FROM_ALL tools/native-metal-query-test.mm)
    target_compile_options(native_metal_query_test PRIVATE -fobjc-arc)
    target_include_directories(native_metal_query_test PRIVATE "${CMAKE_CURRENT_SOURCE_DIR}/src" "${NATIVEX_ROOT}/NativeXRenderer/src" "${REXSDK_DIR}/thirdparty/inja/third_party/include")
    target_compile_definitions(native_metal_query_test PRIVATE PLATFORM_MACOS=1)
    target_link_libraries(native_metal_query_test PRIVATE cosmic_metal_shader cosmic_native_metal native_x_renderer native_x_renderer_sdk
        Diligent-Common Diligent-GraphicsEngineInterface Diligent-PlatformInterface "-framework Metal")
    set_target_properties(native_metal_query_test PROPERTIES OBJCXX_STANDARD 23 OBJCXX_STANDARD_REQUIRED YES)
    add_executable(native_metal_color_test EXCLUDE_FROM_ALL tools/native-metal-color-test.mm)
    target_compile_options(native_metal_color_test PRIVATE -fobjc-arc)
    target_link_libraries(native_metal_color_test PRIVATE cosmic_native_metal "-framework Metal")
    set_target_properties(native_metal_color_test PROPERTIES OBJCXX_STANDARD 23 OBJCXX_STANDARD_REQUIRED YES)
    add_executable(native_metal_guest_test EXCLUDE_FROM_ALL tools/native-metal-guest-test.mm)
    add_executable(native_metal_draw_replay_test EXCLUDE_FROM_ALL tools/native-metal-draw-replay-test.mm)
    add_executable(native_metal_stencil_test EXCLUDE_FROM_ALL tools/native-metal-stencil-test.mm)
    target_compile_options(native_metal_stencil_test PRIVATE -fobjc-arc)
    target_include_directories(native_metal_stencil_test PRIVATE "${NATIVEX_ROOT}/NativeXRenderer/src" "${REXSDK_DIR}/thirdparty/inja/third_party/include")
    target_compile_definitions(native_metal_stencil_test PRIVATE PLATFORM_MACOS=1)
    target_link_libraries(native_metal_stencil_test PRIVATE cosmic_native_metal native_x_renderer
        Diligent-Common Diligent-GraphicsEngineInterface Diligent-PlatformInterface "-framework Metal")
    set_target_properties(native_metal_stencil_test PROPERTIES OBJCXX_STANDARD 23 OBJCXX_STANDARD_REQUIRED YES)
    target_compile_options(native_metal_draw_replay_test PRIVATE -fobjc-arc)
    target_include_directories(native_metal_draw_replay_test PRIVATE "${NATIVEX_ROOT}/NativeXRenderer/src" "${REXSDK_DIR}/thirdparty/inja/third_party/include")
    target_compile_definitions(native_metal_draw_replay_test PRIVATE PLATFORM_MACOS=1)
    target_link_libraries(native_metal_draw_replay_test PRIVATE cosmic_native_metal native_x_renderer
        Diligent-Common Diligent-GraphicsEngineInterface Diligent-PlatformInterface "-framework Metal")
    set_target_properties(native_metal_draw_replay_test PROPERTIES OBJCXX_STANDARD 23 OBJCXX_STANDARD_REQUIRED YES)
    add_executable(native_metal_present_test EXCLUDE_FROM_ALL tools/native-metal-present-test.cpp)
    target_include_directories(native_metal_present_test PRIVATE "${NATIVEX_ROOT}/NativeXRenderer/src")
    target_compile_definitions(native_metal_present_test PRIVATE PLATFORM_MACOS=1)
    target_link_libraries(native_metal_present_test PRIVATE cosmic_native_metal native_x_renderer
        Diligent-Common Diligent-GraphicsEngineInterface Diligent-PlatformInterface)
    target_include_directories(native_metal_guest_test PRIVATE "${NATIVEX_ROOT}/NativeXRenderer/src")
    target_compile_options(native_metal_guest_test PRIVATE -fobjc-arc)
    target_compile_definitions(native_metal_guest_test PRIVATE PLATFORM_MACOS=1)
    target_link_libraries(native_metal_guest_test PRIVATE cosmic_native_metal native_x_renderer
        Diligent-Common Diligent-GraphicsEngineInterface Diligent-PlatformInterface "-framework Metal")
    set_target_properties(native_metal_guest_test PROPERTIES OBJCXX_STANDARD 23 OBJCXX_STANDARD_REQUIRED YES)
    add_executable(native_metal_backend_test EXCLUDE_FROM_ALL tools/native-metal-backend-test.mm)
    target_compile_options(native_metal_backend_test PRIVATE -fobjc-arc)
    target_link_libraries(native_metal_backend_test PRIVATE cosmic_native_metal rex::sdk "-framework AppKit")
    set_target_properties(native_metal_backend_test PROPERTIES OBJCXX_STANDARD 23 OBJCXX_STANDARD_REQUIRED YES)
    add_executable(native_metal_preflight_test EXCLUDE_FROM_ALL tools/native-metal-preflight-test.mm)
    target_compile_options(native_metal_preflight_test PRIVATE -fobjc-arc)
    target_include_directories(native_metal_preflight_test PRIVATE "${CMAKE_CURRENT_SOURCE_DIR}/src" "${NATIVEX_ROOT}/NativeXRenderer/src" "${REXSDK_DIR}/thirdparty/inja/third_party/include")
    target_compile_definitions(native_metal_preflight_test PRIVATE PLATFORM_MACOS=1)
    target_link_libraries(native_metal_preflight_test PRIVATE cosmic_native_metal native_x_renderer native_x_renderer_sdk
        Diligent-Common Diligent-GraphicsEngineInterface Diligent-PlatformInterface "-framework Metal")
    set_target_properties(native_metal_preflight_test PROPERTIES OBJCXX_STANDARD 23 OBJCXX_STANDARD_REQUIRED YES)
    add_executable(native_metal_multislot_classifier_test EXCLUDE_FROM_ALL tools/native-metal-multislot-classifier-test.mm)
    target_compile_options(native_metal_multislot_classifier_test PRIVATE -fobjc-arc)
    target_include_directories(native_metal_multislot_classifier_test PRIVATE "${CMAKE_CURRENT_SOURCE_DIR}/src" "${NATIVEX_ROOT}/NativeXRenderer/src" "${REXSDK_DIR}/thirdparty/inja/third_party/include")
    target_compile_definitions(native_metal_multislot_classifier_test PRIVATE PLATFORM_MACOS=1)
    target_link_libraries(native_metal_multislot_classifier_test PRIVATE cosmic_native_metal native_x_renderer native_x_renderer_sdk
        Diligent-Common Diligent-GraphicsEngineInterface Diligent-PlatformInterface "-framework Metal")
    set_target_properties(native_metal_multislot_classifier_test PROPERTIES OBJCXX_STANDARD 23 OBJCXX_STANDARD_REQUIRED YES)
    add_executable(native_metal_write_watch_test EXCLUDE_FROM_ALL tools/native-metal-write-watch-test.mm)
    target_compile_options(native_metal_write_watch_test PRIVATE -fobjc-arc)
    target_include_directories(native_metal_write_watch_test PRIVATE "${CMAKE_CURRENT_SOURCE_DIR}/src" "${NATIVEX_ROOT}/NativeXRenderer/src" "${REXSDK_DIR}/thirdparty/inja/third_party/include")
    target_compile_definitions(native_metal_write_watch_test PRIVATE PLATFORM_MACOS=1)
    target_link_libraries(native_metal_write_watch_test PRIVATE cosmic_native_metal cosmic_metal_shader native_x_renderer native_x_renderer_sdk
        Diligent-Common Diligent-GraphicsEngineInterface Diligent-PlatformInterface "-framework Metal")
    set_target_properties(native_metal_write_watch_test PROPERTIES OBJCXX_STANDARD 23 OBJCXX_STANDARD_REQUIRED YES)
    add_executable(native_metal_resolve_sampling_test EXCLUDE_FROM_ALL tools/native-metal-resolve-sampling-test.mm)
    target_compile_options(native_metal_resolve_sampling_test PRIVATE -fobjc-arc)
    target_include_directories(native_metal_resolve_sampling_test PRIVATE "${CMAKE_CURRENT_SOURCE_DIR}/src" "${NATIVEX_ROOT}/NativeXRenderer/src" "${REXSDK_DIR}/thirdparty/inja/third_party/include")
    target_compile_definitions(native_metal_resolve_sampling_test PRIVATE PLATFORM_MACOS=1)
    target_link_libraries(native_metal_resolve_sampling_test PRIVATE cosmic_native_metal cosmic_metal_shader native_x_renderer native_x_renderer_sdk
        Diligent-Common Diligent-GraphicsEngineInterface Diligent-PlatformInterface "-framework Metal")
    set_target_properties(native_metal_resolve_sampling_test PROPERTIES OBJCXX_STANDARD 23 OBJCXX_STANDARD_REQUIRED YES)
    add_executable(native_metal_depth_texture_test EXCLUDE_FROM_ALL tools/native-metal-depth-texture-test.mm)
    target_compile_options(native_metal_depth_texture_test PRIVATE -fobjc-arc)
    target_include_directories(native_metal_depth_texture_test PRIVATE "${CMAKE_CURRENT_SOURCE_DIR}/src" "${NATIVEX_ROOT}/NativeXRenderer/src" "${REXSDK_DIR}/thirdparty/inja/third_party/include")
    target_compile_definitions(native_metal_depth_texture_test PRIVATE PLATFORM_MACOS=1)
    target_link_libraries(native_metal_depth_texture_test PRIVATE cosmic_native_metal cosmic_metal_shader native_x_renderer native_x_renderer_sdk
        Diligent-Common Diligent-GraphicsEngineInterface Diligent-PlatformInterface "-framework Metal")
    set_target_properties(native_metal_depth_texture_test PROPERTIES OBJCXX_STANDARD 23 OBJCXX_STANDARD_REQUIRED YES)
    add_executable(native_metal_partial_clear_depth_test EXCLUDE_FROM_ALL tools/native-metal-partial-clear-depth-test.mm)
    target_compile_options(native_metal_partial_clear_depth_test PRIVATE -fobjc-arc)
    target_include_directories(native_metal_partial_clear_depth_test PRIVATE "${CMAKE_CURRENT_SOURCE_DIR}/src" "${NATIVEX_ROOT}/NativeXRenderer/src" "${REXSDK_DIR}/thirdparty/inja/third_party/include")
    target_compile_definitions(native_metal_partial_clear_depth_test PRIVATE PLATFORM_MACOS=1)
    target_link_libraries(native_metal_partial_clear_depth_test PRIVATE cosmic_native_metal cosmic_metal_shader native_x_renderer native_x_renderer_sdk
        Diligent-Common Diligent-GraphicsEngineInterface Diligent-PlatformInterface "-framework Metal")
    set_target_properties(native_metal_partial_clear_depth_test PROPERTIES OBJCXX_STANDARD 23 OBJCXX_STANDARD_REQUIRED YES)
    add_executable(native_metal_title_background_test EXCLUDE_FROM_ALL tools/native-metal-title-background-test.mm)
    target_compile_options(native_metal_title_background_test PRIVATE -fobjc-arc)
    target_include_directories(native_metal_title_background_test PRIVATE "${CMAKE_CURRENT_SOURCE_DIR}/src" "${NATIVEX_ROOT}/NativeXRenderer/src" "${REXSDK_DIR}/thirdparty/inja/third_party/include")
    target_compile_definitions(native_metal_title_background_test PRIVATE PLATFORM_MACOS=1)
    target_link_libraries(native_metal_title_background_test PRIVATE cosmic_native_metal cosmic_metal_shader native_x_renderer native_x_renderer_sdk
        Diligent-Common Diligent-GraphicsEngineInterface Diligent-PlatformInterface "-framework Metal")
    set_target_properties(native_metal_title_background_test PROPERTIES OBJCXX_STANDARD 23 OBJCXX_STANDARD_REQUIRED YES)
endif()
target_include_directories(cosmic_destruct PRIVATE
    "${NATIVEX_ROOT}/NativeXRenderer/src"
    "${REXSDK_DIR}/thirdparty/inja/third_party/include")

# Product preferences are independent of UI/runtime lifetimes. No integration
# side effects until the launcher/in-game panel explicitly constructs a store.
add_library(cosmic_settings STATIC src/product_settings.cpp)
target_include_directories(cosmic_settings PUBLIC "${CMAKE_CURRENT_LIST_DIR}/src")
target_link_libraries(cosmic_settings PRIVATE tomlplusplus)
add_library(cosmic_settings_runtime STATIC src/settings_launch_overrides.cpp)
target_link_libraries(cosmic_settings_runtime PUBLIC cosmic_settings PRIVATE rex::sdk)
add_library(cosmic_save_history STATIC src/save_history.cpp)
target_include_directories(cosmic_save_history PUBLIC
    "${CMAKE_CURRENT_LIST_DIR}/src"
    "${REXSDK_DIR}/thirdparty/inja/third_party/include")
target_link_libraries(cosmic_save_history PRIVATE rex::sdk)
target_link_libraries(cosmic_destruct PRIVATE cosmic_settings_runtime cosmic_save_history)
include(cmake/game-manifest.cmake)
add_library(cosmic_launcher STATIC src/launcher_model.cpp src/launcher_view.cpp
    src/game_validation.cpp src/launcher_host.cpp src/launcher_platform.mm
    src/launcher_hd_scan.cpp src/launcher_webview.mm)
target_include_directories(cosmic_launcher PUBLIC "${CMAKE_CURRENT_LIST_DIR}/src" PRIVATE
    "${CMAKE_CURRENT_BINARY_DIR}/launcher-generated" "${REXSDK_DIR}/thirdparty/imgui"
    "${REXSDK_DIR}/thirdparty/inja/third_party/include")
target_link_libraries(cosmic_launcher PUBLIC cosmic_settings_runtime PRIVATE rex::sdk "-framework AppKit" "-framework QuartzCore" "-framework WebKit")
set_target_properties(cosmic_launcher PROPERTIES OBJCXX_STANDARD 23 OBJCXX_STANDARD_REQUIRED YES)
target_link_libraries(cosmic_destruct PRIVATE cosmic_launcher)
add_executable(launcher_test EXCLUDE_FROM_ALL tools/launcher-test.cpp)
add_executable(launcher_hud_test EXCLUDE_FROM_ALL tools/launcher-hud-test.mm)
target_link_libraries(launcher_hud_test PRIVATE cosmic_launcher)
target_link_options(launcher_hud_test PRIVATE -Wl,-dead_strip)
set_target_properties(launcher_hud_test PROPERTIES OBJCXX_STANDARD 23 OBJCXX_STANDARD_REQUIRED YES)
target_link_libraries(launcher_test PRIVATE cosmic_launcher rex::sdk)
target_include_directories(launcher_test PRIVATE "${REXSDK_DIR}/thirdparty/imgui")
if(APPLE)
    target_link_options(launcher_test PRIVATE -Wl,-dead_strip)
endif()
add_executable(product_settings_test EXCLUDE_FROM_ALL tools/product-settings-test.cpp)
add_executable(save_history_test EXCLUDE_FROM_ALL tools/save-history-test.cpp)
target_link_libraries(save_history_test PRIVATE cosmic_save_history rex::sdk)
if(APPLE)
    target_link_options(save_history_test PRIVATE -Wl,-dead_strip)
endif()
add_executable(game_data_paths_test EXCLUDE_FROM_ALL tools/game-data-paths-test.cpp)
target_include_directories(game_data_paths_test PRIVATE "${CMAKE_CURRENT_SOURCE_DIR}/src")
target_compile_features(game_data_paths_test PRIVATE cxx_std_17)
target_link_libraries(product_settings_test PRIVATE cosmic_settings_runtime rex::sdk)
if(APPLE)
    target_link_options(product_settings_test PRIVATE -Wl,-dead_strip)
endif()
target_include_directories(cosmic_destruct PRIVATE
    "${NATIVEX_ROOT}/NativeXRenderer/include"
)
# Do NOT link rex::ui here. It is an OBJECT library whose objects are already
# inside librexruntime.dylib (which exports WindowedApp/Window/Presenter/etc.),
# so linking it again would compile window.cpp/presenter.cpp/vulkan_provider.cpp
# into the host as well. That duplicates cvar registration and storage, so
# command-line cvars (e.g. --fullscreen, --window_width) are applied to the
# dylib's copy while the running Window code reads the host's defaults.
# Access to rex::ui headers still comes transitively from rex::sdk; imgui
# headers are not, so add only their include directory (headers, not objects).
target_include_directories(cosmic_destruct PRIVATE
    ${REXSDK_DIR}/thirdparty/imgui
    ${REXSDK_DIR}/thirdparty/imgui/backends)

if(APPLE)
    target_link_options(cosmic_destruct PRIVATE
        -Wl,-dead_strip_dylibs
        -Wl,-unexported_symbol,"*glslang*"
        -Wl,-unexported_symbol,"*TPoolAllocator*"
    )
    add_executable(extract_game_textures tools/hd-textures/extract_game_textures.mm)
    target_compile_features(extract_game_textures PRIVATE cxx_std_20)
    target_link_libraries(extract_game_textures PRIVATE
        "-framework Foundation"
        "-framework CoreGraphics"
        "-framework ImageIO"
        "-framework UniformTypeIdentifiers"
    )
endif()

# Focused host-only test: the actual game profile feeds the actual surface decoder.
add_executable(native_menu_text_test EXCLUDE_FROM_ALL tools/native-menu-text-test.cpp
    "${NATIVEX_ROOT}/NativeXRenderer/src/spirv_patch.cpp")
target_include_directories(native_menu_text_test PRIVATE "${NATIVEX_ROOT}/NativeXRenderer/src")
target_compile_features(native_menu_text_test PRIVATE cxx_std_17)

add_executable(native_draw_cache_test EXCLUDE_FROM_ALL tools/native-draw-cache-test.cpp)
add_executable(native_aa_scratch_test EXCLUDE_FROM_ALL tools/native-aa-scratch-test.cpp)
target_include_directories(native_aa_scratch_test PRIVATE "${NATIVEX_ROOT}/NativeXRenderer/src")
target_compile_features(native_aa_scratch_test PRIVATE cxx_std_20)
add_executable(native_vertex_request_test EXCLUDE_FROM_ALL tools/native-vertex-request-test.cpp)
target_include_directories(native_vertex_request_test PRIVATE "${NATIVEX_ROOT}/NativeXRenderer/src")
target_compile_features(native_vertex_request_test PRIVATE cxx_std_17)
add_executable(native_dynamic_state_test EXCLUDE_FROM_ALL tools/native-dynamic-state-test.cpp)
target_include_directories(native_dynamic_state_test PRIVATE
    "${NATIVEX_ROOT}/NativeXRenderer/src"
    $<TARGET_PROPERTY:Diligent-GraphicsEngineVk-static,INCLUDE_DIRECTORIES>)
target_compile_definitions(native_dynamic_state_test PRIVATE
    $<TARGET_PROPERTY:Diligent-GraphicsEngineVk-static,COMPILE_DEFINITIONS>)
target_link_libraries(native_dynamic_state_test PRIVATE native_x_renderer rex::sdk)
if(APPLE)
    target_link_options(native_dynamic_state_test PRIVATE -Wl,-dead_strip)
endif()
add_executable(register_debug_test EXCLUDE_FROM_ALL tools/register-debug-test.cpp)
target_link_libraries(register_debug_test PRIVATE native_x_renderer rex::sdk)
if(APPLE)
    target_link_options(register_debug_test PRIVATE -Wl,-dead_strip)
endif()
target_include_directories(native_draw_cache_test PRIVATE "${NATIVEX_ROOT}/NativeXRenderer/src")
target_link_libraries(native_draw_cache_test PRIVATE native_x_renderer rex::sdk)
if(APPLE)
    target_link_options(native_draw_cache_test PRIVATE -Wl,-dead_strip)
endif()

add_executable(ben10_surface_profile_test
    "${CMAKE_CURRENT_LIST_DIR}/tools/ben10-surface-profile-test.cpp"
    src/native_x_renderer_ben10.cpp)
target_include_directories(ben10_surface_profile_test PRIVATE
    "${CMAKE_CURRENT_LIST_DIR}/src"
    "${NATIVEX_ROOT}/NativeXRenderer/src")
target_link_libraries(ben10_surface_profile_test PRIVATE native_x_renderer rex::sdk
    Diligent-GraphicsEngineInterface Diligent-Common)
if(APPLE)
    target_link_options(ben10_surface_profile_test PRIVATE -Wl,-dead_strip)
endif()

add_executable(native_shader_memory_test "${CMAKE_CURRENT_LIST_DIR}/tools/native-shader-memory-test.cpp")
if(EXISTS "${CMAKE_CURRENT_SOURCE_DIR}/tools/face-lod-shader-test.cpp")
    add_executable(face_lod_shader_test EXCLUDE_FROM_ALL tools/face-lod-shader-test.cpp
        "${NATIVEX_ROOT}/NativeXRenderer/src/spirv_patch.cpp")
    target_include_directories(face_lod_shader_test PRIVATE "${NATIVEX_ROOT}/NativeXRenderer/src")
    target_link_libraries(face_lod_shader_test PRIVATE native_x_renderer_sdk rex::sdk)
    target_link_options(face_lod_shader_test PRIVATE -Wl,-dead_strip)
endif()
target_include_directories(native_shader_memory_test PRIVATE
    "${NATIVEX_ROOT}/NativeXRenderer/src")
target_link_libraries(native_shader_memory_test PRIVATE native_x_renderer rex::sdk
    Diligent-GraphicsEngineInterface Diligent-Common)
if(APPLE)
    target_link_options(native_shader_memory_test PRIVATE -Wl,-dead_strip)
endif()

# Focused host-only test: the telemetry reader must resolve guest addresses in the
# 0x40000000 heap (where the D3D device lives), not just 0x80000000-0xA0000000.
add_executable(ben10_guest_read_test "${CMAKE_CURRENT_LIST_DIR}/tools/ben10-guest-read-test.cpp")
target_include_directories(ben10_guest_read_test PRIVATE
    "${CMAKE_CURRENT_LIST_DIR}/src"
    "${NATIVEX_ROOT}/NativeXRenderer/include")
target_link_libraries(ben10_guest_read_test PRIVATE rex::sdk)
if(APPLE)
    target_link_options(ben10_guest_read_test PRIVATE -Wl,-dead_strip)
endif()

# Optional dev/beta Papaya targets (disabled in Release builds by default).
# Pass -DPAPAYA_ENABLE_BETA_GAMES=ON to build and expose beta titles (e.g. Vilgax Attacks).
option(PAPAYA_ENABLE_BETA_GAMES "Build and expose experimental/beta games in Papaya (marked Beta in launcher)" ON)
set(PAPAYA_VILGAX_GAME_DIR "${CMAKE_CURRENT_LIST_DIR}/game_vilgax" CACHE PATH
    "Optional folder containing Vilgax Attacks default.xex and asset folders")
if(PAPAYA_ENABLE_BETA_GAMES AND
   EXISTS "${PAPAYA_VILGAX_GAME_DIR}/default.xex" AND
   EXISTS "${CMAKE_CURRENT_LIST_DIR}/codegen/vilgax_attacks_manifest.toml")
    message(STATUS "Papaya (dev): enabling beta target vilgax_attacks (${PAPAYA_VILGAX_GAME_DIR})")
    unset(REXGLUE_ENTRYPOINT_GENERATED_SOURCES)
    unset(REXGLUE_ENTRYPOINT_PREFIX)
    unset(REXGLUE_ENTRYPOINT_INCLUDE_DIR)
    set(REXGLUE_HOST_TARGET vilgax_attacks)
    rexglue_project(vilgax_attacks
        OUTPUT_DIR generated/vilgax_attacks
        MANIFEST "${CMAKE_CURRENT_LIST_DIR}/codegen/vilgax_attacks_manifest.toml")
    if(WIN32)
        add_executable(vilgax_attacks WIN32 src/vilgax_main.cpp src/cosmic_destruct_app.cpp src/native_x_renderer_vilgax.cpp)
    else()
        add_executable(vilgax_attacks src/vilgax_main.cpp src/cosmic_destruct_app.cpp src/native_x_renderer_vilgax.cpp)
    endif()
    rexglue_setup_target(vilgax_attacks)
    target_link_libraries(vilgax_attacks PRIVATE
        native_x_renderer
        cosmic_settings_runtime
        cosmic_save_history
        cosmic_launcher)
    if(APPLE)
        target_link_libraries(vilgax_attacks PRIVATE cosmic_native_metal)
        target_link_options(vilgax_attacks PRIVATE
            -Wl,-dead_strip_dylibs
            -Wl,-unexported_symbol,"*glslang*"
            -Wl,-unexported_symbol,"*TPoolAllocator*"
        )
    endif()
    target_include_directories(vilgax_attacks PRIVATE
        "${NATIVEX_ROOT}/NativeXRenderer/src"
        "${NATIVEX_ROOT}/NativeXRenderer/include"
        "${REXSDK_DIR}/thirdparty/inja/third_party/include"
        "${REXSDK_DIR}/thirdparty/imgui"
        "${REXSDK_DIR}/thirdparty/imgui/backends")
else()
    message(STATUS "Papaya: vilgax_attacks target disabled (release build; pass -DPAPAYA_ENABLE_BETA_GAMES=ON with ${PAPAYA_VILGAX_GAME_DIR}/default.xex to enable)")
endif()

if(APPLE)
    add_executable(papaya src/papaya_launcher.mm)
    target_compile_options(papaya PRIVATE -fobjc-arc)
    if(PAPAYA_ENABLE_BETA_GAMES)
        target_compile_definitions(papaya PRIVATE PAPAYA_ENABLE_BETA_GAMES=1)
    endif()
    target_include_directories(papaya PRIVATE
        "${CMAKE_CURRENT_LIST_DIR}/src"
        "${REXSDK_DIR}/thirdparty/inja/third_party/include")
    target_link_libraries(papaya PRIVATE
        cosmic_launcher
        "-framework AppKit"
        "-framework WebKit"
        "-framework QuartzCore")
    target_link_options(papaya PRIVATE -Wl,-dead_strip -Wl,-dead_strip_dylibs)
    set_target_properties(papaya PROPERTIES
        OBJCXX_STANDARD 23
        OBJCXX_STANDARD_REQUIRED YES
        BUILD_RPATH "@executable_path"
        INSTALL_RPATH "@executable_path")
endif()
