#pragma once

#include <cstdint>

namespace cosmic::metal {

// Bump whenever emitted MSL source layout or semantics change to invalidate
// cached MSL libraries and MTLBinaryArchive pipelines.
inline constexpr uint32_t kMslTranslatorVersion = 4;

}  // namespace cosmic::metal
