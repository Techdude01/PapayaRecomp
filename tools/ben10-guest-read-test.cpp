// Pins the guest-memory read used by Ben 10 D3D telemetry. The device object the
// hooks observe lives at 0x40002000 (the 0x40000000 guest-virtual heap); the old
// reader rejected everything outside 0x80000000-0xA0000000 and returned 0, so
// every logged vs/ps/buffer pointer was a fabrication rather than measured state.
#include "native_x_renderer_ben10.h"

#include <sys/mman.h>
#include <unistd.h>

#include <cstdint>
#include <cstdio>

namespace {

// Addresses the telemetry reads, taken from run cosmic_destruct_1382:
// 0x40002000 the observed D3D device, plus the guest windows the SDK maps.
constexpr uint32_t kAddresses[] = {
    0x40002000,  // 0x40000000 guest-virtual heap (where the device actually is)
    0x10000000,  // below the old reader's 0x80000000 floor
    0x8247FF00,  // XEX code window
    0xA0000000,  // physical view of guest memory
};

}  // namespace

int main() {
  const size_t page_size = size_t(sysconf(_SC_PAGESIZE));
  auto* page = static_cast<uint8_t*>(mmap(nullptr, page_size, PROT_READ | PROT_WRITE,
                                          MAP_PRIVATE | MAP_ANON, -1, 0));
  if (page == MAP_FAILED) { std::perror("mmap"); return 1; }

  const uint32_t expected = 0x5A17C0DEu;  // big-endian guest word
  page[0] = uint8_t(expected >> 24);
  page[1] = uint8_t(expected >> 16);
  page[2] = uint8_t(expected >> 8);
  page[3] = uint8_t(expected);

  bool ok = true;
  for (uint32_t address : kAddresses) {
    // ReadGuestU32 never dereferences `base` itself, only base+address, so a
    // fabricated base isolates each guest address without a 4 GB mapping.
    uint8_t* base = page - address;
    const uint32_t actual = cosmic_destruct::ReadGuestU32(base, address);
    if (actual != expected) {
      std::fprintf(stderr, "guest read 0x%08X = 0x%08X, want 0x%08X\n", address, actual,
                   expected);
      ok = false;
    }
  }

  munmap(page, page_size);
  if (!ok) return 1;
  std::puts("ben10 guest read passed");
  return 0;
}
