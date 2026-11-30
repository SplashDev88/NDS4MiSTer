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

#ifndef GPU_H
#define GPU_H

#include <memory>
#include <cstring>

#include "GPU2D.h"
#include "GPU3D.h"
#include "NonStupidBitfield.h"
#ifdef NDS4MISTER_EXPERIMENTAL_FMV_PACKED_COLOR
#include "FmvPackedColor.h"
#endif

namespace melonDS
{
class GPU3D;
class ARMJIT;

static constexpr u32 VRAMDirtyGranularity = 512;
class GPU;

template <u32 Size, u32 MappingGranularity>
struct VRAMTrackingSet
{
    u16 Mapping[Size / MappingGranularity];

    const u32 VRAMBitsPerMapping = MappingGranularity / VRAMDirtyGranularity;

    void Reset()
    {
        for (u32 i = 0; i < Size / MappingGranularity; i++)
        {
            // this is not a real VRAM bank
            // so it will always be a mismatch => the bank will be completely invalidated
            Mapping[i] = 0x8000;
        }
    }
    void InvalidateMapping(u32 slot) noexcept
    {
        // Preserve a remap even if the bank returns before DeriveState runs.
        // Another consumer may have cleared that bank's shared dirty bits.
        Mapping[slot] = 0x8000;
    }
    NonStupidBitField<Size/VRAMDirtyGranularity> DeriveState(const u32* currentMappings, GPU& gpu);
};

class Renderer;

class GPU
{
public:
#ifdef NDS4MISTER_EXPERIMENTAL_FMV_PACKED_COLOR
    ExperimentalFmv::PackedColor FmvPackedColor;
    bool ApplyPackedColor(unsigned bank, unsigned offset, unsigned bytes)
    {
        // LCDC also covers the smaller banks E-I. They have no transaction or
        // dirty flag here; indexing DirtyAll for them can corrupt a staging
        // pointer even though PackedColor::Write rejects the bank itself.
        if (bank >= FmvPackedColor.Armed.size()) return false;
        const bool converted = FmvPackedColor.Write(bank, offset, bytes, VRAM[bank]);
        if (!converted && !FmvPackedColor.DirtyAll[bank]) return false;
        FmvPackedColor.DirtyAll[bank] = false;
        for (unsigned block = 0; block < 0x20000 / VRAMDirtyGranularity; ++block)
            VRAMDirty[bank][block] = true;
        return true;
    }
#endif
    explicit GPU(melonDS::NDS& nds, std::unique_ptr<Renderer>&& renderer = nullptr) noexcept;
    ~GPU() noexcept;
    void Reset() noexcept;
    void Stop() noexcept;

    void DoSavestate(Savestate* file) noexcept;

    void SetRenderer(std::unique_ptr<Renderer>&& renderer) noexcept;
    const Renderer& GetRenderer() const noexcept { return *Rend; }
    Renderer& GetRenderer() noexcept { return *Rend; }

    // return value for GetFramebuffers:
    // true -> pointers to RAM framebuffers are returned via the parameters
    // false -> this renderer doesn't use RAM framebuffers
    //          - values are renderer-specific (ie. OpenGL texture handle)
    bool GetFramebuffers(void** top, void** bottom);

    u8* GetUniqueBankPtr(u32 mask, u32 offset) noexcept;
    const u8* GetUniqueBankPtr(u32 mask, u32 offset) const noexcept;

    u8 Read8(u32 addr);
    u16 Read16(u32 addr);
    u32 Read32(u32 addr);
    void Write8(u32 addr, u8 val);
    void Write16(u32 addr, u16 val);
    void Write32(u32 addr, u32 val);

    void MapVRAM_AB(u32 bank, u8 cnt) noexcept;
    void MapVRAM_CD(u32 bank, u8 cnt) noexcept;
    void MapVRAM_E(u32 bank, u8 cnt) noexcept;
    void MapVRAM_FG(u32 bank, u8 cnt) noexcept;
    void MapVRAM_H(u32 bank, u8 cnt) noexcept;
    void MapVRAM_I(u32 bank, u8 cnt) noexcept;

    /*
        VRAM syncing code for display capture blocks

        The software renderer will write display captures straight to VRAM, making this unnecessary.
        However, hardware-accelerated renderers may want to keep display captures in GPU memory unless
        it is necessary to read them back. This syncing system assists with that.

        Those checks are limited to banks A..D, since those are the only ones that can be used for
        display capture.

        TODO: make checks more efficient
    */

    void SyncVRAM_LCDC(u32 addr, bool write)
    {
        u32 bank = (addr >> 17) & 0x7;
        if (bank >= 4) return;

        if (VRAMMap_LCDC & (1<<bank))
            SyncVRAMCaptureBlock((addr >> 15) & 0xF, write);
    }

    void SyncVRAM_ABG(u32 addr, bool write)
    {
        u32 mask = VRAMMap_ABG[(addr >> 14) & 0x1F];
        addr = (addr >> 15) & 0x3;
        if (mask & (1<<0)) SyncVRAMCaptureBlock((0<<2) | addr, write);
        if (mask & (1<<1)) SyncVRAMCaptureBlock((1<<2) | addr, write);
        if (mask & (1<<2)) SyncVRAMCaptureBlock((2<<2) | addr, write);
        if (mask & (1<<3)) SyncVRAMCaptureBlock((3<<2) | addr, write);
    }

    void SyncVRAM_AOBJ(u32 addr, bool write)
    {
        u32 mask = VRAMMap_AOBJ[(addr >> 14) & 0xF];
        addr = (addr >> 15) & 0x3;
        if (mask & (1<<0)) SyncVRAMCaptureBlock((0<<2) | addr, write);
        if (mask & (1<<1)) SyncVRAMCaptureBlock((1<<2) | addr, write);
    }

    void SyncVRAM_BBG(u32 addr, bool write)
    {
        u32 mask = VRAMMap_BBG[(addr >> 14) & 0x7];
        addr = (addr >> 15) & 0x3;
        if (mask & (1<<2)) SyncVRAMCaptureBlock((2<<2) | addr, write);
    }

    void SyncVRAM_BOBJ(u32 addr, bool write)
    {
        u32 mask = VRAMMap_BOBJ[(addr >> 14) & 0x7];
        addr = (addr >> 15) & 0x3;
        if (mask & (1<<3)) SyncVRAMCaptureBlock((3<<2) | addr, write);
    }

    int GetCaptureBlock_LCDC(u32 offset);

    void GetCaptureInfo_ABG(int* info);
    void GetCaptureInfo_AOBJ(int* info);
    void GetCaptureInfo_BBG(int* info);
    void GetCaptureInfo_BOBJ(int* info);
    void GetCaptureInfo_Texture(int* info);

    template<typename T>
    T ReadVRAM_LCDC(u32 addr) const noexcept
    {
        int bank;

        switch (addr & 0xFF8FC000)
        {
        case 0x06800000: case 0x06804000: case 0x06808000: case 0x0680C000:
        case 0x06810000: case 0x06814000: case 0x06818000: case 0x0681C000:
            bank = 0;
            addr &= 0x1FFFF;
            break;

        case 0x06820000: case 0x06824000: case 0x06828000: case 0x0682C000:
        case 0x06830000: case 0x06834000: case 0x06838000: case 0x0683C000:
            bank = 1;
            addr &= 0x1FFFF;
            break;

        case 0x06840000: case 0x06844000: case 0x06848000: case 0x0684C000:
        case 0x06850000: case 0x06854000: case 0x06858000: case 0x0685C000:
            bank = 2;
            addr &= 0x1FFFF;
            break;

        case 0x06860000: case 0x06864000: case 0x06868000: case 0x0686C000:
        case 0x06870000: case 0x06874000: case 0x06878000: case 0x0687C000:
            bank = 3;
            addr &= 0x1FFFF;
            break;

        case 0x06880000: case 0x06884000: case 0x06888000: case 0x0688C000:
            bank = 4;
            addr &= 0xFFFF;
            break;

        case 0x06890000:
            bank = 5;
            addr &= 0x3FFF;
            break;

        case 0x06894000:
            bank = 6;
            addr &= 0x3FFF;
            break;

        case 0x06898000:
        case 0x0689C000:
            bank = 7;
            addr &= 0x7FFF;
            break;

        case 0x068A0000:
            bank = 8;
            addr &= 0x3FFF;
            break;

        default: return 0;
        }

        if (VRAMMap_LCDC & (1<<bank)) return *(T*)&VRAM[bank][addr];

        return 0;
    }

    template<typename T>
    void WriteVRAM_LCDC(u32 addr, T val)
    {
        int bank;

        switch (addr & 0xFF8FC000)
        {
        case 0x06800000: case 0x06804000: case 0x06808000: case 0x0680C000:
        case 0x06810000: case 0x06814000: case 0x06818000: case 0x0681C000:
            bank = 0;
            addr &= 0x1FFFF;
            break;

        case 0x06820000: case 0x06824000: case 0x06828000: case 0x0682C000:
        case 0x06830000: case 0x06834000: case 0x06838000: case 0x0683C000:
            bank = 1;
            addr &= 0x1FFFF;
            break;

        case 0x06840000: case 0x06844000: case 0x06848000: case 0x0684C000:
        case 0x06850000: case 0x06854000: case 0x06858000: case 0x0685C000:
            bank = 2;
            addr &= 0x1FFFF;
            break;

        case 0x06860000: case 0x06864000: case 0x06868000: case 0x0686C000:
        case 0x06870000: case 0x06874000: case 0x06878000: case 0x0687C000:
            bank = 3;
            addr &= 0x1FFFF;
            break;

        case 0x06880000: case 0x06884000: case 0x06888000: case 0x0688C000:
            bank = 4;
            addr &= 0xFFFF;
            break;

        case 0x06890000:
            bank = 5;
            addr &= 0x3FFF;
            break;

        case 0x06894000:
            bank = 6;
            addr &= 0x3FFF;
            break;

        case 0x06898000:
        case 0x0689C000:
            bank = 7;
            addr &= 0x7FFF;
            break;

        case 0x068A0000:
            bank = 8;
            addr &= 0x3FFF;
            break;

        default: return;
        }

        if (VRAMMap_LCDC & (1<<bank))
        {
            *(T*)&VRAM[bank][addr] = val;
            VRAMDirty[bank][addr / VRAMDirtyGranularity] = true;
#ifdef NDS4MISTER_EXPERIMENTAL_FMV_PACKED_COLOR
            if (FmvReceiverEnabled) ApplyPackedColor(bank, addr, sizeof(T));
#endif
        }
    }


    template<typename T>
    T ReadVRAM_ABG(u32 addr) const noexcept
    {
        u8* ptr = VRAMPtr_ABG[(addr >> 14) & 0x1F];
        if (ptr) return *(T*)&ptr[addr & 0x3FFF];

        T ret = 0;
        u32 mask = VRAMMap_ABG[(addr >> 14) & 0x1F];

        if (mask & (1<<0)) ret |= *(T*)&VRAM_A[addr & 0x1FFFF];
        if (mask & (1<<1)) ret |= *(T*)&VRAM_B[addr & 0x1FFFF];
        if (mask & (1<<2)) ret |= *(T*)&VRAM_C[addr & 0x1FFFF];
        if (mask & (1<<3)) ret |= *(T*)&VRAM_D[addr & 0x1FFFF];
        if (mask & (1<<4)) ret |= *(T*)&VRAM_E[addr & 0xFFFF];
        if (mask & (1<<5)) ret |= *(T*)&VRAM_F[addr & 0x3FFF];
        if (mask & (1<<6)) ret |= *(T*)&VRAM_G[addr & 0x3FFF];

        return ret;
    }

    template<typename T>
    void WriteVRAM_ABG(u32 addr, T val)
    {
        u32 mask = VRAMMap_ABG[(addr >> 14) & 0x1F];

        if (mask & (1<<0))
        {
            VRAMDirty[0][(addr & 0x1FFFF) / VRAMDirtyGranularity] = true;
            *(T*)&VRAM_A[addr & 0x1FFFF] = val;
        }
        if (mask & (1<<1))
        {
            VRAMDirty[1][(addr & 0x1FFFF) / VRAMDirtyGranularity] = true;
            *(T*)&VRAM_B[addr & 0x1FFFF] = val;
        }
        if (mask & (1<<2))
        {
            VRAMDirty[2][(addr & 0x1FFFF) / VRAMDirtyGranularity] = true;
            *(T*)&VRAM_C[addr & 0x1FFFF] = val;
#ifdef NDS4MISTER_EXPERIMENTAL_FMV_PACKED_COLOR
            if (FmvReceiverEnabled) ApplyPackedColor(2, addr & 0x1FFFF, sizeof(T));
#endif
        }
        if (mask & (1<<3))
        {
            VRAMDirty[3][(addr & 0x1FFFF) / VRAMDirtyGranularity] = true;
            *(T*)&VRAM_D[addr & 0x1FFFF] = val;
#ifdef NDS4MISTER_EXPERIMENTAL_FMV_PACKED_COLOR
            if (FmvReceiverEnabled) ApplyPackedColor(3, addr & 0x1FFFF, sizeof(T));
#endif
        }
        if (mask & (1<<4))
        {
            VRAMDirty[4][(addr & 0xFFFF) / VRAMDirtyGranularity] = true;
            *(T*)&VRAM_E[addr & 0xFFFF] = val;
        }
        if (mask & (1<<5))
        {
            VRAMDirty[5][(addr & 0x3FFF) / VRAMDirtyGranularity] = true;
            *(T*)&VRAM_F[addr & 0x3FFF] = val;
        }
        if (mask & (1<<6))
        {
            VRAMDirty[6][(addr & 0x3FFF) / VRAMDirtyGranularity] = true;
            *(T*)&VRAM_G[addr & 0x3FFF] = val;
        }
    }


    template<typename T>
    T ReadVRAM_AOBJ(u32 addr) const noexcept
    {
        u8* ptr = VRAMPtr_AOBJ[(addr >> 14) & 0xF];
        if (ptr) return *(T*)&ptr[addr & 0x3FFF];

        T ret = 0;
        u32 mask = VRAMMap_AOBJ[(addr >> 14) & 0xF];

        if (mask & (1<<0)) ret |= *(T*)&VRAM_A[addr & 0x1FFFF];
        if (mask & (1<<1)) ret |= *(T*)&VRAM_B[addr & 0x1FFFF];
        if (mask & (1<<4)) ret |= *(T*)&VRAM_E[addr & 0xFFFF];
        if (mask & (1<<5)) ret |= *(T*)&VRAM_F[addr & 0x3FFF];
        if (mask & (1<<6)) ret |= *(T*)&VRAM_G[addr & 0x3FFF];

        return ret;
    }

    template<typename T>
    void WriteVRAM_AOBJ(u32 addr, T val)
    {
        u32 mask = VRAMMap_AOBJ[(addr >> 14) & 0xF];

        if (mask & (1<<0))
        {
            VRAMDirty[0][(addr & 0x1FFFF) / VRAMDirtyGranularity] = true;
            *(T*)&VRAM_A[addr & 0x1FFFF] = val;
        }
        if (mask & (1<<1))
        {
            VRAMDirty[1][(addr & 0x1FFFF) / VRAMDirtyGranularity] = true;
            *(T*)&VRAM_B[addr & 0x1FFFF] = val;
        }
        if (mask & (1<<4))
        {
            VRAMDirty[4][(addr & 0xFFFF) / VRAMDirtyGranularity] = true;
            *(T*)&VRAM_E[addr & 0xFFFF] = val;
        }
        if (mask & (1<<5))
        {
            VRAMDirty[5][(addr & 0x3FFF) / VRAMDirtyGranularity] = true;
            *(T*)&VRAM_F[addr & 0x3FFF] = val;
        }
        if (mask & (1<<6))
        {
            VRAMDirty[6][(addr & 0x3FFF) / VRAMDirtyGranularity] = true;
            *(T*)&VRAM_G[addr & 0x3FFF] = val;
        }
    }


    template<typename T>
    T ReadVRAM_BBG(u32 addr) const noexcept
    {
        u8* ptr = VRAMPtr_BBG[(addr >> 14) & 0x7];
        if (ptr) return *(T*)&ptr[addr & 0x3FFF];

        T ret = 0;
        u32 mask = VRAMMap_BBG[(addr >> 14) & 0x7];

        if (mask & (1<<2)) ret |= *(T*)&VRAM_C[addr & 0x1FFFF];
        if (mask & (1<<7)) ret |= *(T*)&VRAM_H[addr & 0x7FFF];
        if (mask & (1<<8)) ret |= *(T*)&VRAM_I[addr & 0x3FFF];

        return ret;
    }

    template<typename T>
    void WriteVRAM_BBG(u32 addr, T val)
    {
        u32 mask = VRAMMap_BBG[(addr >> 14) & 0x7];

        if (mask & (1<<2))
        {
            VRAMDirty[2][(addr & 0x1FFFF) / VRAMDirtyGranularity] = true;
            *(T*)&VRAM_C[addr & 0x1FFFF] = val;
#ifdef NDS4MISTER_EXPERIMENTAL_FMV_PACKED_COLOR
            if (FmvReceiverEnabled) ApplyPackedColor(2, addr & 0x1FFFF, sizeof(T));
#endif
        }
        if (mask & (1<<7))
        {
            VRAMDirty[7][(addr & 0x7FFF) / VRAMDirtyGranularity] = true;
            *(T*)&VRAM_H[addr & 0x7FFF] = val;
        }
        if (mask & (1<<8))
        {
            VRAMDirty[8][(addr & 0x3FFF) / VRAMDirtyGranularity] = true;
            *(T*)&VRAM_I[addr & 0x3FFF] = val;
        }
    }


    // Ordered external replay can avoid invalidating a bank for a write
    // whose bytes already match. Compare each physical target separately:
    // the OR of overlapping read mappings is not proof that each bank matches.
    // The caller guarantees an aligned access within one dirty block.
    template<typename T>
    u32 WriteVRAM_BBGChanged(u32 addr, T val)
    {
        const u32 mask = VRAMMap_BBG[(addr >> 14) & 0x7];
        u32 changed = 0;
        const auto write = [&](u32 bank, u8* bytes, u32 offset) {
            // Fixed-width comparisons keep this tiny operation inlined on
            // Cortex-A9; the generic byte comparison calls __memcmpeq.
            // memcpy retains the four-byte alignment allowed for word pairs.
            static_assert(sizeof(T) == 2 || sizeof(T) == 4 || sizeof(T) == 8);
            bool equal;
            if constexpr (sizeof(T) == 2)
            {
                u16 oldValue, newValue;
                std::memcpy(&oldValue, bytes + offset, sizeof(oldValue));
                std::memcpy(&newValue, &val, sizeof(newValue));
                equal = oldValue == newValue;
            }
            else if constexpr (sizeof(T) == 4)
            {
                u32 oldValue, newValue;
                std::memcpy(&oldValue, bytes + offset, sizeof(oldValue));
                std::memcpy(&newValue, &val, sizeof(newValue));
                equal = oldValue == newValue;
            }
            else
            {
                u32 oldValue[2], newValue[2];
                std::memcpy(oldValue, bytes + offset, sizeof(oldValue));
                std::memcpy(newValue, &val, sizeof(newValue));
                equal = oldValue[0] == newValue[0] && oldValue[1] == newValue[1];
            }
            if (equal) return;
            std::memcpy(bytes + offset, &val, sizeof(T));
            VRAMDirty[bank][offset / VRAMDirtyGranularity] = true;
            changed |= 1u << bank;
        };
        if (mask & (1u << 2)) write(2, VRAM_C, addr & 0x1FFFF);
#ifdef NDS4MISTER_EXPERIMENTAL_FMV_PACKED_COLOR
        if (FmvReceiverEnabled && (mask & (1u << 2)) &&
            ApplyPackedColor(2, addr & 0x1FFFF, sizeof(T)))
            changed |= 1u << 2;
#endif
        if (mask & (1u << 7)) write(7, VRAM_H, addr & 0x7FFF);
        if (mask & (1u << 8)) write(8, VRAM_I, addr & 0x3FFF);
        return changed;
    }


    template<typename T>
    T ReadVRAM_BOBJ(u32 addr) const noexcept
    {
        u8* ptr = VRAMPtr_BOBJ[(addr >> 14) & 0x7];
        if (ptr) return *(T*)&ptr[addr & 0x3FFF];

        T ret = 0;
        u32 mask = VRAMMap_BOBJ[(addr >> 14) & 0x7];

        if (mask & (1<<3)) ret |= *(T*)&VRAM_D[addr & 0x1FFFF];
        if (mask & (1<<8)) ret |= *(T*)&VRAM_I[addr & 0x3FFF];

        return ret;
    }

    template<typename T>
    void WriteVRAM_BOBJ(u32 addr, T val)
    {
        u32 mask = VRAMMap_BOBJ[(addr >> 14) & 0x7];

        if (mask & (1<<3))
        {
            VRAMDirty[3][(addr & 0x1FFFF) / VRAMDirtyGranularity] = true;
            *(T*)&VRAM_D[addr & 0x1FFFF] = val;
#ifdef NDS4MISTER_EXPERIMENTAL_FMV_PACKED_COLOR
            if (FmvReceiverEnabled) ApplyPackedColor(3, addr & 0x1FFFF, sizeof(T));
#endif
        }
        if (mask & (1<<8))
        {
            VRAMDirty[8][(addr & 0x3FFF) / VRAMDirtyGranularity] = true;
            *(T*)&VRAM_I[addr & 0x3FFF] = val;
        }
    }

    template<typename T>
    T ReadVRAM_ARM7(u32 addr) const noexcept
    {
        T ret = 0;
        u32 mask = VRAMMap_ARM7[(addr >> 17) & 0x1];

        if (mask & (1<<2)) ret |= *(T*)&VRAM_C[addr & 0x1FFFF];
        if (mask & (1<<3)) ret |= *(T*)&VRAM_D[addr & 0x1FFFF];

        return ret;
    }

    template<typename T>
    void WriteVRAM_ARM7(u32 addr, T val)
    {
        u32 mask = VRAMMap_ARM7[(addr >> 17) & 0x1];

        if (mask & (1<<2)) *(T*)&VRAM_C[addr & 0x1FFFF] = val;
        if (mask & (1<<3)) *(T*)&VRAM_D[addr & 0x1FFFF] = val;
    }


    template<typename T>
    T ReadVRAM_BG(u32 addr) const noexcept
    {
        if ((addr & 0xFFE00000) == 0x06000000)
            return ReadVRAM_ABG<T>(addr);
        else
            return ReadVRAM_BBG<T>(addr);
    }

    template<typename T>
    T ReadVRAM_OBJ(u32 addr) const noexcept
    {
        if ((addr & 0xFFE00000) == 0x06400000)
            return ReadVRAM_AOBJ<T>(addr);
        else
            return ReadVRAM_BOBJ<T>(addr);
    }


    template<typename T>
    T ReadVRAM_Texture(u32 addr) const noexcept
    {
        T ret = 0;
        u32 mask = VRAMMap_Texture[(addr >> 17) & 0x3];

        if (mask & (1<<0)) ret |= *(T*)&VRAM_A[addr & 0x1FFFF];
        if (mask & (1<<1)) ret |= *(T*)&VRAM_B[addr & 0x1FFFF];
        if (mask & (1<<2)) ret |= *(T*)&VRAM_C[addr & 0x1FFFF];
        if (mask & (1<<3)) ret |= *(T*)&VRAM_D[addr & 0x1FFFF];

        return ret;
    }

    template<typename T>
    T ReadVRAM_TexPal(u32 addr) const noexcept
    {
        T ret = 0;
        u32 mask = VRAMMap_TexPal[(addr >> 14) & 0x7];

        if (mask & (1<<4)) ret |= *(T*)&VRAM_E[addr & 0xFFFF];
        if (mask & (1<<5)) ret |= *(T*)&VRAM_F[addr & 0x3FFF];
        if (mask & (1<<6)) ret |= *(T*)&VRAM_G[addr & 0x3FFF];

        return ret;
    }

    template<typename T>
    T ReadPalette(u32 addr) const noexcept
    {
        return *(T*)&Palette[addr & 0x7FF];
    }

    template<typename T>
    void WritePalette(u32 addr, T val)
    {
        addr &= 0x7FF;

        *(T*)&Palette[addr] = val;
        if (addr & 0x3FE)
            PaletteDirty |= 1 << (addr / VRAMDirtyGranularity);
        else
            PaletteDirty |= 0x10 << (addr / VRAMDirtyGranularity);
    }

    template<typename T>
    T ReadOAM(u32 addr) const noexcept
    {
        return *(T*)&OAM[addr & 0x7FF];
    }

    template<typename T>
    void WriteOAM(u32 addr, T val)
    {
        addr &= 0x7FF;

        *(T*)&OAM[addr] = val;
        MarkSpriteOAMWritten(addr, sizeof(T));
        OAMDirty |= 1 << (addr / 1024);
    }

    template <typename T>
    inline T ReadVRAMFlat_Texture(u32 addr) const
    {
        return *(T*)&VRAMFlat_Texture[addr & 0x7FFFF];
    }
    template <typename T>
    inline T ReadVRAMFlat_TexPal(u32 addr) const
    {
        return *(T*)&VRAMFlat_TexPal[addr & 0x1FFFF];
    }

    void SetPowerCnt(u32 val) noexcept;

    void StartFrame() noexcept;
    void FinishFrame(u32 lines) noexcept;
    void BlankFrame() noexcept;
    void StartScanline(u32 line) noexcept;
    void StartHBlank(u32 line) noexcept;

    // Renderer-only local-LCD seam. This mirrors the FPGA descriptor and
    // performs no scheduling, IRQ, DMA, or display-FIFO callback.
    bool ApplyExternalRendererPhase(
        u32 kind, u32 line, u32 vcount, u32 dispstat9, u32 dispstat7,
        u32 frameSequence, bool render, bool resync,
        bool renderer2DOnly = false) noexcept;

    void Restart3DFrame() noexcept;

    void DisplayFIFO(u32 x) noexcept;

    void SetDispStat(u32 cpu, u16 val, u16 mask) noexcept;
    void SetVCount(u16 val, u16 mask) noexcept;

    bool MakeVRAMFlat_ABGCoherent(NonStupidBitField<512*1024/VRAMDirtyGranularity>& dirty) noexcept;
    bool MakeVRAMFlat_BBGCoherent(NonStupidBitField<128*1024/VRAMDirtyGranularity>& dirty) noexcept;

    bool MakeVRAMFlat_AOBJCoherent(NonStupidBitField<256*1024/VRAMDirtyGranularity>& dirty) noexcept;
    bool MakeVRAMFlat_BOBJCoherent(NonStupidBitField<128*1024/VRAMDirtyGranularity>& dirty) noexcept;

    bool MakeVRAMFlat_ABGExtPalCoherent(NonStupidBitField<32*1024/VRAMDirtyGranularity>& dirty) noexcept;
    bool MakeVRAMFlat_BBGExtPalCoherent(NonStupidBitField<32*1024/VRAMDirtyGranularity>& dirty) noexcept;

    bool MakeVRAMFlat_AOBJExtPalCoherent(NonStupidBitField<8*1024/VRAMDirtyGranularity>& dirty) noexcept;
    bool MakeVRAMFlat_BOBJExtPalCoherent(NonStupidBitField<8*1024/VRAMDirtyGranularity>& dirty) noexcept;

    bool MakeVRAMFlat_TextureCoherent(NonStupidBitField<512*1024/VRAMDirtyGranularity>& dirty) noexcept;
    bool MakeVRAMFlat_TexPalCoherent(NonStupidBitField<128*1024/VRAMDirtyGranularity>& dirty) noexcept;

    melonDS::NDS& NDS;

    bool ScreensEnabled = false;
    bool ScreenSwap = false;

    u16 VCount = 0;
    u16 TotalScanlines = 0;
    u16 DispStat[2] {};
    u8 VRAMCNT[9] {};
    u8 VRAMSTAT = 0;

    u16 MasterBrightnessA;
    u16 MasterBrightnessB;

    u16 DispFIFO[16];
    u8 DispFIFOReadPtr;
    u8 DispFIFOWritePtr;
    alignas(8) u16 DispFIFOBuffer[256];

    u32 CaptureCnt;
    bool CaptureEnable;
#ifdef NDS4MISTER_EXPERIMENTAL_FMV_PACKED_COLOR
    // Selected once, before replay, for a verified virtual movie cartridge.
    // Keep the receiver call out of ordinary games' VRAM-write paths.
    bool FmvReceiverEnabled = false;
#endif

    alignas(u64) u8 Palette[2*1024] {};
    alignas(u64) u8 OAM[2*1024] {};

    alignas(u64) u8 VRAM_A[128*1024] {};
    alignas(u64) u8 VRAM_B[128*1024] {};
    alignas(u64) u8 VRAM_C[128*1024] {};
    alignas(u64) u8 VRAM_D[128*1024] {};
    alignas(u64) u8 VRAM_E[ 64*1024] {};
    alignas(u64) u8 VRAM_F[ 16*1024] {};
    alignas(u64) u8 VRAM_G[ 16*1024] {};
    alignas(u64) u8 VRAM_H[ 32*1024] {};
    alignas(u64) u8 VRAM_I[ 16*1024] {};

    u8* const VRAM[9]     = {VRAM_A,  VRAM_B,  VRAM_C,  VRAM_D,  VRAM_E, VRAM_F, VRAM_G, VRAM_H, VRAM_I};
    u32 const VRAMMask[9] = {0x1FFFF, 0x1FFFF, 0x1FFFF, 0x1FFFF, 0xFFFF, 0x3FFF, 0x3FFF, 0x7FFF, 0x3FFF};

    u32 VRAMMap_LCDC = 0;
    u32 VRAMMap_ABG[0x20] {};
    u32 VRAMMap_AOBJ[0x10] {};
    u32 VRAMMap_BBG[0x8] {};
    u32 VRAMMap_BOBJ[0x8] {};
    u32 VRAMMap_ABGExtPal[4] {};
    u32 VRAMMap_AOBJExtPal {};
    u32 VRAMMap_BBGExtPal[4] {};
    u32 VRAMMap_BOBJExtPal {};
    u32 VRAMMap_Texture[4] {};
    u32 VRAMMap_TexPal[8] {};
    u32 VRAMMap_ARM7[2] {};

    u8* VRAMPtr_ABG[0x20] {};
    u8* VRAMPtr_AOBJ[0x10] {};
    u8* VRAMPtr_BBG[0x8] {};
    u8* VRAMPtr_BOBJ[0x8] {};

    melonDS::GPU2D GPU2D_A;
    melonDS::GPU2D GPU2D_B;
    melonDS::GPU3D GPU3D;

    NonStupidBitField<128*1024/VRAMDirtyGranularity> VRAMDirty[9] {};
    // Changes whenever the coherent OBJ bytes may have changed.
    u64 AOBJCoherencyEpoch = 0;
    u64 BOBJCoherencyEpoch = 0;
    // Off for arbitrary external users that can mutate the public OAM array.
    // Opt in only when every writer uses WriteOAM or marks its direct writes.
    bool SpriteOAMWritesTracked = false;
    u64 SpriteOAMWriteEpoch = 0;
    void SetSpriteOAMWriteTracking(bool tracked) noexcept
    {
        if (SpriteOAMWritesTracked != tracked)
        {
            SpriteOAMWritesTracked = tracked;
            ++SpriteOAMWriteEpoch;
        }
    }
    void MarkSpriteOAMWritten(u32 offset, u32 size) noexcept
    {
        if (SpriteOAMWritesTracked && size && offset < sizeof(OAM))
            ++SpriteOAMWriteEpoch;
    }
    u64 ExternalRenderMemorySequence = 0;
    u64 ExternalRenderVRAMRevision[9] {};
    u64 ExternalRenderPaletteRevision[4] {};
    u64 ExternalRenderOAMRevision[4] {};

    void MarkExternalRenderVRAM(u32 bank) noexcept
    {
        if (bank < 9)
            ExternalRenderVRAMRevision[bank] =
                ++ExternalRenderMemorySequence;
    }
    void MarkExternalRenderVRAMMask(u32 mask) noexcept
    {
        mask &= 0x1ffu;
        if (!mask) return;
        const u64 revision = ++ExternalRenderMemorySequence;
        for (u32 bank=0; bank<9; ++bank)
            if (mask & (1u << bank))
                ExternalRenderVRAMRevision[bank] = revision;
    }
    void MarkExternalRenderPalette(u32 offset, u32 size) noexcept
    {
        if (!size) return;
        const u64 revision = ++ExternalRenderMemorySequence;
        const u32 first = offset / VRAMDirtyGranularity;
        const u32 last = (offset + size - 1) / VRAMDirtyGranularity;
        for (u32 page=first; page<=last && page<4; ++page)
            ExternalRenderPaletteRevision[page] = revision;
    }
    void MarkExternalRenderOAM(u32 offset, u32 size) noexcept
    {
        MarkSpriteOAMWritten(offset, size);
        if (!size) return;
        const u64 revision = ++ExternalRenderMemorySequence;
        const u32 first = offset / VRAMDirtyGranularity;
        const u32 last = (offset + size - 1) / VRAMDirtyGranularity;
        for (u32 page=first; page<=last && page<4; ++page)
            ExternalRenderOAMRevision[page] = revision;
    }
    VRAMTrackingSet<512*1024, 16*1024> VRAMDirty_ABG {};
    VRAMTrackingSet<256*1024, 16*1024> VRAMDirty_AOBJ {};
    VRAMTrackingSet<128*1024, 16*1024> VRAMDirty_BBG {};
    VRAMTrackingSet<128*1024, 16*1024> VRAMDirty_BOBJ {};
    NonStupidBitField<256*1024/VRAMDirtyGranularity> NDS4MiSTerTraceDirtyFlatAOBJ {};
    NonStupidBitField<128*1024/VRAMDirtyGranularity> NDS4MiSTerTraceDirtyFlatBOBJ {};

    VRAMTrackingSet<32*1024, 8*1024> VRAMDirty_ABGExtPal {};
    VRAMTrackingSet<32*1024, 8*1024> VRAMDirty_BBGExtPal {};
    VRAMTrackingSet<8*1024, 8*1024> VRAMDirty_AOBJExtPal {};
    VRAMTrackingSet<8*1024, 8*1024> VRAMDirty_BOBJExtPal {};

    bool TrackTextureUploadPages = false;
    bool BatchSpritePriorities = false;
    VRAMTrackingSet<512*1024, 128*1024> VRAMDirty_Texture {};
    VRAMTrackingSet<128*1024, 16*1024> VRAMDirty_TexPal {};

    u8 VRAMFlat_ABG[512*1024] {};
    u8 VRAMFlat_BBG[128*1024] {};
    u8 VRAMFlat_AOBJ[256*1024] {};
    u8 VRAMFlat_BOBJ[128*1024] {};

    alignas(u16) u8 VRAMFlat_ABGExtPal[32*1024] {};
    alignas(u16) u8 VRAMFlat_BBGExtPal[32*1024] {};

    alignas(u16) u8 VRAMFlat_AOBJExtPal[8*1024] {};
    alignas(u16) u8 VRAMFlat_BOBJExtPal[8*1024] {};

    alignas(u64) u8 VRAMFlat_Texture[512*1024] {};
    alignas(u64) u8 VRAMFlat_TexPal[128*1024] {};

    u32 OAMDirty = 0;
    u32 PaletteDirty = 0;

private:
    void ResetVRAMCache() noexcept;

    template<typename T>
    T ReadVRAM_ABGExtPal(u32 addr) const noexcept
    {
        u32 mask = VRAMMap_ABGExtPal[(addr >> 13) & 0x3];

        T ret = 0;
        if (mask & (1<<4)) ret |= *(T*)&VRAM_E[addr & 0x7FFF];
        if (mask & (1<<5)) ret |= *(T*)&VRAM_F[addr & 0x3FFF];
        if (mask & (1<<6)) ret |= *(T*)&VRAM_G[addr & 0x3FFF];

        return ret;
    }

    template<typename T>
    T ReadVRAM_BBGExtPal(u32 addr) const noexcept
    {
        u32 mask = VRAMMap_BBGExtPal[(addr >> 13) & 0x3];

        T ret = 0;
        if (mask & (1<<7)) ret |= *(T*)&VRAM_H[addr & 0x7FFF];

        return ret;
    }

    template<typename T>
    T ReadVRAM_AOBJExtPal(u32 addr) const noexcept
    {
        u32 mask = VRAMMap_AOBJExtPal;

        T ret = 0;
        if (mask & (1<<4)) ret |= *(T*)&VRAM_F[addr & 0x1FFF];
        if (mask & (1<<5)) ret |= *(T*)&VRAM_G[addr & 0x1FFF];

        return ret;
    }

    template<typename T>
    T ReadVRAM_BOBJExtPal(u32 addr) const noexcept
    {
        u32 mask = VRAMMap_BOBJExtPal;

        T ret = 0;
        if (mask & (1<<8)) ret |= *(T*)&VRAM_I[addr & 0x1FFF];

        return ret;
    }

    template <u32 MappingGranularity, u32 Size>
    constexpr bool CopyLinearVRAM(u8* flat, const u32* mappings, NonStupidBitField<Size>& dirty, u64 (GPU::* const slowAccess)(u32) const noexcept) noexcept
    {
        const u32 VRAMBitsPerMapping = MappingGranularity / VRAMDirtyGranularity;

        bool change = false;

        typename NonStupidBitField<Size>::Iterator it = dirty.Begin();
        while (it != dirty.End())
        {
            u32 offset = *it * VRAMDirtyGranularity;
            u8* dst = flat + offset;
            u8* fastAccess = GetUniqueBankPtr(mappings[*it / VRAMBitsPerMapping], offset);
            if (fastAccess)
            {
                memcpy(dst, fastAccess, VRAMDirtyGranularity);
            }
            else
            {
                for (u32 i = 0; i < VRAMDirtyGranularity; i += 8)
                    *(u64*)&dst[i] = (this->*slowAccess)(offset + i);
            }
            change = true;
            it++;
        }
        return change;
    }

    u16* GetUniqueBankCBF(u32 mask, u32 offset);
    void VRAMCBFlagsSet(u32 bank, u32 block, u16 val);
    void VRAMCBFlagsClear(u32 bank, u32 block);
    void VRAMCBFlagsOr(u32 bank, u32 block, u16 val);
    void CheckCaptureStart();
    void CheckCaptureEnd();
    void SyncVRAMCaptureBlock(u32 block, bool write);
    void SyncAllVRAMCaptures();
    void GetCaptureInfo(int* info, u16** cbf, int len);

    void SetDispStatIRQ(int cpu, int num);

    bool UsesDisplayFIFO();
    void SampleDisplayFIFO(u32 offset, u32 num);

    bool VCountOverride = false;
    u16 NextVCount = 0;

    bool RunFIFO = false;

    u16 VMatch[2] {};

    std::unique_ptr<Renderer> Rend = nullptr;

    u16 VRAMCaptureBlockFlags[16];

    u16* VRAMCBF_ABG[0x20] {};
    u16* VRAMCBF_AOBJ[0x10] {};
    u16* VRAMCBF_BBG[0x8] {};
    u16* VRAMCBF_BOBJ[0x8] {};
};


struct RendererSettings
{
    // scale factor, for renderers that support upscaling
    int ScaleFactor;

    // whether to use separate threads for rendering
    bool Threaded;

    // whether to use hi-res vertex coordinates when applying upscaling
    bool HiresCoordinates;

    // "improved polygon splitting" (regular OpenGL renderer)
    bool BetterPolygons;

    // Keep the software renderer's native 6-bit channel words instead of
    // expanding them to BGRA8888.  This is used only by the MiSTer full-frame
    // path, which repacks those channels directly to scanout BGR666.
    bool PackedOutput = false;

    // Draw the two independent DS 2D engines concurrently. MiSTer's ARM
    // full-frame path uses this to keep the per-HBlank renderer below the
    // hardware scanline cadence; ordinary melonDS frontends leave it off.
    bool Parallel2D = false;

    // Reuse a software-2D line only when the complete renderer input state
    // and the relevant memory revisions are unchanged.
    bool LineCache = false;

    // Collect MiSTer full-video stage timings. Ordinary melonDS frontends
    // leave this disabled, so their renderer hot path has no timing overhead.
    bool StageProfile = false;

    // The MiSTer plane-only H3D service consumes a 3D frame only after the
    // complete-frame fence. It never waits for individual scanlines while
    // rasterization is active, so publishing 192 scanline semaphore tokens
    // adds synchronization traffic without exposing useful parallelism.
    // Ordinary melonDS and MiSTer's full-video shadow keep the streaming
    // scanline contract by leaving this disabled.
    bool FullFrame3D = false;

    // Render only GPU2D engine B. MiSTer's split-video path keeps engine A
    // and the 3D merge in FPGA while reconstructing the missing touch-screen
    // engine on ARM. Skipping engine A also prevents this auxiliary scanline
    // pass from waiting on or restarting the independent 3D raster worker.
    bool EngineBOnly = false;

    // Independent pixel policy for MiSTer's EngineBOnly replay. Disabling B
    // output must preserve register timing and display-capture VRAM effects.
    // Ordinary frontends retain their existing rendering by default.
    bool EngineBPixelsEnabled = true;

    // Cache only B composition in the paired-screen diagnostic renderer.
    // Sprite preparation still runs at its ordinary phase. Unlike LineCache,
    // this never requests a future 3D row from the preceding sprite phase.
    bool PairedBCache = false;

    // Matched MiSTer single-engine mode: draw A and mirror its completed
    // output on both physical screens. Preserve LCD lifecycle and capture.
    bool EngineAOnly = false;

    // Opt-in paired composition reuse based on exact prepared sprite pixels.
    // Sprite preparation still runs at its original phase.
    bool PreparedSpriteLineReuse = false;

    // Composition-only A reuse. Sprite preparation stays at its ordinary
    // phase; 3D rows are compared only after the normal GetLine fence.
    bool PairedACache = false;
    bool Pinball2DCache = false;
    bool TrustedPaletteRevisions = false;
};

struct ExternalRendererStageProfile
{
    u64 Scanlines = 0;
    u64 ScanlineTotalNs = 0;
    u64 Output3DNs = 0;
    u64 CacheDecisionNs = 0;
    u64 EngineANs = 0;
    u64 EngineBNs = 0;
    u64 CompositeANs = 0;
    u64 CompositeBNs = 0;
    u64 CacheCommitNs = 0;
    u64 SpritesANs = 0;
    u64 SpritesBNs = 0;
    u64 ParallelWaitNs = 0;
    u64 ParallelWaitMaxNs = 0;
    u64 ParallelTasks = 0;
    u64 ParallelWorkerSleeps = 0;
    u64 ParallelSpinCompletions = 0;
    u64 ParallelSleepFallbacks = 0;
    u64 EngineBMaxNs = 0;
    u64 SpritesBMaxNs = 0;
    u64 EngineBPixelLines = 0;
    u64 EngineBSpriteLines = 0;
    u64 CompositeFastLines[2] {};
    u64 CompositeMixedLines[2] {};
    u64 CompositeSlowLines[2] {};
    u64 ThreeDFrames = 0;
    u64 ThreeDIdenticalFrames = 0;
    u64 ThreeDCoherenceNs = 0;
    u64 ThreeDClearNs = 0;
    u64 ThreeDSetupNs = 0;
    u64 ThreeDRasterNs = 0;
    u64 ThreeDFinalPassNs = 0;
    u64 ThreeDParallelFrames = 0;
    u64 ThreeDPrimaryRasterNs = 0;
    u64 ThreeDSecondaryRasterNs = 0;
    u64 ThreeDParallelJoinNs = 0;
    u64 ThreeDAdaptiveFrames = 0;
    u64 ThreeDAdaptivePrimaryPermilleTotal = 0;
    u64 ThreeDAdaptivePrimaryPermilleMin = 0;
    u64 ThreeDAdaptivePrimaryPermilleMax = 0;
    u64 ThreeDAdaptiveSplitLineTotal = 0;
    u64 ThreeDAdaptiveSplitLineMin = 0;
    u64 ThreeDAdaptiveSplitLineMax = 0;
    u64 ThreeDBandQueueFrames = 0;
    u64 ThreeDBandQueueJobs = 0;
    u64 ThreeDBandQueueAdvancedScanlines = 0;
    u64 ThreeDBandQueueShadowFallbackFrames = 0;
    u64 ThreeDXPartitionFrames = 0;
    u64 ThreeDXPartitionSplitTotal = 0;
    u64 ThreeDXPartitionSplitMin = 0;
    u64 ThreeDXPartitionSplitMax = 0;
    u64 ThreeDRasterCancelRequests = 0;
    u64 ThreeDRasterCanceledFrames = 0;
    u64 ThreeDRasterRecoveryFrames = 0;
    u64 ThreeDPolygonFrames = 0;
    u64 ThreeDPolygons = 0;
    u64 ThreeDPolygonScanlines = 0;
    u64 ThreeDMaxPolygons = 0;
    u64 ThreeDScheduledPolygonFrames = 0;
    // Temporary raster-mode census. These counters are updated only when
    // StageProfile is enabled, leaving the release hot path untouched.
    // Mode: opaque/translucent/shadow-mask/shadow.
    u64 ThreeDModePolygons[4] {};
    u64 ThreeDModeScanlines[4] {};
    u64 ThreeDTextureFormatPolygons[8] {};
    u64 ThreeDTextureFormatScanlines[8] {};
    u64 ThreeDBlendModePolygons[4] {};
    u64 ThreeDBlendModeScanlines[4] {};
    // Depth: front-facing less/back-facing less/equal-Z/equal-W.
    u64 ThreeDDepthModePolygons[4] {};
    u64 ThreeDDepthModeScanlines[4] {};
    u64 ThreeDCachedModulatePolygons = 0;
    u64 ThreeDCachedModulateScanlines = 0;
    u64 ThreeDAntiAliasPolygons = 0;
    u64 ThreeDEdgeMarkingPolygons = 0;
    u64 ThreeDFogPolygons = 0;
};

class Renderer
{
public:
    explicit Renderer(melonDS::GPU& gpu) : GPU(gpu), BackBuffer(0) {}
    virtual ~Renderer() {}
    virtual bool Init() = 0;
    virtual void Reset() = 0;
    virtual void Stop() = 0;

    virtual void PreSavestate() {}
    virtual void PostSavestate() {}

    virtual void SetRenderSettings(RendererSettings& settings) = 0;

    // Caller owns both full-size native output planes until explicitly detached.
    // Only the replay owner may attach/detach, between completed scanlines.
    // A retained slot identifies disjoint private planes whose owner preserves
    // their pixels between detach and reacquisition. Ordinary attachment or
    // detachment invalidates this promise before any other writer uses a plane.
    virtual bool SetExternalFramebuffers(u32* top, u32* bottom, int retainedSlot = -1)
        { (void)top; (void)bottom; (void)retainedSlot; return false; }
    virtual void DrawScanline(u32 line) = 0;
    virtual void DrawSprites(u32 line) = 0;
    virtual void SetExternalLineCacheReuse(u32 line, bool engineA,
                                           bool engineB)
        { (void)line; (void)engineA; (void)engineB; }
    virtual bool GetExternalLineCacheResult(bool& engineA, bool& engineB)
        { engineA = false; engineB = false; return false; }
    virtual ExternalRendererStageProfile GetExternalRendererStageProfile() const
        { return {}; }

    virtual void Start3DRendering() { Rend3D->RenderFrame(); }
    virtual void Finish3DRendering() { Rend3D->FinishRendering(); }
    virtual void Restart3DRendering() { Rend3D->RestartFrame(); }
    virtual bool Request3DRenderingCancellation() { return false; }
    virtual bool Was3DRenderingCanceled() const { return false; }

    virtual void VBlank() = 0;
    virtual void VBlankEnd() = 0;

    virtual void AllocCapture(u32 bank, u32 start, u32 len) = 0;
    virtual void SyncVRAMCapture(u32 bank, u32 start, u32 len, bool complete) = 0;

    // a renderer may render to RAM buffers, or to something else (ie. OpenGL)
    // if the renderer uses RAM buffers, they should be 32-bit BGRA, 256x192 for each screen
    virtual bool GetFramebuffers(void** top, void** bottom) = 0;
    virtual u32* Get3DScanline(u32 line) { (void)line; return nullptr; }
    // Diagnostic-only observation of the input already consumed by 2D.
    // Unlike Get3DScanline, this must not consume another scanline token.
    virtual const u32* GetLastComposited3DLine() const { return nullptr; }
    virtual bool DumpCompleted3DInputs(const char*) const { return false; }
    virtual void Record3DPalettePhase215() {}
    virtual bool Is3DFrameIdentical() const { return false; }
    virtual bool Get3DNativeBufferHashes(u64 hashes[3]) const
        { (void)hashes; return false; }
    virtual bool GetRenderedScanlines(u32 line, u32** top, u32** bottom)
        { (void)line; (void)top; (void)bottom; return false; }
    virtual bool GetOBJBufferHashes(u64 hashes[4]) { (void)hashes; return false; }
    virtual void SwapBuffers() { BackBuffer ^= 1; }

    virtual bool NeedsShaderCompile() { return false; }
    virtual void ShaderCompileStep(int& current, int& count) {}

protected:
    melonDS::GPU& GPU;

    int BackBuffer;

    std::unique_ptr<Renderer2D> Rend2D_A;
    std::unique_ptr<Renderer2D> Rend2D_B;
    std::unique_ptr<Renderer3D> Rend3D;
};

}

#endif
