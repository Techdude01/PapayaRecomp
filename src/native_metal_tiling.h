#pragma once
#include <utility>
#include <rex/xenos/register.h>

namespace cosmic::metal {
// The capture tracker skips bin-predicated per-tile packets. A tiled host
// attachment contains the whole image, so draw once without the stale tile
// window restriction, preserving the guest screen scissor and MSAA state.
// Matches the pinned NativeX DrawPath::Draw tiled-target contract.
class ScopedTiledDrawWindow {
 public:
  ScopedTiledDrawWindow(rex::xenos::RegisterFile& regs, bool tiled,
                        uint32_t width=0, uint32_t height=0)
      : regs_(regs), active_(tiled) {
    if (!active_) return;
    for (unsigned i=0;i<3;++i) saved_[i]=regs_[indices_[i]];
    regs_.values[indices_[0]]=0;
    regs_.values[indices_[1]]=saved_[1]&0x80000000u;
    regs_.values[indices_[2]]=width|(height<<16);
  }
  ~ScopedTiledDrawWindow() {
    if(active_)for(unsigned i=0;i<3;++i)regs_.values[indices_[i]]=saved_[i];
  }
  ScopedTiledDrawWindow(const ScopedTiledDrawWindow&)=delete;
  ScopedTiledDrawWindow& operator=(const ScopedTiledDrawWindow&)=delete;
 private:
  inline static constexpr uint32_t indices_[3]={
    std::to_underlying(rex::xenos::Register::PA_SC_WINDOW_OFFSET),
    std::to_underlying(rex::xenos::Register::PA_SC_WINDOW_SCISSOR_TL),
    std::to_underlying(rex::xenos::Register::PA_SC_WINDOW_SCISSOR_BR)};
  rex::xenos::RegisterFile& regs_;
  bool active_;
  uint32_t saved_[3]{};
};
}
