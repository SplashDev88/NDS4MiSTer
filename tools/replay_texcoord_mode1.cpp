// SPDX-License-Identifier: GPL-3.0-or-later
// Replay captured VTX1 GPU snapshots and two normalized command frames.
// Fixtures contain user-supplied game data and are never bundled.
#include "NDS.h"
#include "GPU_Soft.h"
#include "GPU3D_Soft.h"
#include <algorithm>
#include <cstdint>
#include <cstdio>
#include <ctime>
#include <fstream>
#include <memory>
#include <stdexcept>
#include <string>
#include <vector>
using namespace melonDS;

static std::vector<u32> result(const GPU3D& g) {
    std::vector<u32> out{g.NumPolygons,g.NumVertices,g.NumOpaquePolygons, u32(g.PolygonPipeline), u32(g.VertexSlotCounter), u32(g.VertexSlotsFree), g.DispCnt, g.LastStripPolygon ? u32(g.LastStripPolygon-g.CurPolygonRAM) : ~0u};
    for(unsigned i=0;i<g.NumPolygons;++i) {
        const auto& p=g.CurPolygonRAM[i];
        out.insert(out.end(),{p.NumVertices,p.SortKey,p.Attr,p.TexParam,p.TexPalette,
                   u32(p.YTop),u32(p.YBottom),u32(p.XTop),u32(p.XBottom),p.VTop,p.VBottom,
                   u32(p.Type),p.FacingView,p.WBuffer,p.Degenerate,p.Translucent,p.IsShadow,p.IsShadowMask});
        for(unsigned j=0;j<p.NumVertices;++j) {
            const auto& v=*p.Vertices[j];
            out.insert(out.end(),{u32(v.FinalPosition[0]),u32(v.FinalPosition[1]),u32(v.HiresPosition[0]),
                u32(v.HiresPosition[1]),u32(p.FinalZ[j]),u32(p.FinalW[j]),u32(v.FinalColor[0]),
                u32(v.FinalColor[1]),u32(v.FinalColor[2]),u32(v.Position[0]),u32(v.Position[1]),u32(v.Position[2]),u32(v.Position[3]), u32(v.Color[0]),u32(v.Color[1]),u32(v.Color[2]), u32(s32(v.TexCoords[0])),u32(s32(v.TexCoords[1])),v.Clipped,u32(&v-g.CurVertexRAM)});
        }
    }
    return out;
}



struct Entry { u32 opcode, param; };
struct Slice { s32 cycles; std::vector<Entry> commands; };
using Frame = std::vector<Slice>;

static void require(bool value,const char* error) {
    if (!value) throw std::runtime_error(error);
}
static u64 cpu_time() {
    timespec ts{};
    clock_gettime(CLOCK_PROCESS_CPUTIME_ID,&ts);
    return u64(ts.tv_sec)*1000000000+ts.tv_nsec;
}
static u32 read_word(std::ifstream& in) {
    u32 value;
    require(bool(in.read(reinterpret_cast<char*>(&value),sizeof(value))),"short word");
    return value;
}

int main(int argc,char** argv) try {
    if (argc!=3 && argc!=4) return 2;
    const unsigned repeats=std::stoul(argv[2]);
    require(repeats>0 && repeats<=512,"bad repeat count");
    std::ifstream in(argv[1],std::ios::binary);
    require(read_word(in)==0x31585456,"wrong fixture format");
    const auto size=read_word(in);
    require(size>10000 && size<4000000,"invalid GPU snapshot size");
    std::vector<u8> snapshot(size);
    require(bool(in.read(reinterpret_cast<char*>(snapshot.data()),size)),"short snapshot");
    std::vector<Frame> frames;
    for (unsigned i=0;i<2;++i) {
        const unsigned count=read_word(in);
        require(count>100 && count<32768,"invalid word count");
        frames.emplace_back();
        for (unsigned j=0;j<count;++j) {
            const auto tag=read_word(in),val=read_word(in);
            if (tag==0xff) frames.back().push_back({s32(val),{}});
            else {
                require(tag<0x73 && !frames.back().empty(),"bad slice");
                frames.back().back().commands.push_back({tag,val});
            }
        }
    }
    require(in.peek()==std::ifstream::traits_type::eof(),"trailing data");
    NDSArgs args;args.JIT=std::nullopt;
    auto nds=std::make_unique<NDS>(std::move(args));
    nds->Reset();
    auto& g=nds->GPU.GPU3D;
    auto& renderer=static_cast<SoftRenderer&>(nds->GetRenderer());
    RendererSettings settings{};settings.ScaleFactor=1;settings.FullFrame3D=true;
    renderer.SetRenderSettings(settings);
    auto& raster=static_cast<SoftRenderer3D&>(*renderer.Rend3D);
    std::ofstream out;
    if (argc==4) out.open(argv[3],std::ios::binary);
    unsigned polys=0, words=0, runs=0;
    u64 modes[4]{}, identity=0;
    u64 elapsed=0,checksum=14695981039346656037ULL;
    for (unsigned pass=0;pass<=repeats;++pass) {
        Savestate saved(snapshot.data(),size,false);nds->GPU.DoSavestate(&saved);
        require(!saved.Error,"bad GPU state");
        // The snapshot supplies this room's register/matrix state. The captured
        // command blocks start at a separate VBlank. Start from an empty input queue.
        g.SetExternalCommandReplay(false);g.SetExternalCommandReplay(true);
        g.SetEnabled(true,true);g.SetLightingResultReuseEnabled(true);
        g.SetHighResolutionCoordinatesEnabled(false);
        g.CmdPIPE.Clear();g.CmdFIFO.Clear();g.CmdStallQueue.Clear();g.ExternalOverflow.clear();
        g.NumTestCommands=g.NumPushPopCommands=g.ExecParamCount=0;
        g.FlushRequest=1;g.VBlank();
        g.VertexNum=g.VertexNumInPoly=g.NumConsecutivePolygons=0;g.LastStripPolygon=nullptr;
        g.VertexPipeline=g.PolygonPipeline=g.NormalPipeline=g.VertexSlotCounter=0;
        g.VertexSlotsFree=1;g.CycleCount=0;
        unsigned matrixMode=g.MatrixMode, textureMode=g.TexParam>>30, matrixWords=0;
        bool knownIdentity=false;
        for (const auto& frame:frames) {
            for (const auto& slice:frame) {
                for (const auto& e:slice.commands) {
                    if (!pass) {
                        if(e.opcode==0x10)matrixMode=e.param&3;
                        if(e.opcode==0x2a)textureMode=e.param>>30;
                        if(e.opcode==0x22) {
                            ++modes[textureMode];
                            identity+=textureMode==1 && knownIdentity;
                        }
                        if(matrixMode==3 && e.opcode==0x15)knownIdentity=true;
                        if(matrixMode==3 && (e.opcode==0x12 || e.opcode==0x14))knownIdentity=false;
                        if(e.opcode>=0x16 && e.opcode<=0x1c) {
                            const unsigned counts[]={16,12,16,12,9,3,3};
                            if(++matrixWords==counts[e.opcode-0x16]) {
                                if(matrixMode==3)knownIdentity=false;
                                matrixWords=0;
                            }
                        }
                    }
                    g.WriteExternalNormalizedCommand(e.opcode,e.param);
                }
                g.CycleCount=slice.cycles;
                g.Timestamp=nds->ARM9Timestamp >> nds->ARM9ClockShift;
                const auto begin=cpu_time();
                g.Run();
                const auto end=cpu_time();
                if(pass) elapsed+=end-begin;
                require(g.ExternalCommandsEmpty(),"recorded slice failed to drain");
                if (!pass) {
                    ++runs;words+=slice.commands.size();
                    if (out.is_open()) {
                        const u32 state[]={g.GXStat,u32(g.CycleCount),g.ExecParamCount,g.FlushRequest,
                            u32(g.VertexPipeline),u32(g.NormalPipeline),u32(g.PolygonPipeline),
                            u32(g.VertexSlotsFree),u32(g.VertexSlotCounter),g.NumVertices,g.NumPolygons};
                        out.write(reinterpret_cast<const char*>(state),sizeof(state));
                        out.write(reinterpret_cast<const char*>(g.ExecParams),sizeof(g.ExecParams));
                    }
                }
            }
            if (!pass) {
                auto geometry=result(g);
                polys+=g.NumPolygons;
                const u32 n=geometry.size();
                for (auto word:geometry)checksum=(checksum^word)*1099511628211ULL;
                if(out.is_open()) {
                    out.write(reinterpret_cast<const char*>(&n),sizeof(n));
                    out.write(reinterpret_cast<const char*>(geometry.data()),n*4);
                }
            }
            g.VBlank();
            if (!pass && out.is_open()) {
                raster.RenderFrame();raster.FinishRendering();
                for (const auto* plane : {raster.ColorBuffer,raster.DepthBuffer,raster.AttrBuffer})
                    for (unsigned layer=0;layer<2;++layer)
                        for (unsigned y=0;y<192;++y)
                            out.write(reinterpret_cast<const char*>(plane+layer*raster.BufferSize+(y+1)*258+1),256*4);
            }
        }
    }
    require(polys>=150 && words>8000 && runs>30,"insufficient rendered geometry");
    require(!out.is_open() || bool(out),"output failed");
    std::printf("GX_GEOMETRY %u %u %u\nGX_OUTPUT %llu\nGX_BENCH %u %llu %.9f\n",
       polys,words,runs,(unsigned long long)checksum,repeats,(unsigned long long)checksum,elapsed*1.e-9);
    std::printf("GX_TEXCOORD_CENSUS %llu %llu %llu %llu identity=%llu\n",
        (unsigned long long)modes[0],(unsigned long long)modes[1],
        (unsigned long long)modes[2],(unsigned long long)modes[3],(unsigned long long)identity);
    return 0;
} catch(const std::exception& e) { std::fprintf(stderr,"%s\n",e.what());return 1; }
