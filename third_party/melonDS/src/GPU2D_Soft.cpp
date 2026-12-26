/*
    Copyright 2016-2026 melonDS team

    This file is part of melonDS.

    melonDS is free software: you can redistribute it and/or modify it under
    the terms of the GNU General Public License as published by the Free
    Software Foundation, either version 3 of the License, or (at your option)
    any later version.

    melonDS is distributed in the hope that it will be useful, but WITHOUT ANY
    WARRANTY; without even the implied warranty of MERCHANTABILITY or FITNESS
    FOR A PARTICULAR PURPOSE. See the GNU General Public License for more details.

    You should have received a copy of the GNU General Public License along
    with melonDS. If not, see http://www.gnu.org/licenses/.
*/

#include "GPU_Soft.h"
#include "GPU_ColorOp.h"
#include "NDS.h"
#include "NDS4MiSTer_2DTrace.h"
#include <cstdlib>
#if defined(__ARM_NEON)
#include <arm_neon.h>
#endif

namespace melonDS
{

void SoftRenderer2D::GetOBJBufferHashes(u64& lineHash, u64& windowHash) const
{
    constexpr u64 Offset = 1469598103934665603ULL, Prime = 1099511628211ULL;
    lineHash = Offset; windowHash = Offset;
    const u8* line = reinterpret_cast<const u8*>(OBJLine);
    for (size_t i = 0; i < sizeof(OBJLine); i++) { lineHash ^= line[i]; lineHash *= Prime; }
    for (u8 value : OBJWindow) { windowHash ^= value; windowHash *= Prime; }
}

SoftRenderer2D::SoftRenderer2D(melonDS::GPU2D& gpu2D, SoftRenderer& parent)
    : Renderer2D(gpu2D), Parent(parent)
{
    // Keep the accepted default unchanged while qualifying this experiment.
    const char* cache = std::getenv("NDS_GPU_SPRITE_PHASE_CACHE");
    if (gpu2D.Num == 1 && cache && std::strcmp(cache, "1") == 0)
        SpriteCache = std::make_unique<SpritePhaseCache>();
    const char* batch = std::getenv("NDS_GPU_SPRITE_BATCH");
    SpriteBatch = !batch || std::strcmp(batch, "0") != 0;
    const char* priorityIndex = std::getenv("NDS_GPU_SPRITE_PRIORITY_INDEX");
    SpritePriorityIndex = !priorityIndex || std::strcmp(priorityIndex, "0") != 0;
    const char* affineTile = std::getenv("NDS_GPU_AFFINE_TILE_CACHE");
    AffineTileCache = !affineTile || std::strcmp(affineTile, "0") != 0;
    const char* packedRows = std::getenv("NDS_GPU_AFFINE_PACKED_ROWS");
    AffinePackedRows = packedRows && std::strcmp(packedRows, "1") == 0;
    const char* paletteCache = std::getenv("NDS_GPU_STANDARD_PALETTE_CACHE");
    StandardPaletteCache = !paletteCache || std::strcmp(paletteCache, "0") != 0;
    const char* setup = std::getenv("NDS_GPU_SPRITE_SETUP_CACHE");
    if (!setup || std::strcmp(setup, "0") != 0)
        SpriteSetup = std::make_unique<SpriteSetupCache>();
    const char* rowIndex = std::getenv("NDS_GPU_SPRITE_ROW_INDEX");
    SpriteRowIndex = !rowIndex || std::strcmp(rowIndex, "0") != 0;
    const char* opaqueSeed = std::getenv("NDS4MISTER_OPAQUE3D_SEED");
    if (opaqueSeed)
        Opaque3DSeed = std::strcmp(opaqueSeed, "auto") == 0 ? -1 :
            (std::strcmp(opaqueSeed, "1") == 0 ? 1 : 0);
    const char* zeroBrightness = std::getenv("NDS4MISTER_ZERO_BRIGHTNESS");
    if (zeroBrightness)
        ZeroBrightness = std::strcmp(zeroBrightness, "auto") == 0 ? -1 :
            (std::strcmp(zeroBrightness, "1") == 0 ? 1 : 0);
    // mosaic table is initialized at compile-time
}

SoftRenderer2D::~SoftRenderer2D()
{
}

void SoftRenderer2D::Reset()
{
    StandardPaletteValid = StandardPaletteChecked = false;
    if (TableCache) TableCache->Invalidate();
    if (ExtendedPalette) ExtendedPalette->ValidPalettes = 0;
    if (TiledRows) TiledRows->Reset();
    if (SpriteCache) SpriteCache->Invalidate();
    if (SpriteSetup) SpriteSetup->Valid = false;
    memset(BGOBJLine, 0, sizeof(BGOBJLine));
    LastWindow.Valid = false;
    memset(WindowMask, 0, sizeof(WindowMask));
    memset(OBJLine, 0, sizeof(OBJLine));
    memset(OBJWindow, 0, sizeof(OBJWindow));

    NumSprites = 0;
}

// BLDCNT 3B45 and weights 10/5. Each channel of 2*A+B fits in one byte.
// Red and blue then have 16 bits each for the product, bias and shift.
void SoftRenderer2D::CompositeQuestLayerLine(u32* dst) const
{
#if defined(__ARM_NEON)
    // BLDCNT 3B45. A full-weight bitmap OBJ over a backdrop reduces
    // to its RGB6 channels with the normal blended metadata. Opaque
    // BG0 and ordinary non-first targets keep their original words.
    const u32 flags = BGOBJLine[0] >> 24;
    const bool copy = !(flags & 0xc5u) || (flags & 0xdfu) == 0x5fu;
    const bool bitmap = flags == 0xd0u && (BGOBJLine[256] & 0x20000000u);
    if (copy || bitmap)
    {
        // Prove the entire row first. Mixed rows retain scalar handling.
        const uint32x4_t top = vdupq_n_u32(flags << 24);
        uint32x4_t diffs = vdupq_n_u32(0);
        uint32x4_t below = vdupq_n_u32(~0u);
        if (bitmap)
        {
            for (unsigned x=0; x<256; x+=4)
            {
                diffs = vorrq_u32(diffs, veorq_u32(top, vld1q_u32(BGOBJLine+x)));
                below = vandq_u32(below, vld1q_u32(BGOBJLine+256+x));
            }
            diffs = vorrq_u32(diffs, vbicq_u32(vdupq_n_u32(0x20000000u), below));
        }
        else
        {
            for (unsigned x=0; x<256; x+=4)
                diffs = vorrq_u32(diffs, veorq_u32(top, vld1q_u32(BGOBJLine+x)));
        }
        const auto halves = vorr_u32(vget_low_u32(diffs), vget_high_u32(diffs));
        if (((vget_lane_u32(halves,0) | vget_lane_u32(halves,1)) >> 24) == 0)
        {
            if (bitmap)
            {
                const auto rgb = vdupq_n_u32(0x003f3f3fu);
                const auto meta = vdupq_n_u32(0xff000000u);
                for (unsigned x=0; x<256; x+=4)
                    vst1q_u32(dst+x, vorrq_u32(meta, vandq_u32(rgb,vld1q_u32(BGOBJLine+x))));
            }
            else
                std::memcpy(dst, BGOBJLine, 256*sizeof(u32));
            return;
        }
    }
#endif
    for (int x=0; x<256; ++x)
    {
        const u32 a=BGOBJLine[x], flag=a>>24;
        if ((flag&0xc5)==0 || (flag&0xdf)==0x5f) {
            dst[x]=a;
            continue;
        }
        const u32 b=BGOBJLine[x+256];
        if (!(b&0xfb000000u)) {
            dst[x]=a;
            continue;
        }
        if ((flag&0xc0)==0xc0) {
            dst[x]=ColorBlend4(a,b,flag&31,16u-(flag&31));
            continue;
        }
        if (flag&0x40) {
            const u32 k=1+(flag&31);
            const u32 rb=(a&0x3f003fu)*k+(b&0x3f003fu)*(32-k);
            const u32 g=(a&0x3f00u)*k+(b&0x3f00u)*(32-k);
            dst[x]=0xff000000u|(((rb+0x100010u)>>5)&0x3f003fu)|(((g+0x1000u)>>5)&0x3f00u);
            continue;
        }
        if (!(flag&0x80) && !(WindowMask[x]&0x20)) {
            dst[x]=a;
            continue;
        }
        const u32 mix=2*(a&0x3f3f3fu)+(b&0x3f3f3fu);
        const u32 rb=((mix&0xff00ffu)*5+0x80008u)>>4;
        const u32 g=((mix&0xff00u)*5+0x800u)>>4;
        dst[x]=0xff000000u|(rb&0x3f003fu)|(g&0x3f00u);
    }
}

u32 SoftRenderer2D::ColorComposite(int i, u32 val1, u32 val2) const
{
    u32 coloreffect = 0;
    u32 eva, evb;

    u32 flag1 = val1 >> 24;
    u32 flag2 = val2 >> 24;

    u32 blendCnt = GPU2D.BlendCnt;

    u32 target2;
    if      (flag2 & 0x80) target2 = 0x1000;
    else if (flag2 & 0x40) target2 = 0x0100;
    else                   target2 = flag2 << 8;

    if ((flag1 & 0x80) && (blendCnt & target2))
    {
        // sprite blending

        coloreffect = 1;

        if (flag1 & 0x40)
        {
            eva = flag1 & 0x1F;
            evb = 16 - eva;
        }
        else
        {
            eva = GPU2D.EVA;
            evb = GPU2D.EVB;
        }
    }
    else if ((flag1 & 0x40) && (blendCnt & target2))
    {
        // 3D layer blending

        coloreffect = 4;
    }
    else
    {
        if      (flag1 & 0x80) flag1 = 0x10;
        else if (flag1 & 0x40) flag1 = 0x01;

        if ((blendCnt & flag1) && (WindowMask[i] & 0x20))
        {
            coloreffect = (blendCnt >> 6) & 0x3;

            if (coloreffect == 1)
            {
                if (blendCnt & target2)
                {
                    eva = GPU2D.EVA;
                    evb = GPU2D.EVB;
                }
                else
                    coloreffect = 0;
            }
        }
    }

    switch (coloreffect)
    {
        case 0: return val1;
        case 1: return ColorBlend4(val1, val2, eva, evb);
        case 2: return ColorBrightnessUp(val1, GPU2D.EVY, 0x8);
        case 3: return ColorBrightnessDown(val1, GPU2D.EVY, 0x7);
        case 4: return ColorBlend5(val1, val2);
    }

    return val1;
}

#if defined(__ARM_NEON)
// Brightening or darkening BG0 by zero preserves its color and replaces its
// metadata byte. Other layers retain their original metadata, including OBJ.
static void CopyZeroBrightnessBG0(u32* dst, const u32* src)
{
    const auto bg0 = vdupq_n_u32(0x41000000u);
    const auto obj = vdupq_n_u32(0x80000000u);
    const auto colors = vdupq_n_u32(0x003f3f3fu);
    const auto alpha = vdupq_n_u32(0xff000000u);
    for (int x = 0; x < 256; x += 4)
    {
        const auto pixel = vld1q_u32(src + x);
        const auto selected = vbicq_u32(vtstq_u32(pixel, bg0), vtstq_u32(pixel, obj));
        const auto bright = vorrq_u32(vandq_u32(pixel, colors), alpha);
        vst1q_u32(dst + x, vbslq_u32(selected, bright, pixel));
    }
}
#endif

void SoftRenderer2D::DrawScanline(u32 line)
{
    StandardPaletteChecked = false;
    u32* dst = Parent.Output2D[GPU2D.Num];

    if (!GPU2D.Enabled)
    {
        // if this 2D unit is disabled in POWCNT, the output is a fixed color
        // (black for unit A, white for unit B)
        u32 fillcolor = (GPU2D.Num == 0) ? 0xFF000000 : 0xFF3F3F3F;
        for (int i = 0; i < 256; i++)
            dst[i] = fillcolor;

        return;
    }

    if (GPU2D.ForcedBlank)
    {
        // forced blank
        for (int i = 0; i < 256; i++)
            dst[i] = 0xFF3F3F3F;

        return;
    }

    PrepareScanline();

    // render BG layers and sprites
    DrawScanline_BGOBJ(line, dst);
}

void SoftRenderer2D::PrepareScanline()
{
    if (GPU2D.Num == 0)
    {
        auto bgDirty = GPU.VRAMDirty_ABG.DeriveState(GPU.VRAMMap_ABG, GPU);
        if (TiledRows)
            for (auto it = bgDirty.Begin(); it != bgDirty.End(); it++)
                TiledRows->BeforePage(GPU, *it * VRAMDirtyGranularity);
        const bool bgChanged = GPU.MakeVRAMFlat_ABGCoherent(bgDirty);
        auto bgExtPalDirty = GPU.VRAMDirty_ABGExtPal.DeriveState(GPU.VRAMMap_ABGExtPal, GPU);
        GPU.MakeVRAMFlat_ABGExtPalCoherent(bgExtPalDirty);
        if (TiledRows && bgExtPalDirty.Data[0]) TiledRows->Reset();
        // One dirty block is precisely one 256-color extended palette.
        static_assert(VRAMDirtyGranularity == 256 * sizeof(u16));
        if (TableCache) TableCache->BackgroundWrites(bgChanged, bgExtPalDirty.Data[0]);
        if (ExtendedPalette) ExtendedPalette->ValidPalettes &= ~bgExtPalDirty.Data[0];
        auto objExtPalDirty = GPU.VRAMDirty_AOBJExtPal.DeriveState(&GPU.VRAMMap_AOBJExtPal, GPU);
        GPU.MakeVRAMFlat_AOBJExtPalCoherent(objExtPalDirty);
    }
    else
    {
        auto bgDirty = GPU.VRAMDirty_BBG.DeriveState(GPU.VRAMMap_BBG, GPU);
        const bool bgChanged = GPU.MakeVRAMFlat_BBGCoherent(bgDirty);
        auto bgExtPalDirty = GPU.VRAMDirty_BBGExtPal.DeriveState(GPU.VRAMMap_BBGExtPal, GPU);
        // H is the only bank supplying the sub-engine extended BG palette.
        // During Kart's brief remap, retain the last coherent palette for
        // this scanline. Force the next ordinary palette lookup to refresh
        // all four slots, even if the scene changes before H is remapped.
        const u32 mode = GPU2D.DispCnt & ~(1u << 30);
        const bool holdMapPalette = !GPU.VRAMMap_BBGExtPal[2] &&
            (mode == 0x11405u || mode == 0x11c05u) &&
            GPU2D.BGCnt[2] == 0x8412 &&
            (GPU2D.BGCnt[3] == 0x8813 || GPU2D.BGCnt[3] == 0xa813) &&
            GPU.GPU3D.KartMapEnabled();
        if (holdMapPalette) GPU.VRAMDirty_BBGExtPal.Reset();
        else GPU.MakeVRAMFlat_BBGExtPalCoherent(bgExtPalDirty);
        // One dirty block is precisely one 256-color extended palette.
        static_assert(VRAMDirtyGranularity == 256 * sizeof(u16));
        if (TableCache) TableCache->BackgroundWrites(bgChanged, bgExtPalDirty.Data[0]);
        if (ExtendedPalette) ExtendedPalette->ValidPalettes &= ~bgExtPalDirty.Data[0];
        auto objExtPalDirty = GPU.VRAMDirty_BOBJExtPal.DeriveState(&GPU.VRAMMap_BOBJExtPal, GPU);
        GPU.MakeVRAMFlat_BOBJExtPalCoherent(objExtPalDirty);
    }
}

void SoftRenderer2D::PrepareWindowMask()
{
    const u32 enabled = GPU2D.DispCnt & 0xE000;
    // The cabin enables all windows with both horizontal spans empty
    // at X=0. At equal coordinates the end test wins, so both horizontal
    // latches clear before pixel zero. The vertical latches survive.
    if (enabled == 0xe000 && GPU.GPU3D.CabinObjectMaskEnabled() &&
        !(GPU2D.Win0Coords[0] | GPU2D.Win0Coords[1] |
          GPU2D.Win1Coords[0] | GPU2D.Win1Coords[1]))
    {
        LastWindow.Valid = false;
        GPU2D.Win0Active &= ~2u;
        GPU2D.Win1Active &= ~2u;
#if defined(__ARM_NEON)
        const auto outside = vdupq_n_u8(GPU2D.WinCnt[2]);
        const auto inside = vdupq_n_u8(GPU2D.WinCnt[3]);
        for (unsigned i = 0; i < 256; i += 16)
        {
            const auto empty = vceqq_u8(vld1q_u8(OBJWindow+i), vdupq_n_u8(0));
            vst1q_u8(WindowMask+i, vbslq_u8(empty, outside, inside));
        }
#else
        for (unsigned i = 0; i < 256; ++i)
            WindowMask[i] = GPU2D.WinCnt[OBJWindow[i] ? 3 : 2];
#endif
        return;
    }
    if (!enabled || !GPU.GPU3D.WindowRowReuseEnabled())
    {
        LastWindow.Valid = false;
        if (enabled)
            GPU2D.CalculateWindowMask(WindowMask, OBJWindow);
        else
            memset(WindowMask, 0xFF, sizeof(WindowMask));
        return;
    }

    // Only these registers, incoming flags and (optionally) OBJ coverage
    // affect the mask. Each engine retains its own previous line in place.
    const u8 key[] = {
        static_cast<u8>(enabled >> 13), GPU2D.Win0Active, GPU2D.Win1Active, 0,
        GPU2D.Win0Coords[0], GPU2D.Win0Coords[1], GPU2D.Win1Coords[0], GPU2D.Win1Coords[1],
        GPU2D.WinCnt[0], GPU2D.WinCnt[1], GPU2D.WinCnt[2], GPU2D.WinCnt[3]
    };
    static_assert(sizeof(key) == sizeof(LastWindow.Key));
    const bool objects = enabled & (1u << 15);
    if (LastWindow.Valid && !std::memcmp(LastWindow.Key, key, sizeof(key)) &&
        (!objects || !std::memcmp(LastWindow.Objects, OBJWindow, sizeof(OBJWindow))))
    {
        GPU2D.Win0Active = LastWindow.End0;
        GPU2D.Win1Active = LastWindow.End1;
        return;
    }

    GPU2D.CalculateWindowMask(WindowMask, OBJWindow);
    std::memcpy(LastWindow.Key, key, sizeof(key));
    if (objects) std::memcpy(LastWindow.Objects, OBJWindow, sizeof(OBJWindow));
    LastWindow.End0 = GPU2D.Win0Active;
    LastWindow.End1 = GPU2D.Win1Active;
    LastWindow.Valid = true;
}

void SoftRenderer2D::AdvanceLineCacheState()
{
    PrepareScanline();
    PrepareWindowMask();
    ApplySpriteMosaicX();
    CurBGXMosaicTable = MosaicTable[GPU2D.BGMosaicSize[0]].data();
}

#define DoDrawBG(type, line, num) \
    do \
    { \
        if ((bgCnt[num] & (1<<6)) && (GPU2D.BGMosaicSize[0] > 0)) \
        { \
            DrawBG_##type<true>(line, num); \
        } \
        else \
        { \
            DrawBG_##type<false>(line, num); \
        } \
    } while (false)

#define DoDrawBG_Large(line) \
    do \
    { \
        if ((bgCnt[2] & (1<<6)) && (GPU2D.BGMosaicSize[0] > 0)) \
        { \
            DrawBG_Large<true>(line); \
        } \
        else \
        { \
            DrawBG_Large<false>(line); \
        } \
    } while (false)

void SoftRenderer2D::DrawBaseTextRow(u32 line)
{
    auto& row = TableCache->Rows[line];
    const auto& engine = GPU2D;
    const u32 backdrop = BGOBJLine[0];
    if (row.Epoch == TableCache->BackgroundEpoch && row.Backdrop == backdrop &&
        row.Display == engine.DispCnt && row.Control == engine.BGCnt[2] &&
        row.X == engine.BGXPos[2] && row.Y == engine.BGYPos[2] &&
        std::memcmp(row.Window, WindowMask, sizeof(row.Window)) == 0)
    {
        std::memcpy(BGOBJLine, row.Layers, sizeof(row.Layers));
        return;
    }
    DrawBG_Text<false>(line, 2);
    row.Epoch = TableCache->BackgroundEpoch;
    row.Control = engine.BGCnt[2];
    row.Display = engine.DispCnt;
    row.X = engine.BGXPos[2];
    row.Y = engine.BGYPos[2];
    row.Backdrop = backdrop;
    std::memcpy(row.Window, WindowMask, sizeof(row.Window));
    std::memcpy(row.Layers, BGOBJLine, sizeof(row.Layers));
}

void SoftRenderer2D::DrawForegroundTextRow(u32 line)
{
    auto& row = TableCache->Foreground[line];
    const auto& engine = GPU2D;
    if (row.Epoch == TableCache->BackgroundEpoch && row.Display == engine.DispCnt &&
        row.Control == engine.BGCnt[1] && row.X == engine.BGXPos[1] &&
        row.Y == engine.BGYPos[1] && std::memcmp(row.Window, WindowMask, sizeof(row.Window)) == 0)
    {
        // Preserve the current underlying layer for blending wherever BG1 is opaque.
        for (unsigned group = 0; group < 32; ++group)
        {
            unsigned bits = row.Coverage[group];
            if (!bits) continue;
            const unsigned x = group * 8;
            if (bits == 0xff)
            {
                std::memcpy(BGOBJLine + 256 + x, BGOBJLine + x, 8 * sizeof(u32));
                std::memcpy(BGOBJLine + x, row.Pixels + x, 8 * sizeof(u32));
            }
            else
            {
                while (bits)
                {
                    const auto pos = x + __builtin_ctz(bits);
                    bits &= bits - 1;
                    BGOBJLine[256 + pos] = BGOBJLine[pos];
                    BGOBJLine[pos] = row.Pixels[pos];
                }
            }
        }
        return;
    }
    DrawBG_Text<false>(line, 1);
    row.Epoch = TableCache->BackgroundEpoch;
    row.Display = engine.DispCnt;
    row.Control = engine.BGCnt[1];
    row.X = engine.BGXPos[1];
    row.Y = engine.BGYPos[1];
    std::memcpy(row.Window, WindowMask, sizeof(row.Window));
    std::memcpy(row.Pixels, BGOBJLine, sizeof(row.Pixels));
    for (unsigned group = 0; group < 32; ++group)
    {
        unsigned bits = 0;
        for (unsigned pixel = 0; pixel < 8; ++pixel)
        {
            // Only entries tagged by the BG1 draw belong to this cached layer.
            if ((row.Pixels[group * 8 + pixel] >> 24) == (1u << 1))
                bits |= 1u << pixel;
        }
        row.Coverage[group] = bits;
    }
}

// Both layers use 512-square tile maps and one live 8-bit tileset.
// The rear map wraps behind the front, or both clip side by side. No sprites or other
// backgrounds can intervene between them on the qualified row.
template<bool direct>
bool SoftRenderer2D::DrawKartLayers(u32* out)
{
    auto& g = GPU2D;
    if (!g.Num || !g.WindowlessAffineRowsEnabled() || g.DispCnt != 0x40011c05u ||
        (g.LayerEnable & 15) != 12 || g.BGCnt[2] != 0x8412 ||
        (!direct && NumSprites && (g.LayerEnable & 16) && (!SpritePriorityIndex || SpritePriorityCount[3])) ||
        g.BGRotA[0] != g.BGRotA[1] || g.BGRotC[0] != g.BGRotC[1] ||
        g.BGYRefInternal[0] != g.BGYRefInternal[1])
        return false;

    u8* vram; u32 mask;
    g.GetBGVRAM(vram, mask);
    if (mask != 0x1ffffu) return false;
    u32 x=g.BGXRefInternal[0],y=g.BGYRefInternal[0];
    const u32 dx=g.BGRotA[0],dy=g.BGRotC[0];
    u32 previous=~0u;
    const u32 separation = x - u32(g.BGXRefInternal[1]);
    if (g.BGCnt[3] == 0x8813 && separation == (512u << 8))
    {
        // Both layers clip and use the same affine step. In BG2 coordinates,
        // BG2 covers [0,512) and BG3 covers [512,1024). Include the half in
        // the map address so crossing the seam also changes the palette.
        if constexpr (direct)
            std::fill_n(out, 256, BGOBJLine[0]);
        const u16* palette = nullptr;
        u32 base = 0, flip = 0, flag = 0;
        for (unsigned i=0; i<256; ++i,x+=dx,y+=dy)
        {
            if (x >= (1024u<<8) || y >= (512u<<8)) continue;
            const unsigned addr = 0x2000u + ((x & 0x20000u)>>4) +
                ((y>>4)&0x1f80u) + ((x>>10)&0x7eu);
            if (addr != previous)
            {
                previous = addr;
                const u16 tile = *reinterpret_cast<const u16*>(vram+addr);
                const unsigned bg = 2 + (x>>17);
                base = 0x10000u + ((tile & 1023u)<<6);
                flip = ((tile&1024u)?7u:0u) | ((tile&2048u)?56u:0u);
                palette = g.GetBGExtPal(bg,tile>>12);
                flag = 0x01000000u<<bg;
            }
            const unsigned offset = ((y>>5)&56u) | ((x>>8)&7u);
            const u8 index = vram[base + (offset^flip)];
            const bool pair = i<255 && (((x^(x+dx))|(y^(y+dy)))<256u);
            if (index)
            {
                if constexpr (direct)
                {
                    const u32 c = palette[index];
                    out[i] = flag | ((c & 31u) << 1) | ((c & 0x3e0u) << 4) |
                        ((c & 0x8000u) >> 7) | ((c & 0x7c00u) << 7);
                    if (pair) out[i+1] = out[i];
                }
                else
                {
                    DrawPixel(&BGOBJLine[i],palette[index],flag);
                    if (pair)
                    {
                        BGOBJLine[i+257] = BGOBJLine[i+1];
                        BGOBJLine[i+1] = BGOBJLine[i];
                    }
                }
            }
            if (pair) { ++i; x+=dx; y+=dy; }
        }
        if constexpr (direct)
        {
            // OBJLine already holds the winning sprite at each x. A
            // priority-3 sprite is behind BG2 but wins a tie with BG3.
            // These clipped backgrounds never overlap, and neither can
            // start a blend. No intermediate sprite lists are needed.
            if ((g.LayerEnable & 16) && NumSprites)
            {
                const auto* pal = reinterpret_cast<const u16*>(&GPU.Palette[0x600]);
                const auto* ext = g.GetOBJExtPal();
                for (unsigned pos=0; pos<256; ++pos)
                {
                    const u32 obj = OBJLine[pos];
                    if (!(obj & OBJ_IsOpaque)) continue;
                    if ((obj & OBJ_BGPrioMask) == OBJ_BGPrioMask &&
                        (out[pos] & 0x04000000u)) continue;
                    const u32 c = (obj & OBJ_DirectColor) ? obj & 0x7fffu :
                        (obj & OBJ_StandardPal) ? pal[obj & 255u] : ext[obj & 4095u];
                    const u32 top = (obj & 0xff000000u) | ((c & 31u) << 1) |
                        ((c & 0x3e0u) << 4) | ((c & 0x8000u) >> 7) | ((c & 0x7c00u) << 7);
                    out[pos] = ColorComposite(pos, top, out[pos]);
                }
            }
        }
        return true;
    }
    if constexpr (direct) return false;
    if (g.BGCnt[3] != 0xa813 || separation != 0) return false;
    u16 back=0, front=0;
    for (unsigned i=0; i<256; ++i,x+=dx,y+=dy)
    {
        const unsigned addr=((y>>4)&0x1f80u) | ((x>>10)&0x7eu);
        if (previous != addr)
        {
            back = *reinterpret_cast<const u16*>(vram+0x4000+addr);
            front = *reinterpret_cast<const u16*>(vram+0x2000+addr);
            previous = addr;
        }
        const unsigned offset=((y>>5)&56u)|((x>>8)&7u);
        // A zero texture index is transparent. Keep the original
        // destination independently for each pixel when either layer
        // is transparent, including pairs with different underlays.
        auto pixel=[&](unsigned tile,unsigned bg) -> u32 {
            const unsigned flip=((tile&1024)?7u:0u)^((tile&2048)?56u:0u);
            const u8 idx=vram[0x10000+((tile&1023)<<6)+(offset^flip)];
            if (!idx) return 0;
            const u32 c=g.GetBGExtPal(bg,tile>>12)[idx];
            return ((c&31u)<<1) | ((((c&0x3e0u)>>4)|(c>>15))<<8) |
                ((c&0x7c00u)<<7) | (0x01000000u<<bg);
        };
        const u32 low=pixel(back,3);
        const u32 high=(x|y)<0x20000u ? pixel(front,2) : 0;
        auto put=[&](unsigned pos) {
            if (low|high) {
                BGOBJLine[pos+256]=(high && low) ? low : BGOBJLine[pos];
                BGOBJLine[pos]=high ? high : low;
            }
        };
        put(i);
        if (i<255 && (((x^(x+dx))|(y^(y+dy)))<256u)) {
            put(++i);
            x+=dx;
            y+=dy;
        }
    }
    return true;
}

template<u32 bgmode>
void SoftRenderer2D::DrawScanlineBGMode(u32 line)
{
    if constexpr (bgmode==5) {
        if (DrawKartLayers()) {
            if ((GPU2D.LayerEnable & 16) && NumSprites)
                for (int prio=2; prio>=0; --prio) InterleaveSprites(prio);
            return;
        }
    }
    u32 dispCnt = GPU2D.DispCnt;
    u16* bgCnt = GPU2D.BGCnt;
    for (int i = 3; i >= 0; i--)
    {
        if ((bgCnt[3] & 0x3) == i)
        {
            if (GPU2D.LayerEnable & (1<<3))
            {
                if (bgmode >= 3)
                    DoDrawBG(Extended, line, 3);
                else if (bgmode >= 1)
                    DoDrawBG(Affine, line, 3);
                else
                    DoDrawBG(Text, line, 3);
            }
        }
        if ((bgCnt[2] & 0x3) == i)
        {
            if (GPU2D.LayerEnable & (1<<2))
            {
                if (bgmode == 5)
                    DoDrawBG(Extended, line, 2);
                else if (bgmode == 4 || bgmode == 2)
                    DoDrawBG(Affine, line, 2);
                // BG2 is the first layer composed at priority 3 when BG3 is off.
                else if (bgmode == 0 && TableCache && line < 192 && i == 3 &&
                         !(GPU2D.LayerEnable & 8) && (dispCnt & (1u << 30)) &&
                         (bgCnt[2] & 0xc0u) == 0x80u)
                    DrawBaseTextRow(line);
                else
                    DoDrawBG(Text, line, 2);
            }
        }
        if ((bgCnt[1] & 0x3) == i)
        {
            if (GPU2D.LayerEnable & (1<<1))
            {
                if (bgmode == 0 && TableCache && line < 192 &&
                    (dispCnt & (1u << 30)) && (bgCnt[1] & 0xc0u) == 0x80u)
                    DrawForegroundTextRow(line);
                else
                    DoDrawBG(Text, line, 1);
            }
        }
        if ((bgCnt[0] & 0x3) == i)
        {
            if (GPU2D.LayerEnable & (1<<0))
            {
                if (!GPU2D.Num && (dispCnt & 0x8))
                    DrawBG_3D();
                else
                    DoDrawBG(Text, line, 0);
            }
        }
        if ((GPU2D.LayerEnable & (1<<4)) && NumSprites)
        {
            InterleaveSprites(i);
        }

    }
}

void SoftRenderer2D::DrawScanlineBGMode6(u32 line)
{
    u32 dispCnt = GPU2D.DispCnt;
    u16* bgCnt = GPU2D.BGCnt;
    for (int i = 3; i >= 0; i--)
    {
        if ((bgCnt[2] & 0x3) == i)
        {
            if (GPU2D.LayerEnable & (1<<2))
            {
                DoDrawBG_Large(line);
            }
        }
        if ((bgCnt[0] & 0x3) == i)
        {
            if (GPU2D.LayerEnable & (1<<0))
            {
                if ((!GPU2D.Num) && (dispCnt & 0x8))
                    DrawBG_3D();
            }
        }
        if ((GPU2D.LayerEnable & (1<<4)) && NumSprites)
        {
            InterleaveSprites(i);
        }
    }
}

void SoftRenderer2D::DrawScanlineBGMode7(u32 line)
{
    u32 dispCnt = GPU2D.DispCnt;
    u16* bgCnt = GPU2D.BGCnt;
    // mode 7 only has text-mode BG0 and BG1

    for (int i = 3; i >= 0; i--)
    {
        if ((bgCnt[1] & 0x3) == i)
        {
            if (GPU2D.LayerEnable & (1<<1))
            {
                DoDrawBG(Text, line, 1);
            }
        }
        if ((bgCnt[0] & 0x3) == i)
        {
            if (GPU2D.LayerEnable & (1<<0))
            {
                if (!GPU2D.Num && (dispCnt & 0x8))
                    DrawBG_3D();
                else
                    DoDrawBG(Text, line, 0);
            }
        }
        if ((GPU2D.LayerEnable & (1<<4)) && NumSprites)
        {
            InterleaveSprites(i);
        }
    }
}

// With no ordinary color effects, a fully opaque 3D row makes every lower
// layer irrelevant to the final pixels. Keep the normal window, mosaic,
// coherence and sprite preparation; bypass only covered drawing. Diagnostic
// layer consumers require the original second-layer metadata and stay normal.
bool SoftRenderer2D::SeedOpaque3DLine(u32* directOutput)
{
    if (GPU2D.Num || !(GPU2D.DispCnt & 8) || !(GPU2D.LayerEnable & 1) ||
        (GPU2D.DispCnt & 0xE000) || GPU.CaptureEnable ||
        ((GPU2D.BlendCnt & 0xC0) && (GPU2D.BlendCnt & 0x3F)) ||
        NDS4MiSTer::Trace2DEnabled() || NDS4MiSTer::CompositeLineEnabled())
        return false;
    if (directOutput)
    {
        // A failed alpha check goes through the normal compositor, which
        // replaces the entire output before the scanline is published.
        u32 differences = 0;
        for (unsigned x = 0; x < 256; ++x)
        {
            const u32 pixel = Parent.Output3D[x];
            differences |= pixel ^ 0x1f000000u;
            directOutput[x] = pixel | 0x40000000u;
        }
        if (differences & 0xff000000u) return false;
#ifdef NDS4MISTER_OPAQUE3D_SEED_TEST
        ++Opaque3DSeedHits;
#endif
        return true;
    }
    for (unsigned x = 0; x < 256; x += 2)
    {
        const u32 a = Parent.Output3D[x], b = Parent.Output3D[x+1];
        if (((a ^ 0x1F000000u) | (b ^ 0x1F000000u)) & 0xFF000000u)
            return false; // The normal path reinitializes both buffers.
        BGOBJLine[x] = a | 0x40000000u;
        BGOBJLine[x+1] = b | 0x40000000u;
        BGOBJLine[x+256] = BGOBJLine[x+257] = 0;
    }
#ifdef NDS4MISTER_OPAQUE3D_SEED_TEST
    ++Opaque3DSeedHits;
#endif
    return true;
}

void SoftRenderer2D::DrawAboveOpaque3D(u32 line)
{
    const u16* bgCnt = GPU2D.BGCnt;
    const unsigned mode = GPU2D.DispCnt & 7;
    const int opaquePriority = bgCnt[0] & 3;
    for (int priority = opaquePriority; priority >= 0; --priority)
    {
        // BG0 wins ties with all other backgrounds. OBJ wins its tie with
        // BG0, so its matching priority must still be interleaved below.
        if (priority < opaquePriority)
        {
            if (mode <= 5 && (GPU2D.LayerEnable & 8) && (bgCnt[3] & 3) == priority)
            {
                if (mode >= 3) DoDrawBG(Extended, line, 3);
                else if (mode >= 1) DoDrawBG(Affine, line, 3);
                else DoDrawBG(Text, line, 3);
            }
            if (mode != 7 && (GPU2D.LayerEnable & 4) && (bgCnt[2] & 3) == priority)
            {
                if (mode == 6) DoDrawBG_Large(line);
                else if (mode == 5) DoDrawBG(Extended, line, 2);
                else if (mode == 4 || mode == 2) DoDrawBG(Affine, line, 2);
                else DoDrawBG(Text, line, 2);
            }
            if (mode != 6 && (GPU2D.LayerEnable & 2) && (bgCnt[1] & 3) == priority)
                DoDrawBG(Text, line, 1);
        }
        if ((GPU2D.LayerEnable & 16) && NumSprites) InterleaveSprites(priority);
    }
}

void SoftRenderer2D::TiledBackgroundRows::BeforePage(melonDS::GPU& gpu, u32 address)
{
    // Called immediately before the flat copy. A single bank maps directly.
    // For an unmapped or combined page invalidate all of its readers.
    const u8* src = gpu.GetUniqueBankPtr(gpu.VRAMMap_ABG[address >> 14], address);
    for (unsigned i = 0; i < VRAMDirtyGranularity; i += 64)
    {
        auto& lines = Readers[(address + i) >> 6];
        const bool base = BaseReaders[(address + i) >> 6] == BaseEpoch;
        if (!base && !(lines[0] | lines[1] | lines[2] | lines[3] | lines[4] | lines[5])) continue;
        if (src && std::memcmp(src + i, gpu.VRAMFlat_ABG + address + i, 64) == 0) continue;
        if (base) ++BaseEpoch;
        for (unsigned k = 0; k < 6; ++k)
        {
            Valid[k] &= ~lines[k];
            Seen[k] &= ~lines[k];
            lines[k] = 0;
        }
    }
}

// The camera and the foreground can scroll at different rates. Keep each
// fully opaque BG1 strip in tile-map coordinates. Only newly exposed tiles
// require palette conversion. Do not touch either plane until all pass.
bool SoftRenderer2D::DrawScrollingBase(u32 line)
{
    const auto& e = GPU2D;
    const u32 cnt = e.BGCnt[1];
    if ((cnt & 0xc000u) != 0xc000u) return false;
    auto& cache = *TiledRows;
    auto& row = cache.Base[line];
    const u32 x = e.BGXPos[1] & 511;
    const u32 y = (e.BGYPos[1] + line) & 511;
    if (row.Epoch != cache.BaseEpoch || row.Display != e.DispCnt ||
        row.Control != cnt || row.Y != y)
    {
        row.Ready = 0;
        row.Epoch = cache.BaseEpoch;
        row.Display = e.DispCnt;
        row.Control = cnt;
        row.Y = y;
    }
    const unsigned first = x >> 3;
    const u64 span = (x & 7) ? 0x1ffffffffULL : 0xffffffffULL;
    u64 need = ((span << first) | (span >> ((64 - first) & 63))) & ~row.Ready;
    if (need)
    {
        const u32 tiles = ((e.DispCnt & 0x07000000) >> 8) + ((cnt & 0x003c) << 12);
        const u32 map = ((e.DispCnt & 0x38000000) >> 11) + ((cnt & 0x1f00) << 3)
            + ((y & 0x1f8) << 3) + ((y & 0x100) << 3);
        const u8* mem = GPU.VRAMFlat_ABG;
        while (need)
        {
            const unsigned col = __builtin_ctzll(need);
            need &= need - 1;
            const u32 address = (map + ((col & 32) << 6) + ((col & 31) << 1)) & 0x7ffff;
            u16 tile;
            std::memcpy(&tile, mem + address, sizeof(tile));
            const unsigned ty = (y & 7) ^ ((tile & 0x800) ? 7 : 0);
            const u32 offset = (tiles + ((tile & 1023) << 6) + (ty << 3)) & 0x7ffff;
            u64 indices;
            std::memcpy(&indices, mem + offset, sizeof(indices));
            if ((indices - 0x0101010101010101ULL) & ~indices & 0x8080808080808080ULL)
                return false;
            if (tile & 0x400) indices = __builtin_bswap64(indices);
            const auto* palette = GetTextPalette((cnt & 0x2000) ? 3 : 1, tile >> 12);
            #pragma GCC unroll 8
            for (unsigned j = 0; j < 8; ++j)
                row.Pixels[col * 8 + j] = palette[u8(indices >> (j * 8))] | 0x02000000u;
            cache.BaseReaders[address >> 6] = cache.BaseEpoch;
            cache.BaseReaders[offset >> 6] = cache.BaseEpoch;
            row.Ready |= u64(1) << col;
        }
    }
    const u32 backdrop = BGOBJLine[0];
    const unsigned count = std::min(256u, 512u - x);
    std::memcpy(BGOBJLine, row.Pixels + x, count * sizeof(u32));
    if (count < 256) std::memcpy(BGOBJLine + count, row.Pixels, (256-count)*sizeof(u32));
    std::fill_n(BGOBJLine + 256, 256, backdrop);
    return true;
}

bool SoftRenderer2D::DrawTiledBackgroundRows(u32 line)
{
    const auto& e = GPU2D;
    const auto* bg = e.BGCnt;
    const bool objects = (e.LayerEnable & 16) && NumSprites;
    // A single window that only masks BG0 does not affect the cached
    // BG1-3 layers. DrawBG_3D still applies the live window on every pixel.
    const bool overlayWindow = e.DispCnt == 0xc8213f3du &&
        e.WinCnt[0] == 0x3e && e.WinCnt[2] == 0x3f;
    if (line >= 192 || (!overlayWindow && (e.DispCnt & 0x4000E00Fu) != 0x4000000Du) ||
        (e.LayerEnable & 15) != 15 || (bg[0] & 3) ||
        (bg[1] & 0xc3) != 0x83 || (bg[2] & 0xc3) != 1 || (bg[3] & 0xc3) != 2 ||
        e.BGRotA[0] != 256 || e.BGRotA[1] != 256 || e.BGRotC[0] || e.BGRotC[1] ||
        !AffineTileCache || !StandardPaletteCache || !ExtendedPalette ||
        (objects && (!SpritePriorityIndex || SpritePriorityCount[2] || SpritePriorityCount[3])))
        return false;

    auto& rows = *TiledRows;
    auto& slot = rows.Rows[line];
    const TiledBackgroundRows::Key state {
        e.DispCnt, BGOBJLine[0], e.BGXRefInternal[0], e.BGYRefInternal[0],
        e.BGXRefInternal[1], e.BGYRefInternal[1],
        bg[1], bg[2], bg[3], e.BGXPos[1], e.BGYPos[1], 0
    };
    const u32 bit = 1u << (line & 31);
    auto& valid = rows.Valid[line >> 5];
    auto& seen = rows.Seen[line >> 5];
    // In mode 5 the second extended background often consists entirely of
    // tile zero. Test its eight live indices and the complete wrapping map
    // row. A nonzero entry, including a flip, falls back to the normal path.
    const auto blankBG2 = [&](bool track) {
#if defined(__ARM_NEON)
        if ((bg[2] & 0xe000u) != 0xa000u) return false;
        const u32 y = (u32(e.BGYRefInternal[0]) >> 8) & 511;
        const u32 chars = (((e.DispCnt & 0x07000000u) >> 8) +
            ((bg[2] & 0x3cu) << 12) + ((y & 7) << 3)) & 0x7ffffu;
        const u8* mem = GPU.VRAMFlat_ABG;
        u64 indices;
        std::memcpy(&indices, mem + chars, sizeof(indices));
        if (indices) return false;
        // All 64 entries fit in two aligned 64-byte dependency units.
        const u32 map = (((e.DispCnt & 0x38000000u) >> 11) +
            ((bg[2] & 0x1f00u) << 3) + ((y >> 3) << 7)) & 0x7ffffu;
        const u8* row = mem + map;
        auto a = vorrq_u8(vld1q_u8(row), vld1q_u8(row + 16));
        auto b = vorrq_u8(vld1q_u8(row + 32), vld1q_u8(row + 48));
        auto c = vorrq_u8(vld1q_u8(row + 64), vld1q_u8(row + 80));
        auto d = vorrq_u8(vld1q_u8(row + 96), vld1q_u8(row + 112));
        const auto any = vorrq_u8(vorrq_u8(a, b), vorrq_u8(c, d));
        const auto halves = vreinterpret_u32_u8(vorr_u8(vget_low_u8(any), vget_high_u8(any)));
        if (vget_lane_u32(vorr_u32(halves, vrev64_u32(halves)), 0)) return false;
        if (track)
        {
            rows.Track(line, map, chars);
            rows.Track(line, map + 64, chars);
        }
        return true;
#else
        (void)track;
        return false;
#endif
    };

    // A 512-pixel wrapping map can repeat the same 16-tile pattern.
    // Decode that period once. Each copy still covers its own BG1 pixels.
    // This is only used while scrolling, with no cached row to invalidate.
    const auto drawRepeatBG3 = [&]() {
        if ((bg[3] & 0xe000u) != 0xa000u) return false;
        const u32 x = (u32(e.BGXRefInternal[1]) >> 8) & 127;
        const u32 y = (u32(e.BGYRefInternal[1]) >> 8) & 511;
        const u32 map = (((e.DispCnt & 0x38000000u) >> 11) +
            ((bg[3] & 0x1f00u) << 3) + ((y >> 3) << 7)) & 0x7ffffu;
        const u8* mem = GPU.VRAMFlat_ABG;
        const u8* row = mem + map;
        if (std::memcmp(row, row + 32, 96)) return false;
        const u32 chars = ((e.DispCnt & 0x07000000u) >> 8) + ((bg[3] & 0x3cu) << 12);
        for (u32 col = 0; col < 16; ++col)
        {
            u16 tile;
            std::memcpy(&tile, row + (col << 1), sizeof(tile));
            const u32 ty = (y & 7) ^ ((tile & 0x800) ? 7 : 0);
            const u32 at = (chars + ((tile & 1023) << 6) + (ty << 3)) & 0x7ffffu;
            u64 indices;
            std::memcpy(&indices, mem + at, sizeof(indices));
            if (!indices) continue;
            if (tile & 0x400) indices = __builtin_bswap64(indices);
            const auto* pal = GetTextPalette(3, tile >> 12);
            #pragma GCC unroll 8
            for (unsigned j = 0; j < 8; ++j)
            {
                const u8 index = static_cast<u8>(indices >> (j * 8));
                if (!index) continue;
                u32* dst = BGOBJLine + (((col << 3) + j - x) & 127);
                const u32 color = pal[index] | 0x08000000u;
                dst[256] = dst[0];
                dst[384] = dst[128];
                dst[0] = dst[128] = color;
            }
        }
        return true;
    };

    // Skip storage and dependency tracking for continuously scrolling rows.
    if (!(seen & bit) || std::memcmp(&slot.State, &state, sizeof(state)))
    {
        valid &= ~bit;
        seen |= bit;
        slot.State = state;
        if (!DrawScrollingBase(line)) return false;
        if (!drawRepeatBG3()) DrawBG_ExtendedImpl<false, true>(line, 3);
        if (!blankBG2(false)) DrawBG_ExtendedImpl<false, true>(line, 2);
    }
    else if (valid & bit)
        std::memcpy(BGOBJLine, slot.Layers, sizeof(slot.Layers));
    else
    {
        DrawBG_TextImpl<false, true, true>(line, 1);
        DrawBG_ExtendedImpl<false, true, true>(line, 3);
        if (!blankBG2(true)) DrawBG_ExtendedImpl<false, true, true>(line, 2);
        std::memcpy(slot.Layers, BGOBJLine, sizeof(slot.Layers));
        valid |= bit;
    }
    if (objects) InterleaveSprites(1);
    DrawBG_3D();
    if (objects) InterleaveSprites(0);
    return true;
}

// The flat map is coherent for this scanline. A 256-wide text layer
// wraps to the same 32 entries at any horizontal scroll. If they select
// a single 4bpp tile row with all palette indices zero, neither palette
// bank nor horizontal flip can contribute a pixel.
static inline bool TransparentTextRow(const u8* vram, u32 mask,
                                      u32 map, u32 tiles, u32 y)
{
    const u8* entries = vram + (map & mask);
    u32 first;
    std::memcpy(&first, entries, sizeof(first));
    if ((first ^ (first >> 16)) & 0x0bffu) return false;
    const u32 row = (y & 7u) ^ ((first & 0x800u) ? 7u : 0u);
    const u32 address = tiles + ((first & 0x3ffu) << 5) + row * 4;
    u32 indices;
    std::memcpy(&indices, vram + (address & mask), sizeof(indices));
    if (indices) return false;

    u32 pairs[16];
    std::memcpy(pairs, entries, sizeof(pairs));
    u32 diff = 0;
    for (u32 pair : pairs) diff |= pair ^ first;
    return !(diff & 0x0bff0bffu);
}

#if defined(__ARM_NEON)
// In text mode on engine B with no sprites or windows, both layers
// carry ordinary background or backdrop IDs. Blend each targeted pair
// with the same RGB6 rounding, saturation and tag as ColorBlend4.
static inline void BlendTextPairs(u32* dst, const u32* layers, u32 control, u8 eva, u8 evb)
{
    const auto first = vdupq_n_u32((control & 0x3fu) << 24);
    const auto second = vdupq_n_u32((control & 0x3f00u) << 16);
    const auto rgb = vdupq_n_u8(63);
    const auto alpha = vdup_n_u8(eva);
    const auto beta = vdup_n_u8(evb);
    const auto mix = [=](uint8x8_t a, uint8x8_t b) {
        const auto sum = vmlal_u8(vmull_u8(a, alpha), b, beta);
        return vrshrn_n_u16(sum, 4);
    };
    for (unsigned x = 0; x < 256; x += 4)
    {
        const auto top = vld1q_u32(layers + x);
        const auto bottom = vld1q_u32(layers + x + 256);
        const auto use = vandq_u32(vtstq_u32(top, first), vtstq_u32(bottom, second));
        const auto a = vandq_u8(vreinterpretq_u8_u32(top), rgb);
        const auto b = vandq_u8(vreinterpretq_u8_u32(bottom), rgb);
        const auto mixed = vcombine_u8(mix(vget_low_u8(a), vget_low_u8(b)),
                                       mix(vget_high_u8(a), vget_high_u8(b)));
        const auto result = vorrq_u32(vreinterpretq_u32_u8(vminq_u8(mixed, rgb)),
                                      vdupq_n_u32(0xff000000u));
        vst1q_u32(dst + x, vbslq_u32(use, result, top));
    }
}
#endif

void SoftRenderer2D::DrawScanline_BGOBJ(u32 line, u32* dst)
{
#if defined(__ARM_NEON)
    // With empty text layers and no sprites, only BG0 and the backdrop
    // survive. Neither may be a first target, nor the backdrop a second
    // target for forced 3D blending. Test the live map and tile bytes on
    // each scanline so a mid-frame write immediately restores normal drawing.
    const u32 display = GPU2D.DispCnt;
    const u32 active = GPU2D.LayerEnable;
    if (!GPU2D.Num && !NumSprites && (active & 1u) && (active & 14u) &&
        (display & 0x3e00fu) == 0x10008u && !(GPU2D.BlendCnt & 0x2021u) &&
        !GPU.CaptureEnable && !(GPU.CaptureCnt & (1u<<31)) &&
        !TableCache && !TiledRows && !GPU.GPU3D.NarrowOverlaySpansEnabled() &&
        !NDS4MiSTer::Trace2DEnabled() && !NDS4MiSTer::CompositeLineEnabled() &&
        !NDS4MiSTer::CompositeLineBypassEnabled())
    {
        const auto empty = [&](unsigned bg) {
            if (!(active & (1u << bg))) return true;
            const u32 control = GPU2D.BGCnt[bg];
            // 256-wide, 4bpp, no mosaic. Height may be 256 or 512.
            if (control & 0x40c0u) return false;
            const u32 y = GPU2D.BGYPos[bg] + line;
            const u32 map = ((display & 0x38000000u) >> 11) +
                ((control & 0x1f00u) << 3) +
                ((y & ((control & 0x8000u) ? 0x1f8u : 0xf8u)) << 3);
            const u32 tiles = ((display & 0x07000000u) >> 8) +
                ((control & 0x3cu) << 12);
            return TransparentTextRow(GPU.VRAMFlat_ABG, 0x7ffffu, map, tiles, y);
        };
        // Fully opaque BG0 hides text at the same or lower priority.
        // Verify every foreground row against live VRAM and every 3D
        // alpha before touching the destination. A single hole needs
        // the ordinary compositor to expose the layers behind it.
        if (fpga3d::reuseJohtoModels && !(display & (1u << 12)) &&
            !(GPU2D.BGCnt[0] & 0x40u) && !(GPU2D.BlendCnt & 0x3f00u))
        {
            const auto behind = [&](unsigned bg) {
                return (GPU2D.BGCnt[bg] & 3u) >= (GPU2D.BGCnt[0] & 3u) || empty(bg);
            };
            if (behind(1) && behind(2) && behind(3))
            {
                const auto opaque = vdupq_n_u32(0x1f000000u);
                auto diff = vdupq_n_u32(0);
                for (unsigned x = 0; x < 256; x += 8)
                {
                    const auto lo = veorq_u32(vld1q_u32(Parent.Output3D + x), opaque);
                    const auto hi = veorq_u32(vld1q_u32(Parent.Output3D + x + 4), opaque);
                    diff = vorrq_u32(diff, vorrq_u32(lo, hi));
                }
                const auto pair = vorr_u32(vget_low_u32(diff), vget_high_u32(diff));
                if (!((vget_lane_u32(pair, 0) | vget_lane_u32(pair, 1)) & 0xff000000u))
                {
                    PrepareWindowMask();
                    ApplySpriteMosaicX();
                    CurBGXMosaicTable = MosaicTable[GPU2D.BGMosaicSize[0]].data();
                    const auto tag = vdupq_n_u32(0x40000000u);
                    for (unsigned x = 0; x < 256; x += 4)
                        vst1q_u32(dst + x, vorrq_u32(vld1q_u32(Parent.Output3D + x), tag));
                    if (Parent.StageProfileEnabled)
                        ++Parent.StageProfile.CompositeFastLines[GPU2D.Num];
                    return;
                }
            }
        }
        if (empty(1) && empty(2) && empty(3))
        {
            PrepareWindowMask();
            ApplySpriteMosaicX();
            CurBGXMosaicTable = MosaicTable[GPU2D.BGMosaicSize[0]].data();
            u16 raw;
            std::memcpy(&raw, GPU.Palette, sizeof(raw));
            const auto base = vdupq_n_u32(0x20000000u | ((raw & 31u) << 1) |
                ((raw & 0x3e0u) << 4) | ((raw & 0x8000u) >> 7) | ((raw & 0x7c00u) << 7));
            const auto tag = vdupq_n_u32(0x40000000u);
            const auto rgb = vdupq_n_u32(0xffffffu);
            for (unsigned x = 0; x < 256; x += 4)
            {
                const auto p = vld1q_u32(Parent.Output3D + x);
                vst1q_u32(dst + x, vbslq_u32(vcgtq_u32(p, rgb), vorrq_u32(p, tag), base));
            }
            if (Parent.StageProfileEnabled)
                ++Parent.StageProfile.CompositeFastLines[GPU2D.Num];
            return;
        }
    }
#endif

    // The NSMB map uses BG0 as its only background, with no windows.
    // If no objects cover this row, only the backdrop and 3D are visible.
    // Keep scanline state in sync without filling two scratch planes.
    if (!NumSprites && !GPU2D.Num && GPU2D.LayerEnable == 0x11 &&
        GPU2D.DispCnt == 0xc821113du && GPU2D.BlendCnt == 0x3e41u &&
        GPU2D.Vector3DLayerEnabled() && GPU.GPU3D.FixedWProjectionEnabled() &&
        !GPU.CaptureEnable && !NDS4MiSTer::Trace2DEnabled() &&
        !NDS4MiSTer::CompositeLineEnabled() && !NDS4MiSTer::CompositeLineBypassEnabled())
    {
        PrepareWindowMask();
        ApplySpriteMosaicX();
        CurBGXMosaicTable = MosaicTable[GPU2D.BGMosaicSize[0]].data();
        u16 raw;
        std::memcpy(&raw, GPU.Palette, sizeof(raw));
        const u32 backdrop = 0x20000000u | ((raw & 31u) << 1) |
            ((raw & 0x3e0u) << 4) | ((raw & 0x8000u) >> 7) | ((raw & 0x7c00u) << 7);
        for (unsigned x=0; x<256; ++x)
        {
            const u32 v = Parent.Output3D[x];
            const u32 top = v | 0x40000000u;
            if ((v >> 24) == 31) dst[x] = top;
            else if (v >> 24) dst[x] = ColorBlend5(top, backdrop);
            else dst[x] = backdrop;
        }
        if (Parent.StageProfileEnabled)
            ++Parent.StageProfile.CompositeFastLines[GPU2D.Num];
        return;
    }
    const bool seedEnabled = Opaque3DSeed < 0 ?
        GPU2D.Opaque3DSeedEnabled() : Opaque3DSeed != 0;
    const bool only3D = GPU2D.DirectOpaque3DEnabled() &&
        !(GPU2D.LayerEnable & 0x0e) && !NumSprites;
    const bool opaqueSeeded = seedEnabled && SeedOpaque3DLine(only3D ? dst : nullptr);
#if defined(__ARM_NEON)
    // A priority tie puts another BG behind BG0. A sprite tie puts
    // the sprite in front, so its original interleave order is valid.
    const auto& bg = GPU2D.BGCnt;
    const u32 layers = GPU2D.LayerEnable;
    const bool backmost3D = !opaqueSeeded && !GPU2D.Num && (layers & 1) &&
        (GPU2D.DispCnt & 0xe008u) == 8 && (bg[0] & 3) == 3 &&
        (!(layers & 2) || (bg[1] & 3) != 3) &&
        (!(layers & 4) || (bg[2] & 3) != 3) &&
        (!(layers & 8) || (bg[3] & 3) != 3) &&
        !TableCache && !TiledRows;
#else
    constexpr bool backmost3D = false;
#endif
    PrepareWindowMask();

    ApplySpriteMosaicX();
    CurBGXMosaicTable = MosaicTable[GPU2D.BGMosaicSize[0]].data();

    if (!opaqueSeeded)
    {
        u64 backdrop;
        if (GPU2D.Num)
            backdrop = *(u16*)&GPU.Palette[0x400];
        else
            backdrop = *(u16*)&GPU.Palette[0];

        {
            u8 r = (backdrop & 0x001F) << 1;
            u8 g = ((backdrop & 0x03E0) >> 4) | ((backdrop & 0x8000) >> 15);
            u8 b = (backdrop & 0x7C00) >> 9;

            backdrop = r | (g << 8) | (b << 16) | 0x20000000;
            // Kart's race view has just BG0 and sprites. With no blend
            // targets the selected pixel survives unchanged, including
            // its flags. An OBJ wins a priority tie with the 3D layer.
            if (!GPU2D.Num && GPU2D.DispCnt == 0x1f108u &&
                GPU2D.LayerEnable == 0x11u && !GPU2D.BlendCnt &&
                GPU.GPU3D.KartMapEnabled() && !GPU.CaptureEnable &&
                !NDS4MiSTer::Trace2DEnabled() && !NDS4MiSTer::CompositeLineEnabled() &&
                !NDS4MiSTer::CompositeLineBypassEnabled())
            {
                const auto* pal = reinterpret_cast<const u16*>(&GPU.Palette[0x200]);
                const auto* ext = GPU2D.GetOBJExtPal();
                const u32 priority = (GPU2D.BGCnt[0] & 3u) << 16;
                for (unsigned x = 0; x < 256; ++x)
                {
                    const u32 v = Parent.Output3D[x];
                    const bool bg = (v >> 24) && (WindowMask[x] & 1u);
                    const u32 obj = NumSprites ? OBJLine[x] : 0u;
                    if ((obj & OBJ_IsOpaque) && (WindowMask[x] & 0x10u) &&
                        (!bg || (obj & OBJ_BGPrioMask) <= priority))
                    {
                        const u32 c = (obj & OBJ_DirectColor) ? obj & 0x7fffu :
                            (obj & OBJ_StandardPal) ? pal[obj & 255u] : ext[obj & 4095u];
                        dst[x] = (obj & 0xff000000u) | ((c & 31u) << 1) |
                            ((c & 0x3e0u) << 4) | ((c & 0x8000u) >> 7) | ((c & 0x7c00u) << 7);
                    }
                    else
                        dst[x] = bg ? v | 0x40000000u : static_cast<u32>(backdrop);
                }
                if (Parent.StageProfileEnabled)
                    ++Parent.StageProfile.CompositeFastLines[GPU2D.Num];
                return;
            }
            // A clipped Kart map writes the final row itself. Avoid
            // clearing two scratch planes unless the row falls back.
            if (GPU2D.Num && GPU2D.DispCnt == 0x40011c05u &&
                GPU2D.BlendCnt == 0x3f40u && !TiledRows && !TableCache &&
                !GPU.CaptureEnable && GPU.GPU3D.KartMapEnabled() &&
                !NDS4MiSTer::Trace2DEnabled() && !NDS4MiSTer::CompositeLineEnabled() &&
                !NDS4MiSTer::CompositeLineBypassEnabled())
            {
                BGOBJLine[0] = static_cast<u32>(backdrop);
                if (DrawKartLayers<true>(dst))
                {
                    if (Parent.StageProfileEnabled)
                        ++Parent.StageProfile.CompositeFastLines[GPU2D.Num];
                    return;
                }
            }
            backdrop |= (backdrop << 32);

            // When BG0 is the first layer drawn, no earlier BG or sprite
            // can contribute beneath it. Keep both output planes identical
            // for every alpha value, including transparent 3D pixels.
#if defined(__ARM_NEON)
            if (backmost3D)
            {
                const auto base = vdupq_n_u32(static_cast<u32>(backdrop));
                const auto mark = vdupq_n_u32(0x40000000u);
                const auto rgb = vdupq_n_u32(0x00ffffffu);
                for (unsigned x = 0; x < 256; x += 4)
                {
                    const auto pixel = vld1q_u32(Parent.Output3D + x);
                    const auto visible = vcgtq_u32(pixel, rgb);
                    vst1q_u32(BGOBJLine + x, vbslq_u32(visible, vorrq_u32(pixel, mark), base));
                    vst1q_u32(BGOBJLine + x + 256, vandq_u32(visible, base));
                }
            }
            else
#endif
            {
                for (int i = 0; i < 256; i+=2)
                    *(u64*)&BGOBJLine[i] = backdrop;
                for (int i = 256; i < 512; i+=2)
                    *(u64*)&BGOBJLine[i] = 0;
            }
        }

    }

    // The preview alternates a direct-color bitmap and an OBJ-only view
    // on B. Neither has windows, a second visible layer or BG blending.
    const auto kartCameraLine = [&](u32* out) {
        if (!GPU2D.Num || !GPU.CaptureEnable || !GPU.ScreensEnabled ||
            !GPU.GPU3D.KartMapEnabled() || GPU2D.BlendCnt != 0x3f40u ||
            NDS4MiSTer::Trace2DEnabled() || NDS4MiSTer::CompositeLineEnabled() ||
            NDS4MiSTer::CompositeLineBypassEnabled())
            return false;
        const u32 backdrop = BGOBJLine[0];
        const auto expand = [](u32 c) {
            return ((c & 31u) << 1) | ((c & 0x3e0u) << 4) | ((c & 0x7c00u) << 7);
        };
        if (GPU.CaptureCnt == 0x80330010u && GPU.GPU2D_A.DispCnt == 0x10308u &&
            GPU2D.DispCnt == 0x10425u && GPU2D.LayerEnable == 4 &&
            GPU2D.BGCnt[2] == 0x4084u && GPU2D.BGRotA[0] == 256 &&
            !GPU2D.BGRotC[0] && !GPU2D.BGXRefInternal[0] &&
            u32(GPU2D.BGYRefInternal[0]) < 0x10000u)
        {
            const auto* bg = reinterpret_cast<const u16*>(GPU.VRAMFlat_BBG) +
                             (GPU2D.BGYRefInternal[0] & 0xff00);
            for (unsigned x=0; x<256; ++x)
            {
                const u32 c = bg[x];
                out[x] = (c & 0x8000u) ? 0x04000000u | expand(c) : backdrop;
            }
            return true;
        }
        if (GPU.CaptureCnt != 0x80320010u || GPU.GPU2D_A.DispCnt != 0x11308u ||
            GPU2D.DispCnt != 0x11025u || GPU2D.LayerEnable != 0x10)
            return false;
        const auto* palette = reinterpret_cast<const u16*>(&GPU.Palette[0x600]);
        for (unsigned x=0; x<256; ++x)
        {
            const u32 obj = NumSprites ? OBJLine[x] : 0u;
            if (!(obj & OBJ_IsOpaque))
                out[x] = backdrop;
            else if ((obj & (0xff000000u | OBJ_DirectColor)) == (0xd0000000u | OBJ_DirectColor))
                out[x] = 0xff000000u | expand(obj);
            else
            {
                const u16 raw = (obj & OBJ_DirectColor) ? (obj & 0x7fffu) :
                    (obj & OBJ_StandardPal) ? palette[obj & 0xffu] : GPU2D.GetOBJExtPal()[obj & 0xfffu];
                const u32 color = expand(raw) | ((raw & 0x8000u) >> 7);
                out[x] = ColorComposite(x, (obj & 0xff000000u) | color, backdrop);
            }
        }
        return true;
    };

    if (kartCameraLine(dst))
    {
        if (Parent.StageProfileEnabled)
            ++Parent.StageProfile.CompositeFastLines[GPU2D.Num];
        return;
    }

    // Spirit Tracks alternates the camera captured into LCDC C/D. Engine
    // A contains only the 3D plane on sprite-free rows. On engine B all
    // sprites win priority over an unscaled, direct-color BG3 (ties too).
    // Use the same prepared VRAM, window and mosaic state as ordinary rows.
    const auto trainLine = [&]() {
        if (!fpga3d::spiritShadowStrips || !GPU.CaptureEnable ||
            !GPU.ScreensEnabled || GPU.GPU2D_B.DispCnt != 0x40211835u ||
            !((GPU.CaptureCnt == 0x80320010u && GPU.GPU2D_A.DispCnt == 0x11118u) ||
              (GPU.CaptureCnt == 0x80330010u && GPU.GPU2D_A.DispCnt == 0x19118u)) ||
            NDS4MiSTer::Trace2DEnabled() || NDS4MiSTer::CompositeLineEnabled() ||
            NDS4MiSTer::CompositeLineBypassEnabled())
            return false;
        const u32 backdrop = BGOBJLine[0];
        if (!GPU2D.Num)
        {
            if (NumSprites || GPU2D.LayerEnable != 0x11u || opaqueSeeded || backmost3D ||
                (GPU2D.BlendCnt != 0x850u && GPU2D.BlendCnt != 0x3f40u) ||
                GPU.GPU3D.NarrowOverlaySpansEnabled())
                return false;
            const bool blend = GPU2D.BlendCnt & 0x2000u;
            for (unsigned x=0; x<256; ++x)
            {
                const u32 c = Parent.Output3D[x];
                const u32 top = c | 0x40000000u;
                dst[x] = !(c >> 24) ? backdrop :
                    (blend && (c >> 24) != 31 ? ColorBlend5(top, backdrop) : top);
            }
            return true;
        }
        if (GPU2D.LayerEnable != 0x18u || GPU2D.BlendCnt != 0x3f40u ||
            GPU2D.BGCnt[3] != 0x4087u || GPU2D.BGRotA[1] != 256 ||
            GPU2D.BGRotC[1] || GPU2D.BGXRefInternal[1] ||
            u32(GPU2D.BGYRefInternal[1]) >= 0x10000u)
            return false;
        const auto* bg = reinterpret_cast<const u16*>(GPU.VRAMFlat_BBG) +
            (GPU2D.BGYRefInternal[1] & 0xff00);
        const auto* palette = reinterpret_cast<const u16*>(&GPU.Palette[0x600]);
        const auto* extended = GPU2D.GetOBJExtPal();
        const auto expand = [](u32 c) {
            return ((c & 31u) << 1) | ((c & 0x3e0u) << 4) |
                   ((c & 0x7c00u) << 7) | ((c & 0x8000u) >> 7);
        };
        for (unsigned x=0; x<256; ++x)
        {
            const u32 obj = NumSprites ? OBJLine[x] : 0u;
            // A direct bitmap sprite at alpha 16 replaces the second target.
            if ((obj & (0xff000000u | OBJ_IsOpaque | OBJ_DirectColor)) ==
                       (0xd0000000u | OBJ_IsOpaque | OBJ_DirectColor))
            {
                dst[x] = 0xff000000u | expand(obj & 0x7fffu);
                continue;
            }
            const u32 raw = bg[x];
            const u32 below = (raw & 0x8000u) ? 0x08000000u | expand(raw & 0x7fffu) : backdrop;
            if (!(obj & OBJ_IsOpaque))
            {
                dst[x] = below;
                continue;
            }
            const u16 c = (obj & OBJ_DirectColor) ? (obj & 0x7fffu) :
                (obj & OBJ_StandardPal) ? palette[obj & 0xffu] : extended[obj & 0xfffu];
            dst[x] = ColorComposite(x, (obj & 0xff000000u) | expand(c), below);
        }
        return true;
    };
    if (trainLine())
    {
        if (Parent.StageProfileEnabled)
            ++Parent.StageProfile.CompositeFastLines[GPU2D.Num];
        return;
    }

    if (SpritePriorityIndex && (GPU2D.LayerEnable & (1<<4)) && NumSprites)
        IndexSpritePriorities();

    // A regular BG with no first target cannot blend with its underlay.
    // Keep both planes for capture, external consumers and persistent row caches.
    OmitSolidBackgroundUnderlay = !(GPU2D.BlendCnt & 0x3F) && !TableCache &&
        !GPU.CaptureEnable && !NDS4MiSTer::Trace2DEnabled() &&
        !NDS4MiSTer::CompositeLineEnabled();
    if (opaqueSeeded && only3D)
    {
        if (Parent.StageProfileEnabled)
            ++Parent.StageProfile.CompositeFastLines[GPU2D.Num];
        return;
    }
    if (opaqueSeeded || backmost3D) DrawAboveOpaque3D(line);
    else switch (GPU2D.DispCnt & 0x7)
    {
        case 0: DrawScanlineBGMode<0>(line); break;
        case 1: DrawScanlineBGMode<1>(line); break;
        case 2: DrawScanlineBGMode<2>(line); break;
        case 3: DrawScanlineBGMode<3>(line); break;
        case 4: DrawScanlineBGMode<4>(line); break;
        case 5:
            if (!TiledRows || !DrawTiledBackgroundRows(line))
                DrawScanlineBGMode<5>(line);
            break;
        case 6: DrawScanlineBGMode6(line); break;
        case 7: DrawScanlineBGMode7(line); break;
    }

    OmitSolidBackgroundUnderlay = false;

    const u8 displayMode = static_cast<u8>(
        (GPU2D.DispCnt >> 16) & (GPU2D.Num ? 0x1 : 0x3));
    const u16 masterBrightness =
        GPU2D.Num ? GPU.MasterBrightnessB : GPU.MasterBrightnessA;
    if (NDS4MiSTer::CompositeLineEnabled())
        NDS4MiSTer::EmitCompositeLine(GPU.NDS.NumFrames, static_cast<u16>(line),
            static_cast<u8>(GPU2D.Num), GPU.ScreenSwap, BGOBJLine, BGOBJLine+256,
            WindowMask, GPU2D.BlendCnt, GPU2D.EVA, GPU2D.EVB, GPU2D.EVY,
            displayMode, masterBrightness);

    // A standalone FPGA consumer can perform this exact operation from the
    // emitted top/second metadata. Keep software composition whenever display
    // capture is active because the emulated DS may read Output2D back into
    // VRAM; otherwise the live layer producer does not consume this buffer.
    bool compositePassthrough =
        NDS4MiSTer::CompositeLineBypassEnabled() && !GPU.CaptureEnable &&
        displayMode == 1 && ((masterBrightness >> 14) & 0x3) == 0;
    bool compositeMixed = false;
    // In the Observatory BG2 and BG3 stay selected for alpha blending
    // after both layers have been hidden. BG3 is the only second target,
    // even for forced OBJ and 3D blending. Keep every top pixel and flag.
    if (GPU2D.BlendCnt == 0x0844 && !(GPU2D.LayerEnable & 0x0c) &&
        GPU.GPU3D.InactiveBlendEnabled())
        compositePassthrough = true;


    // With alpha selected, a hidden first target cannot start a normal
    // blend. Forced OBJ and 3D effects still depend on an eligible underlay.
    // Count the backdrop even when every BG and sprite layer is disabled.
    if (!compositePassthrough && (GPU2D.BlendCnt & 0xc0u) == 0x40u)
    {
        const unsigned active = 0x20u | (GPU2D.LayerEnable & 0x1fu);
        const unsigned second = (GPU2D.BlendCnt >> 8) & active;
        if (!second)
            compositePassthrough = true;
        else if (!(GPU2D.BlendCnt & active))
        {
            // BG0 cannot be under itself. OBJ of equal priority is drawn
            // after BG0, so even the lowest-priority OBJ cannot be beneath
            // priority-3 BG0. Other second targets stay conservative.
            const bool canBlend3D = !GPU2D.Num && (GPU2D.DispCnt & 8u) &&
                (active & 1u) && ((second & 0x2eu) ||
                 ((second & 16u) && (GPU2D.BGCnt[0] & 3u) != 3u));
            if (!canBlend3D)
            {
                u32 flags = 0;
                if ((active & 16u) && NumSprites)
                    for (unsigned x = 0; x < 256; ++x) flags |= BGOBJLine[x];
                if (!(flags & 0x80000000u))
                    compositePassthrough = true;
            }
        }
    }

    // ColorComposite() can only change an ordinary top pixel when a normal
    // color effect is selected for at least one first target.  Semi-transparent
    // OBJ and 3D pixels have their own forced-blend rules, so retain the slow
    // path whenever either flag occurs anywhere on the line.
    if (!compositePassthrough &&
        ((((GPU2D.BlendCnt >> 6) & 0x3) == 0) ||
         ((GPU2D.BlendCnt & 0x003F) == 0)))
    {
        // Without second targets, neither forced OBJ nor forced 3D
        // blending can change a pixel. Ordinary effects are already ruled
        // out by the enclosing condition.
        // On a line seeded by opaque 3D, only a translucent OBJ can still blend.
        if ((GPU2D.BlendCnt & 0x3F00) == 0 ||
            (opaqueSeeded && (!(GPU2D.LayerEnable & (1u << 4)) || !NumSprites)))
            compositePassthrough = true;
        else
        {
            u64 specialFlags = 0;
            for (int i = 0; i < 256; i += 2)
                specialFlags |= *(const u64*)&BGOBJLine[i];
            const u64 blendFlags = opaqueSeeded ? 0x8000000080000000ULL : 0xC0000000C0000000ULL;
            if ((specialFlags & blendFlags) == 0)
                compositePassthrough = true;
            else
                compositeMixed = true;
        }
    }

    // With every first target selected and no second targets, zero-strength
    // brightness changes no RGB6 components. It still normalizes metadata to
    // FF, unlike the ordinary passthrough path. Windows must allow effects.
    const bool zeroBrightnessEnabled = ZeroBrightness < 0 ?
        GPU2D.ZeroBrightnessEnabled() : ZeroBrightness != 0;
    if (zeroBrightnessEnabled && !compositePassthrough &&
        !(GPU2D.DispCnt & 0xE000) && GPU2D.EVY == 0 &&
        (GPU2D.BlendCnt & 0x3FBF) == 0x00BF)
    {
        for (int i = 0; i < 256; i++)
            dst[i] = (BGOBJLine[i] & 0x003F3F3Fu) | 0xFF000000u;
#ifdef NDS4MISTER_ZERO_BRIGHTNESS_TEST
        ++ZeroBrightnessHits;
#endif
        if (Parent.StageProfileEnabled)
            ++Parent.StageProfile.CompositeFastLines[GPU2D.Num];
    }
#if defined(__ARM_NEON)
    else if (fpga3d::reuseJohtoModels && GPU2D.Num && !compositePassthrough &&
             !(GPU2D.DispCnt & 0xf007u) && !(GPU2D.LayerEnable & 16u) && !NumSprites &&
             (GPU2D.BlendCnt & 0xc0u) == 0x40u && GPU2D.EVA <= 16 && GPU2D.EVB <= 16)
    {
        BlendTextPairs(dst, BGOBJLine, GPU2D.BlendCnt, GPU2D.EVA, GPU2D.EVB);
        if (Parent.StageProfileEnabled)
            ++Parent.StageProfile.CompositeFastLines[GPU2D.Num];
    }
    else if (!compositePassthrough && !(GPU2D.DispCnt & 0xE000) &&
             GPU2D.EVY == 0 && (GPU2D.BlendCnt & 0xFFBFu) == 0x0081u)
    {
        CopyZeroBrightnessBG0(dst, BGOBJLine);
        if (Parent.StageProfileEnabled)
            ++Parent.StageProfile.CompositeFastLines[GPU2D.Num];
    }
#endif
    else if (compositePassthrough)
    {
        memcpy(dst, BGOBJLine, 256*sizeof(u32));
        if (Parent.StageProfileEnabled)
            ++Parent.StageProfile.CompositeFastLines[GPU2D.Num];
    }
    else if (GPU2D.Vector3DLayerEnabled() && GPU.GPU3D.FixedWProjectionEnabled() &&
             (GPU2D.DispCnt == 0xc821113du ||
              (TiledRows && (GPU2D.DispCnt & ~0x2000u) == 0xc8211f3du)) &&
             GPU2D.BlendCnt == 0x3e41u &&
             !GPU.CaptureEnable && !GPU2D.Num)
    {
        // NSMB map and opening: only BG0 is a first target. Fully opaque 3D returns
        // its top word unchanged even for forced ColorBlend5. Ordinary
        // non-BG0 pixels pass through. Preserve the full path otherwise.
#if defined(__ARM_NEON)
        // In the opening most spans contain opaque 3D and ordinary
        // backgrounds. Only inspect the second layer on mixed spans.
        if (GPU2D.DispCnt != 0xc821113du)
        {
            for (int x = 0; x < 256; x += 8)
            {
                const auto a = vld1q_u32(BGOBJLine + x);
                const auto b = vld1q_u32(BGOBJLine + x + 4);
                const auto high = vcombine_u16(vshrn_n_u32(a, 16), vshrn_n_u32(b, 16));
                const auto flags = vshrn_n_u16(high, 8);
                const auto special = vbic_u8(vand_u8(flags, vdup_n_u8(0xc1)),
                                              vceq_u8(flags, vdup_n_u8(0x5f)));
                if (!vget_lane_u64(vreinterpret_u64_u8(special), 0))
                {
                    vst1q_u32(dst + x, a);
                    vst1q_u32(dst + x + 4, b);
                    continue;
                }
                for (int i = x; i < x + 8; ++i)
                    dst[i] = ColorComposite(i, BGOBJLine[i], BGOBJLine[256+i]);
            }
        }
        else
#endif
        for (int i = 0; i < 256; ++i)
        {
            const u32 top = BGOBJLine[i];
            const u32 flag = top >> 24;
            dst[i] = (flag == 0x5fu || !(flag & 0xc1u)) ?
                top : ColorComposite(i, top, BGOBJLine[256+i]);
        }
        if (Parent.StageProfileEnabled)
            ++Parent.StageProfile.CompositeFastLines[GPU2D.Num];
    }
    else if (GPU.GPU3D.CampBlendEnabled() && GPU2D.BlendCnt == 0x3B45 &&
             GPU2D.EVA == 10 && GPU2D.EVB == 5)
    {
        CompositeQuestLayerLine(dst);
        if (Parent.StageProfileEnabled)
            ++Parent.StageProfile.CompositeFastLines[GPU2D.Num];
    }
    else if (compositeMixed)
    {
        for (int i = 0; i < 256; i += 2)
        {
            const u64 top = *(const u64*)&BGOBJLine[i];
            // An opaque 3D pixel also survives forced ColorBlend5
            // unchanged (including metadata). Bit 7 excludes translucent
            // OBJ; ordinary effects remain disabled on this mixed path.
            if ((top & 0xC0000000C0000000ULL) == 0 ||
                (top & 0xDF000000DF000000ULL) == 0x5F0000005F000000ULL)
                *(u64*)&dst[i] = top;
            else
            {
                dst[i] = (BGOBJLine[i] & 0xC0000000u) ?
                    ColorComposite(i, BGOBJLine[i], BGOBJLine[256+i]) :
                    BGOBJLine[i];
                dst[i+1] = (BGOBJLine[i+1] & 0xC0000000u) ?
                    ColorComposite(i+1, BGOBJLine[i+1], BGOBJLine[257+i]) :
                    BGOBJLine[i+1];
            }
        }
        if (Parent.StageProfileEnabled)
            ++Parent.StageProfile.CompositeMixedLines[GPU2D.Num];
    }
    else
    {
        for (int i = 0; i < 256; i++)
            dst[i] = ColorComposite(i, BGOBJLine[i], BGOBJLine[256+i]);
        if (Parent.StageProfileEnabled)
            ++Parent.StageProfile.CompositeSlowLines[GPU2D.Num];
    }
}


void SoftRenderer2D::DrawPixel(u32* dst, u16 color, u32 flag)
{
    u8 r = (color & 0x001F) << 1;
    u8 g = ((color & 0x03E0) >> 4) | ((color & 0x8000) >> 15);
    u8 b = (color & 0x7C00) >> 9;

    *(dst+256) = *dst;
    *dst = r | (g << 8) | (b << 16) | flag;
}

void SoftRenderer2D::DrawBG_3D()
{
#if defined(__ARM_NEON)
    if (GPU2D.Vector3DLayerEnabled())
    {
        // Move the old top pixel down only when both the 3D alpha and
        // the window allow the 3D layer. Keep both layers intact elsewhere.
        const uint32x4_t tag = vdupq_n_u32(0x40000000);
        int begin = 0, end = 256;
        if (GPU.GPU3D.NarrowOverlaySpansEnabled() && GPU.GPU3D.FixedWProjectionEnabled())
            static_cast<const SoftRenderer3D*>(Parent.Rend3D.get())->LimitComposition(
                GPU.VCount, Parent.Output3D, begin, end);
        for (int i = begin; i < end; i += 8)
        {
            const uint32x4_t a = vld1q_u32(Parent.Output3D + i);
            const uint32x4_t b = vld1q_u32(Parent.Output3D + i + 4);
            const uint16x8_t high = vcombine_u16(vshrn_n_u32(a, 16), vshrn_n_u32(b, 16));
            const uint8x8_t alpha = vcgt_u8(vshrn_n_u16(high, 8), vdup_n_u8(0));
            const uint8x8_t window = vtst_u8(vld1_u8(WindowMask + i), vdup_n_u8(1));
            const uint8x8_t mask = vand_u8(alpha, window);
            const uint64_t bits = vget_lane_u64(vreinterpret_u64_u8(mask), 0);
            if (!bits) continue;

            const uint32x4_t top0 = vld1q_u32(BGOBJLine + i);
            const uint32x4_t top1 = vld1q_u32(BGOBJLine + i + 4);
            if (bits == UINT64_MAX)
            {
                vst1q_u32(BGOBJLine + i + 256, top0);
                vst1q_u32(BGOBJLine + i + 260, top1);
                vst1q_u32(BGOBJLine + i, vorrq_u32(a, tag));
                vst1q_u32(BGOBJLine + i + 4, vorrq_u32(b, tag));
                continue;
            }
            const int16x8_t wide = vmovl_s8(vreinterpret_s8_u8(mask));
            const uint32x4_t m0 = vreinterpretq_u32_s32(vmovl_s16(vget_low_s16(wide)));
            const uint32x4_t m1 = vreinterpretq_u32_s32(vmovl_s16(vget_high_s16(wide)));
            vst1q_u32(BGOBJLine + i + 256, vbslq_u32(m0, top0, vld1q_u32(BGOBJLine + i + 256)));
            vst1q_u32(BGOBJLine + i + 260, vbslq_u32(m1, top1, vld1q_u32(BGOBJLine + i + 260)));
            vst1q_u32(BGOBJLine + i, vbslq_u32(m0, vorrq_u32(a, tag), top0));
            vst1q_u32(BGOBJLine + i + 4, vbslq_u32(m1, vorrq_u32(b, tag), top1));
        }
        return;
    }
#endif
    for (int i = 0; i < 256; i++)
    {
        u32 c = Parent.Output3D[i];

        if ((c >> 24) == 0) continue;
        if (!(WindowMask[i] & 0x01)) continue;

        BGOBJLine[i+256] = BGOBJLine[i];
        BGOBJLine[i] = c | 0x40000000;
    }
}

const u32* SoftRenderer2D::GetStandardBGColors(const u16* palette)
{
    // Matched external replay tracks effective writes separately for each palette.
    // Other callers can write raw bytes and require the full comparison.
    // The cache is invalidated on reset, state load and tracking-mode changes.
    if (!StandardPaletteChecked)
    {
        const bool changedRevision = StandardPaletteRevision &&
            CachedStandardPaletteRevision != *StandardPaletteRevision;
        if (!StandardPaletteValid || ((changedRevision || !StandardPaletteRevision) &&
            std::memcmp(StandardPaletteRaw, palette, sizeof(StandardPaletteRaw))))
        {
            std::memcpy(StandardPaletteRaw, palette, sizeof(StandardPaletteRaw));
            for (unsigned i = 0; i < 256; ++i)
            {
                const u32 c = StandardPaletteRaw[i];
                StandardPaletteColors[i] = ((c & 31u) << 1) |
                    (((c & 0x3e0u) >> 4 | (c >> 15)) << 8) |
                    ((c & 0x7c00u) << 7);
            }
            StandardPaletteValid = true;
        }
        if (StandardPaletteRevision) CachedStandardPaletteRevision = *StandardPaletteRevision;
        StandardPaletteChecked = true;
    }
    return StandardPaletteColors;
}

template<bool cached>
void SoftRenderer2D::DrawPalettePixel(u32* dst, u32 color, u32 flag)
{
    if constexpr (cached) { dst[256] = dst[0]; dst[0] = color | flag; }
    else DrawPixel(dst, static_cast<u16>(color), flag);
}

const u32* SoftRenderer2D::GetTextPalette(u32 slot, u32 palette)
{
    const unsigned index = slot * 16 + palette;
    const u64 bit = u64(1) << index;
    PaletteExpansion& palettes = ExtendedPalette ? *ExtendedPalette : static_cast<PaletteExpansion&>(*TableCache);
    auto& colors = palettes.Colors[index];
    if (!(palettes.ValidPalettes & bit))
    {
        const u16* raw = GPU2D.GetBGExtPal(slot, palette);
        for (unsigned i = 0; i < colors.size(); ++i)
        {
            const u32 c = raw[i];
            colors[i] = ((c & 31u) << 1) | ((((c & 0x3e0u) >> 4) | (c >> 15)) << 8) |
                ((c & 0x7c00u) << 7);
        }
        palettes.ValidPalettes |= bit;
    }
    return colors.data();
}

template<bool mosaic>
void SoftRenderer2D::DrawBG_Text(u32 line, u32 bgnum)
{
    // Extended 8bpp tiles use a separately tracked palette for each VRAM slot.
    const bool eligible = !(GPU2D.BGCnt[bgnum] & (1u << 7)) ||
        (!mosaic && (TableCache || ExtendedPalette || !(GPU2D.DispCnt & (1u << 30))));
    if (StandardPaletteCache && eligible) DrawBG_TextImpl<mosaic, true>(line, bgnum);
    else DrawBG_TextImpl<mosaic, false>(line, bgnum);
}

// No windows, mosaic, first blend targets or layer exports. Transparent
// entries preserve both layers. Every opaque BG replaces the top directly.
// A later OBJ or 3D draw pushes this new top before any forced blending.
static void DrawDawnTextRow(u32* dst, const u8* vram, u32 mask, const u32* palette,
                            u32 map, u32 tiles, u32 wide, u32 x, u32 y, u32 flag)
{
    // Only the two clipped tiles need per-pixel bounds. The map consists
    // of aligned 64-byte rows, so the interior needs at most two spans.
    const u32 row = tiles + ((y & 7) << 2);
    auto fetch = [&](u16 entry) {
        const u32 offset = ((row + ((entry & 1023u) << 5)) ^
                            ((entry & 2048u) ? 28u : 0u)) & mask;
        u32 word;
        std::memcpy(&word, vram + offset, sizeof(word));
        return word;
    };
    auto partial = [&](unsigned start, unsigned count) {
        u16 entry;
        const u32 address = (map + ((x & 248u) >> 2) + ((x & wide) << 3)) & mask;
        std::memcpy(&entry, vram + address, sizeof(entry));
        const u32 word = fetch(entry);
        const auto* bank = palette + ((entry >> 12) << 4);
        for (unsigned i=0; i<count; ++i)
        {
            unsigned j = (start+i) ^ (entry & 1024u ? 7u : 0u);
            unsigned c = (word >> (4*j)) & 15u;
            if (c) dst[i] = bank[c] | flag;
        }
        dst += count;
        x += count;
    };
    const unsigned clipped = x & 7;
    if (clipped) partial(clipped, 8 - clipped);
    unsigned remaining = clipped ? 31 : 32;
    while (remaining)
    {
        const unsigned column = (x >> 3) & 31u;
        const unsigned span = std::min(remaining, 32u - column);
        const auto* entries = vram + ((map + ((x & wide) << 3)) & mask) + column * 2;
        remaining -= span;
        x += span * 8;
        for (unsigned t=0; t<span; ++t, dst+=8)
        {
            u16 entry;
            std::memcpy(&entry, entries + 2*t, sizeof(entry));
            u32 word = fetch(entry);
            if (!word) continue;
            const auto* bank = palette + ((entry >> 12) << 4);
            const bool flip = entry & 1024u;
            if (word == (word & 15u) * 0x11111111u)
                std::fill_n(dst, 8, bank[word & 15u] | flag);
            else
            {
                // Test the eight indices once. Any zero causes a borrow
                // at its first occurrence, setting that nibble's high bit.
                const bool holes = (word - 0x11111111u) & ~word & 0x88888888u;
                if (flip)
                {
                    word = __builtin_bswap32(word);
                    word = ((word & 0x0f0f0f0fu) << 4) | ((word >> 4) & 0x0f0f0f0fu);
                }
                if (!holes)
                {
                    for (unsigned i=0; i<8; ++i)
                        dst[i] = bank[(word >> (4*i)) & 15u] | flag;
                }
                else
                {
                    for (unsigned i=0; i<8; ++i)
                    {
                        const unsigned c = (word >> (4*i)) & 15u;
                        if (c) dst[i] = bank[c] | flag;
                    }
                }
            }
        }
    }
    if (clipped) partial(0, clipped);
}

template<bool mosaic, bool cached, bool track>
void SoftRenderer2D::DrawBG_TextImpl(u32 line, u32 bgnum)
{
    // workaround for backgrounds missing on aarch64 with lto build
    asm volatile ("" : : : "memory");

    u16 bgcnt = GPU2D.BGCnt[bgnum];

    u32 tilesetaddr, tilemapaddr;
    u16* pal;
    u32 extpal, extpalslot;

    u16 xoff = GPU2D.BGXPos[bgnum];
    u16 yoff = GPU2D.BGYPos[bgnum];

    if (bgcnt & (1<<6))
        yoff += GPU2D.BGMosaicLine;
    else
        yoff += line;
    /*u16 yoff = GPU2D.BGYPos[bgnum] + line;

    if (bgcnt & (1<<6))
    {
        // vertical mosaic
        yoff -= GPU2D.BGMosaicY;
    }*/

    u32 widexmask = (bgcnt & (1<<14)) ? 0x100 : 0;

    extpal = (GPU2D.DispCnt & (1<<30));
    if (extpal) extpalslot = ((bgnum<2) && (bgcnt&0x2000)) ? (2+bgnum) : bgnum;

    u8* bgvram;
    u32 bgvrammask;
    GPU2D.GetBGVRAM(bgvram, bgvrammask);
    if (GPU2D.Num)
    {
        tilesetaddr = ((bgcnt & 0x003C) << 12);
        tilemapaddr = ((bgcnt & 0x1F00) << 3);

        pal = (u16*)&GPU.Palette[0x400];
    }
    else
    {
        tilesetaddr = ((GPU2D.DispCnt & 0x07000000) >> 8) + ((bgcnt & 0x003C) << 12);
        tilemapaddr = ((GPU2D.DispCnt & 0x38000000) >> 11) + ((bgcnt & 0x1F00) << 3);

        pal = (u16*)&GPU.Palette[0];
    }

    // adjust Y position in tilemap
    if (bgcnt & (1<<15))
    {
        tilemapaddr += ((yoff & 0x1F8) << 3);
        if (bgcnt & (1<<14))
            tilemapaddr += ((yoff & 0x100) << 3);
    }
    else
        tilemapaddr += ((yoff & 0xF8) << 3);

    if constexpr (!mosaic && cached)
    {
        // A 256-pixel text map wraps to this same 32-entry row at any scroll X.
        // One transparent tile row covers the whole layer if every entry selects
        // that tile and vertical flip. Palette bank and horizontal flip don't matter.
        if (!(bgcnt & ((1u << 14) | (1u << 7))))
        {
            if (TransparentTextRow(bgvram, bgvrammask, tilemapaddr, tilesetaddr, yoff))
                return;
        }
    }

    const u32* converted = nullptr;
    if constexpr (cached)
    {
        if (!(bgcnt & (1u << 7)) || !extpal) converted = GetStandardBGColors(pal);
    }

    if constexpr (!mosaic && cached && !track)
    {
        if (OmitSolidBackgroundUnderlay && !(GPU2D.DispCnt & 0xe000u) &&
            !(bgcnt & 128u) && GPU.GPU3D.IsPositionalDamageProbeEligible())
        {
            DrawDawnTextRow(BGOBJLine, bgvram, bgvrammask, converted, tilemapaddr,
                            tilesetaddr, widexmask, xoff, yoff, 0x01000000u << bgnum);
            return;
        }
    }
    // The non-mosaic path advances monotonically through the source row.
    // Consume one tile-row span at a time so tilemap, palette, and row state
    // are loaded once per eight pixels instead of rechecking the tile edge
    // for every pixel. Mosaic retains the general per-pixel path below.
    if constexpr (!mosaic)
    {
        int screenX = 0;
        while (screenX < 256)
        {
            const u32 xpos = xoff;
            const u32 mapAddress = (tilemapaddr + ((xpos & 0xF8) >> 2) +
                                    ((xpos & widexmask) << 3)) & bgvrammask;
            const u16 curtile = *(u16*)&bgvram[mapAddress];
            const u32 sourceOffset = xpos & 0x7;
            const u32 span = ((8 - sourceOffset) <
                              static_cast<u32>(256 - screenX)) ?
                (8 - sourceOffset) : static_cast<u32>(256 - screenX);

            if (bgcnt & (1<<7))
            {
                const auto* curpal = [&]() {
                    if constexpr (cached) return extpal ? GetTextPalette(extpalslot, curtile >> 12) : converted;
                    else return extpal ? GPU2D.GetBGExtPal(extpalslot, curtile >> 12) : pal;
                }();
                const u32 pixelsaddr =
                    tilesetaddr + ((curtile & 0x03FF) << 6) +
                    (((curtile & (1<<11)) ?
                      (7-(yoff&0x7)) : (yoff&0x7)) << 3);
                if constexpr (track) TiledRows->Track(line, mapAddress, pixelsaddr & bgvrammask);
                if (span == 8)
                {
                    u32 windowWords[2];
                    std::memcpy(windowWords, &WindowMask[screenX],
                                sizeof(windowWords));
                    const u32 windowBit = 1u << bgnum;
                    if (((windowWords[0] | windowWords[1]) &
                         (windowBit * 0x01010101u)) == 0)
                    {
                        screenX += 8;
                        xoff = static_cast<u16>(xoff + 8);
                        continue;
                    }
                    // An entire 8bpp tile row is one aligned doubleword. Its address
                    // cannot cross the power-of-two flat VRAM boundary. Read
                    // once and specialize the eight byte positions, retaining
                    // the ordinary window, transparent-index and layer rules.
                    u64 packed;
                    std::memcpy(&packed, &bgvram[pixelsaddr & bgvrammask],
                                sizeof(packed));
                    const u32 layerFlag = 0x01000000u << bgnum;
                    if constexpr (cached) {
                        if ((TableCache || ExtendedPalette) && extpal) {
                            if (packed == 0) {
                                screenX += 8; xoff = static_cast<u16>(xoff + 8);
                                continue;
                            }
                            const auto enabled = windowBit * 0x01010101u;
                            const bool visible = ((windowWords[0] & windowWords[1]) & enabled) == enabled;
                            const bool solid = !((packed - 0x0101010101010101ULL) &
                                                 ~packed & 0x8080808080808080ULL);
                            if (visible && solid) {
                                auto* dst = &BGOBJLine[screenX];
                                std::memcpy(dst + 256, dst, 8 * sizeof(*dst));
                                const unsigned flip = (curtile & (1u << 10)) ? 7u : 0u;
                                const u8* indices = &bgvram[pixelsaddr & bgvrammask];
                                for (unsigned j = 0; j < 8; ++j)
                                    dst[j] = curpal[indices[j ^ flip]] | layerFlag;
                                screenX += 8; xoff = static_cast<u16>(xoff + 8);
                                continue;
                            }
                        }
                    }
                    auto draw = [&](u32 outputOffset, u32 shift)
#if defined(__GNUC__) || defined(__clang__)
                        __attribute__((always_inline))
#endif
                    {
                        const u32 outputX = screenX + outputOffset;
                        const u32 color = (packed >> shift) & 0xFFu;
                        if (color && (WindowMask[outputX] & windowBit))
                            DrawPalettePixel<cached>(&BGOBJLine[outputX], curpal[color],
                                      layerFlag);
                    };
                    if (curtile & (1u << 10))
                    {
                        draw(0, 56); draw(1, 48); draw(2, 40); draw(3, 32);
                        draw(4, 24); draw(5, 16); draw(6, 8); draw(7, 0);
                    }
                    else
                    {
                        draw(0, 0); draw(1, 8); draw(2, 16); draw(3, 24);
                        draw(4, 32); draw(5, 40); draw(6, 48); draw(7, 56);
                    }
                    screenX += 8;
                    xoff = static_cast<u16>(xoff + 8);
                    continue;
                }
                for (u32 j = 0; j < span; ++j)
                {
                    const int outputX = screenX + static_cast<int>(j);
                    if (!(WindowMask[outputX] & (1<<bgnum)))
                        continue;
                    const u32 tileX = (curtile & (1<<10)) ?
                        (7-((xpos+j)&0x7)) : ((xpos+j)&0x7);
                    const u8 color =
                        bgvram[(pixelsaddr + tileX) & bgvrammask];
                    if (color)
                        DrawPalettePixel<cached>(&BGOBJLine[outputX], curpal[color],
                                  0x01000000<<bgnum);
                }
            }
            else
            {
                const auto* const curpal = [&]() {
                    if constexpr (cached) return converted + ((curtile & 0xF000) >> 8);
                    else return pal + ((curtile & 0xF000) >> 8);
                }();
                const u32 pixelsaddr =
                    tilesetaddr + ((curtile & 0x03FF) << 5) +
                    (((curtile & (1<<11)) ?
                      (7-(yoff&0x7)) : (yoff&0x7)) << 2);
                if (span == 8)
                {
                    // An entire 4bpp tile row is one aligned word. Its address
                    // cannot cross the power-of-two flat VRAM boundary. Read
                    // once and specialize the eight nibble positions, retaining
                    // the ordinary window, transparent-index and layer rules.
                    u32 packed;
                    std::memcpy(&packed, &bgvram[pixelsaddr & bgvrammask],
                                sizeof(packed));
                    const u32 layerFlag = 0x01000000u << bgnum;
                    if constexpr (cached)
                    {
                        // Eight zero palette indices leave both compositing layers untouched.
                        if (packed == 0)
                        {
                            // Eight adjacent entries within the same tilemap block are contiguous.
                            // A clear tile row stays clear across palette and horizontal-flip changes.
                            if (screenX <= 256 - 64 && (xpos & 0xF8u) <= 24u * 8u &&
                                mapAddress + 15 <= bgvrammask)
                            {
                                u32 entries[4];
                                std::memcpy(entries, &bgvram[mapAddress], sizeof(entries));
                                const u32 pair = u32(curtile) | (u32(curtile) << 16);
                                const u32 different = (entries[0] ^ pair) | (entries[1] ^ pair) |
                                                      (entries[2] ^ pair) | (entries[3] ^ pair);
                                if ((different & 0x0BFF0BFFu) == 0)
                                {
                                    screenX += 64;
                                    xoff = static_cast<u16>(xoff + 64);
                                    continue;
                                }
                            }
                            screenX += 8;
                            xoff = static_cast<u16>(xoff + 8);
                            continue;
                        }
                    }
                    u32 windowWords[2];
                    std::memcpy(windowWords, &WindowMask[screenX],
                                sizeof(windowWords));
                    const u32 windowBit = 1u << bgnum;
                    if (((windowWords[0] | windowWords[1]) &
                         (windowBit * 0x01010101u)) == 0)
                    {
                        screenX += 8;
                        xoff = static_cast<u16>(xoff + 8);
                        continue;
                    }
                    if constexpr (cached)
                    {
                        const u32 windowBits = windowBit * 0x01010101u;
                        const u32 first = packed & 15u;
                        if (packed == first * 0x11111111u &&
                            (windowWords[0] & windowWords[1] & windowBits) == windowBits)
                        {
                            if (!OmitSolidBackgroundUnderlay)
                                std::copy_n(&BGOBJLine[screenX], 8, &BGOBJLine[screenX + 256]);
                            std::fill_n(&BGOBJLine[screenX], 8, curpal[first] | layerFlag);
                            screenX += 8;
                            xoff = static_cast<u16>(xoff + 8);
                            continue;
                        }
                    }
                    auto draw = [&](u32 outputOffset, u32 shift)
#if defined(__GNUC__) || defined(__clang__)
                        __attribute__((always_inline))
#endif
                    {
                        const u32 outputX = screenX + outputOffset;
                        const u32 color = (packed >> shift) & 0xFu;
                        if (color && (WindowMask[outputX] & windowBit))
                            DrawPalettePixel<cached>(&BGOBJLine[outputX], curpal[color],
                                      layerFlag);
                    };
                    if (curtile & (1u << 10))
                    {
                        draw(0, 28); draw(1, 24); draw(2, 20); draw(3, 16);
                        draw(4, 12); draw(5, 8); draw(6, 4); draw(7, 0);
                    }
                    else
                    {
                        draw(0, 0); draw(1, 4); draw(2, 8); draw(3, 12);
                        draw(4, 16); draw(5, 20); draw(6, 24); draw(7, 28);
                    }
                    screenX += 8;
                    xoff = static_cast<u16>(xoff + 8);
                    continue;
                }
                for (u32 j = 0; j < span; ++j)
                {
                    const int outputX = screenX + static_cast<int>(j);
                    if (!(WindowMask[outputX] & (1<<bgnum)))
                        continue;
                    const u32 tileX = (curtile & (1<<10)) ?
                        (7-((xpos+j)&0x7)) : ((xpos+j)&0x7);
                    const u8 packed = bgvram[
                        (pixelsaddr + (tileX >> 1)) & bgvrammask];
                    const u8 color = tileX & 1 ?
                        packed >> 4 : packed & 0x0F;
                    if (color)
                        DrawPalettePixel<cached>(&BGOBJLine[outputX], curpal[color],
                                  0x01000000<<bgnum);
                }
            }

            screenX += static_cast<int>(span);
            xoff = static_cast<u16>(xoff + span);
        }
        return;
    }

    u16 curtile;
    u16* curpal;
    u32 pixelsaddr;
    u8 color;
    u32 lastxpos;

    if (bgcnt & (1<<7))
    {
        // 256-color

        // preload shit as needed
        if ((xoff & 0x7) || mosaic)
        {
            curtile = *(u16*)&bgvram[(tilemapaddr + ((xoff & 0xF8) >> 2) + ((xoff & widexmask) << 3)) & bgvrammask];

            if (extpal) curpal = GPU2D.GetBGExtPal(extpalslot, curtile>>12);
            else        curpal = pal;

            pixelsaddr = tilesetaddr + ((curtile & 0x03FF) << 6)
                                     + (((curtile & (1<<11)) ? (7-(yoff&0x7)) : (yoff&0x7)) << 3);
        }

        if (mosaic) lastxpos = xoff;

        for (int i = 0; i < 256; i++)
        {
            u32 xpos;
            if (mosaic) xpos = xoff - CurBGXMosaicTable[i];
            else        xpos = xoff;

            if ((!mosaic && (!(xpos & 0x7))) ||
                (mosaic && ((xpos >> 3) != (lastxpos >> 3))))
            {
                // load a new tile
                curtile = *(u16*)&bgvram[(tilemapaddr + ((xpos & 0xF8) >> 2) + ((xpos & widexmask) << 3)) & bgvrammask];

                if (extpal) curpal = GPU2D.GetBGExtPal(extpalslot, curtile>>12);
                else        curpal = pal;

                pixelsaddr = tilesetaddr + ((curtile & 0x03FF) << 6)
                                         + (((curtile & (1<<11)) ? (7-(yoff&0x7)) : (yoff&0x7)) << 3);

                if (mosaic) lastxpos = xpos;
            }

            // draw pixel
            if (WindowMask[i] & (1<<bgnum))
            {
                u32 tilexoff = (curtile & (1<<10)) ? (7-(xpos&0x7)) : (xpos&0x7);
                color = bgvram[(pixelsaddr + tilexoff) & bgvrammask];

                if (color)
                    DrawPixel(&BGOBJLine[i], curpal[color], 0x01000000<<bgnum);
            }

            xoff++;
        }
    }
    else
    {
        // 16-color
        const auto* palette4 = [&]() {
            if constexpr (cached) return converted;
            else return pal;
        }();
        const auto* curpal4 = palette4;

        // preload shit as needed
        if ((xoff & 0x7) || mosaic)
        {
            curtile = *(u16*)&bgvram[((tilemapaddr + ((xoff & 0xF8) >> 2) + ((xoff & widexmask) << 3))) & bgvrammask];
            curpal4 = palette4 + ((curtile & 0xF000) >> 8);
            pixelsaddr = tilesetaddr + ((curtile & 0x03FF) << 5)
                                     + (((curtile & (1<<11)) ? (7-(yoff&0x7)) : (yoff&0x7)) << 2);
        }

        if (mosaic) lastxpos = xoff;

        for (int i = 0; i < 256; i++)
        {
            u32 xpos;
            if (mosaic) xpos = xoff - CurBGXMosaicTable[i];
            else        xpos = xoff;

            if ((!mosaic && (!(xpos & 0x7))) ||
                (mosaic && ((xpos >> 3) != (lastxpos >> 3))))
            {
                // load a new tile
                curtile = *(u16*)&bgvram[(tilemapaddr + ((xpos & 0xF8) >> 2) + ((xpos & widexmask) << 3)) & bgvrammask];
                curpal4 = palette4 + ((curtile & 0xF000) >> 8);
                pixelsaddr = tilesetaddr + ((curtile & 0x03FF) << 5)
                                         + (((curtile & (1<<11)) ? (7-(yoff&0x7)) : (yoff&0x7)) << 2);

                if (mosaic) lastxpos = xpos;
            }

            // draw pixel
            if (WindowMask[i] & (1<<bgnum))
            {
                u32 tilexoff = (curtile & (1<<10)) ? (7-(xpos&0x7)) : (xpos&0x7);
                if (tilexoff & 0x1)
                {
                    color = bgvram[(pixelsaddr + (tilexoff >> 1)) & bgvrammask] >> 4;
                }
                else
                {
                    color = bgvram[(pixelsaddr + (tilexoff >> 1)) & bgvrammask] & 0x0F;
                }

                if (color)
                    DrawPalettePixel<cached>(&BGOBJLine[i], curpal4[color], 0x01000000<<bgnum);
            }

            xoff++;
        }
    }
}

template<bool mosaic>
void SoftRenderer2D::DrawBG_Affine(u32 line, u32 bgnum)
{
    u16 bgcnt = GPU2D.BGCnt[bgnum];

    u32 tilesetaddr, tilemapaddr;
    u16* pal;

    u32 coordmask;
    u32 yshift;
    switch ((bgcnt >> 14) & 0x3)
    {
        case 0: coordmask = 0x07800; yshift = 7; break;
        case 1: coordmask = 0x0F800; yshift = 8; break;
        case 2: coordmask = 0x1F800; yshift = 9; break;
        case 3: coordmask = 0x3F800; yshift = 10; break;
    }

    u32 overflowmask;
    if (bgcnt & (1<<13)) overflowmask = 0;
    else                 overflowmask = ~(coordmask | 0x7FF);

    s16 rotA = GPU2D.BGRotA[bgnum-2];
    s16 rotC = GPU2D.BGRotC[bgnum-2];

    s32 rotX = GPU2D.BGXRefInternal[bgnum-2];
    s32 rotY = GPU2D.BGYRefInternal[bgnum-2];

    u8* bgvram;
    u32 bgvrammask;
    GPU2D.GetBGVRAM(bgvram, bgvrammask);

    if (GPU2D.Num)
    {
        tilesetaddr = ((bgcnt & 0x003C) << 12);
        tilemapaddr = ((bgcnt & 0x1F00) << 3);

        pal = (u16*)&GPU.Palette[0x400];
    }
    else
    {
        tilesetaddr = ((GPU2D.DispCnt & 0x07000000) >> 8) + ((bgcnt & 0x003C) << 12);
        tilemapaddr = ((GPU2D.DispCnt & 0x38000000) >> 11) + ((bgcnt & 0x1F00) << 3);

        pal = (u16*)&GPU.Palette[0];
    }

    u16 curtile;
    u8 color;

    yshift -= 3;

    for (int i = 0; i < 256; i++)
    {
        if (WindowMask[i] & (1<<bgnum))
        {
            s32 finalX, finalY;
            if (mosaic)
            {
                int im = CurBGXMosaicTable[i];
                finalX = rotX - (im * rotA);
                finalY = rotY - (im * rotC);
            }
            else
            {
                finalX = rotX;
                finalY = rotY;
            }

            if ((!((finalX|finalY) & overflowmask)))
            {
                curtile = bgvram[(tilemapaddr + ((((finalY & coordmask) >> 11) << yshift) + ((finalX & coordmask) >> 11))) & bgvrammask];

                // draw pixel
                u32 tilexoff = (finalX >> 8) & 0x7;
                u32 tileyoff = (finalY >> 8) & 0x7;

                color = bgvram[(tilesetaddr + (curtile << 6) + (tileyoff << 3) + tilexoff) & bgvrammask];

                if (color)
                    DrawPixel(&BGOBJLine[i], pal[color], 0x01000000<<bgnum);
            }
        }

        rotX += rotA;
        rotY += rotC;
    }
}

template<bool mosaic>
void SoftRenderer2D::DrawBG_Extended(u32 line, u32 bgnum)
{
    // Keep bitmap and direct-color modes separate. An extended palette
    // belongs to the selected tile, so resolve its bank after each map read.
    if (StandardPaletteCache && !(GPU2D.BGCnt[bgnum] & (1u << 7)) &&
        (!(GPU2D.DispCnt & (1u << 30)) || (!mosaic && ExtendedPalette)))
        DrawBG_ExtendedImpl<mosaic, true>(line, bgnum);
    else
        DrawBG_ExtendedImpl<mosaic, false>(line, bgnum);
}

template<bool mosaic, bool cached, bool track>
void SoftRenderer2D::DrawBG_ExtendedImpl(u32 line, u32 bgnum)
{
    u16 bgcnt = GPU2D.BGCnt[bgnum];

    u32 tilesetaddr, tilemapaddr;
    u16* pal;
    u32 extpal;

    u8* bgvram;
    u32 bgvrammask;
    GPU2D.GetBGVRAM(bgvram, bgvrammask);

    extpal = (GPU2D.DispCnt & (1<<30));

    s16 rotA = GPU2D.BGRotA[bgnum-2];
    s16 rotC = GPU2D.BGRotC[bgnum-2];

    s32 rotX = GPU2D.BGXRefInternal[bgnum-2];
    s32 rotY = GPU2D.BGYRefInternal[bgnum-2];

    if (bgcnt & (1<<7))
    {
        // bitmap modes

        u32 xmask, ymask;
        u32 yshift;
        switch ((bgcnt >> 14) & 0x3)
        {
            case 0: xmask = 0x07FFF; ymask = 0x07FFF; yshift = 7; break;
            case 1: xmask = 0x0FFFF; ymask = 0x0FFFF; yshift = 8; break;
            case 2: xmask = 0x1FFFF; ymask = 0x0FFFF; yshift = 9; break;
            case 3: xmask = 0x1FFFF; ymask = 0x1FFFF; yshift = 9; break;
        }

        u32 ofxmask, ofymask;
        if (bgcnt & (1<<13))
        {
            ofxmask = 0;
            ofymask = 0;
        }
        else
        {
            ofxmask = ~xmask;
            ofymask = ~ymask;
        }

        tilemapaddr = ((bgcnt & 0x1F00) << 6);

        if (bgcnt & (1<<2))
        {
            // direct color bitmap

            u16 color;

            for (int i = 0; i < 256; i++)
            {
                if (WindowMask[i] & (1<<bgnum))
                {
                    s32 finalX, finalY;
                    if (mosaic)
                    {
                        int im = CurBGXMosaicTable[i];
                        finalX = rotX - (im * rotA);
                        finalY = rotY - (im * rotC);
                    }
                    else
                    {
                        finalX = rotX;
                        finalY = rotY;
                    }

                    if (!(finalX & ofxmask) && !(finalY & ofymask))
                    {
                        color = *(u16*)&bgvram[(tilemapaddr + (((((finalY & ymask) >> 8) << yshift) + ((finalX & xmask) >> 8)) << 1)) & bgvrammask];

                        if (color & 0x8000)
                            DrawPixel(&BGOBJLine[i], color & 0x7FFF, 0x01000000<<bgnum);
                    }
                }

                rotX += rotA;
                rotY += rotC;
            }
        }
        else
        {
            // 256-color bitmap

            if (GPU2D.Num) pal = (u16*)&GPU.Palette[0x400];
            else           pal = (u16*)&GPU.Palette[0];

            u8 color;

            for (int i = 0; i < 256; i++)
            {
                if (WindowMask[i] & (1<<bgnum))
                {
                    s32 finalX, finalY;
                    if (mosaic)
                    {
                        int im = CurBGXMosaicTable[i];
                        finalX = rotX - (im * rotA);
                        finalY = rotY - (im * rotC);
                    }
                    else
                    {
                        finalX = rotX;
                        finalY = rotY;
                    }

                    if (!(finalX & ofxmask) && !(finalY & ofymask))
                    {
                        color = bgvram[(tilemapaddr + (((finalY & ymask) >> 8) << yshift) + ((finalX & xmask) >> 8)) & bgvrammask];

                        if (color)
                            DrawPixel(&BGOBJLine[i], pal[color], 0x01000000<<bgnum);
                    }
                }

                rotX += rotA;
                rotY += rotC;
            }
        }
    }
    else
    {
        // mixed affine/text mode

        u32 coordmask;
        u32 yshift;
        switch ((bgcnt >> 14) & 0x3)
        {
            case 0: coordmask = 0x07800; yshift = 7; break;
            case 1: coordmask = 0x0F800; yshift = 8; break;
            case 2: coordmask = 0x1F800; yshift = 9; break;
            case 3: coordmask = 0x3F800; yshift = 10; break;
        }

        u32 overflowmask;
        if (bgcnt & (1<<13)) overflowmask = 0;
        else                 overflowmask = ~(coordmask | 0x7FF);

        if (GPU2D.Num)
        {
            tilesetaddr = ((bgcnt & 0x003C) << 12);
            tilemapaddr = ((bgcnt & 0x1F00) << 3);

            pal = (u16*)&GPU.Palette[0x400];
        }
        else
        {
            tilesetaddr = ((GPU2D.DispCnt & 0x07000000) >> 8) + ((bgcnt & 0x003C) << 12);
            tilemapaddr = ((GPU2D.DispCnt & 0x38000000) >> 11) + ((bgcnt & 0x1F00) << 3);

            pal = (u16*)&GPU.Palette[0];
        }

        const auto* colors = [&]() {
            if constexpr (cached) return extpal ? static_cast<const u32*>(nullptr) : GetStandardBGColors(pal);
            else return pal;
        }();
        u16 curtile;
        const auto* curpal = colors;
        u8 color;

        yshift -= 3;

        // With unit horizontal stepping, one tile-map/palette lookup serves
        // the remaining pixels of this tile. Keep this within one scanline:
        // register, VRAM and palette changes remain visible on the next call.
        if constexpr (!mosaic)
        {
            if (AffineTileCache && rotA == 0x100 && rotC == 0)
            {
                if (rotY & overflowmask) return;
                const u32 mapRow = ((rotY & coordmask) >> 11) << yshift;
                const u32 tileY = (rotY >> 5) & 56u;
                const bool noWindow = GPU2D.WindowlessAffineRowsEnabled() && !(GPU2D.DispCnt & 0xE000u);
                const u32 layer = 0x01000000u << bgnum;
                const u8 windowBit = 1u << bgnum;
                int i = 0;
                while (i < 256)
                {
                    const u32 tileX = (rotX >> 8) & 7u;
                    const int run = std::min<int>(8 - tileX, 256 - i);
                    if (!(rotX & overflowmask))
                    {
                        const u32 mapAddress = (tilemapaddr +
                            ((mapRow + ((rotX & coordmask) >> 11)) << 1)) & bgvrammask;
                        const u16 tile = *(u16*)&bgvram[mapAddress];
                        const u32 flipX = (tile & (1u << 10)) ? 7u : 0u;
                        const u32 row = tileY ^ ((tile & (1u << 11)) ? 56u : 0u);
                        const u32 rowAddress = (tilesetaddr +
                            ((tile & 0x3FFu) << 6) + row) & bgvrammask;
                        // Tile rows and the VRAM wrap boundary are aligned
                        // to eight bytes, so this row cannot cross the wrap.
                        const u8* pixels = &bgvram[rowAddress];
                        if constexpr (track) TiledRows->Track(line, mapAddress, rowAddress);
                        const auto* palette = colors;
                        if (extpal)
                        {
                            if constexpr (cached) palette = GetTextPalette(bgnum, tile >> 12);
                            else palette = GPU2D.GetBGExtPal(bgnum, tile >> 12);
                        }
                        // A complete, aligned tile row is one doubleword.
                        // Keep the two partial boundary runs on the scalar path.
                        // Palette pointers and pixels are still fetched afresh
                        // for every scanline; this introduces no lifetime cache.
                        if (AffinePackedRows && run == 8)
                        {
                            if constexpr (cached)
                            {
                                if (noWindow)
                                {
                                    // With all three hardware windows disabled, every column enables this BG.
                                    // Transparent indices still preserve both prior layer values.
                                    u64 indices;
                                    std::memcpy(&indices, pixels, sizeof(indices));
                                    if (indices != 0)
                                    {
                                        if (flipX) indices = __builtin_bswap64(indices);
                                        #pragma GCC unroll 8
                                        for (unsigned x = 0; x < 8; ++x)
                                        {
                                            const u8 index = static_cast<u8>(indices >> (x * 8));
                                            if (index) DrawPalettePixel<true>(&BGOBJLine[i+x], palette[index], layer);
                                        }
                                    }
                                    i += 8;
                                    rotX += 8 * 0x100;
                                    continue;
                                }
                            }
                            u32 windows[2];
                            std::memcpy(windows, &WindowMask[i], sizeof(windows));
                            const u32 bits = windowBit * 0x01010101u;
                            if ((windows[0] | windows[1]) & bits)
                            {
                                u64 packed;
                                std::memcpy(&packed, pixels, sizeof(packed));
                                const bool allVisible = (windows[0] & windows[1] & bits) == bits;
                                if constexpr (cached)
                                {
                                    // The palette conversion already contains all RGB6 bits.
                                    // Copy both layers in blocks only for complete coverage.
                                    if (ExtendedPalette && extpal && allVisible)
                                    {
                                        if (packed == 0)
                                        {
                                            i += 8;
                                            rotX += 8 * 0x100;
                                            continue;
                                        }
                                        const u64 zero = (packed - 0x0101010101010101ULL) &
                                            ~packed & 0x8080808080808080ULL;
                                        if (!zero)
                                        {
                                            auto* dst = BGOBJLine + i;
                                            std::memcpy(dst + 256, dst, 8 * sizeof(*dst));
                                            if (flipX) packed = __builtin_bswap64(packed);
                                            #pragma GCC unroll 8
                                            for (unsigned j = 0; j < 8; ++j)
                                                dst[j] = palette[u8(packed >> (j * 8))] | layer;
                                            i += 8;
                                            rotX += 8 * 0x100;
                                            continue;
                                        }
                                    }
                                }
                                auto draw = [&](u32 x, u32 shift)
#if defined(__GNUC__) || defined(__clang__)
                                    __attribute__((always_inline))
#endif
                                {
                                    const u32 index = (packed >> shift) & 255u;
                                    if (index && (allVisible || (WindowMask[i+x] & windowBit)))
                                        DrawPalettePixel<cached>(&BGOBJLine[i+x], palette[index], layer);
                                };
                                if (flipX)
                                {
                                    draw(0,56); draw(1,48); draw(2,40); draw(3,32);
                                    draw(4,24); draw(5,16); draw(6,8); draw(7,0);
                                }
                                else
                                {
                                    draw(0,0); draw(1,8); draw(2,16); draw(3,24);
                                    draw(4,32); draw(5,40); draw(6,48); draw(7,56);
                                }
                            }
                        }
                        else for (int j = 0; j < run; ++j)
                        {
                            if (!(WindowMask[i + j] & windowBit)) continue;
                            const u8 index = pixels[(tileX + j) ^ flipX];
                            if (index)
                                DrawPalettePixel<cached>(&BGOBJLine[i + j], palette[index], layer);
                        }
                    }
                    i += run;
                    rotX += run * 0x100;
                }
                return;
            }
        }

        if (AffineTileCache)
        {
            // Adjacent affine pixels usually address the same tile even when
            // rotated or scaled. Reuse only its map entry and palette pointer
            // within this call. VRAM and register changes on the next scanline
            // start with an empty cache; all pixel fetches remain live.
            u32 previousMapAddress = ~0u;
            u32 tileBase = 0, tileFlip = 0;
            const auto* tilePalette = colors;
            for (int i = 0; i < 256; ++i)
            {
                if (WindowMask[i] & (1<<bgnum))
                {
                    const int im = mosaic ? CurBGXMosaicTable[i] : 0;
                    const s32 finalX = rotX - im * rotA;
                    const s32 finalY = rotY - im * rotC;
                    if (!((finalX | finalY) & overflowmask))
                    {
                        const u32 mapAddress = (tilemapaddr +
                            (((((finalY & coordmask) >> 11) << yshift) +
                              ((finalX & coordmask) >> 11)) << 1)) & bgvrammask;
                        if (mapAddress != previousMapAddress)
                        {
                            const u16 tile = *(u16*)&bgvram[mapAddress];
                            previousMapAddress = mapAddress;
                            tileBase = tilesetaddr + ((tile & 0x03FF) << 6);
                            tileFlip = (tile & (1<<10) ? 7u : 0u) |
                                (tile & (1<<11) ? 56u : 0u);
                            if (extpal)
                            {
                                if constexpr (cached) tilePalette = GetTextPalette(bgnum, tile >> 12);
                                else tilePalette = GPU2D.GetBGExtPal(bgnum, tile >> 12);
                            }
                        }
                        const u32 offset = (((finalY >> 5) & 56) |
                            ((finalX >> 8) & 7)) ^ tileFlip;
                        const u8 index = bgvram[(tileBase + offset) & bgvrammask];
                        if (index)
                            DrawPalettePixel<cached>(&BGOBJLine[i], tilePalette[index], 0x01000000<<bgnum);
                    }
                }
                rotX += rotA;
                rotY += rotC;
            }
            return;
        }

        for (int i = 0; i < 256; i++)
        {
            if (WindowMask[i] & (1<<bgnum))
            {
                s32 finalX, finalY;
                if (mosaic)
                {
                    int im = CurBGXMosaicTable[i];
                    finalX = rotX - (im * rotA);
                    finalY = rotY - (im * rotC);
                }
                else
                {
                    finalX = rotX;
                    finalY = rotY;
                }

                if ((!((finalX|finalY) & overflowmask)))
                {
                    curtile = *(u16*)&bgvram[(tilemapaddr + (((((finalY & coordmask) >> 11) << yshift) + ((finalX & coordmask) >> 11)) << 1)) & bgvrammask];

                    if (extpal)
                    {
                        if constexpr (cached) curpal = GetTextPalette(bgnum, curtile >> 12);
                        else curpal = GPU2D.GetBGExtPal(bgnum, curtile >> 12);
                    }

                    // draw pixel
                    u32 tilexoff = (finalX >> 8) & 0x7;
                    u32 tileyoff = (finalY >> 8) & 0x7;

                    if (curtile & (1<<10)) tilexoff = 7-tilexoff;
                    if (curtile & (1<<11)) tileyoff = 7-tileyoff;

                    color = bgvram[(tilesetaddr + ((curtile & 0x03FF) << 6) + (tileyoff << 3) + tilexoff) & bgvrammask];

                    if (color)
                        DrawPalettePixel<cached>(&BGOBJLine[i], curpal[color], 0x01000000<<bgnum);
                }
            }

            rotX += rotA;
            rotY += rotC;
        }
    }
}

template<bool mosaic>
void SoftRenderer2D::DrawBG_Large(u32 line) // BG is always BG2
{
    u16 bgcnt = GPU2D.BGCnt[2];

    u16* pal;

    // large BG sizes:
    // 0: 512x1024
    // 1: 1024x512
    // 2: 512x256
    // 3: 512x512
    u32 xmask, ymask;
    u32 yshift;
    switch ((bgcnt >> 14) & 0x3)
    {
        case 0: xmask = 0x1FFFF; ymask = 0x3FFFF; yshift = 9; break;
        case 1: xmask = 0x3FFFF; ymask = 0x1FFFF; yshift = 10; break;
        case 2: xmask = 0x1FFFF; ymask = 0x0FFFF; yshift = 9; break;
        case 3: xmask = 0x1FFFF; ymask = 0x1FFFF; yshift = 9; break;
    }

    u32 ofxmask, ofymask;
    if (bgcnt & (1<<13))
    {
        ofxmask = 0;
        ofymask = 0;
    }
    else
    {
        ofxmask = ~xmask;
        ofymask = ~ymask;
    }

    s16 rotA = GPU2D.BGRotA[0];
    s16 rotC = GPU2D.BGRotC[0];

    s32 rotX = GPU2D.BGXRefInternal[0];
    s32 rotY = GPU2D.BGYRefInternal[0];

    u8* bgvram;
    u32 bgvrammask;
    GPU2D.GetBGVRAM(bgvram, bgvrammask);

    // 256-color bitmap

    if (GPU2D.Num) pal = (u16*)&GPU.Palette[0x400];
    else           pal = (u16*)&GPU.Palette[0];

    u8 color;

    for (int i = 0; i < 256; i++)
    {
        if (WindowMask[i] & (1<<2))
        {
            s32 finalX, finalY;
            if (mosaic)
            {
                int im = CurBGXMosaicTable[i];
                finalX = rotX - (im * rotA);
                finalY = rotY - (im * rotC);
            }
            else
            {
                finalX = rotX;
                finalY = rotY;
            }

            if (!(finalX & ofxmask) && !(finalY & ofymask))
            {
                color = bgvram[((((finalY & ymask) >> 8) << yshift) + ((finalX & xmask) >> 8)) & bgvrammask];

                if (color)
                    DrawPixel(&BGOBJLine[i], pal[color], 0x01000000<<2);
            }
        }

        rotX += rotA;
        rotY += rotC;
    }
}


void SoftRenderer2D::ApplySpriteMosaicX()
{
    /*
     * apply X mosaic if needed
     * X mosaic for sprites is applied after all sprites are rendered
     *
     * rules:
     * pixels are processed from left to right
     * current pixel value is latched if:
     * - the X mosaic counter is 0
     * - the current pixel doesn't receive sprite mosaic
     * - the current pixel receives sprite mosaic and the previous one didn't, or vice versa
     * - the current BG-relative priority value is lower than the previous one
     */

    u8 mosw = GPU2D.OBJMosaicSize[0];
    if (mosw == 0) return;

    u8 mosx = 0;
    u32 latchcolor;
    for (int i = 0; i < 256; i++)
    {
        u32 curcolor = OBJLine[i];
        bool latch = false;

        if (mosx == 0)
            latch = true;
        else if (!(curcolor & OBJ_Mosaic))
            latch = true;
        else if (!(latchcolor & OBJ_Mosaic))
            latch = true;
        else if ((curcolor & OBJ_BGPrioMask) < (latchcolor & OBJ_BGPrioMask))
            latch = true;

        if (latch)
            latchcolor = curcolor;

        OBJLine[i] = latchcolor;

        if (mosx == mosw)
            mosx = 0;
        else
            mosx++;
    }
}

void SoftRenderer2D::IndexSpritePriorities()
{
    // Mosaic and window evaluation have already completed for this scanline.
    // Build only the pixel positions; palette reads remain at composition time.
    // Nothing is retained across scanlines or memory/register writes.
    std::memset(SpritePriorityCount, 0, sizeof(SpritePriorityCount));
    auto indexPixel = [&](u32 x) {
        const u32 pixel = OBJLine[x];
        if (!(pixel & OBJ_IsOpaque) || !(WindowMask[x] & 0x10)) return;
        const u32 priority = (pixel >> 16) & 3;
        SpritePriorityPixels[priority][SpritePriorityCount[priority]++] = x;
    };
#if defined(__ARM_NEON) && __BYTE_ORDER__ == __ORDER_LITTLE_ENDIAN__
    if (GPU.BatchSpritePriorities)
    {
        const auto offsets = vcreate_u8(0x0706050403020100ULL);
        for (u32 x = 0; x < 256; x += 8)
        {
            // Byte two contains the OBJ priority in bits 0-1 and opacity in bit 2.
            const auto flags = vld4_u8(reinterpret_cast<const u8*>(OBJLine + x)).val[2];
            const auto allowed = vshr_n_u8(vld1_u8(WindowMask + x), 2);
            const auto visible = vand_u8(vand_u8(flags, allowed), vdup_n_u8(4));
            if (!vget_lane_u64(vreinterpret_u64_u8(visible), 0)) continue;
            const auto keys = vorr_u8(visible, vand_u8(flags, vdup_n_u8(3)));
            const auto equal = vceq_u8(keys, vdup_lane_u8(keys, 0));
            if (vget_lane_u64(vreinterpret_u64_u8(equal), 0) == ~u64(0))
            {
                const u32 priority = vget_lane_u8(keys, 0) & 3;
                auto& count = SpritePriorityCount[priority];
                vst1_u8(SpritePriorityPixels[priority] + count, vadd_u8(offsets, vdup_n_u8(x)));
                count += 8;
            }
            else
                for (u32 i = x; i < x + 8; ++i) indexPixel(i);
        }
        return;
    }
#endif
    for (u32 x = 0; x < 256; ++x) indexPixel(x);
}

void SoftRenderer2D::InterleaveSprites(u32 prio)
{
    u32 attrmask = (prio << 16) | OBJ_IsOpaque;
    u16* pal = (u16*)&GPU.Palette[GPU2D.Num ? 0x600 : 0x200];
    u16* extpal = GPU2D.GetOBJExtPal();

    if (SpritePriorityIndex)
    {
        for (u32 n = 0; n < SpritePriorityCount[prio]; ++n)
        {
            const u32 i = SpritePriorityPixels[prio][n];
            const u32 pixel = OBJLine[i];
            const u16 color = (pixel & OBJ_DirectColor) ? (pixel & 0x7FFF) :
                (pixel & OBJ_StandardPal) ? pal[pixel & 0xFF] : extpal[pixel & 0xFFF];
            DrawPixel(&BGOBJLine[i], color, pixel & 0xFF000000);
        }
        return;
    }

    for (u32 i = 0; i < 256; i++)
    {
        if ((OBJLine[i] & OBJ_OpaPrioMask) != attrmask)
            continue;
        if (!(WindowMask[i] & 0x10))
            continue;

        u16 color;
        u32 pixel = OBJLine[i];

        if (pixel & OBJ_DirectColor)
            color = pixel & 0x7FFF;
        else if (pixel & OBJ_StandardPal)
            color = pal[pixel & 0xFF];
        else
            color = extpal[pixel & 0xFFF];

        DrawPixel(&BGOBJLine[i], color, pixel & 0xFF000000);
    }
}

#define DoDrawSprite(type, ...) \
    do \
    { \
        if (iswin) \
        { \
            DrawSprite_##type<true>(__VA_ARGS__); \
        } \
        else \
        { \
            DrawSprite_##type<false>(__VA_ARGS__); \
        } \
    } while (0)

void SoftRenderer2D::UpdateSpriteSetup()
{
    auto& cache = *SpriteSetup;
    if (cache.Valid && GPU.SpriteOAMWritesTracked &&
        cache.ObservedWriteEpoch == GPU.SpriteOAMWriteEpoch)
        return;
    const u8* bytes = GPU.OAM + (GPU2D.Num ? 0x400 : 0);
    cache.ObservedWriteEpoch = GPU.SpriteOAMWriteEpoch;
    if (cache.Valid && !std::memcmp(cache.OAM.data(), bytes, cache.OAM.size()))
        return;
    std::memcpy(cache.OAM.data(), bytes, cache.OAM.size());
    const u16* oam = reinterpret_cast<const u16*>(bytes);
    static constexpr u8 widths[16] =
        {8,16,8,8,16,32,8,8,32,32,16,8,64,64,32,8};
    static constexpr u8 heights[16] =
        {8,8,16,8,16,8,32,8,32,16,32,8,64,32,64,8};
    cache.Count = 0;
    for (unsigned num = 0; num < 128; ++num)
    {
        const u16 a0 = oam[num*4], a1 = oam[num*4+1];
        const unsigned type = (a0 >> 8) & 3;
        if (type == 2) continue;
        const unsigned size = (a0 >> 14) | ((a1 & 0xC000) >> 12);
        const unsigned width = widths[size], height = heights[size];
        const unsigned bw = width << (type == 3), bh = height << (type == 3);
        const s32 x = (a1 & 0x1FF) - ((a1 & 0x100) ? 512 : 0);
        if (x <= -static_cast<s32>(bw)) continue;
        cache.Sprites[cache.Count++] = {
            static_cast<u16>(num), a0, static_cast<s16>(x),
            static_cast<u8>(a0), static_cast<u8>(width), static_cast<u8>(height),
            static_cast<u8>(bw), static_cast<u8>(bh)};
    }
    if (SpriteRowIndex && cache.Count)
    {
        // Only membership is cached. OAM priority, mosaic adjustment, affine
        // coefficients and texels retain their original drawing phase.
        std::memset(cache.Rows.data(), 0, sizeof(cache.Rows));
        for (unsigned n = 0; n < cache.Count; ++n)
        {
            const auto& spr = cache.Sprites[n];
            const u32 bit = 1u << (n & 31);
            for (unsigned y = 0; y < spr.BoundHeight; ++y)
                cache.Rows[(spr.Y + y) & 255][n >> 5] |= bit;
        }
    }
    cache.Valid = true;
}

void SoftRenderer2D::DrawSprites(u32 line)
{
    // the OBJ buffers don't get updated at all if the 2D engine is disabled
    if (!GPU2D.Enabled)
    {
        StandardPaletteValid = StandardPaletteChecked = false;
    if (SpriteCache) SpriteCache->Invalidate();
        return;
    }

    if (GPU2D.Num == 0)
    {
        auto objDirty = GPU.VRAMDirty_AOBJ.DeriveState(GPU.VRAMMap_AOBJ, GPU);
        GPU.MakeVRAMFlat_AOBJCoherent(objDirty);
    }
    else
    {
        auto objDirty = GPU.VRAMDirty_BOBJ.DeriveState(GPU.VRAMMap_BOBJ, GPU);
        GPU.MakeVRAMFlat_BOBJCoherent(objDirty);
    }

    SpritePhaseCache::Entry* cacheEntry = nullptr;
    SpritePhaseCache::Key cacheKey;
    bool storeSpriteResult = false;
    if (SpriteCache)
    {
        // Stay at the original sprite phase. Coherency above always runs,
        // including when this cache hits. Capture/tracing use the full path.
        const bool eligible = line < 192 && GPU2D.OBJEnable &&
            !GPU.CaptureEnable && !(GPU.CaptureCnt & (1u << 31)) &&
            !NDS4MiSTer::Trace2DEnabled() && !NDS4MiSTer::CompositeLineEnabled();
        if (eligible)
        {
            // Full OAM includes every affine matrix. Compare effective bytes:
            // games commonly rewrite the same OAM contents each frame.
            if (!SpriteCache->OAMValid || !GPU.SpriteOAMWritesTracked ||
                SpriteCache->ObservedWriteEpoch != GPU.SpriteOAMWriteEpoch)
            {
                // A write generation is only a dirty hint, never evidence of
                // changed contents: redundant/rejected writes remain exact hits.
                if (!SpriteCache->OAMValid ||
                    std::memcmp(SpriteCache->OAM.data(), GPU.OAM+1024, 1024))
                {
                    std::memcpy(SpriteCache->OAM.data(), GPU.OAM+1024, 1024);
                    ++SpriteCache->OAMEpoch;
                    SpriteCache->OAMValid = true;
                }
                SpriteCache->ObservedWriteEpoch = GPU.SpriteOAMWriteEpoch;
            }
            cacheKey = {SpriteCache->OAMEpoch, GPU.BOBJCoherencyEpoch,
                        GPU2D.DispCnt, GPU2D.OBJMosaicLine};
            cacheEntry = &SpriteCache->Lines[line];
            storeSpriteResult = cacheEntry->Valid && cacheEntry->Input == cacheKey;
            if (storeSpriteResult && cacheEntry->OutputValid)
            {
                std::memcpy(OBJLine, cacheEntry->Line, sizeof(OBJLine));
                std::memcpy(OBJWindow, cacheEntry->Window, sizeof(OBJWindow));
                NumSprites = cacheEntry->Count;
                return;
            }
        }
        else SpriteCache->Invalidate();
    }

    NumSprites = 0;
    memset(OBJLine, 0, sizeof(OBJLine));
    memset(OBJWindow, 0, sizeof(OBJWindow));

    if (!GPU2D.OBJEnable)
        return;

    u16* oam = (u16*)&GPU.OAM[GPU2D.Num ? 0x400 : 0];

    const s32 spritewidth[16] =
    {
        8, 16, 8, 8,
        16, 32, 8, 8,
        32, 32, 16, 8,
        64, 64, 32, 8
    };
    const s32 spriteheight[16] =
    {
        8, 8, 16, 8,
        16, 8, 32, 8,
        32, 16, 32, 8,
        64, 32, 64, 8
    };

    if (SpriteSetup)
    {
        UpdateSpriteSetup();
        if (SpriteRowIndex)
        {
            const auto& row = SpriteSetup->Rows[line & 255];
            for (unsigned word = 0; word < (SpriteSetup->Count + 31) / 32; ++word)
            {
                u32 pending = row[word];
                while (pending)
                {
                    const unsigned n = word * 32 + __builtin_ctz(pending);
                    pending &= pending - 1;
                    const auto& spr = SpriteSetup->Sprites[n];
                    s32 ypos = (line - spr.Y) & 0xFF;
                    const bool iswin = ((spr.Attr0 >> 10) & 3) == 2;
                    if ((spr.Attr0 & (1 << 12)) && !iswin)
                    {
                        ypos = (GPU2D.OBJMosaicLine - spr.Y) & 0xFF;
                        if (ypos >= spr.BoundHeight) ypos = 0;
                    }
                    if (spr.Attr0 & (1 << 8))
                        DoDrawSprite(Rotscale, spr.Number, spr.BoundWidth, spr.BoundHeight,
                                     spr.Width, spr.Height, spr.X, ypos);
                    else
                        DoDrawSprite(Normal, spr.Number, spr.Width, spr.Height, spr.X, ypos);
                    ++NumSprites;
                }
            }
        }
        else for (unsigned n = 0; n < SpriteSetup->Count; ++n)
        {
            const auto& spr = SpriteSetup->Sprites[n];
            s32 ypos = (line - spr.Y) & 0xFF;
            if (ypos >= spr.BoundHeight) continue;
            const bool iswin = ((spr.Attr0 >> 10) & 3) == 2;
            if ((spr.Attr0 & (1 << 12)) && !iswin)
            {
                ypos = (GPU2D.OBJMosaicLine - spr.Y) & 0xFF;
                if (ypos >= spr.BoundHeight) ypos = 0;
            }
            if (spr.Attr0 & (1 << 8))
                DoDrawSprite(Rotscale, spr.Number, spr.BoundWidth, spr.BoundHeight,
                             spr.Width, spr.Height, spr.X, ypos);
            else
                DoDrawSprite(Normal, spr.Number, spr.Width, spr.Height, spr.X, ypos);
            ++NumSprites;
        }
    }
    else for (int sprnum = 0; sprnum < 128; sprnum++)
    {
        u16* attrib = &oam[sprnum*4];

        u16 sprtype = (attrib[0] >> 8) & 0x3;
        if (sprtype == 2) // disabled
            continue;

        bool iswin = (((attrib[0] >> 10) & 0x3) == 2);

        u32 sizeparam = (attrib[0] >> 14) | ((attrib[1] & 0xC000) >> 12);
        s32 width = spritewidth[sizeparam];
        s32 height = spriteheight[sizeparam];
        s32 boundwidth = width;
        s32 boundheight = height;

        if (sprtype == 3) // double-size rotscale sprite
        {
            boundwidth <<= 1;
            boundheight <<= 1;
        }

        // TODO checkme (128-tall sprite overflow thing)
        s32 ypos = attrib[0] & 0xFF;
        if (((line - ypos) & 0xFF) >= boundheight)
            continue;

        s32 xpos = (s32)(attrib[1] << 23) >> 23;
        if (xpos <= -boundwidth)
            continue;

        if ((attrib[0] & (1<<12)) && (!iswin))
        {
            // adjust Y position for sprite mosaic
            // (sprite mosaic does not apply to OBJ-window sprites)
            // a ypos greater than the sprite height means we underflowed, due to OBJMosaicLine being
            // latched before the sprite's top, so we clamp it to 0
            ypos = (GPU2D.OBJMosaicLine - ypos) & 0xFF;
            if (ypos >= boundheight) ypos = 0;
        }
        else
            ypos = (line - ypos) & 0xFF;

        if (sprtype & 1)
            DoDrawSprite(Rotscale, sprnum, boundwidth, boundheight, width, height, xpos, ypos);
        else
            DoDrawSprite(Normal, sprnum, width, height, xpos, ypos);

        NumSprites++;
    }
    if (cacheEntry)
    {
        cacheEntry->Input = cacheKey;
        // A changed key is cheap to remember. Store pixels only once that
        // exact key repeats, avoiding 1,280 bytes of write traffic per miss
        // in scenes whose sprite inputs change every frame.
        cacheEntry->OutputValid = storeSpriteResult;
        if (storeSpriteResult)
        {
            std::memcpy(cacheEntry->Line, OBJLine, sizeof(OBJLine));
            std::memcpy(cacheEntry->Window, OBJWindow, sizeof(OBJWindow));
            cacheEntry->Count = NumSprites;
        }
        cacheEntry->Valid = true;
    }
}

template<bool window>
void SoftRenderer2D::DrawSpritePixel(int color, u32 pixelattr, s32 xpos)
{
    if (window)
    {
        if (color != -1)
            OBJWindow[xpos] = 1;
    }
    else
    {
        u32 oldpixel = OBJLine[xpos];
        bool oldisopaque = !!(oldpixel & OBJ_IsOpaque);
        bool newisopaque = (color != -1);
        bool priocheck = (pixelattr & OBJ_BGPrioMask) < (oldpixel & OBJ_BGPrioMask);

        if (newisopaque && (!oldisopaque || priocheck))
        {
            OBJLine[xpos] = color | pixelattr;
        }
        else if (!newisopaque && !oldisopaque)
        {
            OBJLine[xpos] &= ~(OBJ_Mosaic | OBJ_BGPrioMask);
            OBJLine[xpos] |= (pixelattr & (OBJ_IsSprite | OBJ_Mosaic | OBJ_BGPrioMask));
        }
    }
}

// Complete tile rows do not cross the OBJ VRAM wrap boundary. Decode eight
// neighboring palette indices once and apply the original priority/mosaic rules.
template<bool window>
void SoftRenderer2D::DrawSpritePixelBatch8(
    const u8* src, bool fourBit, bool flip, u32 pixelattr, s32 xpos)
{
#if defined(__ARM_NEON)
    uint8x8_t colors;
    if (fourBit)
    {
        u32 packed;
        std::memcpy(&packed, src, sizeof(packed));
        if constexpr (!window)
        {
            if (!packed && !GPU2D.Num && GPU2D.Opaque3DSeedEnabled())
            {
                // A transparent OBJ changes priority and mosaic only where
                // the destination is also transparent. Preserve all other bits.
                const auto mask = vdupq_n_u32(OBJ_Mosaic | OBJ_BGPrioMask);
                const auto incoming = vdupq_n_u32(pixelattr & (OBJ_IsSprite | OBJ_Mosaic | OBJ_BGPrioMask));
                for (unsigned i = 0; i < 8; i += 4)
                {
                    auto* destination = OBJLine + xpos + i;
                    const auto old = vld1q_u32(destination);
                    const auto occupied = vtstq_u32(old, vdupq_n_u32(OBJ_IsOpaque));
                    const auto empty = vorrq_u32(vbicq_u32(old, mask), incoming);
                    vst1q_u32(destination, vbslq_u32(occupied, old, empty));
                }
                return;
            }
        }
        const auto bytes = vcreate_u8(packed);
        colors = vzip_u8(vand_u8(bytes, vdup_n_u8(15)),
                         vshr_n_u8(bytes, 4)).val[0];
    }
    else colors = vld1_u8(src);
    if (flip) colors = vrev64_u8(colors);
    if constexpr (window)
    {
        const auto present = vand_u8(vmvn_u8(vceq_u8(colors, vdup_n_u8(0))),
                                    vdup_n_u8(1));
        vst1_u8(OBJWindow+xpos, vorr_u8(vld1_u8(OBJWindow+xpos), present));
    }
    else
    {
        const auto wide = vmovl_u8(colors);
        const auto attr = vdupq_n_u32(pixelattr);
        const auto zero = vdupq_n_u32(0);
        const auto priority = vdupq_n_u32(OBJ_BGPrioMask);
        const auto attrPriority = vdupq_n_u32(pixelattr & OBJ_BGPrioMask);
        const auto attrTransparent = vdupq_n_u32(
            pixelattr & (OBJ_IsSprite | OBJ_Mosaic | OBJ_BGPrioMask));
        auto draw = [&](uint32x4_t color, u32* dst) {
            const auto old = vld1q_u32(dst);
            const auto oldTransparent = vceqq_u32(
                vandq_u32(old, vdupq_n_u32(OBJ_IsOpaque)), zero);
            const auto newTransparent = vceqq_u32(color, zero);
            const auto replace = vandq_u32(vmvnq_u32(newTransparent),
                vorrq_u32(oldTransparent,
                          vcltq_u32(attrPriority, vandq_u32(old, priority))));
            const auto empty = vandq_u32(oldTransparent, newTransparent);
            const auto transparent = vorrq_u32(
                vbicq_u32(old, vdupq_n_u32(OBJ_Mosaic | OBJ_BGPrioMask)),
                attrTransparent);
            const auto opaque = vbslq_u32(replace, vorrq_u32(color, attr), old);
            vst1q_u32(dst, vbslq_u32(empty, transparent, opaque));
        };
        draw(vmovl_u16(vget_low_u16(wide)), OBJLine+xpos);
        draw(vmovl_u16(vget_high_u16(wide)), OBJLine+xpos+4);
    }
#else
    for (unsigned x=0; x<8; ++x)
    {
        const unsigned offset = flip ? 7-x : x;
        const unsigned color = fourBit ?
            ((src[offset/2] >> ((offset&1)*4)) & 15) : src[offset];
        DrawSpritePixel<window>(color ? static_cast<int>(color) : -1,
                                pixelattr, xpos+x);
    }
#endif
}

template<bool window>
void SoftRenderer2D::DrawSprite_Rotscale(u32 num, u32 boundwidth, u32 boundheight, u32 width, u32 height, s32 xpos, s32 ypos)
{
    u16* oam = (u16*)&GPU.OAM[GPU2D.Num ? 0x400 : 0];
    u16* attrib = &oam[num * 4];
    u16* rotparams = &oam[(((attrib[1] >> 9) & 0x1F) * 16) + 3];

    u32 pixelattr = ((attrib[2] & 0x0C00) << 6) | OBJ_IsSprite | OBJ_IsOpaque;
    u32 tilenum = attrib[2] & 0x03FF;
    u32 spritemode = window ? 0 : ((attrib[0] >> 10) & 0x3);

    u32 ytilefactor;

    u8* objvram;
    u32 objvrammask;
    GPU2D.GetOBJVRAM(objvram, objvrammask);

    s32 centerX = boundwidth >> 1;
    s32 centerY = boundheight >> 1;

    if ((attrib[0] & (1<<12)) && !window)
    {
        // apply Y mosaic
        pixelattr |= OBJ_Mosaic;
    }

    u32 xoff;
    if (xpos >= 0)
    {
        xoff = 0;
        if ((xpos+boundwidth) > 256)
            boundwidth = 256-xpos;
    }
    else
    {
        xoff = -xpos;
        xpos = 0;
    }

    s16 rotA = (s16)rotparams[0];
    s16 rotB = (s16)rotparams[4];
    s16 rotC = (s16)rotparams[8];
    s16 rotD = (s16)rotparams[12];

    s32 rotX = ((xoff-centerX) * rotA) + ((ypos-centerY) * rotB) + (width << 7);
    s32 rotY = ((xoff-centerX) * rotC) + ((ypos-centerY) * rotD) + (height << 7);

    width <<= 8;
    height <<= 8;

    u16 color = 0; // transparent in all cases

    if (spritemode == 3)
    {
        u32 alpha = attrib[2] >> 12;
        if (!alpha) return;
        alpha++;

        pixelattr |= (0xC0000000 | (alpha << 24));

        u32 pixelsaddr;
        if (GPU2D.DispCnt & 0x40)
        {
            if (GPU2D.DispCnt & 0x20)
            {
                // 'reserved'
                // draws nothing

                return;
            }
            else
            {
                pixelsaddr = tilenum << (7 + ((GPU2D.DispCnt >> 22) & 0x1));
                ytilefactor = ((width >> 8) * 2);
            }
        }
        else
        {
            if (GPU2D.DispCnt & 0x20)
            {
                pixelsaddr = ((tilenum & 0x01F) << 4) + ((tilenum & 0x3E0) << 7);
                ytilefactor = (256 * 2);
            }
            else
            {
                pixelsaddr = ((tilenum & 0x00F) << 4) + ((tilenum & 0x3F0) << 7);
                ytilefactor = (128 * 2);
            }
        }

        for (; xoff < boundwidth;)
        {
            if ((u32)rotX < width && (u32)rotY < height)
            {
                color = *(u16*)&objvram[(pixelsaddr + ((rotY >> 8) * ytilefactor) + ((rotX >> 8) << 1)) & objvrammask];

                DrawSpritePixel<window>((color&0x8000) ? color : -1, pixelattr, xpos);
            }

            rotX += rotA;
            rotY += rotC;
            xoff++;
            xpos++;
        }
    }
    else
    {
        u32 pixelsaddr = tilenum;
        if (GPU2D.DispCnt & (1<<4))
        {
            pixelsaddr <<= ((GPU2D.DispCnt >> 20) & 0x3);
            ytilefactor = (width >> 11) << ((attrib[0] & 0x2000) ? 1:0);
        }
        else
        {
            ytilefactor = 0x20;
        }

        if (spritemode == 1) pixelattr |= 0x80000000;
        else                 pixelattr |= 0x10000000;

        ytilefactor <<= 5;
        pixelsaddr <<= 5;

        if (attrib[0] & (1<<13))
        {
            // 256-color

            if (!window)
            {
                if (!(GPU2D.DispCnt & (1<<31)))
                    pixelattr |= OBJ_StandardPal;
                else
                    pixelattr |= ((attrib[2] & 0xF000) >> 4);
            }

            for (; xoff < boundwidth;)
            {
                if ((u32)rotX < width && (u32)rotY < height)
                {
                    color = objvram[(pixelsaddr + ((rotY>>11)*ytilefactor) + ((rotY&0x700)>>5) + ((rotX>>11)*64) + ((rotX&0x700)>>8)) & objvrammask];

                    DrawSpritePixel<window>(color ? color : -1, pixelattr, xpos);
                }

                rotX += rotA;
                rotY += rotC;
                xoff++;
                xpos++;
            }
        }
        else
        {
            // 16-color
            if (!window)
            {
                pixelattr |= OBJ_StandardPal;
                pixelattr |= ((attrib[2] & 0xF000) >> 8);
            }

            for (; xoff < boundwidth;)
            {
                if ((u32)rotX < width && (u32)rotY < height)
                {
                    color = objvram[(pixelsaddr + ((rotY>>11)*ytilefactor) + ((rotY&0x700)>>6) + ((rotX>>11)*32) + ((rotX&0x700)>>9)) & objvrammask];
                    if (rotX & 0x100)
                        color >>= 4;
                    else
                        color &= 0x0F;

                    DrawSpritePixel<window>(color ? color : -1, pixelattr, xpos);
                }

                rotX += rotA;
                rotY += rotC;
                xoff++;
                xpos++;
            }
        }
    }
}

template<bool window>
void SoftRenderer2D::DrawSprite_Normal(u32 num, u32 width, u32 height, s32 xpos, s32 ypos)
{
    u16* oam = (u16*)&GPU.OAM[GPU2D.Num ? 0x400 : 0];
    u16* attrib = &oam[num * 4];

    u32 pixelattr = ((attrib[2] & 0x0C00) << 6) | OBJ_IsSprite | OBJ_IsOpaque;
    u32 tilenum = attrib[2] & 0x03FF;
    u32 spritemode = window ? 0 : ((attrib[0] >> 10) & 0x3);

    u32 wmask = width - 8; // really ((width - 1) & ~0x7)

    if ((attrib[0] & (1<<12)) && !window)
    {
        // apply Y mosaic
        pixelattr |= OBJ_Mosaic;
    }

    u8* objvram;
    u32 objvrammask;
    GPU2D.GetOBJVRAM(objvram, objvrammask);

    // yflip
    if (attrib[1] & (1<<13))
        ypos = height-1 - ypos;

    u32 xoff;
    u32 xend = width;
    if (xpos >= 0)
    {
        xoff = 0;
        if ((xpos+xend) > 256)
            xend = 256-xpos;
    }
    else
    {
        xoff = -xpos;
        xpos = 0;
    }

    u16 color = 0; // transparent in all cases

    if (spritemode == 3)
    {
        // bitmap sprite

        u32 alpha = attrib[2] >> 12;
        if (!alpha) return;
        alpha++;

        pixelattr |= (0xC0000000 | (alpha << 24));

        u32 pixelsaddr = tilenum;
        if (GPU2D.DispCnt & 0x40)
        {
            if (GPU2D.DispCnt & 0x20)
            {
                // 'reserved'
                // draws nothing

                return;
            }
            else
            {
                pixelsaddr <<= (7 + ((GPU2D.DispCnt >> 22) & 0x1));
                pixelsaddr += (ypos * width * 2);
            }
        }
        else
        {
            if (GPU2D.DispCnt & 0x20)
            {
                pixelsaddr = ((tilenum & 0x01F) << 4) + ((tilenum & 0x3E0) << 7);
                pixelsaddr += (ypos * 256 * 2);
            }
            else
            {
                pixelsaddr = ((tilenum & 0x00F) << 4) + ((tilenum & 0x3F0) << 7);
                pixelsaddr += (ypos * 128 * 2);
            }
        }

        s32 pixelstride;

        if (attrib[1] & (1<<12)) // xflip
        {
            pixelsaddr += ((width-1) << 1);
            pixelsaddr -= (xoff << 1);
            pixelstride = -2;
        }
        else
        {
            pixelsaddr += (xoff << 1);
            pixelstride = 2;
        }

        for (; xoff < xend;)
        {
            color = *(u16*)&objvram[pixelsaddr & objvrammask];

            pixelsaddr += pixelstride;

            DrawSpritePixel<window>((color&0x8000) ? color : -1, pixelattr, xpos);

            xoff++;
            xpos++;
        }
    }
    else
    {
        u32 pixelsaddr = tilenum;
        if (GPU2D.DispCnt & (1<<4))
        {
            pixelsaddr <<= ((GPU2D.DispCnt >> 20) & 0x3);
            pixelsaddr += ((ypos >> 3) * (width >> 3)) << ((attrib[0] & 0x2000) ? 1:0);
        }
        else
        {
            pixelsaddr += ((ypos >> 3) * 0x20);
        }

        if (spritemode == 1) pixelattr |= 0x80000000;
        else                 pixelattr |= 0x10000000;

        if (attrib[0] & (1<<13))
        {
            // 256-color
            pixelsaddr <<= 5;
            pixelsaddr += ((ypos & 0x7) << 3);
            s32 pixelstride;

            if (!window)
            {
                if (!(GPU2D.DispCnt & (1<<31)))
                    pixelattr |= OBJ_StandardPal;
                else
                    pixelattr |= ((attrib[2] & 0xF000) >> 4);
            }

            if (attrib[1] & (1<<12)) // xflip
            {
                pixelsaddr += (((width-1) & wmask) << 3);
                pixelsaddr += ((width-1) & 0x7);
                pixelsaddr -= ((xoff & wmask) << 3);
                pixelsaddr -= (xoff & 0x7);
                pixelstride = -1;
            }
            else
            {
                pixelsaddr += ((xoff & wmask) << 3);
                pixelsaddr += (xoff & 0x7);
                pixelstride = 1;
            }

            for (; xoff < xend;)
            {
                if (SpriteBatch && !(xoff & 7) && xend-xoff >= 8)
                {
                    const bool flip = pixelstride < 0;
                    const auto address = (pixelsaddr - (flip ? 7 : 0)) & objvrammask;
                    DrawSpritePixelBatch8<window>(objvram+address, false, flip,
                                                  pixelattr, xpos);
                    pixelsaddr += 64 * pixelstride;
                    xoff += 8; xpos += 8;
                    continue;
                }
                color = objvram[pixelsaddr & objvrammask];

                pixelsaddr += pixelstride;

                DrawSpritePixel<window>(color ? color : -1, pixelattr, xpos);

                xoff++;
                xpos++;
                if (!(xoff & 0x7)) pixelsaddr += (56 * pixelstride);
            }
        }
        else
        {
            // 16-color
            pixelsaddr <<= 5;
            pixelsaddr += ((ypos & 0x7) << 2);
            s32 pixelstride;

            if (!window)
            {
                pixelattr |= OBJ_StandardPal;
                pixelattr |= ((attrib[2] & 0xF000) >> 8);
            }

            // TODO: optimize VRAM access!!
            // TODO: do xflip better? the 'two pixels per byte' thing makes it a bit shitty

            if (attrib[1] & (1<<12)) // xflip
            {
                pixelsaddr += (((width-1) & wmask) << 2);
                pixelsaddr += (((width-1) & 0x7) >> 1);
                pixelsaddr -= ((xoff & wmask) << 2);
                pixelsaddr -= ((xoff & 0x7) >> 1);
                pixelstride = -1;
            }
            else
            {
                pixelsaddr += ((xoff & wmask) << 2);
                pixelsaddr += ((xoff & 0x7) >> 1);
                pixelstride = 1;
            }

            for (; xoff < xend;)
            {
                if (SpriteBatch && !(xoff & 7) && xend-xoff >= 8)
                {
                    const bool flip = pixelstride < 0;
                    const auto address = (pixelsaddr - (flip ? 3 : 0)) & objvrammask;
                    DrawSpritePixelBatch8<window>(objvram+address, true, flip,
                                                  pixelattr, xpos);
                    pixelsaddr += 32 * pixelstride;
                    xoff += 8; xpos += 8;
                    continue;
                }
                if (attrib[1] & (1<<12))
                {
                    if (xoff & 0x1) { color = objvram[pixelsaddr & objvrammask] & 0x0F; pixelsaddr--; }
                    else              color = objvram[pixelsaddr & objvrammask] >> 4;
                }
                else
                {
                    if (xoff & 0x1) { color = objvram[pixelsaddr & objvrammask] >> 4; pixelsaddr++; }
                    else              color = objvram[pixelsaddr & objvrammask] & 0x0F;
                }

                DrawSpritePixel<window>(color ? color : -1, pixelattr, xpos);

                xoff++;
                xpos++;
                if (!(xoff & 0x7)) pixelsaddr += ((attrib[1] & 0x1000) ? -28 : 28);
            }
        }
    }
}

}
