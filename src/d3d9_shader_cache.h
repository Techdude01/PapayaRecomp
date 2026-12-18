#pragma once

#include <bit>
#include <cstddef>
#include <utility>
#include <vector>

namespace cosmic_destruct::d3d9 {

// One table per guest producer. Entries stay at stable indices until the
// tracker epoch changes. A full table falls back to the normal shader flush.
template<class Key, class Entry, class Hash, size_t Capacity = 2048>
class ShaderFlushCache {
  static_assert(std::has_single_bit(Capacity));
  struct Slot {
    Key key{};
    Entry entry{};
    bool occupied = false;
  };
  std::vector<Slot> slots_;
  size_t recent_ = Capacity;
  static constexpr size_t mask = Capacity - 1;

 public:
  void clear() {
    recent_ = Capacity;
    slots_.clear();
  }

  const Entry* find(const Key& key) {
    if (recent_ != Capacity && slots_[recent_].key == key) return &slots_[recent_].entry;
    if (slots_.empty()) return nullptr;
    const size_t start = Hash{}(key);
    for (size_t i = 0; i < Capacity; ++i) {
      const size_t index = (start + i) & mask;
      const auto& slot = slots_[index];
      if (!slot.occupied) break;
      if (slot.key == key) {
        recent_ = index;
        return &slot.entry;
      }
    }
    return nullptr;
  }

  bool insert(const Key& key, Entry&& entry) {
    if (slots_.empty()) slots_.resize(Capacity);
    const size_t start = Hash{}(key);
    for (size_t i = 0; i < Capacity; ++i) {
      const size_t index = (start + i) & mask;
      auto& slot = slots_[index];
      if (!slot.occupied) {
        slot = {key, std::move(entry), true};
        recent_ = index;
        return true;
      }
      if (slot.key == key) return false;
    }
    return false;
  }
};

}  // namespace cosmic_destruct::d3d9
