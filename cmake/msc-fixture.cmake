# Offline-only DXBC frontend plus the exact NativeX SPIR-V translator.
add_executable(msc_fixture EXCLUDE_FROM_ALL tools/msc-spike/fixture.cpp
    "${NATIVEX_ROOT}/NativeXRenderer/src/spirv_patch.cpp")
foreach(part dxbc dxbc_translator dxbc_translator_alu dxbc_translator_fetch
             dxbc_translator_memexport dxbc_translator_om)
    target_sources(msc_fixture PRIVATE
        "${REXSDK_DIR}/src/graphics/pipeline/shader/${part}.cpp")
endforeach()
target_sources(msc_fixture PRIVATE "${REXSDK_DIR}/thirdparty/dxbc/DXBCChecksum.cpp")
target_include_directories(msc_fixture PRIVATE "${REXSDK_DIR}"
    "${NATIVEX_ROOT}/NativeXRenderer/src")
target_precompile_headers(msc_fixture PRIVATE <rex/logging.h>)
target_link_libraries(msc_fixture PRIVATE native_x_renderer_sdk rex::runtime xxHash::xxhash)
target_link_options(msc_fixture PRIVATE -Wl,-dead_strip)
add_executable(msc_fixture_contract_test EXCLUDE_FROM_ALL tools/msc-spike/fixture-contract-test.cpp)
target_include_directories(msc_fixture_contract_test PRIVATE "${NATIVEX_ROOT}/NativeXRenderer/src")
add_executable(msc_vertex_instrument_test EXCLUDE_FROM_ALL
    tools/msc-spike/vertex-instrument-test.cpp
    "${REXSDK_DIR}/src/graphics/pipeline/shader/dxbc.cpp"
    "${REXSDK_DIR}/thirdparty/dxbc/DXBCChecksum.cpp")
target_include_directories(msc_vertex_instrument_test PRIVATE "${REXSDK_DIR}")
target_link_libraries(msc_vertex_instrument_test PRIVATE native_x_renderer_sdk rex::runtime)
add_executable(msc_replay_vulkan EXCLUDE_FROM_ALL tools/msc-spike/replay-vulkan.cpp)
target_include_directories(msc_replay_vulkan PRIVATE "${NATIVEX_ROOT}/NativeXRenderer/src")
target_link_libraries(msc_replay_vulkan PRIVATE native_x_renderer
    Diligent-GraphicsEngineVk-static Diligent-GraphicsEngineVkInterface
    Diligent-GraphicsEngineInterface Diligent-PlatformInterface Diligent-Common)
