// SPDX-License-Identifier: GPL-3.0-only
#pragma once
#include "compact_producer.h"
#include "../../third_party/melonDS/src/GPU3D_Soft.h"
namespace fpga3d {
// Experimental, invoked only explicitly. No hardware ownership or MMIO here.
// SetupRenderPolygons, BuildScanlinePolygonLists and texture binding must precede
// build(). On failure the caller must restore raster setup before fallback,
// exactly as for the existing expanded producer. Never publish partial words.
struct CompactRenderer {
 static std::optional<RectangleTile> tile(const melonDS::SoftRenderer3D& r,
     const melonDS::SoftRenderer3D::RendererPolygon& rp,unsigned first,unsigned end){
  const auto& ps=rp.PixelState;const auto& p=*rp.PolyData;
  // TileFirstRow certifies cyclic corners, equal W/Z, constant white color,
  // no wrapping, integral one-texel steps, and the complete texture footprint.
  // Retain explicit wire-contract restrictions, including attributes whose
  // software effect might be redundant but whose command bits are observable.
  if(!rp.TileFirstRow || !ps.PreparedRectangle || ps.PolyAlpha!=31 ||
     !ps.TextureEnabled || !ps.CachedModulate || !ps.ConstantVertexColor ||
     ps.TextureWrapFlags || ps.BlendMode || p.IsShadow || p.IsShadowMask ||
     (p.Attr&((1u<<11)|(1u<<14))) || first>=end || end>192 ||
     rp.SlopeL.Increment || rp.SlopeR.Increment || rp.RectangleStepT ||
     (rp.RectangleStepS!=16 && rp.RectangleStepS!=-16))return std::nullopt;
  const auto* v=p.Vertices[rp.CurVL];const auto* color=v->FinalColor;
  const int width=rp.XR-rp.XL,startX=std::clamp(rp.XL,0,256),endX=std::clamp(rp.XR,0,256);
  const int stepT=rp.TileRowStride<0?-16:16;
  const int s=int(v->TexCoords[0])+(startX-rp.XL)*rp.RectangleStepS;
  const int t=int(v->TexCoords[1])+(int(first)-p.YTop)*stepT;
  const int lastT=t+(int(end-first)-1)*stepT;
  const auto binding=r.FpgaFrame.textureOffsets.find(ps.TexturePixels);
  if(width<2 || width>256 || startX>=endX || binding==r.FpgaFrame.textureOffsets.end() ||
     color[0]!=color[1] || color[0]!=color[2] || unsigned(color[0])>511 ||
     p.FinalW[0]>65535 || (p.FinalW[0]&127) || p.FinalZ[0]>0xffffff ||
     s<-32768 || s>32767 || t<-32768 || t>32767 || lastT<-32768 || lastT>32767 ||
     r.GPU3D.RenderAlphaRef>=31)return std::nullopt;
  const auto texture=binding->second,base=texture&~3u;
  const unsigned shiftS=ps.TextureWidthShift,shiftT=__builtin_ctz(unsigned(ps.TextureHeight));
  if(base<Textures || base>=Textures+TextureBytes || (base&7) || (texture&3)==3 ||
     ((texture&1) && (base&63)) || shiftS<3 || shiftS>10 || shiftT<3 || shiftT>10)return std::nullopt;
  const unsigned flags=Linear|Textured|(p.WBuffer?WBuffer:0)|(p.FacingView?Front:Back);
  RectangleTile d{};
  d[0]=unsigned(startX)|(unsigned(endX)<<16);
  d[1]=unsigned(width)|(unsigned(startX-rp.XL)<<16);
  d[2]=p.FinalZ[0]|(flags<<24);d[3]=p.FinalW[0]|(p.FinalW[0]<<16);
  d[4]=((base-Textures)>>3)|((shiftS-3)<<17)|((shiftT-3)<<20)|((texture&3)<<23);
  d[5]=uint16_t(s)|(uint32_t(uint16_t(t))<<16);
  d[6]=((rp.PolyAttr>>24)&63)|((rp.PolyAttr&16)?64:0)|((rp.PolyAttr&0x8000)?128:0)|
    (first<<8)|(end<<16)|((rp.RectangleStepS<0)?1u<<25:0)|((stepT<0)?1u<<26:0)|
    ((int(first)==p.YTop)?1u<<27:0)|((int(end)==p.YBottom && int(end)-1!=p.YTop)?1u<<28:0);
  d[7]=unsigned(std::clamp(rp.XL+1,0,256))|(unsigned(std::clamp(rp.XR-1,0,256))<<9)|
    (r.GPU3D.RenderAlphaRef<<18)|(unsigned(color[0])<<23);
  return d;
 }
 static bool build(melonDS::SoftRenderer3D& r,CompactProducer& out,bool packedCache=false){
  if(!r.FullFrameCompletion || r.AlternateRows || r.Quarter || r.Tiny ||
     (r.EffectiveDispCnt&(1u<<14)) || r.CurrentPolygonCount>768 ||
     r.FpgaFrame.active || r.FpgaFrame.recyclePublished ||
     !r.FpgaFrame.valid || !r.FpgaEmitting)return false;
  const bool savedCache=r.FpgaSpanCacheEnabled;r.FpgaSpanCacheEnabled=packedCache;
  struct Restore {bool& target;bool value;~Restore(){target=value;}} restore{r.FpgaSpanCacheEnabled,savedCache};
  Restore restorePacked{r.FpgaFrame.recyclePublished,false};
  try{
   out.reset(r.CurrentPolygonCount,r.FpgaFrame.commands);r.FpgaFrame.commands.clear();
   r.FpgaFrame.packedCommands.clear();r.FpgaFrame.published=0;
   r.FpgaFrame.recyclePublished=packedCache;
   if(packedCache)r.PrepareFpgaSpanCache();
   for(int i=0;i<r.CurrentPolygonCount;i++){
    const auto first=r.PolygonFirstScanline[i],end=r.PolygonEndScanline[i];
    const auto d=tile(r,r.PolygonList[i],first,end);out.polygon(i,first,end,d?&*d:nullptr);
   }
   for(unsigned y=0;y<192;y++){
    const auto offset=r.FirstPixelOffset+y*r.ScanlineWidth;
    const auto clearCommand=clear(y,r.ColorBuffer[offset],r.DepthBuffer[offset],
      (r.AttrBuffer[offset]&16)!=0,r.AttrBuffer[offset],r.EffectiveDispCnt);
    for(unsigned word=0;word<unsigned(r.CurrentPolygonCount+31)/32;word++){
     auto active=out.mask(y,word);
     while(active){
      const unsigned i=word*32+__builtin_ctz(active);active&=active-1;
      auto& rp=r.PolygonList[i];
      if(out.tiled(i)){
       r.PrevIsShadowMask=false;
       r.FinalPassMinX[y]=std::min<uint16_t>(r.FinalPassMinX[y],std::clamp(rp.XL,0,256));
       r.FinalPassMaxX[y]=std::max<uint16_t>(r.FinalPassMaxX[y],std::clamp(rp.XR,0,256));
      }else{
       r.FpgaFrame.commands.clear();r.FpgaFrame.packedCommands.clear();
       if(rp.PolyData->IsShadowMask)
        r.RenderShadowMaskScanline(&rp,y,r.PrevIsShadowMask,r.StencilBuffer,0,256);
       else r.RenderFpgaPolygonScanline(&rp,y,r.PrevIsShadowMask,r.StencilBuffer,
         0,256,r.FinalPassMinX,r.FinalPassMaxX);
       if(!r.FpgaFrame.valid)return false;
       if(packedCache)out.packedRow(i,y,r.FpgaFrame.packedCommands);
       else out.row(i,y,r.FpgaFrame.commands);
      }
     }
    }
    const bool fogClear=(r.EffectiveDispCnt&128) && (r.GPU3D.RenderClearAttr1&(1u<<15));
    out.line(y,clearCommand,flush(y,fogClear?0:std::min(r.FinalPassMinX[y],r.FinalPassMaxX[y]),
      fogClear?256:r.FinalPassMaxX[y]));
   }
   out.finish();r.FpgaFrame.commands.clear();return true;
  }catch(const std::invalid_argument&){r.FpgaFrame.commands.clear();return false;}
 }
};
}
