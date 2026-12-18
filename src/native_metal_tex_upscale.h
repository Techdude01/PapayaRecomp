#pragma once

#include <cstdint>
#include <string>

#if defined(__OBJC__)
#import <Metal/Metal.h>
#endif

namespace cosmic::metal {

#if defined(__OBJC__)
id<MTLTexture> UpscaleR8UiTexture4x(id<MTLDevice> d, id<MTLCommandQueue> q,
                                     id<MTLTexture> src_tex, uint32_t levels,
                                     bool private_dst, std::string& e);
#endif

}  // namespace cosmic::metal
