cmake_minimum_required(VERSION 3.22)
project(cosmicr_native_x_platform_probe LANGUAGES C CXX OBJC OBJCXX)

if(NOT APPLE OR NOT DILIGENT_ROOT)
  message(FATAL_ERROR "This probe requires macOS and -DDILIGENT_ROOT=<pinned DiligentCore checkout>")
endif()

foreach(option IN ITEMS DILIGENT_NO_DIRECT3D11 DILIGENT_NO_DIRECT3D12 DILIGENT_NO_OPENGL
    DILIGENT_NO_METAL DILIGENT_NO_WEBGPU DILIGENT_NO_ARCHIVER DILIGENT_NO_GLSLANG
    DILIGENT_NO_HLSL DILIGENT_NO_DSR DILIGENT_NO_FSR DILIGENT_NO_SUPER_RESOLUTION)
  set(${option} ON CACHE BOOL "Minimal Vulkan probe" FORCE)
endforeach()
set(DILIGENT_BUILD_TESTS OFF CACHE BOOL "" FORCE)
set(DILIGENT_INSTALL_CORE OFF CACHE BOOL "" FORCE)
add_subdirectory("${DILIGENT_ROOT}" "${CMAKE_BINARY_DIR}/diligent" EXCLUDE_FROM_ALL)
find_package(SDL3 CONFIG REQUIRED)

add_executable(native_x_platform_probe main.mm)
target_compile_features(native_x_platform_probe PRIVATE cxx_std_17)
target_link_libraries(native_x_platform_probe PRIVATE SDL3::SDL3 Diligent-GraphicsEngineVk-static
  Diligent-GraphicsEngineVkInterface Diligent-GraphicsEngineInterface Diligent-Common
  Diligent-PlatformInterface Vulkan::Headers volk "-framework AppKit" "-framework QuartzCore")
