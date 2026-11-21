#include "native_metal_edram.h"
#include <iostream>
#include <chrono>
#include <stdexcept>
using cosmic::metal::ClearedEdram;
static void Check(bool b,const char* m){if(!b)throw std::runtime_error(m);}
int main()try{
  using L=ClearedEdram::Layout;
  {
    ClearedEdram cold;
    cold.Update({0,1280,1,false},0,0,1280,720,true,0);
    std::vector<uint32_t> alias;
    Check(cold.Read({0,1280,0,false},1280,1440,alias),"cold uniform alias unreadable");
    Check(std::all_of(alias.begin(),alias.end(),[](uint32_t v){return v==0;}),"cold zero clear changed");
    Check(!cold.backing_initialization_bytes()&&!cold.backing_flag_bytes_written()&&
          !cold.backing_value_bytes_written(),"uniform clear/read allocated backing arrays");
  }
  {
    ClearedEdram stale;L tile{0,80,0,false};uint32_t value=0;
    stale.Update(tile,0,0,1,1,true,0xaaaaaaaa);
    stale.Update(tile,0,0,80,16,true,0xbbbbbbbb);
    stale.Update(tile,0,0,80,16,false);
    stale.Update(tile,1,0,1,1,true,0xcccccccc);
    Check(!stale.ReadKnownWord(0,value),"lazy tile reuse resurrected stale backing flags");
    Check(stale.ReadKnownWord(1,value)&&value==0xcccccccc,"lazy tile partial reuse lost new value");
  }
  ClearedEdram e; std::vector<uint32_t> pixels;
  L msaa{0,1280,1,false},single{0,1280,0,false};
  Check(!e.Read(single,1280,720,pixels),"unwritten allocation accepted");
  // Independent inverse mapping: 2x guest sample rows become successive 1x
  // rows, with row-major 80x16-word tiles. No averaging or linear Y alias.
  for(unsigned y=0;y<360;++y)for(unsigned x=0;x<1280;++x){
    uint32_t v=0xa0000000u|(y<<12)|x;e.Update(msaa,x,y,1,1,true,v);
    for(unsigned s=0;s<2;++s){uint64_t expected=((2*y+s)/16*16+x/80)*1280+((2*y+s)%16)*80+x%80;
      Check(ClearedEdram::Word(msaa,x,y,s)==expected,"sample/tile address");}
  }
  Check(e.Read(single,1280,720,pixels),"complete physical clear not transferred");
  for(unsigned y=0;y<720;++y)for(unsigned x=0;x<1280;++x)
    Check(pixels[y*1280+x]==(0xa0000000u|((y/2)<<12)|x),"distinct clear data changed");
  e.Update({768,1280,1,true},0,0,1280,384,false);
  Check(e.Read(single,1280,720,pixels),"disjoint depth write damaged transfer");
  e.Update({0,1280,0,true},0,0,1,1,false);
  Check(!e.Read(single,1280,720,pixels),"overlapping depth write ignored");
  e.Update(msaa,0,0,1280,360,true,0x80402010);
  uint32_t uniform;
  Check(e.ReadUniformColor(single,1280,720,uniform)&&uniform==0x80402010,
        "uniform 2x clear must initialize a complete 1x alias");
  e.Update(single,7,11,1,1,false);
  Check(!e.ReadUniformColor(single,1280,720,uniform),"uniform alias overlaps an unknown write");
  Check(!e.Read(single,1280,720,pixels),"unknown draw write treated as clear");
  e.Update(single,7,11,1,1,true,0x01020304);
  Check(!e.ReadUniformColor(single,1280,720,uniform),"uniform alias accepts conflicting clear values");
  Check(e.Read(single,1280,720,pixels)&&pixels[11*1280+7]==0x01020304,"latest writer lost");
  Check(!e.Read({2047,1280,0,false},1280,720,pixels),"overflow transfer accepted");
  Check(ClearedEdram::Word({0,80,0,true},0,0,0)==40,"depth half-tile swap");
  ClearedEdram partial;partial.Update(msaa,0,0,1280,359,true,0);
  Check(!partial.Read(single,1280,720,pixels),"missing final row accepted");
  for(uint32_t mode=0;mode<3;++mode){
    ClearedEdram spans;L physical{0,320,0,false}, layout{0,320u>>(mode>=2),mode,false};
    spans.Update(physical,0,0,320,128,true,0x11223344);
    std::vector<uint32_t> reference(ClearedEdram::kWords,0x11223344);
    // Rectangle crosses both 80-sample tile and 16-sample row boundaries.
    spans.Update(layout,37,7,66,19,true,0xaabbccdd);
    for(uint32_t y=7;y<26;++y)for(uint32_t x=37;x<103;++x)for(uint32_t s=0;s<(1u<<mode);++s)
      reference[ClearedEdram::Word(layout,x,y,s)]=0xaabbccdd;
    Check(spans.Read(physical,320,128,pixels),"span clear lost known coverage");
    for(uint32_t y=0;y<128;++y)for(uint32_t x=0;x<320;++x)
      Check(pixels[y*320+x]==reference[ClearedEdram::Word(physical,x,y,0)],"span update differs from scalar addressing");
  }
  {
    ClearedEdram idem;L layout{0,1280,1,false};
    idem.Update(layout,0,0,1280,720,false);
    Check(idem.skipped_unknown_updates()==1&&idem.span_words_touched()==0,"empty invalidation walked words");
    idem.Update(layout,0,0,1280,720,true,0x11223344);
    Check(idem.active_known_tiles()>0,"clear lost tile counts");
    idem.Update(layout,0,0,1280,720,false);
    Check(!idem.active_known_tiles(),"invalidation retained known tiles");
    auto touched=idem.span_words_touched();auto start=std::chrono::steady_clock::now();
    for(unsigned i=0;i<10000;++i)idem.Update(layout,0,0,1280,720,false);
    auto us=std::chrono::duration<double,std::micro>(std::chrono::steady_clock::now()-start).count();
    Check(idem.span_words_touched()==touched&&idem.skipped_unknown_updates()==10001,"repeated invalidation walked words");
    std::cout<<"10000 repeated invalidations: "<<us<<" us, zero span words touched\n";
    idem.Update({1600,1280,0,false},0,0,1280,16,true,0x55667788);
    idem.Update(layout,16,16,32,32,true,0);
    idem.Update(layout,0,0,1280,720,false);
    Check(idem.Read({1600,1280,0,false},1280,16,pixels),"disjoint high-tile clear lost");
    Check(!idem.Read({0,1280,0,false},1280,720,pixels),"partial known clear falsely accepted");
    idem.Reset();Check(!idem.active_known_tiles()&&!idem.Read({1600,1280,0,false},1280,16,pixels),"reset retained authority");
  }
  {
    ClearedEdram tracker;std::vector<uint8_t> known(ClearedEdram::kWords,0);
    std::vector<uint32_t> values(ClearedEdram::kWords,0);
    auto scalar=[](L l,uint64_t x,uint64_t y,uint32_t sample){
      uint64_t sx=x*(l.msaa==2?2:1)+(sample/2),sy=y*(l.msaa?2:1)+(sample%2);
      auto pitch=(uint64_t(l.pitch_pixels)*(l.msaa==2?2:1)+79)/80;
      auto tile=uint64_t(l.base_tiles)+(sy/16)*pitch+sx/80;
      auto column=sx%80;if(l.depth)column=(column+40)%80;
      return tile*1280+(sy%16)*80+column;
    };
    auto compare=[&]{
      uint32_t active=0;
      for(uint64_t a=0;a<ClearedEdram::kWords;++a){uint32_t value=0;
        Check(tracker.ReadKnownWord(a,value)==bool(known[a]),"scalar known-word authority mismatch");
        if(known[a])Check(value==values[a],"scalar known clear value mismatch");
        if(a%1280==0){unsigned count=0;for(unsigned i=0;i<1280;++i)count+=bool(known[a+i]);
          active+=count!=0;Check(count==tracker.known_words_in_tile(a/1280),"per-tile known count drift");}
      }
      Check(active==tracker.active_known_tiles(),"tile known count drift");
    };
    auto update=[&](L l,uint32_t x,uint32_t y,uint32_t w,uint32_t h,bool clear,uint32_t value){
      tracker.Update(l,x,y,w,h,clear,value);
      for(uint64_t py=y;py<uint64_t(y)+h;++py)for(uint64_t px=x;px<uint64_t(x)+w;++px)
        for(uint32_t sample=0;sample<(1u<<l.msaa);++sample){auto a=scalar(l,px,py,sample);
          if(a<ClearedEdram::kWords){known[a]=clear&&!l.depth;if(known[a])values[a]=value;}}
    };
    update({0,640,0,false},0,0,640,100,true,0);compare();
    update({0,320,1,false},10,10,100,35,false,0);compare();
    update({0,320,1,false},10,10,100,35,false,0);compare();
    update({0,160,2,false},5,5,40,30,true,0xdeadbeef);compare();
    update({0,640,0,true},20,20,50,50,false,0);compare();
    update({2040,1280,0,false},0,0,1280,32,true,0x12345678);compare();
    update({2040,1280,0,false},0,0,1280,32,false,0);compare();
    update({100,256,0,false},0,0,256,64,true,0);compare();
    Check(tracker.Read({100,256,0,false},256,64,pixels),"zero-valued known clear unreadable");
    Check(std::all_of(pixels.begin(),pixels.end(),[](uint32_t x){return x==0;}),"zero clear changed");
    update({0,80,0,false},UINT32_MAX,0,1,1,true,0xffffffff);compare();
    update({2048,80,0,false},0,0,1,1,true,1);compare();
    // Deterministic transitions: empty -> full -> partial -> full -> empty
    update({50,80,0,false},0,0,80,16,true,0x11111111);compare();
    update({50,80,0,false},0,0,40,16,true,0x22222222);compare();
    update({50,80,0,false},0,0,80,16,true,0x33333333);compare();
    update({50,80,0,false},20,5,30,8,false,0);compare();
    update({50,80,0,false},0,0,80,16,false,0);compare();
    // Materialized flags must not reappear after a uniform clear/invalidation.
    update({60,80,0,false},0,0,1,1,true,0xaaaa1111);compare();
    update({60,80,0,false},0,0,80,16,true,0xbbbb2222);compare();
    update({60,80,0,false},0,0,80,16,false,0);compare();
    update({60,80,0,false},1,0,1,1,true,0xcccc3333);compare();
    {
      uint32_t value=0;
      Check(!tracker.ReadKnownWord(60ull*1280,value),"stale materialized flag resurrected");
      Check(tracker.ReadKnownWord(60ull*1280+1,value)&&value==0xcccc3333,"new partial clear lost");
      Check(!tracker.Read({60,80,0,false},2,1,pixels),"Read exposed stale backing flags");
    }
    update({62,80,0,false},0,0,80,16,true,0x0f0e0d0c);compare();
    update({62,80,0,true},0,0,20,16,false,0);compare();
    {
      uint32_t value=0;
      Check(tracker.ReadKnownWord(62ull*1280,value)&&value==0x0f0e0d0c,"depth swap damaged low lanes");
      Check(!tracker.ReadKnownWord(62ull*1280+40,value),"depth swap retained high lanes");
    }
    update({62,80,0,true},0,0,80,16,false,0);compare();
    update({61,80,2,false},0,0,40,8,true,0x99887766);compare();
    Check(tracker.Read({61,80,0,false},80,16,pixels),"4x uniform tile not readable by 1x alias");
    update({61,80,0,false},0,0,80,16,true,0);compare();
    auto stores=tracker.backing_flag_bytes_written()+tracker.backing_value_bytes_written();
    update({61,80,0,false},7,3,20,8,true,0);compare();
    Check(tracker.backing_flag_bytes_written()+tracker.backing_value_bytes_written()==stores,
          "same-value partial clear materialized uniform storage");
    uint32_t rng=0x1826ab;
    auto next=[&]{rng=rng*1664525u+1013904223u;return rng;};
    for(unsigned i=0;i<200;++i){
      L l{next()%32,80u*(1+next()%8),next()%3,bool(next()&1)};
      auto x=next()%170,y=next()%40,w=next()%60,h=next()%20;bool clear=next()&1;auto value=next();
      update(l,x,y,w,h,clear,value);if(i%20==0)compare();
    }
    compare();uint32_t ignored=0;Check(!tracker.ReadKnownWord(ClearedEdram::kWords,ignored),"out-of-range word accepted");
    tracker.Reset();std::fill(known.begin(),known.end(),0);compare();
    Check(!tracker.backing_flag_bytes_written()&&!tracker.backing_value_bytes_written()&&
          !tracker.flag_words_scanned()&&!tracker.uniform_tiles_updated(),"reset retained counters");
    // Reset may retain backing flags too: partial reuse must not expose them.
    update({60,80,0,false},2,0,1,1,true,0x77777777);compare();
    tracker.Reset();std::fill(known.begin(),known.end(),0);compare();
    L hd{0,1280,1,false};
    update(hd,0,0,1280,720,true,0x11223344);compare();
    update(hd,0,0,1280,720,true,0);compare();
    update(hd,0,0,1280,720,false,0);compare();
    Check(tracker.backing_flag_bytes_written()==0&&tracker.backing_value_bytes_written()==0&&
          tracker.flag_words_scanned()==0&&tracker.backing_initialization_bytes()==0,
          "aligned full-tile workload touched backing arrays");
    Check(tracker.span_words_touched()==3ull*1280*1440,"logical tile span accounting");
    update({720,1024,0,false},0,0,1024,1024,true,0xffffffff);compare();
    update({720,1024,0,false},64,64,512,512,false,0);compare();
    update({0,1280,0,false},0,0,1280,720,true,0);compare();
    update({0,1280,0,false},16,16,120,40,true,0xff00ff00);compare();
    update({2044,320,0,false},0,0,320,32,true,0x44332211);compare();
    update({2044,320,0,false},80,0,160,16,false,0);compare();
    std::cout<<"Logical span words="<<tracker.span_words_touched()
             <<" flag bytes written="<<tracker.backing_flag_bytes_written()
             <<" value bytes written="<<tracker.backing_value_bytes_written()
             <<" flags scanned="<<tracker.flag_words_scanned()
             <<" uniform tile operations="<<tracker.uniform_tiles_updated()<<'\n';
  }
  std::cout<<"EDRAM clear-word transfer, aliases, idempotent invalidation and independent scalar reference pass\n";return 0;
}catch(const std::exception& e){std::cerr<<e.what()<<'\n';return 1;}
