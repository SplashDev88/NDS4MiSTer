// SPDX-License-Identifier: GPL-3.0-only
// Exercise the real renderer against its raw-palette path, including both
// layer planes. Test-only access does not change production object layout.
#include <bits/stdc++.h>
#define private public
#include "NDS.h"
#include "GPU_Soft.h"
#include "GPU2D_Soft.h"
#undef private
using namespace melonDS;
static uint32_t seed = 0x5719a3c5u;
static uint32_t random32() { seed ^= seed << 13; seed ^= seed >> 17; seed ^= seed << 5; return seed; }
static u32 referenceColor(u16 raw)
{
    return ((raw & 31u) << 1) | ((((raw >> 5) & 31u) * 2 + (raw >> 15)) << 8)
        | (((raw >> 10) & 31u) << 17);
}

static void paletteEdges(NDS& nds)
{
    auto& gpu=nds.GPU;
    auto& renderer=static_cast<SoftRenderer&>(nds.GetRenderer());
    RendererSettings cfg{};cfg.ScaleFactor=1;cfg.FullFrame3D=true;cfg.PackedOutput=true;
    cfg.TrustedPaletteRevisions=true;
    renderer.SetRenderSettings(cfg);
    auto inspect=[&]() {
        for (unsigned engine=0;engine<2;++engine) {
            auto* r=static_cast<SoftRenderer2D*>((engine?renderer.Rend2D_B:renderer.Rend2D_A).get());
            const auto* words=reinterpret_cast<const u16*>(gpu.Palette+engine*1024);
            if (r->StandardPaletteRevision != (cfg.TrustedPaletteRevisions ?
                    &gpu.ExternalRenderPaletteRevision[engine*2] : nullptr))
                throw std::runtime_error("wrong engine revision");
            r->StandardPaletteChecked=false;
            auto* converted=r->GetStandardBGColors(words);
            for (unsigned i=0;i<256;++i)
                if (converted[i]!=referenceColor(words[i])) throw std::runtime_error("stale standard palette");
        }
    };
    inspect();
    // Include every raw color (including bit 15) on both engines.
    for(unsigned page=0;page<256;++page) {
        const unsigned engine=page&1;
        for(unsigned e=0;e<2;++e){
            unsigned off=1024*(engine^e);
            auto* p=reinterpret_cast<u16*>(gpu.Palette+off);
            for(unsigned i=0;i<256;++i)p[i]=u16((page<<8)|i);
            const u64 other=gpu.ExternalRenderPaletteRevision[(engine^e^1)*2];
            gpu.MarkExternalRenderPalette(off,512);
            if (other!=gpu.ExternalRenderPaletteRevision[(engine^e^1)*2])
                throw std::runtime_error("engine revisions not independent");
            inspect();inspect();
        }
    }
    Savestate saved;
    gpu.DoSavestate(&saved);
    saved.Finish();
    if(saved.Error)throw std::runtime_error("GPU save");
    gpu.WritePalette<u16>(0,0x8337);
    gpu.MarkExternalRenderPalette(0,2);
    gpu.WritePalette<u16>(1026,0x342a);
    gpu.MarkExternalRenderPalette(1026,2);
    inspect();
    // Restore while both caches have valid expansions of the mutated values.
    Savestate load(saved.Buffer(),saved.Length(),false);
    gpu.DoSavestate(&load);
    if(load.Error)throw std::runtime_error("GPU load");
    inspect();
    const auto bgA=gpu.ExternalRenderPaletteRevision[0], bgB=gpu.ExternalRenderPaletteRevision[2];
    gpu.MarkExternalRenderPalette(512,2);
    gpu.MarkExternalRenderPalette(1536,4);
    if(bgA!=gpu.ExternalRenderPaletteRevision[0] || bgB!=gpu.ExternalRenderPaletteRevision[2])
        throw std::runtime_error("OBJ write changed BG revision");
    inspect();
    cfg.TrustedPaletteRevisions=false;renderer.SetRenderSettings(cfg);
    reinterpret_cast<u16*>(gpu.Palette)[27]^=0x8000;
    reinterpret_cast<u16*>(gpu.Palette+1024)[119]^=0x2e6e;
    inspect();
    cfg.TrustedPaletteRevisions=true;renderer.SetRenderSettings(cfg);inspect();
    nds.Reset();inspect();
    std::puts("PALETTE_REVISION_LIFECYCLE_PASS");
}

static void paletteScanlines(NDS& nds)
{
    nds.Reset();
    auto& gpu=nds.GPU;
    auto& parent=static_cast<SoftRenderer&>(nds.GetRenderer());
    std::array<std::unique_ptr<SoftRenderer2D>,2> reference,tracked;
    std::array<std::array<u32,256>,2> previous{};
    unsigned changes[2]{};
    for(unsigned e=0;e<2;++e) {
        auto& engine=e?gpu.GPU2D_B:gpu.GPU2D_A;
        engine.Enabled=true;engine.ForcedBlank=false;
        engine.DispCnt=(1u<<16)|(1u<<8);engine.LayerEnable=1;
        engine.BGCnt[0]=(1u<<7)|(1u<<8);
        reference[e]=std::make_unique<SoftRenderer2D>(engine,parent);
        reference[e]->StandardPaletteCache=false;
        tracked[e]=std::make_unique<SoftRenderer2D>(engine,parent);
        tracked[e]->StandardPaletteRevision=&gpu.ExternalRenderPaletteRevision[e*2];
        tracked[e]->PrepareScanline();
        u8* vram;u32 mask;engine.GetBGVRAM(vram,mask);
        std::memset(vram,0,mask+1);std::memset(vram,1,64);
        gpu.WritePalette<u16>(e*1024+2,0x1234+e);
        gpu.MarkExternalRenderPalette(e*1024+2,2);
    }
    for(unsigned line=0;line<192;++line) {
        if(line==64 || line==97) {
            const unsigned e=line==97;
            gpu.WritePalette<u16>(e*1024+2,0x7c1f+e*0x210);
            gpu.MarkExternalRenderPalette(e*1024+2,2);
        }
        for(unsigned e=0;e<2;++e) {
            reference[e]->DrawScanline(line);
            std::array<u32,256> expected;
            std::copy_n(parent.Output2D[e],256,expected.begin());
            tracked[e]->DrawScanline(line); // Must reset Checked itself each line.
            if(!tracked[e]->StandardPaletteChecked ||
               std::memcmp(expected.data(),parent.Output2D[e],sizeof(expected)))
                throw std::runtime_error("mid-frame palette output mismatch");
            if(line && previous[e]!=expected)++changes[e];
            previous[e]=expected;
        }
    }
    if(changes[0]!=1 || changes[1]!=1)throw std::runtime_error("palette scanline fixture was not visible");
    nds.Reset();
    std::puts("PALETTE_SCANLINES_PASS lines=384 independent_mid_frame_changes=2");
}

int main() try
{
    unsetenv("NDS4MISTER_DUAL_CORE_3D");
    NDSArgs args; args.JIT = std::nullopt;
    auto nds = std::make_unique<NDS>(std::move(args)); nds->Reset();
    auto& gpu = nds->GPU;
    auto& parent = static_cast<SoftRenderer&>(nds->GetRenderer());
    paletteEdges(*nds);
    paletteScanlines(*nds);
    unsigned cases = 0, changed = 0, text8 = 0, affine8 = 0;
    u64 hash = 1469598103934665603ULL;
    for (bool tracked : {false, true})
    for (unsigned engine = 0; engine < 2; ++engine)
    {
        auto& e = engine ? gpu.GPU2D_B : gpu.GPU2D_A;
        SoftRenderer2D r(e, parent);
        r.StandardPaletteRevision = tracked ? &gpu.ExternalRenderPaletteRevision[engine*2] : nullptr;
        u8* vram; u32 mask; e.GetBGVRAM(vram, mask);
        for (u32 i = 0; i <= mask; ++i) vram[i] = random32();
        for (auto& x : gpu.Palette) x = random32();
        for (unsigned slot = 0; slot < 4; ++slot)
            for (unsigned pal = 0; pal < 16; ++pal)
            {
                auto* colors = e.GetBGExtPal(slot, pal);
                for (unsigned i = 0; i < 256; ++i) colors[i] = random32();
            }
        std::array<u32, 512> initial, reference;
        std::array<u8, 256> mosaic;
        for (unsigned test = 0; test < 16384; ++test)
        {
            const unsigned bg = 2 + (test & 1);
            const bool extended = test & 2, extpal = test & 4;
            const bool useMosaic = test & 8, eightBit = test & 16;
            e.DispCnt = (u32(extpal) << 30) | ((random32() & 7) << 24) | ((random32() & 7) << 27);
            e.BGCnt[bg] = (random32() & 0xff7c) | (u32(eightBit) << 7);
            e.BGXPos[bg] = random32(); e.BGYPos[bg] = random32();
            e.BGMosaicLine = random32() % 192;
            const int boundary[] = {-257, -1, 0, 7, 127, 255, 511, 1023};
            e.BGXRefInternal[bg-2] = boundary[(test >> 5) & 7] * 256 + (random32() & 255);
            e.BGYRefInternal[bg-2] = int(random32() % 1026 - 1) * 256;
            e.BGRotA[bg-2] = test % 3 ? 256 : s16(random32());
            e.BGRotC[bg-2] = test % 3 ? 0 : s16(random32());
            const unsigned mosaicSize = 1 + random32() % 16;
            for (unsigned i = 0; i < 256; ++i)
            {
                mosaic[i] = i % mosaicSize;
                r.WindowMask[i] = test % 3 == 0 ? 0x3f : test % 3 == 1 ? 0 : random32();
            }
            r.CurBGXMosaicTable = mosaic.data();
            r.AffineTileCache = test & 256;
            for (auto& x : initial) x = random32();
            // Test raw and tracked writes between scanlines, including unchanged
            // palettes and writes to the opposite engine or to an OBJ page.
            vram[random32() & mask] = random32();
            if (test % 4)
            {
                const unsigned offset = random32() % sizeof(gpu.Palette);
                gpu.Palette[offset] = random32();
                if (tracked) gpu.MarkExternalRenderPalette(offset, 1);
            }
            const auto draw = [&] {
                if (extended)
                {
                    if (useMosaic) r.DrawBG_Extended<true>(test % 192, bg);
                    else r.DrawBG_Extended<false>(test % 192, bg);
                }
                else
                {
                    if (useMosaic) r.DrawBG_Text<true>(test % 192, bg);
                    else r.DrawBG_Text<false>(test % 192, bg);
                }
            };
            std::copy(initial.begin(), initial.end(), r.BGOBJLine);
            r.StandardPaletteCache = false; r.StandardPaletteChecked = false; draw();
            std::copy(std::begin(r.BGOBJLine), std::end(r.BGOBJLine), reference.begin());
            std::copy(initial.begin(), initial.end(), r.BGOBJLine);
            r.StandardPaletteCache = true; r.StandardPaletteChecked = false; draw();
            if (std::memcmp(reference.data(), r.BGOBJLine, sizeof(r.BGOBJLine)))
                throw std::runtime_error("palette mismatch engine=" + std::to_string(engine) + " case=" + std::to_string(test));
            changed += reference != initial;
            text8 += !extended && eightBit && !extpal && !useMosaic;
            affine8 += extended && !eightBit && !extpal;
            for (u32 value : reference) { hash ^= value; hash *= 1099511628211ULL; }
            ++cases;
        }
    }
    if (cases != 65536 || changed < 12000 || text8 < 2000 || affine8 < 2000)
        throw std::runtime_error("insufficient exercised cases");
    std::cout << "BACKGROUND_PALETTE_ORACLE_PASS cases=" << cases << " changed=" << changed
              << " text8=" << text8 << " affine8=" << affine8 << " hash=" << hash << '\n';
}
catch (const std::exception& e) { std::cerr << e.what() << '\n'; return 1; }
