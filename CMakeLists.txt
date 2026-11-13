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

include("${CMAKE_CURRENT_LIST_DIR}/cmake/rexglue.cmake")


# Sources
set(COSMICDESTRUCT_SOURCES
    src/main.cpp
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

rexglue_setup_target(cosmic_destruct GPU_PLUGINS xenos)
target_link_libraries(cosmic_destruct PRIVATE native_x_renderer)

# Product preferences are independent of UI/runtime lifetimes. No integration
# side effects until the launcher/in-game panel explicitly constructs a store.
add_library(cosmic_settings STATIC src/product_settings.cpp)
target_include_directories(cosmic_settings PUBLIC "${CMAKE_CURRENT_LIST_DIR}/src")
target_link_libraries(cosmic_settings PRIVATE tomlplusplus)
add_library(cosmic_settings_runtime STATIC src/settings_launch_overrides.cpp)
target_link_libraries(cosmic_settings_runtime PUBLIC cosmic_settings PRIVATE rex::runtime)
target_link_libraries(cosmic_destruct PRIVATE cosmic_settings_runtime)
include(cmake/game-manifest.cmake)
add_library(cosmic_launcher STATIC src/launcher_model.cpp src/launcher_view.cpp
    src/game_validation.cpp src/launcher_host.cpp src/launcher_platform.mm)
target_include_directories(cosmic_launcher PUBLIC "${CMAKE_CURRENT_LIST_DIR}/src" PRIVATE
    "${CMAKE_CURRENT_BINARY_DIR}/launcher-generated" "${REXSDK_DIR}/thirdparty/imgui")
target_link_libraries(cosmic_launcher PUBLIC cosmic_settings_runtime PRIVATE rex::runtime "-framework AppKit" "-framework QuartzCore")
set_target_properties(cosmic_launcher PROPERTIES OBJCXX_STANDARD 23 OBJCXX_STANDARD_REQUIRED YES)
target_link_libraries(cosmic_destruct PRIVATE cosmic_launcher)
add_executable(launcher_test EXCLUDE_FROM_ALL tools/launcher-test.cpp)
add_executable(launcher_hud_test EXCLUDE_FROM_ALL tools/launcher-hud-test.mm)
target_link_libraries(launcher_hud_test PRIVATE cosmic_launcher)
target_link_options(launcher_hud_test PRIVATE -Wl,-dead_strip)
set_target_properties(launcher_hud_test PROPERTIES OBJCXX_STANDARD 23 OBJCXX_STANDARD_REQUIRED YES)
target_link_libraries(launcher_test PRIVATE cosmic_launcher rex::runtime)
target_include_directories(launcher_test PRIVATE "${REXSDK_DIR}/thirdparty/imgui")
if(APPLE)
    target_link_options(launcher_test PRIVATE -Wl,-dead_strip)
endif()
add_executable(product_settings_test EXCLUDE_FROM_ALL tools/product-settings-test.cpp)
add_executable(game_data_paths_test EXCLUDE_FROM_ALL tools/game-data-paths-test.cpp)
target_include_directories(game_data_paths_test PRIVATE "${CMAKE_CURRENT_SOURCE_DIR}/src")
target_compile_features(game_data_paths_test PRIVATE cxx_std_17)
target_link_libraries(product_settings_test PRIVATE cosmic_settings_runtime rex::runtime)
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
# Access to rex::ui headers still comes transitively from rex::runtime; imgui
# headers are not, so add only their include directory (headers, not objects).
target_include_directories(cosmic_destruct PRIVATE
    ${REXSDK_DIR}/thirdparty/imgui
    ${REXSDK_DIR}/thirdparty/imgui/backends)

if(APPLE)
    target_link_options(cosmic_destruct PRIVATE
        -Wl,-unexported_symbol,"*glslang*"
        -Wl,-unexported_symbol,"*TPoolAllocator*"
    )
endif()

# Focused host-only test: the actual game profile feeds the actual surface decoder.
add_executable(native_menu_text_test EXCLUDE_FROM_ALL tools/native-menu-text-test.cpp
    "${NATIVEX_ROOT}/NativeXRenderer/src/spirv_patch.cpp")
target_include_directories(native_menu_text_test PRIVATE "${NATIVEX_ROOT}/NativeXRenderer/src")
target_compile_features(native_menu_text_test PRIVATE cxx_std_17)

add_executable(pink_pixels EXCLUDE_FROM_ALL tools/pink-pixels.cpp)
target_compile_features(pink_pixels PRIVATE cxx_std_17)

add_executable(native_draw_cache_test EXCLUDE_FROM_ALL tools/native-draw-cache-test.cpp)
add_executable(native_aa_scratch_test EXCLUDE_FROM_ALL tools/native-aa-scratch-test.cpp)
target_include_directories(native_aa_scratch_test PRIVATE "${NATIVEX_ROOT}/NativeXRenderer/src")
target_compile_features(native_aa_scratch_test PRIVATE cxx_std_20)
add_executable(native_vertex_request_test EXCLUDE_FROM_ALL tools/native-vertex-request-test.cpp)
target_include_directories(native_vertex_request_test PRIVATE "${NATIVEX_ROOT}/NativeXRenderer/src")
target_compile_features(native_vertex_request_test PRIVATE cxx_std_17)
add_executable(native_dynamic_state_test EXCLUDE_FROM_ALL tools/native-dynamic-state-test.cpp)
target_include_directories(native_dynamic_state_test PRIVATE
    $<TARGET_PROPERTY:Diligent-GraphicsEngineVk-static,INCLUDE_DIRECTORIES>)
target_compile_definitions(native_dynamic_state_test PRIVATE
    $<TARGET_PROPERTY:Diligent-GraphicsEngineVk-static,COMPILE_DEFINITIONS>)
target_link_libraries(native_dynamic_state_test PRIVATE native_x_renderer rex::runtime)
if(APPLE)
    target_link_options(native_dynamic_state_test PRIVATE -Wl,-dead_strip)
endif()
add_executable(register_debug_test EXCLUDE_FROM_ALL tools/register-debug-test.cpp)
target_link_libraries(register_debug_test PRIVATE native_x_renderer rex::runtime)
if(APPLE)
    target_link_options(register_debug_test PRIVATE -Wl,-dead_strip)
endif()
target_include_directories(native_draw_cache_test PRIVATE "${NATIVEX_ROOT}/NativeXRenderer/src")
target_link_libraries(native_draw_cache_test PRIVATE native_x_renderer rex::runtime)
if(APPLE)
    target_link_options(native_draw_cache_test PRIVATE -Wl,-dead_strip)
endif()

add_executable(ben10_surface_profile_test
    "${CMAKE_CURRENT_LIST_DIR}/tools/ben10-surface-profile-test.cpp"
    src/native_x_renderer_ben10.cpp)
target_include_directories(ben10_surface_profile_test PRIVATE
    "${CMAKE_CURRENT_LIST_DIR}/src"
    "${NATIVEX_ROOT}/NativeXRenderer/src")
target_link_libraries(ben10_surface_profile_test PRIVATE native_x_renderer rex::runtime
    Diligent-GraphicsEngineInterface Diligent-Common fmt::fmt)
if(APPLE)
    target_link_options(ben10_surface_profile_test PRIVATE -Wl,-dead_strip)
endif()

add_executable(native_shader_memory_test "${CMAKE_CURRENT_LIST_DIR}/tools/native-shader-memory-test.cpp")
target_include_directories(native_shader_memory_test PRIVATE
    "${NATIVEX_ROOT}/NativeXRenderer/src")
target_link_libraries(native_shader_memory_test PRIVATE native_x_renderer rex::runtime
    Diligent-GraphicsEngineInterface Diligent-Common fmt::fmt)
if(APPLE)
    target_link_options(native_shader_memory_test PRIVATE -Wl,-dead_strip)
endif()

# Focused host-only test: the telemetry reader must resolve guest addresses in the
# 0x40000000 heap (where the D3D device lives), not just 0x80000000-0xA0000000.
add_executable(ben10_guest_read_test "${CMAKE_CURRENT_LIST_DIR}/tools/ben10-guest-read-test.cpp")
target_include_directories(ben10_guest_read_test PRIVATE
    "${CMAKE_CURRENT_LIST_DIR}/src"
    "${NATIVEX_ROOT}/NativeXRenderer/include")
target_link_libraries(ben10_guest_read_test PRIVATE rex::runtime)
if(APPLE)
    target_link_options(ben10_guest_read_test PRIVATE -Wl,-dead_strip)
endif()
