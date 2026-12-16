#include "../src/d3d9_prediction.h"
using namespace cosmic_destruct::d3d9;

static_assert(Physical(0xa0012000) == 0x12000);
static_assert(Physical(0xe0012000) == 0x13000);
static_assert(Vertices(0x48, 12, 3).initiator == 0x00030088);
static_assert(Vertices(0x48, 12, 3).offset == 12);
constexpr auto small = Indexed(4, 0xfffffffe, 2, 30, 0x40000000, 0xa0008000);
static_assert(small.offset == 0xfffffffe && small.dma_base == 0x8004);
static_assert(small.dma_size == 0x8000001e && small.initiator == 0x001e0004);
constexpr auto wide = Indexed(4, 9, 3, 15, 0xa0000000, 0xe0008000);
static_assert(wide.dma_base == 0x900c && wide.dma_size == 0x4000001e && wide.initiator == 0x000f0804);
static_assert(InlineFetch(0xe0004000, 144) == Fetch{1,0,1,0,0x5003,0x10000092});
constexpr auto texture = BindTexture({0x3ffc00,0x800,0,0x7ff80000,0x40000000,0xff},
                                     {2,0xe0004000,42,7,0x3c0,0xa0010000},2,8);
static_assert(texture == Fetch{0x3ffc02,0x5800,42,0x7ff80007,0x40000208,0x100ff});
int main() {}
