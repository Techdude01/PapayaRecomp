// Exercise the actual shader pointer helper against distinct virtual and physical views.
#include "internal.h"

#include <sys/mman.h>
#include <unistd.h>

#include <cstdint>
#include <cstdio>

int main() {
  const size_t page = size_t(sysconf(_SC_PAGESIZE));
  const size_t physical_offset = 0x100000000ull;
  const size_t length = physical_offset + page * 2;
  auto* base = static_cast<uint8_t*>(mmap(nullptr, length, PROT_NONE, MAP_PRIVATE | MAP_ANON, -1, 0));
  if (base == MAP_FAILED) { std::perror("mmap"); return 1; }
  if (mprotect(base + page, page, PROT_READ | PROT_WRITE) ||
      mprotect(base + physical_offset + page, page, PROT_READ | PROT_WRITE)) {
    std::perror("mprotect");
    munmap(base, length);
    return 1;
  }
  base[page] = 0x12;
  base[physical_offset + page] = 0x34;
  using native_x_renderer::internal::ShaderMicrocodePointer;
  bool ok = *ShaderMicrocodePointer(base, uint32_t(page), true) == 0x12 &&
            *ShaderMicrocodePointer(base, 0xA0000000u | uint32_t(page), false) == 0x34;
  munmap(base, length);
  if (!ok) { std::fputs("shader memory view mismatch\n", stderr); return 1; }
  std::puts("shader memory views passed");
  return 0;
}
