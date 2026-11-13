#include "vertex_request_batch.h"
#include <vector>
#include <iostream>
#include <stdexcept>
using namespace native_x_renderer;
using Range = std::pair<uint32_t,uint32_t>;
static void Check(bool ok, const char* message) { if (!ok) throw std::runtime_error(message); }
int main() {
  const Range ranges[]{{10,20},{20,20},{60,5}};
  std::vector<Range> singles, batched;
  auto single = [&](uint32_t a, uint32_t b) { singles.emplace_back(a,b); };
  SubmitVertexRequests(ranges,3,100,single,[&](auto* p,size_t n) { batched.assign(p,p+n); return true; });
  Check(singles.empty() && batched == std::vector<Range>(ranges,ranges+3), "batch must preserve every requested byte range");
  SubmitVertexRequests(ranges,3,100,single,[](auto*,size_t) { return false; });
  Check(singles == batched, "failed batch must fall back to original individual requests");
  singles.clear();
  const Range invalid[]{{10,20},{95,10},{UINT32_MAX,2}};
  SubmitVertexRequests(invalid,3,100,single,[](auto*,size_t) { throw std::runtime_error("invalid batch attempted"); return true; });
  Check(singles == std::vector<Range>(invalid,invalid+3), "invalid ranges must retain individual request semantics");
  singles.clear();
  SubmitVertexRequests(ranges,1,100,single,[](auto*,size_t) { throw std::runtime_error("single range batched"); return true; });
  Check(singles.size()==1 && singles[0]==ranges[0], "single request must retain SDK fast path");
  SubmitVertexRequests(ranges,0,100,single,[](auto*,size_t) { return false; });
  Check(singles.size()==1,"empty requests must be a no-op");
  std::cout << "Vertex batch coverage, invalid inputs and failure fallback passed.\n";
}
