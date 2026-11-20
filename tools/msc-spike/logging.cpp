// Console log sink for unchanged macXenos converter sources, without an emulator.
#include <algorithm>
#include <cstdio>
#include "xenia/base/logging.h"
namespace xe::logging {
bool ShouldLog(LogLevel, uint32_t) { return true; }
namespace internal {
thread_local char buffer[65536];
std::pair<char*, size_t> GetThreadBuffer() { return {buffer, sizeof(buffer)}; }
void AppendLogLine(LogLevel, char prefix, size_t written) {
  std::fprintf(stderr, "%c %.*s\n", prefix,
               int(std::min(written, sizeof(buffer))), buffer);
}
}  // namespace internal
}  // namespace xe::logging
