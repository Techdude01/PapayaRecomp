cmake_minimum_required(VERSION 3.25)
project(cosmic_msc_offline LANGUAGES C CXX OBJCXX)
set(CMAKE_CXX_STANDARD 20)
set(CMAKE_CXX_STANDARD_REQUIRED ON)
if(NOT APPLE OR NOT CMAKE_SYSTEM_PROCESSOR MATCHES "arm64|aarch64")
    message(FATAL_ERROR "This offline spike targets macOS arm64")
endif()
set(MACXENOS_ROOT "${CMAKE_CURRENT_LIST_DIR}/../../out/research/macXenos" CACHE PATH "Pinned macXenos checkout")
get_filename_component(MACXENOS_ROOT "${MACXENOS_ROOT}" ABSOLUTE)
execute_process(COMMAND git -C "${MACXENOS_ROOT}" rev-parse HEAD
    OUTPUT_VARIABLE upstream_revision OUTPUT_STRIP_TRAILING_WHITESPACE COMMAND_ERROR_IS_FATAL ANY)
if(NOT upstream_revision STREQUAL "ba46014b86c4184d55a3d7da626ba855e4f4c80d")
    message(FATAL_ERROR "Unexpected macXenos revision: ${upstream_revision}")
endif()
# Reuse upstream dependency recipes verbatim, in an isolated CMake scope. Only
# the MSC/dxilconv block is evaluated; the emulator, JIT and renderer are absent.
file(READ "${MACXENOS_ROOT}/third_party/CMakeLists.txt" upstream_deps)
string(FIND "${upstream_deps}" "if(APPLE AND XENIA_GPU_METAL)" deps_start)
if(deps_start LESS 0)
    message(FATAL_ERROR "Pinned MSC dependency block missing")
endif()
string(SUBSTRING "${upstream_deps}" ${deps_start} -1 deps_block)
string(REPLACE "\${CMAKE_CURRENT_SOURCE_DIR}" "${MACXENOS_ROOT}/third_party" deps_block "${deps_block}")
file(WRITE "${CMAKE_CURRENT_BINARY_DIR}/upstream-msc-deps.cmake" "${deps_block}")
set(XENIA_GPU_METAL ON)
set(XE_TARGET_X86_64 FALSE)
set(CMAKE_OSX_DEPLOYMENT_TARGET 14.0)
include("${CMAKE_CURRENT_BINARY_DIR}/upstream-msc-deps.cmake")
add_executable(msc_convert converter.cpp logging.cpp
    "${MACXENOS_ROOT}/src/xenia/gpu/metal/dxbc_to_dxil_converter.cc"
    "${MACXENOS_ROOT}/src/xenia/gpu/metal/metal_shader_converter.cc"
    "${MACXENOS_ROOT}/third_party/fmt/src/format.cc"
    "${MACXENOS_ROOT}/third_party/xxhash/xxhash.c")
target_include_directories(msc_convert PRIVATE "${MACXENOS_ROOT}" "${MACXENOS_ROOT}/src"
    "${MACXENOS_ROOT}/third_party/fmt/include")
target_link_libraries(msc_convert PRIVATE xenia-third-party-dxilconv
    xenia-third-party-metal-shader-converter "-framework Foundation" "-framework Metal")
# Read the DXIL LLVM module with the exact LLVM version that produced it.
set(dxc "${MACXENOS_ROOT}/third_party/DirectXShaderCompiler")
set(dxc_build "${dxc}/build_dxilconv_macos")
add_executable(msc_dxil_dis dxil-dis.cpp "${dxc}/lib/Bitcode/Reader/BitReader.cpp")
add_dependencies(msc_dxil_dis xenia-third-party-dxilconv-build)
target_include_directories(msc_dxil_dis PRIVATE "${dxc}/include" "${dxc_build}/include")
target_compile_definitions(msc_dxil_dis PRIVATE __STDC_LIMIT_MACROS __STDC_CONSTANT_MACROS)
target_link_libraries(msc_dxil_dis PRIVATE
    "${dxc_build}/lib/libLLVMBitReader.a" "${dxc_build}/lib/libLLVMCore.a"
    "${dxc_build}/lib/libLLVMSupport.a" z)
add_executable(msc_library_check library-check.mm)
target_link_libraries(msc_library_check PRIVATE "-framework Foundation" "-framework Metal")
add_executable(msc_replay_metal replay-metal.mm)
target_compile_options(msc_replay_metal PRIVATE -fobjc-arc)
target_compile_definitions(msc_replay_metal PRIVATE PLATFORM_MACOS=1)
target_include_directories(msc_replay_metal PRIVATE "${MACXENOS_ROOT}" "${MACXENOS_ROOT}/src"
    "${MACXENOS_ROOT}/third_party/fmt/include"
    "${CMAKE_CURRENT_LIST_DIR}/../../external/nativex/NativeXRenderer/src"
    "${CMAKE_CURRENT_LIST_DIR}/../../external/nativex/DiligentCore/Graphics/GraphicsEngine/interface"
    "${MACXENOS_ROOT}/third_party/metal-shader-converter/include")
target_link_libraries(msc_replay_metal PRIVATE "-framework Foundation" "-framework Metal")
