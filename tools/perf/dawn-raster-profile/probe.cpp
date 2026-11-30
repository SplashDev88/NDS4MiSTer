#include "NDS.h"
#include "GPU_Soft.h"
#include "GPU3D_Soft.h"
#include <array>
#include <chrono>
#include <cstdio>
#include <cstdlib>
#include <fstream>
#include <memory>
#include <stdexcept>
#include <string>
#include <vector>
using namespace melonDS;
#include "workload.inc"

template<class G> static auto coverage(G& gpu,bool enabled,int) -> decltype(gpu.SetTileDepthBoundsEnabled(enabled),void()) { gpu.SetTileDepthBoundsEnabled(enabled); }
template<class G> static void coverage(G&,bool,long) {}
int main(int argc,char** argv) try {
    if(argc!=5) return 2;
    const std::string scene=argv[1];
    const bool exact=std::string(argv[2])=="exact";
    const bool dual=std::stoi(argv[exact?3:4])!=0;
    if(dual) setenv("NDS4MISTER_DUAL_CORE_3D","1",1);
    else unsetenv("NDS4MISTER_DUAL_CORE_3D");
    NDSArgs args;
    args.JIT=std::nullopt;
    auto n=std::make_unique<NDS>(std::move(args));
    n->Reset();
    auto& renderer=n->GetRenderer();
    auto& gpu=n->GPU;
    auto& g=gpu.GPU3D;
    std::ifstream file(scene,std::ios::binary|std::ios::ate);
    if(!file || file.tellg()<=0 || file.tellg()>64000000) return 2;
    std::vector<u8> raw(static_cast<size_t>(file.tellg()));
    file.seekg(0);
    if(!file.read(reinterpret_cast<char*>(raw.data()),raw.size())) return 2;
    Savestate state(raw.data(),raw.size(),false);
    gpu.DoSavestate(&state);
    if(state.Error) return 2;
    g.SetEnabled(true,true);
    g.SetExternalCommandReplay(true);
    const bool dawn = scene.find("castlevania") != std::string::npos &&
                      scene.find("nsmb") == std::string::npos && scene.find("kart") == std::string::npos;
    g.SetIntegralTextureSpansEnabled(dawn);
    coverage(g,dawn,0);
    g.SetApproximateFactorsEnabled(scene.find("kart")!=std::string::npos);
    if (!exact) g.RenderDispCnt = (g.RenderDispCnt|1u) & ~(16u|32u|128u|(1u<<14));
    g.SetDrawPositionReuseEnabled();
    RendererSettings cfg{};
    cfg.Threaded=dual;
    cfg.ScaleFactor=1;
    cfg.FullFrame3D=true;
    cfg.PackedOutput=true;
    renderer.SetRenderSettings(cfg);
    renderer.Finish3DRendering();
    auto& soft=*static_cast<SoftRenderer3D*>(static_cast<SoftRenderer&>(renderer).Rend3D.get());
    soft.DisabledEffectBits &= ~(16u|32u|128u|(1u<<14));
    const int stride = soft.ScanlineWidth;
    const int firstGuard = soft.FirstPixelOffset - stride - 1;
    if (stride != 258) {
        for (const auto* plane : {soft.ColorBuffer,soft.DepthBuffer,soft.AttrBuffer}) {
            for (int row=0;row<2*soft.NumScanlines;++row) {
                const auto address=reinterpret_cast<uintptr_t>(plane+row*stride+firstGuard+1);
                if (address%16) throw std::runtime_error("row not vector aligned");
            }
        }
    }
    auto render=[&] {
        g.RenderFrameIdentical=false;
        renderer.Start3DRendering();
        renderer.Finish3DRendering();
    };
    if(exact) {
        std::ofstream dump(argv[4],std::ios::binary);
        const u32 baseDisp=g.RenderDispCnt & ~(16u|32u|128u|(1u<<14));
        unsigned shadowCount=0;
        for (unsigned frame=0;frame<8;++frame) {
            const u32 modes[]={0,16,32,16|32,128,1u<<14,0,16|32};
            g.RenderDispCnt = baseDisp | modes[frame];
            coverage(g,dawn && frame != 3,0);
            g.SetTextureOpacityEnabled(frame==2 || frame==3 || frame==4);
            soft.AlternateRowsRequested=frame==6;
            soft.QuarterRequested=false;
            soft.TinyRequested=false;
            if (frame==7) {
                for (unsigned i=0;i+1<g.RenderNumPolygons;i+=47) {
                    auto* mask=g.RenderPolygonRAM[i];
                    auto* shadow=g.RenderPolygonRAM[i+1];
                    mask->IsShadowMask=true; mask->IsShadow=false;
                    mask->Attr=(mask->Attr&~(0x3f000030u))|0x30u;
                    shadow->IsShadow=true; shadow->IsShadowMask=false;
                    shadow->Attr=(shadow->Attr&~(0x3f000030u))|0x01000030u;
                    shadowCount++;
                }
            }
            g.RenderClearAttr2=(g.RenderClearAttr2&0xffff0000u)|(0x7000u+frame);
            g.RenderClearAttr1=(g.RenderClearAttr1&0xc0ffffffu)|((frame+1u)<<24);
            render();
            if ((soft.EffectiveDispCnt & (16|32|128|(1u<<14))) != modes[frame] ||
                (frame==7 && !soft.LowerLayerBufferSize))
                throw std::runtime_error("requested render mode inactive");
            u64 native[3];
            soft.GetNativeBufferHashes(native);
            int index=0;
            for (const u32* p : {soft.ColorBuffer,soft.DepthBuffer,soft.AttrBuffer}) {
                u64 hash=1469598103934665603ULL;
                for(int row=0;row<soft.NumScanlines*2;++row) {
                    const u32* guarded=p+row*stride+firstGuard;
                    dump.write(reinterpret_cast<const char*>(guarded),258*sizeof(u32));
                    for (int x=0;x<258;++x) hash=(hash^guarded[x])*1099511628211ULL;
                }
                if (hash!=native[index++]) throw std::runtime_error("buffer hash contract changed");
            }
            g.RenderXPos=frame%3==0?0:frame%3==1?11:505;
            for (int y=0;y<192;++y) {
                const u32* pixels=renderer.Get3DScanline(y);
                dump.write(reinterpret_cast<const char*>(pixels),256*sizeof(u32));
            }
            g.RenderXPos=0;
        }
        dump.close();
        if (!dump) return 2;
        std::printf("FRAMES 8 %u %u\n",g.RenderNumPolygons,shadowCount);
    } else {
        if(!g.RenderNumPolygons || std::stoi(argv[3])!=0) return 2;
        g.RenderDispCnt=(g.RenderDispCnt|1u)&~(16u|32u|128u|(1u<<14));
        const auto* workload=(scene.find("bat")!=std::string::npos || scene.find("C9_BAT_SEQUENCE")!=std::string::npos)?batWork:fightWork;
        const unsigned count=g.RenderNumPolygons;
        unsigned writes=0;
        const unsigned frames=std::stoul(argv[2]);
        double us=0;
        render();
        for(unsigned i=0;i<frames;++i) {
            const auto w=workload[i%24];
            const u32 same=u64(w.equal)*count/w.total;
            const u32 rotate=(i*37+i/24*11)%count;
            for(unsigned j=same;j<count;++j)
                g.RenderPolygonRAM[(j+rotate)%count]->SortKey^=0x10208401u;
            if(w.retained<w.equal) {
                for(unsigned j=0;j<count;j+=11) {
                    const auto& p=*g.RenderPolygonRAM[(j+rotate)%count];
                    const auto format=(p.TexParam>>26)&7u;
                    if(!format) continue;
                    const bool palette=(i&1) && format!=7;
                    const u32 address=palette?((p.TexPalette<<(format==2?3:4))&0x1ffffu):((p.TexParam&0xffffu)<<3);
                    const u32 mapping=palette?gpu.VRAMMap_TexPal[address>>14]:gpu.VRAMMap_Texture[address>>17];
                    if(!mapping) continue;
                    const unsigned bank=__builtin_ctz(mapping);
                    const unsigned offset=address&gpu.VRAMMask[bank];
                    gpu.VRAM[bank][offset]^=u8(1u<<(j%7));
                    gpu.VRAMDirty[bank][offset/VRAMDirtyGranularity]=true;
                    ++writes;
                }
            }
            auto start=std::chrono::steady_clock::now();
            render();
            us+=std::chrono::duration<double,std::micro>(std::chrono::steady_clock::now()-start).count();
        }
        if(!writes || soft.BackgroundRowFrames<frames) throw std::runtime_error("missing moving redraws");
        u64 h[3];
        soft.GetNativeBufferHashes(h);
        std::printf("R %u %u %.4f %llu %llu %llu %u\n",count,frames,us/frames,
                    (unsigned long long)h[0],(unsigned long long)h[1],(unsigned long long)h[2],
                    soft.EffectiveDispCnt&16);
    }
    std::printf("W %u %u %llu\n",unsigned(soft.RenderThreadRunning.load()),
                unsigned(soft.ParallelRasterThreadRunning.load()),(unsigned long long)soft.ParallelRasterJobs.load());
    return 0;
} catch(const std::exception& e) {std::fprintf(stderr,"%s\n",e.what());return 1;}
