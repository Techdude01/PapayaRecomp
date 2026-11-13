#pragma once
// Offline inspection of the real ImGui draw lists. No window, GPU or guest.
#include <imgui.h>
#include <algorithm>
#include <array>
#include <cmath>
#include <filesystem>
#include <fstream>
#include <vector>

inline void WriteLauncherPreview(const std::filesystem::path& file,
                                 const unsigned char* atlas, int aw, int ah) {
  const auto* data = ImGui::GetDrawData();
  const int width = int(data->DisplaySize.x), height = int(data->DisplaySize.y);
  std::vector<unsigned char> rgb(size_t(width)*height*3, 0);
  auto edge = [](ImVec2 a, ImVec2 b, ImVec2 p) { return (b.x-a.x)*(p.y-a.y)-(b.y-a.y)*(p.x-a.x); };
  auto color = [](ImU32 packed, int channel) { return float((packed >> (channel*8)) & 255)/255; };
  for (const auto* list : data->CmdLists) for (const auto& cmd : list->CmdBuffer) {
    if (cmd.UserCallback) continue;
    for (unsigned i=0; i<cmd.ElemCount; i+=3) {
      const auto& a=list->VtxBuffer[cmd.VtxOffset+list->IdxBuffer[cmd.IdxOffset+i]];
      const auto& b=list->VtxBuffer[cmd.VtxOffset+list->IdxBuffer[cmd.IdxOffset+i+1]];
      const auto& c=list->VtxBuffer[cmd.VtxOffset+list->IdxBuffer[cmd.IdxOffset+i+2]];
      const float area=edge(a.pos,b.pos,c.pos); if (std::abs(area)<1e-6f) continue;
      int x0=std::max({0,int(std::floor(std::min({a.pos.x,b.pos.x,c.pos.x}))),int(std::ceil(cmd.ClipRect.x))});
      int y0=std::max({0,int(std::floor(std::min({a.pos.y,b.pos.y,c.pos.y}))),int(std::ceil(cmd.ClipRect.y))});
      int x1=std::min({width,int(std::ceil(std::max({a.pos.x,b.pos.x,c.pos.x}))),int(cmd.ClipRect.z)});
      int y1=std::min({height,int(std::ceil(std::max({a.pos.y,b.pos.y,c.pos.y}))),int(cmd.ClipRect.w)});
      for (int y=y0;y<y1;++y) for (int x=x0;x<x1;++x) {
        ImVec2 p(x+.5f,y+.5f);
        float wa=edge(b.pos,c.pos,p)/area, wb=edge(c.pos,a.pos,p)/area, wc=1-wa-wb;
        if (wa<0 || wb<0 || wc<0) continue;
        float u=(wa*a.uv.x+wb*b.uv.x+wc*c.uv.x)*aw-.5f;
        float v=(wa*a.uv.y+wb*b.uv.y+wc*c.uv.y)*ah-.5f;
        int tx=int(std::floor(u)),ty=int(std::floor(v)); float fx=u-tx,fy=v-ty;
        std::array<float,4> tex{};
        for (int j=0;j<2;++j) for (int k=0;k<2;++k) {
          float weight=(k?fx:1-fx)*(j?fy:1-fy);
          size_t at=(size_t(std::clamp(ty+j,0,ah-1))*aw+std::clamp(tx+k,0,aw-1))*4;
          for (int ch=0;ch<4;++ch) tex[ch]+=weight*atlas[at+ch]/255;
        }
        float alpha=tex[3]*(wa*color(a.col,3)+wb*color(b.col,3)+wc*color(c.col,3));
        size_t dest=(size_t(y)*width+x)*3;
        for (int ch=0;ch<3;++ch) {
          float source=tex[ch]*(wa*color(a.col,ch)+wb*color(b.col,ch)+wc*color(c.col,ch));
          rgb[dest+ch]=static_cast<unsigned char>(std::clamp(source*alpha*255+rgb[dest+ch]*(1-alpha),0.f,255.f));
        }
      }
    }
  }
  std::ofstream out(file,std::ios::binary);
  out << "P6\n" << width << ' ' << height << "\n255\n";
  out.write(reinterpret_cast<const char*>(rgb.data()),rgb.size());
}
