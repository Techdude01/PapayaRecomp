#pragma once
#include <algorithm>
#include <array>
#include <cstdint>
#include <cstring>
#include <vector>

namespace cosmic::metal {
// Narrow authority: only words written by completed guest RGBA8 clears are
// known. Draws and depth writes invalidate their physical footprint. This is
// not a general render-target cache or a claim that new allocations are zero.
class ClearedEdram {
 public:
  struct Layout { uint32_t base_tiles, pitch_pixels, msaa; bool depth; };
  static constexpr uint32_t kWords = 2048 * 80 * 16;
  static constexpr uint32_t kMaxTiles = 2048;
  static constexpr uint32_t kWordsPerTile = 80 * 16;
  // ReXGlue render-target ownership uses 80x16-sample tiles; macXenos
  // metal_edram_msl.h xe_edram_offset_bytes spells out this same mapping.
  static uint64_t Word(Layout l, uint32_t x, uint32_t y, uint32_t sample) {
    uint64_t sx = (uint64_t(x) << (l.msaa >= 2)) + ((sample >> 1) & 1);
    uint64_t sy = (uint64_t(y) << (l.msaa >= 1)) + (sample & 1);
    uint64_t pitch = ((uint64_t(l.pitch_pixels) << (l.msaa >= 2)) + 79) / 80;
    uint64_t tile = l.base_tiles + (sy / 16) * pitch + sx / 80;
    uint32_t local_x = sx % 80;
    if (l.depth) local_x = local_x < 40 ? local_x + 40 : local_x - 40;
    return tile * 1280 + (sy % 16) * 80 + local_x;
  }
  void Update(Layout l, uint32_t x, uint32_t y, uint32_t w, uint32_t h,
              bool known_color_clear, uint32_t rgba = 0) {
    if (!w || !h || l.base_tiles >= kMaxTiles) return;
    const bool known = known_color_clear && !l.depth;
    const uint64_t left=uint64_t(x)<<(l.msaa>=2), right=(uint64_t(x)+w)<<(l.msaa>=2);
    const uint64_t top=uint64_t(y)<<(l.msaa>=1), bottom=(uint64_t(y)+h)<<(l.msaa>=1);
    const uint64_t pitch=((uint64_t(l.pitch_pixels)<<(l.msaa>=2))+79)/80;
    if (!known) {
      if (!any_known_tiles_) { ++skipped_unknown_updates_; return; }
      bool any=false;
      for(uint64_t ty=top/16;ty<=(bottom-1)/16&&!any;++ty){
        const uint64_t first=l.base_tiles+ty*pitch+left/80;
        if(first>=kMaxTiles)break;
        const uint64_t end=std::min<uint64_t>(kMaxTiles,l.base_tiles+ty*pitch+(right-1)/80+1);
        for(uint64_t tile=first;tile<end;++tile)if(tile_known_count_[tile]){any=true;break;}
      }
      if(!any){++skipped_unknown_updates_;return;}
    }
    // Whole physical tiles need only metadata. Boundary tiles retain exact
    // per-word authority, including the depth half-tile lane permutation.
    for(uint64_t ty=top/16;ty<=(bottom-1)/16;++ty){
      if(l.base_tiles+ty*pitch+left/80>=kMaxTiles)break;
      const uint64_t y0=std::max(top,ty*16), y1=std::min(bottom,(ty+1)*16);
      for(uint64_t tx=left/80;tx<=(right-1)/80;++tx){
        const uint64_t tile=l.base_tiles+ty*pitch+tx;
        if(tile>=kMaxTiles)break; // wrap=false
        const uint64_t x0=std::max(left,tx*80), x1=std::min(right,(tx+1)*80);
        if(!known&&!tile_known_count_[tile])continue;
        if(y1-y0==16&&x1-x0==80){
          if(known){
            if(!tile_known_count_[tile])++any_known_tiles_;
            tile_known_count_[tile]=kWordsPerTile;
            uniform_[tile]=true;uniform_rgba_[tile]=rgba;
          }else{
            tile_known_count_[tile]=0;uniform_[tile]=false;--any_known_tiles_;
          }
          ++uniform_tiles_updated_;span_words_touched_+=kWordsPerTile;
          continue;
        }
        if(known&&uniform_[tile]&&uniform_rgba_[tile]==rgba){
          span_words_touched_+=(y1-y0)*(x1-x0);continue;
        }
        PreparePartial(uint32_t(tile));
        for(uint64_t sy=y0;sy<y1;++sy)for(uint64_t sx=x0;sx<x1;){
          const uint32_t local=sx%80;
          const uint32_t boundary=l.depth&&local<40?40:80;
          const uint32_t n=uint32_t(std::min<uint64_t>(x1-sx,boundary-local));
          const uint32_t physical=l.depth?(local<40?local+40:local-40):local;
          const uint64_t a=tile*kWordsPerTile+(sy%16)*80+physical;
          auto* flags=known_.data()+a;
          const uint16_t tile_known=tile_known_count_[tile];
          if(known){
            uint32_t added=0;
            if(!tile_known)added=n;
            else if(tile_known!=kWordsPerTile){added=n-CountKnown(flags,n);flag_words_scanned_+=n;}
            if(added){
              std::memset(flags,1,n);backing_flag_bytes_written_+=n;
              if(!tile_known)++any_known_tiles_;
              tile_known_count_[tile]=uint16_t(tile_known+added);
            }
            std::fill_n(words_.data()+a,n,rgba);backing_value_bytes_written_+=uint64_t(n)*4;
          }else if(tile_known){
            uint32_t removed=n;
            if(tile_known!=kWordsPerTile){removed=CountKnown(flags,n);flag_words_scanned_+=n;}
            if(removed){
              std::memset(flags,0,n);backing_flag_bytes_written_+=n;
              tile_known_count_[tile]=uint16_t(tile_known-removed);
              if(!tile_known_count_[tile])--any_known_tiles_;
            }
          }
          span_words_touched_+=n;sx+=n;
        }
      }
    }
  }
  bool Read(Layout l, uint32_t w, uint32_t h, std::vector<uint32_t>& pixels) const {
    pixels.clear();
    if(!w||!h||l.msaa||l.depth||!l.pitch_pixels||!any_known_tiles_)return false;
    for(uint32_t y=0;y<h;++y)for(uint32_t x=0;x<w;++x){
      uint32_t value;
      if(!ReadKnownWord(Word(l,x,y,0),value))return false;
    }
    pixels.resize(size_t(w)*h);
    for(uint32_t y=0;y<h;++y)for(uint32_t x=0;x<w;++x)
      ReadKnownWord(Word(l,x,y,0),pixels[size_t(y)*w+x]);
    return true;
  }
  bool ReadKnownWord(uint64_t word,uint32_t& value) const {
    if(word>=kWords)return false;
    const auto tile=word/kWordsPerTile;
    if(!tile_known_count_[tile])return false;
    if(uniform_[tile]){value=uniform_rgba_[tile];return true;}
    if(known_.empty()||!known_[word])return false;
    value=words_[word];return true;
  }
  bool ReadUniformColor(Layout layout, uint32_t width, uint32_t height, uint32_t& value) const {
    if (!width || !height || layout.msaa > 2 || layout.depth || !layout.pitch_pixels ||
        !ReadKnownWord(Word(layout, 0, 0, 0), value)) return false;
    const uint32_t samples = 1u << layout.msaa;
    for (uint32_t y = 0; y < height; ++y) {
      for (uint32_t x = 0; x < width; ++x) {
        for (uint32_t sample = 0; sample < samples; ++sample) {
          uint32_t word;
          if (!ReadKnownWord(Word(layout, x, y, sample), word) || word != value) return false;
        }
      }
    }
    return true;
  }
  void Reset(){
    // Metadata invalidates backing authority; PreparePartial clears obsolete
    // flags before reuse, so resetting need not walk either backing allocation.
    tile_known_count_.fill(0);uniform_.fill(false);uniform_rgba_.fill(0);
    any_known_tiles_=0;skipped_unknown_updates_=span_words_touched_=0;
    backing_flag_bytes_written_=backing_value_bytes_written_=backing_initialization_bytes_=0;
    flag_words_scanned_=uniform_tiles_updated_=tile_materializations_=0;
  }
  uint64_t skipped_unknown_updates() const{return skipped_unknown_updates_;}
  // Logical processed span words, not physical stores (counter schema 2).
  uint64_t span_words_touched() const{return span_words_touched_;}
  uint32_t active_known_tiles() const{return any_known_tiles_;}
  uint32_t known_words_in_tile(uint32_t tile) const{return tile<kMaxTiles?tile_known_count_[tile]:0;}
  uint64_t backing_flag_bytes_written() const{return backing_flag_bytes_written_;}
  uint64_t backing_value_bytes_written() const{return backing_value_bytes_written_;}
  uint64_t backing_initialization_bytes() const{return backing_initialization_bytes_;}
  uint64_t flag_words_scanned() const{return flag_words_scanned_;}
  uint64_t uniform_tiles_updated() const{return uniform_tiles_updated_;}
  uint64_t tile_materializations() const{return tile_materializations_;}
 private:
  void PreparePartial(uint32_t tile){
    if(words_.empty()){
      words_.resize(kWords,0);known_.resize(kWords,0);
      backing_initialization_bytes_+=uint64_t(kWords)*5;
    }
    const size_t base=size_t(tile)*kWordsPerTile;
    if(uniform_[tile]){
      std::memset(known_.data()+base,1,kWordsPerTile);
      std::fill_n(words_.data()+base,kWordsPerTile,uniform_rgba_[tile]);
      backing_flag_bytes_written_+=kWordsPerTile;
      backing_value_bytes_written_+=uint64_t(kWordsPerTile)*4;
      uniform_[tile]=false;++tile_materializations_;
    }else if(!tile_known_count_[tile]){
      // Crucial unknown -> materialized transition: stale flags can survive a
      // lazy full clear/invalidation (or Reset). Never expose them on reuse.
      std::memset(known_.data()+base,0,kWordsPerTile);
      backing_flag_bytes_written_+=kWordsPerTile;
    }
  }
  static uint32_t CountKnown(const uint8_t* flags,uint32_t n){
    uint32_t sum=0,i=0;
    for(;i+8<=n;i+=8){
      uint64_t chunk;std::memcpy(&chunk,flags+i,8);
      sum+=uint32_t((chunk*0x0101010101010101ULL)>>56);
    }
    for(;i<n;++i)sum+=flags[i];
    return sum;
  }
  std::vector<uint32_t> words_;
  std::vector<uint8_t> known_;
  std::array<uint16_t,kMaxTiles> tile_known_count_{};
  std::array<bool,kMaxTiles> uniform_{};
  std::array<uint32_t,kMaxTiles> uniform_rgba_{};
  uint32_t any_known_tiles_=0;
  uint64_t skipped_unknown_updates_=0,span_words_touched_=0;
  uint64_t backing_flag_bytes_written_=0,backing_value_bytes_written_=0,backing_initialization_bytes_=0;
  uint64_t flag_words_scanned_=0,uniform_tiles_updated_=0,tile_materializations_=0;
};
}
