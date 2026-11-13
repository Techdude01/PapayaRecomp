#include "aa_scratch_cache.h"
#include <memory>
#include <iostream>
#include <stdexcept>
using namespace native_x_renderer;
static void Check(bool ok, const char* message) { if (!ok) throw std::runtime_error(message); }
int main() {
  AAScratchCache<std::shared_ptr<int>, 2> cache;
  int creates = 0;
  auto create = [&](auto& resource) { resource = std::make_shared<int>(++creates); return true; };
  const AAScratchKey a{1280,720,1}, b{640,360,1}, c{1280,720,2};
  auto first = cache.Acquire(a, create);
  auto second = cache.Acquire(b, create);
  Check(cache.Acquire(a, create) == first, "alternating dimensions must reuse the exact input");
  Check(!cache.Acquire(c, [](auto&) { return false; }), "failed creation must propagate");
  Check(cache.Acquire(b, create) == second && creates == 2, "failure must not evict valid resources");
  cache.Acquire(a, create); // b becomes LRU
  std::weak_ptr<int> lifetime = second;
  cache.Acquire(c, create);
  Check(cache.evictions == 1 && creates == 3, "format change must create a distinct bounded entry");
  Check(!lifetime.expired(), "caller ownership must survive eviction");
  second.reset(); Check(lifetime.expired(), "eviction must release cache ownership");
  cache.Clear(); Check(cache.created == 0 && cache.hits == 0, "reinitialize must clear ownership and stats");
  Check(cache.Acquire(a, create) != first, "device reinitialization must not reuse old resources");
  std::cout << "AA scratch descriptor reuse, LRU, failure and ownership passed.\n";
}
