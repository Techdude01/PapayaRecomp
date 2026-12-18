#pragma once

#include <cstddef>
#include <string>

#include <rex/xenos/format.h>

namespace cosmic::metal {

bool DecodeDmaIndexData(void* dst, const void* src, size_t count, bool is16,
                        rex::xenos::Endian swap, std::string& e);

}  // namespace cosmic::metal
