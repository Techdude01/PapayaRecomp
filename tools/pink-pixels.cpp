#include <algorithm>
#include <cstdint>
#include <fstream>
#include <iostream>
#include <sstream>
#include <string>
#include <vector>

int main(int argc, char** argv) {
  if (argc != 4) return 2;
  std::ifstream list(argv[1]);
  std::ofstream output(argv[3]);
  output << "record_index,filename,width,height,pixels,magenta,exact,near_exact,roi_magenta,roi_exact,min_x,min_y,max_x,max_y,components,largest_component,touches_edges,edge_strip\n";
  std::string line;
  size_t images = 0;
  while (std::getline(list, line)) {
    std::istringstream entry(line);
    uint64_t record;
    std::string filename;
    int rx, ry, rw, rh;
    if (!(entry >> record >> filename >> rx >> ry >> rw >> rh)) return 3;
    std::ifstream image(std::string(argv[2]) + "/" + filename, std::ios::binary);
    std::string magic;
    int w, h, limit;
    if (!(image >> magic >> w >> h >> limit) || magic != "P6" || w <= 0 || h <= 0 || limit != 255) return 4;
    image.get();
    const size_t pixels = size_t(w) * h;
    std::vector<uint8_t> rgb(pixels * 3), mask(pixels);
    image.read(reinterpret_cast<char*>(rgb.data()), rgb.size());
    if (size_t(image.gcount()) != rgb.size()) return 5;
    uint64_t magenta = 0, exact = 0, near = 0, roi_magenta = 0, roi_exact = 0;
    int minx = w, miny = h, maxx = -1, maxy = -1;
    for (int y = 0; y < h; ++y) {
      for (int x = 0; x < w; ++x) {
        const size_t index = size_t(y) * w + x;
        const auto* p = rgb.data() + index * 3;
        const bool candidate = p[0] >= 200 && p[2] >= 200 && p[1] <= 80;
        const bool precise = p[0] == 255 && p[1] == 0 && p[2] == 255;
        const bool close = p[0] >= 252 && p[2] >= 252 && p[1] <= 3;
        const bool roi = x >= rx && y >= ry && x < int64_t(rx) + rw && y < int64_t(ry) + rh;
        exact += precise; near += close;
        roi_exact += roi && precise; roi_magenta += roi && candidate;
        if (candidate) {
          ++magenta; mask[index] = 1;
          minx = std::min(minx, x); miny = std::min(miny, y);
          maxx = std::max(maxx, x); maxy = std::max(maxy, y);
        }
      }
    }
    uint64_t components = 0, largest = 0;
    std::vector<size_t> queue;
    if (magenta) {
      queue.reserve(magenta);
      for (size_t index = 0; index < pixels; ++index) {
        if (!mask[index]) continue;
        ++components; queue.clear(); queue.push_back(index); mask[index] = 0;
        for (size_t next = 0; next < queue.size(); ++next) {
          size_t at = queue[next];
          auto visit = [&](size_t neighbor) {
            if (mask[neighbor]) { mask[neighbor] = 0; queue.push_back(neighbor); }
          };
          if (at % w) visit(at - 1);
          if (at % w + 1 < size_t(w)) visit(at + 1);
          if (at >= size_t(w)) visit(at - w);
          if (at + w < pixels) visit(at + w);
        }
        largest = std::max(largest, uint64_t(queue.size()));
      }
    } else { minx = miny = -1; }
    unsigned edges = magenta ? unsigned(minx == 0) | (unsigned(miny == 0) << 1) |
      (unsigned(maxx == w - 1) << 2) | (unsigned(maxy == h - 1) << 3) : 0;
    bool strip = magenta && ((maxx - minx + 1 > .75 * w && maxy - miny + 1 < .25 * h && (edges & 10)) ||
                            (maxy - miny + 1 > .75 * h && maxx - minx + 1 < .25 * w && (edges & 5)));
    output << record << ',' << filename << ',' << w << ',' << h << ',' << pixels << ',' << magenta << ',' << exact
           << ',' << near << ',' << roi_magenta << ',' << roi_exact << ',' << minx << ',' << miny << ',' << maxx
           << ',' << maxy << ',' << components << ',' << largest << ',' << edges << ',' << strip << '\n';
    if (++images % 500 == 0) std::cerr << "Analyzed " << images << " images\n";
  }
  output.close();
  return list.bad() || output.fail() ? 6 : 0;
}
