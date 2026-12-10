#ifndef GPU3D_TEXCACHE
#define GPU3D_TEXCACHE

#include "types.h"
#include "GPU.h"
#include "NDS4MiSTer_TextureRangeHash.h"

#include <assert.h>
#include <unordered_map>
#include <vector>

#define XXH_STATIC_LINKING_ONLY
#include "xxhash/xxhash.h"

namespace melonDS
{

inline u32 TextureWidth(u32 texparam)
{
    return 8 << ((texparam >> 20) & 0x7);
}

inline u32 TextureHeight(u32 texparam)
{
    return 8 << ((texparam >> 23) & 0x7);
}

enum
{
    outputFmt_RGB6A5,
    outputFmt_RGBA8,
    outputFmt_BGRA8
};

// Palette-indexed 4bpp textures account for almost all of the measured
// texture-miss decode time in the MiSTer software renderer.  Keep the packed
// word expansion separate from palette conversion so the miss path can
// convert its sixteen RGB555 entries once, then reuse the compact RGB6A5
// table for every texel in the texture.
template <int colorBits>
[[gnu::always_inline, gnu::hot]] inline void
NDS4MiSTerDecodeNColorWordRGB6A5(
    u16 packed, const u32* expandedPalette, u32* output) noexcept
{
    static_assert(colorBits > 0 && colorBits <= 8);
    constexpr u32 mask = (1u << colorBits) - 1u;
    constexpr int pixels = 16 / colorBits;
    for (int i = 0; i < pixels; ++i)
    {
        output[i] = expandedPalette[packed & mask];
        packed >>= colorBits;
    }
}

template <int outputFmt>
void ConvertBitmapTexture(u32 width, u32 height, u32* output, u32 addr, GPU& gpu);
struct CompressedPaletteBounds
{
    u32 Begin = 0x10000, End = 0;
    void Include(u16 auxiliary)
    {
        const u32 offset = (auxiliary & 0x3FFF) * 4;
        Begin = std::min(Begin, offset);
        // Include all four colors read by the decoder, including modes that
        // replace some of them with interpolation or transparency.
        End = std::max(End, offset + 8);
    }
};
template <int outputFmt, bool TrackPaletteBounds = false>
void ConvertCompressedTexture(u32 width, u32 height, u32* output, u32 addr, u32 addrAux, u32 palAddr, GPU& gpu,
                              CompressedPaletteBounds* bounds = nullptr);
template <int outputFmt, int X, int Y>
void ConvertAXIYTexture(u32 width, u32 height, u32* output, u32 addr, u32 palAddr, GPU& gpu);
template <int outputFmt, int colorBits>
void ConvertNColorsTexture(u32 width, u32 height, u32* output, u32 addr, u32 palAddr, bool color0Transparent, GPU& gpu);

// Cortex-A9 crossover: <=256 texels retain the cheaper legacy decoder.
inline constexpr u32 NDS4MiSTerNColor8PaletteMinTexels = 512;
void NDS4MiSTerConvertNColors8TextureRGB6A5(
    u32 width, u32 height, u32* output, u32 addr, u32 palAddr,
    bool color0Transparent, GPU& gpu);

void NDS4MiSTerConvertNColors4TextureRGB6A5(
    u32 texParam, u32* output, u32 palAddr, GPU& gpu);

bool TextureHistoryRangeDiffers(const u8* left, const u8* right, u32 size) noexcept;

template <typename TexLoaderT, typename TexHandleT>
class Texcache
{
public:
    // Optional extra decoded storage retained with each 16x16 texture layer.
    size_t Extra16x16HistoryBytes = 0;
    Texcache(melonDS::GPU& gpu, const TexLoaderT& texloader)
        : GPU(gpu), TexLoader(texloader) // probably better if this would be a move constructor???
    {}

    TexLoaderT& Loader() noexcept { return TexLoader; }

    bool ValidateBytes = false;
    bool RangeHashReuseEnabled = false;
    bool CompressedPaletteRangeEnabled = false;
    bool NColor8PaletteExpansionEnabled = false;
    bool ContentIdentityEnabled = false;
    u64 ContentHistoryHits = 0, ContentHistoryMisses = 0;

    u64 MaskedHash(u8* vram, u32 vramSize, u32 addr, u32 size)
    {
        u64 hash = 0;

        while (size > 0)
        {
            u32 pieceSize;
            if (addr + size > vramSize)
                // wraps around, only do the part inside
                pieceSize = vramSize - addr;
            else
                // fits completely inside
                pieceSize = size;

            hash = XXH64(&vram[addr], pieceSize, hash);

            addr += pieceSize;
            addr &= (vramSize - 1);
            assert(size >= pieceSize);
            size -= pieceSize;
        }

        return hash;
    }

    bool CheckInvalid(u32 start, u32 size, u64 oldHash, u64* dirty, u8* vram, u32 vramSize,
                      NDS4MiSTerTextureRangeHashes* hashes = nullptr,
                      const std::vector<u8>* snapshot = nullptr)
    {
        u32 startBit = start / VRAMDirtyGranularity;
        u32 bitsCount = ((start + size + VRAMDirtyGranularity - 1) / VRAMDirtyGranularity) - startBit;
    
        u32 startEntry = startBit >> 6;
        u64 entriesCount = ((startBit + bitsCount + 0x3F) >> 6) - startEntry;
        for (u32 j = startEntry; j < startEntry + entriesCount; j++)
        {
            if (GetRangedBitMask(j, startBit, bitsCount) & dirty[j & ((vramSize / (VRAMDirtyGranularity * 64))-1)])
            {
                // One dirty block is enough to check the entire input range.
                // Later dirty blocks cannot change that same comparison.
                if (snapshot)
                    return !MatchesRange(*snapshot, vram, vramSize, start, size);
                const auto calculate = [&] { return MaskedHash(vram, vramSize, start, size); };
                const auto hash = hashes ? hashes->Get(vram, vramSize, start, size, calculate)
                                         : calculate();
                return hash != oldHash;
            }
        }

        return false;
    }

    struct UploadTrace
    {
        u32 Held = 0, Expired = 0, Reassigned = 0;
        std::array<u8, 4> TextureAge {};
        std::array<u8, 8> PaletteAge {};
    };

    // A remapped VRAM bank can dirty every block while retaining almost all
    // of its bytes. Compare only uniquely mapped memory. Overlapping banks
    // still need the normal OR read in GPU::CopyLinearVRAM.
    template<u32 MappingBytes, u32 Blocks>
    void FilterUnchangedBlocks(NonStupidBitField<Blocks>& dirty,
                               const u32* mappings, const u8* flat)
    {
        constexpr u32 groupBytes = 16 * 1024; // smallest texture or palette bank
        constexpr u32 groupBlocks = groupBytes / VRAMDirtyGranularity;
        static_assert(groupBlocks == 32 && Blocks % 64 == 0 && MappingBytes % groupBytes == 0);
        for (u32 first = 0; first < Blocks; first += groupBlocks)
        {
            u64& word = dirty.Data[first / 64];
            const u32 shift = first % 64;
            u32 pending = static_cast<u32>(word >> shift);
            if (!pending) continue;
            const u32 offset = first * VRAMDirtyGranularity;
            const u8* source = GPU.GetUniqueBankPtr(mappings[offset / MappingBytes], offset);
            if (!source) continue;
            u32 changed = pending;
            if (pending == UINT32_MAX && std::memcmp(flat + offset, source, groupBytes) == 0)
                changed = 0;
            else
            {
                while (pending)
                {
                    const u32 bit = __builtin_ctz(pending);
                    const u32 local = bit * VRAMDirtyGranularity;
                    if (std::memcmp(flat + offset + local, source + local, VRAMDirtyGranularity) == 0)
                        changed &= ~(1u << bit);
                    pending &= pending - 1;
                }
            }
            const u64 groupMask = u64(UINT32_MAX) << shift;
            word = (word & ~groupMask) | (u64(changed) << shift);
        }
    }

    bool Update(u8& clrBitmapDirty, bool preserveUploadSnapshot = false,
                UploadTrace* trace = nullptr, bool filterUnchanged = false)
    {
        if (trace) *trace = {};
        auto textureDirty = GPU.VRAMDirty_Texture.DeriveState(GPU.VRAMMap_Texture, GPU);
        auto texPalDirty = GPU.VRAMDirty_TexPal.DeriveState(GPU.VRAMMap_TexPal, GPU);

        if (preserveUploadSnapshot)
        {
            PreservePendingUpload<128*1024>(textureDirty,
                GPU.VRAMMap_Texture, TextureSnapshotBanks, TextureSnapshotAge, trace, 0);
            PreservePendingUpload<16*1024>(texPalDirty,
                GPU.VRAMMap_TexPal, PaletteSnapshotBanks, PaletteSnapshotAge, trace, 4);
            if (trace)
            {
                trace->TextureAge = TextureSnapshotAge;
                trace->PaletteAge = PaletteSnapshotAge;
            }
        }

        if (filterUnchanged)
        {
            FilterUnchangedBlocks<128*1024>(textureDirty, GPU.VRAMMap_Texture, GPU.VRAMFlat_Texture);
            FilterUnchangedBlocks<16*1024>(texPalDirty, GPU.VRAMMap_TexPal, GPU.VRAMFlat_TexPal);
        }

        bool textureChanged = GPU.MakeVRAMFlat_TextureCoherent(textureDirty);
        bool texPalChanged = GPU.MakeVRAMFlat_TexPalCoherent(texPalDirty);

        clrBitmapDirty = 0;

        if (textureChanged || texPalChanged)
        {
            // check if slots 2 and 3 are dirty (for the clear bitmap)
            for (u32 j = (0x40000/(VRAMDirtyGranularity*64)); j < (0x60000/(VRAMDirtyGranularity*64)); j++)
            {
                if (textureDirty.Data[j])
                {
                    clrBitmapDirty |= (1<<0);
                    break;
                }
            }
            for (u32 j = (0x60000/(VRAMDirtyGranularity*64)); j < (0x80000/(VRAMDirtyGranularity*64)); j++)
            {
                if (textureDirty.Data[j])
                {
                    clrBitmapDirty |= (1<<1);
                    break;
                }
            }

            NDS4MiSTerTextureRangeHashes rangeHashes;
            auto* hashes = RangeHashReuseEnabled ? &rangeHashes : nullptr;

            //printf("check invalidation %d\n", TexCache.size());
            for (auto it = Cache.begin(); it != Cache.end();)
            {
                TexCacheEntry& entry = it->second;
                if (textureChanged)
                {
                    for (u32 i = 0; i < 2; i++)
                    {
                        if (CheckInvalid(entry.TextureRAMStart[i], entry.TextureRAMSize[i],
                                entry.TextureHash[i],
                                textureDirty.Data,
                                GPU.VRAMFlat_Texture, sizeof(GPU.VRAMFlat_Texture), hashes,
                                entry.CompareBytes ? &entry.SourceBytes[i] : nullptr))
                            goto invalidate;
                    }
                }

                if (texPalChanged && entry.TexPalSize > 0)
                {
                    if (CheckInvalid(entry.TexPalStart, entry.TexPalSize,
                            entry.TexPalHash,
                            texPalDirty.Data,
                            GPU.VRAMFlat_TexPal, sizeof(GPU.VRAMFlat_TexPal), hashes,
                            entry.CompareBytes ? &entry.SourceBytes[2] : nullptr))
                        goto invalidate;
                }

                it++;
                continue;
            invalidate:
                RetireTexture(it->first, entry);

                //printf("invalidating texture %d\n", entry.ImageDescriptor);

                it = Cache.erase(it);
            }

            return true;
        }

        return false;
    }

    static u64 TextureKey(u32 texParam, u32 palBase)
    {
        // Sampling and coordinate generation do not affect decoded texels.
        texParam &= ~0xC00F0000;

        u32 fmt = (texParam >> 26) & 0x7;
        u64 key = texParam;
        if (fmt != 7)
        {
            key |= (u64)palBase << 32;
            if (fmt == 5)
                key &= ~((u64)1 << 29);
        }
        return key;
    }

    bool HasDecodedTexture(u32 texParam, u32 palBase) const
    {
        return Cache.find(TextureKey(texParam, palBase)) != Cache.end();
    }

    void GetTexture(u32 texParam, u32 palBase, TexHandleT& textureHandle, u32& layer, u32*& helper)
    {
        const u64 key = TextureKey(texParam, palBase);
        texParam &= ~0xC00F0000u;
        const u32 fmt = (texParam >> 26) & 7;
        //printf("%" PRIx64 " %" PRIx32 " %" PRIx32 "\n", key, texParam, palBase);

        assert(fmt != 0 && "no texture is not a texture format!");

        auto it = Cache.find(key);

        if (it != Cache.end())
        {
            textureHandle = it->second.Texture.TextureID;
            layer = it->second.Texture.Layer;
            helper = &it->second.LastVariant;
            return;
        }

        if (ContentIdentityEnabled)
        {
            auto history = ContentHistory.find(key);
            if (history != ContentHistory.end())
            {
                auto& versions = history->second;
                for (auto v=versions.begin(); v!=versions.end(); ++v)
                {
                    if (!MatchesSnapshot(*v)) continue;
                    TexCacheEntry restored = std::move(*v);
                    ContentHistoryBytes -= TextureCost(restored);
                    versions.erase(v);
                    if (versions.empty()) ContentHistory.erase(history);
                    auto& active = Cache.emplace(key, std::move(restored)).first->second;
                    textureHandle = active.Texture.TextureID;
                    layer = active.Texture.Layer;
                    helper = &active.LastVariant;
                    ++ContentHistoryHits;
                    return;
                }
            }
            ++ContentHistoryMisses;
        }

        u32 widthLog2 = (texParam >> 20) & 0x7;
        u32 heightLog2 = (texParam >> 23) & 0x7;
        u32 width = 8 << widthLog2;
        u32 height = 8 << heightLog2;

        u32 addr = (texParam & 0xFFFF) * 8;

        TexCacheEntry entry = {0};

        entry.TextureRAMStart[0] = addr;
        entry.WidthLog2 = widthLog2;
        entry.HeightLog2 = heightLog2;

        // apparently a new texture
        if (fmt == 7)
        {
            entry.TextureRAMSize[0] = width*height*2;

            ConvertBitmapTexture<outputFmt_RGB6A5>(width, height, DecodingBuffer, addr, GPU);
        }
        else if (fmt == 5)
        {
            u32 slot1addr = 0x20000 + ((addr & 0x1FFFC) >> 1);
            if (addr >= 0x40000)
                slot1addr += 0x10000;

            entry.TextureRAMSize[0] = width*height/16*4;
            entry.TextureRAMStart[1] = slot1addr;
            entry.TextureRAMSize[1] = width*height/16*2;
            entry.TexPalStart = palBase*16;
            entry.TexPalSize = 0x10000;

            if (CompressedPaletteRangeEnabled)
            {
                CompressedPaletteBounds bounds;
                ConvertCompressedTexture<outputFmt_RGB6A5, true>(width, height, DecodingBuffer,
                    addr, slot1addr, entry.TexPalStart, GPU, &bounds);
                // Auxiliary selectors remain a separate hashed dependency.
                // A changed selector invalidates this entry before these
                // palette bounds can be reused. Palette addresses wrap at128KiB.
                entry.TexPalStart = (entry.TexPalStart + bounds.Begin) & 0x1FFFF;
                entry.TexPalSize = bounds.End - bounds.Begin;
            }
            else
                ConvertCompressedTexture<outputFmt_RGB6A5>(width, height, DecodingBuffer, addr, slot1addr, entry.TexPalStart, GPU);
        }
        else
        {
            u32 texSize, palAddr = palBase*16, numPalEntries;
            switch (fmt)
            {
            case 1: texSize = width*height; numPalEntries = 32; break;
            case 6: texSize = width*height; numPalEntries = 8; break;
            case 2: texSize = width*height/4; numPalEntries = 4; palAddr >>= 1; break;
            case 3: texSize = width*height/2; numPalEntries = 16; break;
            case 4: texSize = width*height; numPalEntries = 256; break;
            }

            palAddr &= 0x1FFFF;

            /*printf("creating texture | fmt: %d | %dx%d | %08x | %08x\n", fmt, width, height, addr, palAddr);
            svcSleepThread(1000*1000);*/

            entry.TextureRAMSize[0] = texSize;
            entry.TexPalStart = palAddr;
            entry.TexPalSize = numPalEntries*2;

            //assert(entry.TexPalStart+entry.TexPalSize <= 128*1024*1024);

            bool color0Transparent = texParam & (1 << 29);

            switch (fmt)
            {
            case 1: ConvertAXIYTexture<outputFmt_RGB6A5, 3, 5>(width, height, DecodingBuffer, addr, palAddr, GPU); break;
            case 6: ConvertAXIYTexture<outputFmt_RGB6A5, 5, 3>(width, height, DecodingBuffer, addr, palAddr, GPU); break;
            case 2: ConvertNColorsTexture<outputFmt_RGB6A5, 2>(width, height, DecodingBuffer, addr, palAddr, color0Transparent, GPU); break;
            case 3: NDS4MiSTerConvertNColors4TextureRGB6A5(
                texParam, DecodingBuffer, palAddr, GPU); break;
            case 4:
                if (NColor8PaletteExpansionEnabled &&
                    width * height >= NDS4MiSTerNColor8PaletteMinTexels)
                    NDS4MiSTerConvertNColors8TextureRGB6A5(
                        width, height, DecodingBuffer, addr, palAddr, color0Transparent, GPU);
                else
                    ConvertNColorsTexture<outputFmt_RGB6A5, 8>(
                        width, height, DecodingBuffer, addr, palAddr, color0Transparent, GPU);
                break;
            }
        }

        // The snapshot budget is shared with texture history. If it is full,
        // use the existing hashes. Remember the choice on the entry so a
        // later policy change cannot read an uninitialized hash.
        if (ValidateBytes || (ContentIdentityEnabled && width*height*4 <= 1024*1024))
            CaptureSnapshot(entry);
        entry.CompareBytes = ValidateBytes && !entry.SourceBytes[0].empty();
        if (!entry.CompareBytes)
        {
            for (int i = 0; i < 2; i++)
            {
                if (entry.TextureRAMSize[i])
                    entry.TextureHash[i] = MaskedHash(GPU.VRAMFlat_Texture, sizeof(GPU.VRAMFlat_Texture),
                        entry.TextureRAMStart[i], entry.TextureRAMSize[i]);
            }
            if (entry.TexPalSize)
                entry.TexPalHash = MaskedHash(GPU.VRAMFlat_TexPal, sizeof(GPU.VRAMFlat_TexPal),
                    entry.TexPalStart, entry.TexPalSize);
        }

        auto& texArrays = TexArrays[widthLog2][heightLog2];
        auto& freeTextures = FreeTextures[widthLog2][heightLog2];

        if (freeTextures.size() == 0)
        {
            texArrays.resize(texArrays.size()+1);
            TexHandleT& array = texArrays[texArrays.size()-1];

            u32 layers = std::min<u32>((8*1024*1024) / (width*height*4), 64);

            // allocate new array texture
            //printf("allocating new layer set for %d %d %d %d\n", width, height, texArrays.size()-1, array.ImageDescriptor);
            array = TexLoader.GenerateTexture(width, height, layers);

            for (u32 i = 0; i < layers; i++)
            {
                freeTextures.push_back(TexArrayEntry{array, i});
            }
        }

        TexArrayEntry storagePlace = freeTextures[freeTextures.size()-1];
        freeTextures.pop_back();

        entry.Texture = storagePlace;

        TexLoader.UploadTexture(storagePlace.TextureID, width, height, storagePlace.Layer, DecodingBuffer);
        //printf("using storage place %d %d | %d %d (%d)\n", width, height, storagePlace.TexArrayIdx, storagePlace.LayerIdx, array.ImageDescriptor);

        textureHandle = storagePlace.TextureID;
        layer = storagePlace.Layer;
        helper = &Cache.emplace(key, std::move(entry)).first->second.LastVariant;
        return;
    }

    void Reset()
    {
        ContentHistory.clear();
        ContentHistoryBytes = SnapshotBytes = 0;
        TextureSnapshotBanks.fill(0); TextureSnapshotAge.fill(0);
        PaletteSnapshotBanks.fill(0); PaletteSnapshotAge.fill(0);
        for (u32 i = 0; i < 8; i++)
        {
            for (u32 j = 0; j < 8; j++)
            {
                for (u32 k = 0; k < TexArrays[i][j].size(); k++)
                    TexLoader.DeleteTexture(TexArrays[i][j][k]);
                TexArrays[i][j].clear();
                FreeTextures[i][j].clear();
            }
        }
        Cache.clear();
    }

private:
    melonDS::GPU& GPU;

    // External display replay can reach a render boundary while the slower
    // guest is still uploading through LCDC. Keep only its derived texture
    // view stable for four render attempts; CPU-visible mappings and VRAM
    // writes remain authoritative. A remap forces a full refresh through
    // DeriveState. Expiry or reassignment to another engine exposes the
    // normal unmapped contents, so a permanent unmap cannot retain forever.
    template <u32 Granularity, u32 Bits, size_t Slots>
    void PreservePendingUpload(NonStupidBitField<Bits>& dirty,
        const u32* mapping, std::array<u32, Slots>& previous,
        std::array<u8, Slots>& age, UploadTrace* trace, u32 traceOffset)
    {
        constexpr u32 bitsPerSlot = Granularity / VRAMDirtyGranularity;
        for (u32 slot = 0; slot < Slots; ++slot)
        {
            if (mapping[slot])
            {
                previous[slot] = mapping[slot]; age[slot] = 0;
                continue;
            }
            if (!previous[slot]) continue;
            bool upload = true;
            for (u32 banks = previous[slot]; banks; banks &= banks - 1)
                upload &= (GPU.VRAMCNT[__builtin_ctz(banks)] & 0x87) == 0x80;
            if (upload && age[slot] < 4)
            {
                ++age[slot];
                if (trace) trace->Held |= 1u << (slot + traceOffset);
                const u32 start = slot * bitsPerSlot;
                for (u32 word = start / 64; word < (start + bitsPerSlot + 63) / 64; ++word)
                    dirty.Data[word] &= ~GetRangedBitMask(word, start, bitsPerSlot);
            }
            else
            {
                if (trace)
                {
                    if (upload) trace->Expired |= 1u << (slot + traceOffset);
                    else trace->Reassigned |= 1u << (slot + traceOffset);
                }
                // DeriveState already saw the zero map on an earlier held
                // attempt. Force the deferred clear now, even without writes.
                if (age[slot]) dirty.SetRange(slot * bitsPerSlot, bitsPerSlot);
                previous[slot] = 0; age[slot] = 0;
            }
        }
    }
    std::array<u32, 4> TextureSnapshotBanks {};
    std::array<u8, 4> TextureSnapshotAge {};
    std::array<u32, 8> PaletteSnapshotBanks {};
    std::array<u8, 8> PaletteSnapshotAge {};

    struct TexArrayEntry
    {
        TexHandleT TextureID;
        u32 Layer;
    };

    struct TexCacheEntry
    {
        u32 LastVariant; // very cheap way to make variant lookup faster

        u32 TextureRAMStart[2], TextureRAMSize[2];
        u32 TexPalStart, TexPalSize;
        bool CompareBytes;
        u8 WidthLog2, HeightLog2;
        TexArrayEntry Texture;

        u64 TextureHash[2];
        u64 TexPalHash;
        std::array<std::vector<u8>,3> SourceBytes;
    };
    std::unordered_map<u64, TexCacheEntry> Cache;
    std::unordered_map<u64, std::vector<TexCacheEntry>> ContentHistory;
    // Bound extra resident data across active entries and history. Texture
    // allocations are returned to the existing pool when history expires.
    static constexpr size_t MaxHistoryBytes = 8 * 1024 * 1024;
    static constexpr size_t MaxSnapshotBytes = 4 * 1024 * 1024;
    size_t ContentHistoryBytes = 0;
    size_t SnapshotBytes = 0;

    static size_t SnapshotCost(const TexCacheEntry& e)
    {
        size_t bytes = 0;
        for (const auto& input : e.SourceBytes) bytes += input.size();
        return bytes;
    }

    size_t TextureCost(const TexCacheEntry& e) const
    {
        size_t bytes=(8u<<e.WidthLog2)*(8u<<e.HeightLog2)*4;
        if (e.WidthLog2 == 1 && e.HeightLog2 == 1) bytes += Extra16x16HistoryBytes;
        return bytes + SnapshotCost(e);
    }
    static void SnapshotRange(std::vector<u8>& dest, const u8* src,
                              u32 capacity, u32 start, u32 size)
    {
        dest.resize(size);
        for(u32 done=0;done<size;)
        {
            const u32 offset=(start+done)&(capacity-1);
            const u32 n=std::min(size-done,capacity-offset);
            std::memcpy(dest.data()+done,src+offset,n);done+=n;
        }
    }
    static bool MatchesRange(const std::vector<u8>& saved, const u8* src,
                             u32 capacity, u32 start, u32 size)
    {
        if(saved.size()!=size)return false;
        for(u32 done=0;done<size;)
        {
            const u32 offset=(start+done)&(capacity-1);
            const u32 n=std::min(size-done,capacity-offset);
            if (TextureHistoryRangeDiffers(saved.data()+done, src+offset, n)) return false;
            done+=n;
        }
        return true;
    }
    void CaptureSnapshot(TexCacheEntry& e)
    {
        const size_t bytes = size_t(e.TextureRAMSize[0]) +
            e.TextureRAMSize[1] + e.TexPalSize;
        if (bytes > MaxSnapshotBytes - SnapshotBytes) return;
        SnapshotBytes += bytes;
        for(int i=0;i<2;++i)SnapshotRange(e.SourceBytes[i],GPU.VRAMFlat_Texture,
            sizeof(GPU.VRAMFlat_Texture),e.TextureRAMStart[i],e.TextureRAMSize[i]);
        SnapshotRange(e.SourceBytes[2],GPU.VRAMFlat_TexPal,
            sizeof(GPU.VRAMFlat_TexPal),e.TexPalStart,e.TexPalSize);
    }
    bool MatchesSnapshot(const TexCacheEntry& e)
    {
        // Palette is small and changes most often; reject it before reading
        // texture bytes. Exact source comparison authorizes reuse, not hashes.
        if(!MatchesRange(e.SourceBytes[2],GPU.VRAMFlat_TexPal,
            sizeof(GPU.VRAMFlat_TexPal),e.TexPalStart,e.TexPalSize))return false;
        for(int i=0;i<2;++i)if(!MatchesRange(e.SourceBytes[i],GPU.VRAMFlat_Texture,
            sizeof(GPU.VRAMFlat_Texture),e.TextureRAMStart[i],e.TextureRAMSize[i]))return false;
        return true;
    }
    void ReleaseEntry(TexCacheEntry& e)
    {
        SnapshotBytes -= SnapshotCost(e);
        FreeTextures[e.WidthLog2][e.HeightLog2].push_back(e.Texture);
    }

    void RetireTexture(u64 key, TexCacheEntry& e)
    {
        if (!ContentIdentityEnabled || e.SourceBytes[0].empty())
        {
            ReleaseEntry(e);
            return;
        }
        auto& versions = ContentHistory[key];
        if (versions.size() >= 2)
        {
            auto& old = versions.front();
            ContentHistoryBytes -= TextureCost(old);
            ReleaseEntry(old);
            versions.erase(versions.begin());
        }
        ContentHistoryBytes += TextureCost(e);
        versions.push_back(std::move(e));
        if (ContentHistoryBytes > MaxHistoryBytes)
        {
            for (auto& [unused, history] : ContentHistory)
                for (auto& old : history) ReleaseEntry(old);
            ContentHistory.clear();
            ContentHistoryBytes = 0;
        }
    }

    TexLoaderT TexLoader;

    std::vector<TexArrayEntry> FreeTextures[8][8];
    std::vector<TexHandleT> TexArrays[8][8];

    u32 DecodingBuffer[1024*1024];
};

}

#endif
