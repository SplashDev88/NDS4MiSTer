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

#pragma once

#include "GPU2D.h"
#include <cstring>

namespace melonDS
{
class SoftRenderer;

class SoftRenderer2D : public Renderer2D
{
public:
    SoftRenderer2D(melonDS::GPU2D& gpu2D, SoftRenderer& parent);
    ~SoftRenderer2D() override;
    bool Init() override { return true; }
    void Reset() override;

    void DrawScanline(u32 line) override;
    void DrawSprites(u32 line) override;
    void PrepareScanline();
    void AdvanceLineCacheState();
    void VBlank() override {}
    void VBlankEnd() override {};
    void GetOBJBufferHashes(u64& lineHash, u64& windowHash) const;

private:
    // The paired output cache compares these buffers before X mosaic changes
    // them, after sprite preparation and any parallel worker have completed.
    friend class SoftRenderer;
    // Each bit tracks one 512-byte extended palette in this engine.
    struct PaletteExpansion
    {
        std::array<std::array<u32, 256>, 64> Colors;
        u64 ValidPalettes = 0;
    };
    std::unique_ptr<PaletteExpansion> ExtendedPalette;
    // For mode 5, reuse only the tiled backgrounds below BG0. Sprite
    // priority, the incoming 3D image and final colors remain live.
    struct TiledBackgroundRows
    {
        struct Key
        {
            u32 Display, Backdrop;
            s32 X2, Y2, X3, Y3;
            u16 Text, Bg2, Bg3, X1, Y1, Pad;
        };
        static_assert(sizeof(Key) == 36);
        struct Row
        {
            Key State;
            alignas(16) u32 Layers[512];
        };
        Row Rows[192] {};
        struct BaseRow
        {
            u64 Ready = 0, Epoch = 0;
            u32 Display, Control, Y;
            alignas(16) u32 Pixels[512];
        };
        BaseRow Base[192] {};
        u64 BaseEpoch = 1;
        u64 BaseReaders[512 * 1024 / 64] {};
        // Map entries and 8bpp tile rows cannot straddle a 64-byte unit.
        // Retired readers may force an extra miss, never a false hit.
        u32 Readers[512 * 1024 / 64][6] {};
        u32 Valid[6] {}, Seen[6] {};
        void Reset()
        {
            std::memset(Valid, 0, sizeof(Valid));
            std::memset(Seen, 0, sizeof(Seen));
            ++BaseEpoch;
        }
        void Track(u32 y, u32 map, u32 tile)
        {
            const u32 mask = 1u << (y & 31);
            Readers[map >> 6][y >> 5] |= mask;
            Readers[tile >> 6][y >> 5] |= mask;
        }
        void BeforePage(melonDS::GPU& gpu, u32 address);
    };
    std::unique_ptr<TiledBackgroundRows> TiledRows;
    bool DrawTiledBackgroundRows(u32 line);
    bool DrawScrollingBase(u32 line);


    // Metroid Prime Pinball builds its tables from two extended-color text layers.
    struct TableRenderCache : PaletteExpansion
    {
        // Below BG1 and all objects, BG2 starts with only the backdrop.

        struct BaseRow
        {
            u64 Epoch = 0;
            u32 Display = 0, Backdrop = 0;
            u16 Control = 0, X = 0, Y = 0;
            u8 Window[256];
            u32 Layers[512];
        };
        std::array<BaseRow, 192> Rows {};
        u64 BackgroundEpoch = 1;

        struct ForegroundRow
        {
            u64 Epoch = 0;
            u32 Display = 0;
            u16 Control = 0, X = 0, Y = 0;
            u8 Window[256], Coverage[32];
            u32 Pixels[256];
        };
        std::array<ForegroundRow, 192> Foreground {};

        void BackgroundWrites(bool tilesChanged, u64 paletteMask)
        {
            ValidPalettes &= ~paletteMask;
            if (tilesChanged || paletteMask) ++BackgroundEpoch;
        }
        void Invalidate() { ValidPalettes = 0; ++BackgroundEpoch; }
    };
    std::unique_ptr<TableRenderCache> TableCache;
    void DrawBaseTextRow(u32 line);
    void DrawForegroundTextRow(u32 line);
    const u32* GetTextPalette(u32 slot, u32 palette);
    SoftRenderer& Parent;

    // Experimental, opt-in B-only cache of the pre-mosaic sprite result.
    struct SpritePhaseCache
    {
        struct Key
        {
            u64 OAMEpoch = 0, VRAMEpoch = 0;
            u32 DispCnt = 0, MosaicLine = 0;
            bool operator==(const Key& other) const
            {
                return OAMEpoch == other.OAMEpoch && VRAMEpoch == other.VRAMEpoch &&
                    DispCnt == other.DispCnt && MosaicLine == other.MosaicLine;
            }
        };
        struct Entry
        {
            Key Input;
            alignas(8) u32 Line[256];
            u8 Window[256];
            u32 Count = 0;
            bool Valid = false, OutputValid = false;
        };
        std::array<Entry,192> Lines;
        std::array<u8,1024> OAM {};
        u64 OAMEpoch = 0, ObservedWriteEpoch = 0;
        bool OAMValid = false;
        void Invalidate()
        {
            for (auto& entry : Lines) entry.Valid = false;
            OAMValid = false;
        }
    };
    std::unique_ptr<SpritePhaseCache> SpriteCache;

    // OAM-only setup: pixel data, palettes, mosaic phase, and affine matrices
    // are still read at the original sprite phase. Preserve OAM priority order.
    struct SpriteSetupCache
    {
        struct Entry
        {
            u16 Number, Attr0;
            s16 X;
            u8 Y, Width, Height, BoundWidth, BoundHeight;
        };
        std::array<Entry, 128> Sprites;
        std::array<u8, 1024> OAM {};
        u64 ObservedWriteEpoch = 0;
        unsigned Count = 0;
        bool Valid = false;
        std::array<std::array<u32, 4>, 256> Rows;
    };
    std::unique_ptr<SpriteSetupCache> SpriteSetup;
    void UpdateSpriteSetup();
    bool SpriteBatch = true;
    bool SpriteRowIndex = true;
    bool SpritePriorityIndex = true;
    bool AffineTileCache = true;
    bool AffinePackedRows = false;
    bool StandardPaletteCache = true;
    int ZeroBrightness = -1; // -1: cartridge policy; 0/1: diagnostic override
#ifdef NDS4MISTER_ZERO_BRIGHTNESS_TEST
    u64 ZeroBrightnessHits = 0;
#endif
    int Opaque3DSeed = -1; // -1: cartridge policy; 0/1: diagnostic override
#ifdef NDS4MISTER_OPAQUE3D_SEED_TEST
    u64 Opaque3DSeedHits = 0;
#endif
    bool SeedOpaque3DLine(u32* directOutput = nullptr);
    void DrawAboveOpaque3D(u32 line);
    bool OmitSolidBackgroundUnderlay = false;
    bool StandardPaletteValid = false, StandardPaletteChecked = false;
    const u64* StandardPaletteRevision = nullptr;
    u64 CachedStandardPaletteRevision = 0;
    alignas(16) u16 StandardPaletteRaw[256] {};
    alignas(16) u32 StandardPaletteColors[256] {};
    const u32* GetStandardBGColors(const u16* palette);
    template<bool cached> static void DrawPalettePixel(u32* dst, u32 color, u32 flag);
    u8 SpritePriorityPixels[4][256];
    u16 SpritePriorityCount[4] {};
    void IndexSpritePriorities();
    template<bool window> void DrawSpritePixelBatch8(
        const u8* src, bool fourBit, bool flip, u32 pixelattr, s32 xpos);



    enum
    {
        OBJ_StandardPal = (1<<12),
        OBJ_DirectColor = (1<<15),
        OBJ_BGPrioMask = (0x3<<16),
        OBJ_IsOpaque = (1<<18),
        OBJ_OpaPrioMask = (OBJ_BGPrioMask | OBJ_IsOpaque),
        OBJ_IsSprite = (1<<19),
        OBJ_Mosaic = (1<<20),
    };

    alignas(8) u32 BGOBJLine[256*2];

    alignas(8) u8 WindowMask[256];
    struct WindowRow
    {
        u8 Key[12];
        u8 End0, End1;
        bool Valid = false;
        alignas(8) u8 Objects[256];
    } LastWindow;
    void PrepareWindowMask();

    alignas(8) u32 OBJLine[256];
    alignas(8) u8 OBJWindow[256];

    u32 NumSprites;

    u8* CurBGXMosaicTable;
    array2d<u8, 16, 256> MosaicTable = []() constexpr
    {
        array2d<u8, 16, 256> table {};
        // initialize mosaic table
        for (int m = 0; m < 16; m++)
        {
            for (int x = 0; x < 256; x++)
            {
                int offset = x % (m+1);
                table[m][x] = offset;
            }
        }

        return table;
    }();

    void CompositeQuestLayerLine(u32* dst) const;
    u32 ColorComposite(int i, u32 val1, u32 val2) const;

    struct KartMapFrame {
        struct Transform { s32 x, y; s16 a, b, c, d; } bg[2];
        u32 display = 0;
        u16 control = 0;
        u16 next = 0;
    } KartMap {};
    template<bool direct = false> bool DrawKartLayers(u32* out = nullptr);
    template<u32 bgmode> void DrawScanlineBGMode(u32 line);
    void DrawScanlineBGMode6(u32 line);
    void DrawScanlineBGMode7(u32 line);
    void DrawScanline_BGOBJ(u32 line, u32* dst);

    static void DrawPixel(u32* dst, u16 color, u32 flag);

    void DrawBG_3D();
    template<bool mosaic> void DrawBG_Text(u32 line, u32 bgnum);
    template<bool mosaic, bool cached, bool track = false> void DrawBG_TextImpl(u32 line, u32 bgnum);
    template<bool mosaic> void DrawBG_Affine(u32 line, u32 bgnum);
    template<bool mosaic> void DrawBG_Extended(u32 line, u32 bgnum);
    template<bool mosaic, bool cached, bool track = false> void DrawBG_ExtendedImpl(u32 line, u32 bgnum);
    template<bool mosaic> void DrawBG_Large(u32 line);

    void ApplySpriteMosaicX();
    void InterleaveSprites(u32 prio);
    template<bool window> void DrawSpritePixel(int color, u32 pixelattr, s32 xpos);
    template<bool window> void DrawSprite_Rotscale(u32 num, u32 boundwidth, u32 boundheight, u32 width, u32 height, s32 xpos, s32 ypos);
    template<bool window> void DrawSprite_Normal(u32 num, u32 width, u32 height, s32 xpos, s32 ypos);
};

}
