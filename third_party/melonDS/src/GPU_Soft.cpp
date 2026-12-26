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

#if defined(__ARM_NEON) && defined(__ARMEL__)
#include <arm_neon.h>
#endif
#include "NDS.h"
#include "GPU_Soft.h"
#include "GPU_ColorOp.h"
#include "NDS4MiSTer_2DTrace.h"

#include <algorithm>
#include <chrono>

namespace melonDS
{

namespace
{
using ProfileClock = std::chrono::steady_clock;

u64 profileElapsedNs(ProfileClock::time_point started)
{
    return static_cast<u64>(std::chrono::duration_cast<std::chrono::nanoseconds>(
        ProfileClock::now() - started).count());
}

ProfileClock::time_point profileStarted(bool enabled)
{
    return enabled ? ProfileClock::now() : ProfileClock::time_point {};
}
}

SoftRenderer::SoftRenderer(melonDS::NDS& nds)
    : Renderer(nds.GPU)
{
    const size_t len = 256 * 192;
    Framebuffer[0][0] = new u32[len];
    Framebuffer[0][1] = new u32[len];
    Framebuffer[1][0] = new u32[len];
    Framebuffer[1][1] = new u32[len];
    BackBuffer = 0;

    Rend2D_A = std::make_unique<SoftRenderer2D>(GPU.GPU2D_A, *this);
    Rend2D_B = std::make_unique<SoftRenderer2D>(GPU.GPU2D_B, *this);
    Rend3D = std::make_unique<SoftRenderer3D>(GPU.GPU3D, *this);
}

SoftRenderer::~SoftRenderer()
{
    SetParallel2D(false);
    delete[] Framebuffer[0][0];
    delete[] Framebuffer[0][1];
    delete[] Framebuffer[1][0];
    delete[] Framebuffer[1][1];
}

bool SoftRenderer::BorrowDawnRow(u32 line)
{
    auto& engine = *static_cast<SoftRenderer2D*>(Rend2D_B.get());
    if (line < 192 && GPU.GPU3D.IsPositionalDamageProbeEligible() && BRowStamps && BSpriteIdentity && GPU.GPU2D_B.Enabled &&
        GPU.GPU2D_B.OBJEnable && GPU.SpriteOAMWritesTracked &&
        engine.SpriteSetup && engine.SpriteRowIndex && !engine.SpriteCache &&
        !GPU.CaptureEnable && !(GPU.CaptureCnt & (1u << 31)) &&
        !NDS4MiSTer::Trace2DEnabled() && !NDS4MiSTer::CompositeLineEnabled())
    {
        const auto& snapshot = (*BSpriteIdentity)[line];
        const auto& key = CachedBSprites[line];
        if (snapshot.Valid && snapshot.Count && BRowStamps->Cached[line] &&
            key.Line == line && key.DispCnt == GPU.GPU2D_B.DispCnt &&
            key.OBJEnable == GPU.GPU2D_B.OBJEnable && key.MosaicLine == GPU.GPU2D_B.OBJMosaicLine)
        {
            // Mapping changes and pending OBJ writes take effect at this sprite phase.
            auto dirty = GPU.VRAMDirty_BOBJ.DeriveState(GPU.VRAMMap_BOBJ, GPU);
            GPU.MakeVRAMFlat_BOBJCoherent(dirty);
            if (key.VRAMEpoch == GPU.BOBJCoherencyEpoch)
            {
                engine.UpdateSpriteSetup();
                const auto& setup = *engine.SpriteSetup;
                BRowStamps->Update(setup.OAM.data(), setup.ObservedWriteEpoch);
                if (BRowStamps->Cached[line] == BRowStamps->Current[line])
                {
                    // Keep the immutable pre-mosaic row in the committed cache.
                    BRowStamps->Borrowed = line;
                    engine.NumSprites = snapshot.Count;
                    return true;
                }
            }
        }
    }
    return false;
}

void SoftRenderer::MaterializeDawnRow()
{
    if (!BRowStamps || BRowStamps->Borrowed >= 192) return;
    auto& engine = *static_cast<SoftRenderer2D*>(Rend2D_B.get());
    const auto& row = (*BSpriteIdentity)[BRowStamps->Borrowed];
    std::memcpy(engine.OBJLine, row.Pixels, sizeof(row.Pixels));
    std::memcpy(engine.OBJWindow, row.Window, sizeof(row.Window));
    BRowStamps->Borrowed = 192;
}

void SoftRenderer::InvalidateBSpriteIdentity()
{
    MaterializeDawnRow();
    if (BRowStamps)
    {
        BRowStamps->Valid = false;
        BRowStamps->Prepared = 0;
    }
    if (BSpriteIdentity)
        for (auto& entry : *BSpriteIdentity) entry.Valid = false;
}

void SoftRenderer::Reset()
{
    CachedBottomIds.fill(0);
    InvalidateExternalBMapping();
    InvalidateBSpriteIdentity();
    SetExternalFramebuffers(nullptr, nullptr);
    const size_t len = 256 * 192 * sizeof(u32);
    memset(Framebuffer[0][0], 0, len);
    memset(Framebuffer[0][1], 0, len);
    memset(Framebuffer[1][0], 0, len);
    memset(Framebuffer[1][1], 0, len);

    Rend2D_A->Reset();
    Rend2D_B->Reset();
    Rend3D->Reset();
    memset(ExternalLineCacheValid, 0, sizeof(ExternalLineCacheValid));
    memset(ExternalLineCache3DValid, 0, sizeof(ExternalLineCache3DValid));
    memset(LineCacheStateValid, 0, sizeof(LineCacheStateValid));
    PreparedASpritesValid = false;
    PreparedBSpritesValid = false;
    ExternalLineCacheReuse[0] = false;
    ExternalLineCacheReuse[1] = false;
    LastExternalLineCacheReuse[0] = false;
    LastExternalLineCacheReuse[1] = false;
    ExternalLineCacheLine = ~0u;
    Prepared3DLine = ~0u;
    PreparedLineStateLine = ~0u;
    SpriteCacheLine = ~0u;
    SpriteDrawSkipped[0] = false;
    SpriteDrawSkipped[1] = false;
    StageProfile = {};
}

void SoftRenderer::Stop()
{
    SetExternalFramebuffers(nullptr, nullptr);
    // clear framebuffers to black
    const size_t len = 256 * 192 * sizeof(u32);
    memset(Framebuffer[0][0], 0, len);
    memset(Framebuffer[0][1], 0, len);
    memset(Framebuffer[1][0], 0, len);
    memset(Framebuffer[1][1], 0, len);
}


void SoftRenderer::PreSavestate()
{
    auto rend3d = dynamic_cast<SoftRenderer3D*>(Rend3D.get());
    if (rend3d->IsThreaded())
        rend3d->SetupRenderThread();
}

void SoftRenderer::PostSavestate()
{
    CachedBottomIds.fill(0);
    InvalidateExternalBMapping();
    RetainedBRows.fill(0);
    InvalidateBSpriteIdentity();
    for (auto* renderer : {Rend2D_A.get(), Rend2D_B.get()}) {
        auto* engine = static_cast<SoftRenderer2D*>(renderer);
        engine->StandardPaletteValid = engine->StandardPaletteChecked = false;
        if (engine->TableCache) engine->TableCache->Invalidate();
        if (engine->ExtendedPalette) engine->ExtendedPalette->ValidPalettes = 0;
        if (engine->TiledRows) engine->TiledRows->Reset();
    }
    if (PairedACache)
    {
        memset(LineCacheStateValid[0], 0, sizeof(LineCacheStateValid[0]));
        memset(ExternalLineCacheValid[0], 0, sizeof(ExternalLineCacheValid[0]));
        memset(ExternalLineCache3DValid, 0, sizeof(ExternalLineCache3DValid));
    }
    PreparedASpritesValid = false;
    PreparedBSpritesValid = false;
    auto rend3d = dynamic_cast<SoftRenderer3D*>(Rend3D.get());
    if (rend3d->IsThreaded())
        rend3d->EnableRenderThread();
}


void SoftRenderer::SetRenderSettings(RendererSettings& settings)
{
    MaterializeDawnRow();
    CachedBottomIds.fill(0);
    RetainedBRows.fill(0);
    for (auto* renderer : {Rend2D_A.get(), Rend2D_B.get()})
    {
        auto* engine = static_cast<SoftRenderer2D*>(renderer);
        // DS standard BG palettes occupy the first 512-byte page of each engine.
        const u64* revision = settings.TrustedPaletteRevisions ?
            &GPU.ExternalRenderPaletteRevision[renderer == Rend2D_A.get() ? 0 : 2] : nullptr;
        if (engine->StandardPaletteRevision != revision)
        {
            engine->StandardPaletteValid = engine->StandardPaletteChecked = false;
            engine->StandardPaletteRevision = revision;
        }
        auto& cache = engine->TableCache;
        auto& palette = engine->ExtendedPalette;
        if (!settings.Pinball2DCache && GPU.GPU3D.ExpandedBGPaletteEnabled())
        {
            if (!palette) palette = std::make_unique<SoftRenderer2D::PaletteExpansion>();
        }
        else palette.reset();
        if (palette && renderer == Rend2D_A.get())
        {
            if (!engine->TiledRows) engine->TiledRows = std::make_unique<SoftRenderer2D::TiledBackgroundRows>();
        }
        else engine->TiledRows.reset();
        if (settings.Pinball2DCache && !cache)
            cache = std::make_unique<SoftRenderer2D::TableRenderCache>();
        else if (!settings.Pinball2DCache)
            cache.reset();
    }
    PreparedASpritesValid = false;
    PreparedBSpritesValid = false;
    PackedOutput = settings.PackedOutput;
    EngineBOnly = settings.EngineBOnly;
    EngineAOnly = settings.EngineAOnly && !EngineBOnly;
    EngineBPixelsEnabled = settings.EngineBPixelsEnabled;
    StageProfileEnabled = settings.StageProfile;
    // The general cache already owns B's line keys and can omit sprite work.
    // Keep its contract separate from the composition-only paired cache.
    const bool pairedBCache = settings.PairedBCache && !settings.LineCache && !EngineAOnly;
    const bool pairedACache = settings.PairedACache && !settings.LineCache &&
        !EngineBOnly && !EngineAOnly;
    const bool preparedSpriteLineReuse = settings.PreparedSpriteLineReuse &&
        pairedBCache && !EngineBOnly;
    if (preparedSpriteLineReuse)
    {
        if (!BSpriteIdentity)
            BSpriteIdentity = std::make_unique<std::array<PreparedSpriteIdentity, 192>>();
        if (!BRowStamps) BRowStamps = std::make_unique<BSpriteRowStamps>();
        InvalidateBSpriteIdentity();
    }
    else
    {
        BSpriteIdentity.reset();
        BRowStamps.reset();
    }
    if (LineCache != settings.LineCache || PairedBCache != pairedBCache ||
        PairedACache != pairedACache ||
        PreparedSpriteLineReuse != preparedSpriteLineReuse)
    {
        PreparedSpriteLineReuse = preparedSpriteLineReuse;
        LineCache = settings.LineCache;
        PairedBCache = pairedBCache;
        PairedACache = pairedACache;
        memset(LineCacheStateValid, 0, sizeof(LineCacheStateValid));
        memset(ExternalLineCacheValid, 0, sizeof(ExternalLineCacheValid));
        memset(ExternalLineCache3DValid, 0,
               sizeof(ExternalLineCache3DValid));
    }
    SetParallel2D(settings.Parallel2D);
    auto rend3d = dynamic_cast<SoftRenderer3D*>(Rend3D.get());
    rend3d->SetFullFrameCompletion(settings.FullFrame3D);
    rend3d->SetThreaded(settings.Threaded);
}

void SoftRenderer::SetParallel2D(bool enabled)
{
    if (enabled == Parallel2D) return;

    if (enabled)
    {
        Parallel2D = true;
        ParallelThread = std::thread(&SoftRenderer::Parallel2DThreadFunc, this);
        return;
    }

    WaitParallel2DTask();
    {
        std::lock_guard<std::mutex> lock(ParallelMutex);
        ParallelTask.store(Parallel2DTask::Stop, std::memory_order_release);
    }
    ParallelCondition.notify_one();
    if (ParallelThread.joinable()) ParallelThread.join();
    ParallelTask.store(Parallel2DTask::None, std::memory_order_relaxed);
    Parallel2D = false;
}

void SoftRenderer::Parallel2DThreadFunc()
{
    // Adjacent scanline tasks arrive only a few microseconds apart. Stay hot
    // for that bounded interval instead of paying two futex wakeups for every
    // line; skipped frames and VBlank gaps still fall back to a real sleep.
    constexpr u32 SpinPolls = 32768;
    for (;;)
    {
        Parallel2DTask task = ParallelTask.load(std::memory_order_acquire);
        for (u32 spin = 0;
             task == Parallel2DTask::None && spin < SpinPolls; ++spin)
            task = ParallelTask.load(std::memory_order_acquire);
        {
            if (task == Parallel2DTask::None)
            {
                if (StageProfileEnabled)
                    ++StageProfile.ParallelWorkerSleeps;
                std::unique_lock<std::mutex> lock(ParallelMutex);
                ParallelCondition.wait(lock, [this] {
                    return ParallelTask.load(std::memory_order_acquire) !=
                        Parallel2DTask::None;
                });
                task = ParallelTask.load(std::memory_order_acquire);
            }
        }

        const u32 line = ParallelLine;
        u32* const destination = ParallelDestination;

        if (task == Parallel2DTask::Stop) return;
        if (StageProfileEnabled) ++StageProfile.ParallelTasks;
        if (task == Parallel2DTask::Scanline)
        {
            const auto engineStarted = profileStarted(StageProfileEnabled);
            Rend2D_B->DrawScanline(line);
            if (StageProfileEnabled)
            {
                const u64 elapsed = profileElapsedNs(engineStarted);
                StageProfile.EngineBNs += elapsed;
                StageProfile.EngineBMaxNs = std::max(
                    StageProfile.EngineBMaxNs, elapsed);
            }
            const auto compositeStarted = profileStarted(StageProfileEnabled);
            DrawScanlineB(line, destination);
            if (StageProfileEnabled)
                StageProfile.CompositeBNs += profileElapsedNs(compositeStarted);
        }
        else
        {
            const auto spritesStarted = profileStarted(StageProfileEnabled);
            Rend2D_B->DrawSprites(line);
            if (StageProfileEnabled)
            {
                const u64 elapsed = profileElapsedNs(spritesStarted);
                StageProfile.SpritesBNs += elapsed;
                StageProfile.SpritesBMaxNs = std::max(
                    StageProfile.SpritesBMaxNs, elapsed);
            }
        }

        {
            std::lock_guard<std::mutex> lock(ParallelMutex);
            ParallelTask.store(Parallel2DTask::None, std::memory_order_release);
        }
        ParallelDone.notify_one();
    }
}

void SoftRenderer::StartParallel2DTask(
    Parallel2DTask task, u32 line, u32* destination)
{
    {
        std::lock_guard<std::mutex> lock(ParallelMutex);
        ParallelLine = line;
        ParallelDestination = destination;
        ParallelTask.store(task, std::memory_order_release);
    }
    ParallelCondition.notify_one();
}

void SoftRenderer::WaitParallel2DTask()
{
    constexpr u32 SpinPolls = 32768;
    for (u32 spin = 0; spin < SpinPolls; ++spin)
        if (ParallelTask.load(std::memory_order_acquire) ==
            Parallel2DTask::None)
        {
            if (StageProfileEnabled)
                ++StageProfile.ParallelSpinCompletions;
            return;
        }
    if (StageProfileEnabled) ++StageProfile.ParallelSleepFallbacks;
    std::unique_lock<std::mutex> lock(ParallelMutex);
    ParallelDone.wait(lock, [this] {
        return ParallelTask.load(std::memory_order_acquire) ==
            Parallel2DTask::None;
    });
}

void SoftRenderer::SetExternalLineCacheReuse(
    u32 line, bool engineA, bool engineB)
{
    ExternalLineCacheLine = line;
    ExternalLineCacheReuse[0] = engineA;
    ExternalLineCacheReuse[1] = engineB;
}

SoftRenderer::EngineLineState SoftRenderer::CaptureLineState(
    u32 engine, bool ignoreOAM) const
{
    EngineLineState state{};
    const GPU2D& source = engine == 0 ? GPU.GPU2D_A : GPU.GPU2D_B;
    state.DispCnt = source.DispCnt;
    memcpy(state.DispCntLatch, source.DispCntLatch,
           sizeof(state.DispCntLatch));
    memcpy(state.BGCnt, source.BGCnt, sizeof(state.BGCnt));
    memcpy(state.BGXPos, source.BGXPos, sizeof(state.BGXPos));
    memcpy(state.BGYPos, source.BGYPos, sizeof(state.BGYPos));
    memcpy(state.BGXRef, source.BGXRef, sizeof(state.BGXRef));
    memcpy(state.BGYRef, source.BGYRef, sizeof(state.BGYRef));
    memcpy(state.BGXRefInternal, source.BGXRefInternal,
           sizeof(state.BGXRefInternal));
    memcpy(state.BGYRefInternal, source.BGYRefInternal,
           sizeof(state.BGYRefInternal));
    memcpy(state.BGXRefReload, source.BGXRefReload,
           sizeof(state.BGXRefReload));
    memcpy(state.BGYRefReload, source.BGYRefReload,
           sizeof(state.BGYRefReload));
    memcpy(state.BGRotA, source.BGRotA, sizeof(state.BGRotA));
    memcpy(state.BGRotB, source.BGRotB, sizeof(state.BGRotB));
    memcpy(state.BGRotC, source.BGRotC, sizeof(state.BGRotC));
    memcpy(state.BGRotD, source.BGRotD, sizeof(state.BGRotD));
    memcpy(state.Win0Coords, source.Win0Coords, sizeof(state.Win0Coords));
    memcpy(state.Win1Coords, source.Win1Coords, sizeof(state.Win1Coords));
    memcpy(state.WinCnt, source.WinCnt, sizeof(state.WinCnt));
    memcpy(state.BGMosaicSize, source.BGMosaicSize,
           sizeof(state.BGMosaicSize));
    memcpy(state.OBJMosaicSize, source.OBJMosaicSize,
           sizeof(state.OBJMosaicSize));
    state.BGMosaicLine = source.BGMosaicLine;
    state.OBJMosaicLine = source.OBJMosaicLine;
    state.BlendCnt = source.BlendCnt;
    state.BlendAlpha = source.BlendAlpha;
    state.LayerEnable = source.LayerEnable;
    state.OBJEnable = source.OBJEnable;
    state.ForcedBlank = source.ForcedBlank;
    state.Win0Active = source.Win0Active;
    state.Win1Active = source.Win1Active;
    state.BGMosaicY = source.BGMosaicY;
    state.BGMosaicYMax = source.BGMosaicYMax;
    state.OBJMosaicY = source.OBJMosaicY;
    state.EVA = source.EVA;
    state.EVB = source.EVB;
    state.EVY = source.EVY;
    state.BGMosaicLatch = source.BGMosaicLatch;
    state.OBJMosaicLatch = source.OBJMosaicLatch;
    state.Enabled = source.Enabled;

    if (engine == 1 && BMemory.Tracking)
    {
        if (!BMemory.Valid)
        {
            BMemory.Banks = 0;
            auto snapshot = [&](auto& target, const auto& mappings) {
                for (unsigned i = 0; i < std::size(target); ++i)
                {
                    target[i] = static_cast<u16>(mappings[i]);
                    BMemory.Banks |= mappings[i];
                }
            };
            snapshot(BMemory.BG, GPU.VRAMMap_BBG);
            snapshot(BMemory.OBJ, GPU.VRAMMap_BOBJ);
            snapshot(BMemory.BGExt, GPU.VRAMMap_BBGExtPal);
            BMemory.OBJExt = static_cast<u16>(GPU.VRAMMap_BOBJExtPal);
            BMemory.Banks |= GPU.VRAMMap_BOBJExtPal;
        }
        if (!BMemory.Valid || BMemory.Sequence != GPU.ExternalRenderMemorySequence)
        {
            BMemory.Revision = 0;
            for (u32 banks = BMemory.Banks & 0x1ffu; banks; banks &= banks - 1)
                BMemory.Revision = std::max(BMemory.Revision,
                    GPU.ExternalRenderVRAMRevision[__builtin_ctz(banks)]);
            BMemory.Sequence = GPU.ExternalRenderMemorySequence;
            BMemory.Valid = true;
        }
        memcpy(state.BGMap, BMemory.BG, sizeof(BMemory.BG));
        memcpy(state.OBJMap, BMemory.OBJ, sizeof(BMemory.OBJ));
        memcpy(state.BGExtMap, BMemory.BGExt, sizeof(BMemory.BGExt));
        state.OBJExtMap = BMemory.OBJExt;
        state.LCDCMap = GPU.VRAMMap_LCDC;
        state.MasterBrightness = GPU.MasterBrightnessB;
        state.MemoryRevision = std::max(BMemory.Revision, std::max(
            GPU.ExternalRenderPaletteRevision[2], GPU.ExternalRenderPaletteRevision[3]));
        if (!ignoreOAM)
            state.MemoryRevision = std::max(state.MemoryRevision, std::max(
                GPU.ExternalRenderOAMRevision[2], GPU.ExternalRenderOAMRevision[3]));
        return state;
    }

    u32 bankMask = 0;
    if (engine == 0)
    {
        for (u32 i = 0; i < 32; ++i)
            state.BGMap[i] = static_cast<u16>(GPU.VRAMMap_ABG[i]);
        for (u32 i = 0; i < 16; ++i)
            state.OBJMap[i] = static_cast<u16>(GPU.VRAMMap_AOBJ[i]);
        for (u32 i = 0; i < 4; ++i)
            state.BGExtMap[i] =
                static_cast<u16>(GPU.VRAMMap_ABGExtPal[i]);
        state.OBJExtMap = GPU.VRAMMap_AOBJExtPal;
        state.MasterBrightness = GPU.MasterBrightnessA;
        for (u32 mapping : GPU.VRAMMap_ABG) bankMask |= mapping;
        for (u32 mapping : GPU.VRAMMap_AOBJ) bankMask |= mapping;
        for (u32 mapping : GPU.VRAMMap_ABGExtPal) bankMask |= mapping;
        bankMask |= GPU.VRAMMap_AOBJExtPal;
    }
    else
    {
        for (u32 i = 0; i < 8; ++i)
            state.BGMap[i] = static_cast<u16>(GPU.VRAMMap_BBG[i]);
        for (u32 i = 0; i < 8; ++i)
            state.OBJMap[i] = static_cast<u16>(GPU.VRAMMap_BOBJ[i]);
        for (u32 i = 0; i < 4; ++i)
            state.BGExtMap[i] =
                static_cast<u16>(GPU.VRAMMap_BBGExtPal[i]);
        state.OBJExtMap = GPU.VRAMMap_BOBJExtPal;
        state.MasterBrightness = GPU.MasterBrightnessB;
        for (u32 mapping : GPU.VRAMMap_BBG) bankMask |= mapping;
        for (u32 mapping : GPU.VRAMMap_BOBJ) bankMask |= mapping;
        for (u32 mapping : GPU.VRAMMap_BBGExtPal) bankMask |= mapping;
        bankMask |= GPU.VRAMMap_BOBJExtPal;
    }
    state.LCDCMap = GPU.VRAMMap_LCDC;
    const u32 firstPage = engine * 2;
    for (u32 page=firstPage; page<firstPage+2; ++page)
    {
        state.MemoryRevision = std::max(
            state.MemoryRevision, GPU.ExternalRenderPaletteRevision[page]);
        if (!ignoreOAM)
            state.MemoryRevision = std::max(
                state.MemoryRevision, GPU.ExternalRenderOAMRevision[page]);
    }
    if (engine == 0 && ((source.DispCnt >> 16) & 3u) == 2u)
        bankMask |= GPU.VRAMMap_LCDC;
    for (u32 bank=0; bank<9; ++bank)
        if (bankMask & (1u << bank))
            state.MemoryRevision = std::max(
                state.MemoryRevision, GPU.ExternalRenderVRAMRevision[bank]);
    return state;
}

void SoftRenderer::DrawScanline(u32 line)
{
    // A second draw without preparing sprites may see X-mosaiced buffers.
    const u64 preparedStamp = BRowStamps ? BRowStamps->Prepared : 0;
    if (BRowStamps) BRowStamps->Prepared = 0;
    const auto scanlineStarted = profileStarted(StageProfileEnabled);
    u32 *dstA, *dstB;
    const u32 destinationLine = line;
    if (BottomOutput && line < 192) (*BottomOutput)[line] = 0;
    const u8 physicalBit = RetainedSlotBit << unsigned(GPU.ScreenSwap);
    u8 previousPlanes = 0;
    if (RetainedSlotBit && destinationLine < RetainedBRows.size())
    {
        previousPlanes = RetainedBRows[destinationLine];
        // This draw can overwrite either physical screen, including on blanks.
        RetainedBRows[destinationLine] &= ~(3u * RetainedSlotBit);
    }
    u32 dstoffset = 256 * line;
    auto* output = ExternalFramebuffer[0] ? ExternalFramebuffer : Framebuffer[BackBuffer];
    if (GPU.ScreenSwap)
    {
        dstA = &output[0][dstoffset];
        dstB = &output[1][dstoffset];
    }
    else
    {
        dstA = &output[1][dstoffset];
        dstB = &output[0][dstoffset];
    }

    // A reused map row bypasses SoftRenderer2D::DrawScanline. Track the
    // raster before the cache lookup so even a cached row zero anchors
    // the transform. Cache keys and rendered pixels must see the same
    // origin. Restore the live registers before leaving this scanline.
    auto& g = GPU.GPU2D_B;
    using Map = SoftRenderer2D::KartMapFrame;
    struct MapRestore
    {
        melonDS::GPU2D& g;
        unsigned count = 0;
        Map::Transform saved[2];
        bool restorePalette = false;
        explicit MapRestore(melonDS::GPU2D& gpu) : g(gpu) {}
        ~MapRestore()
        {
            if (restorePalette) g.DispCnt &= ~(1u << 30);
            for (unsigned i=0; i<count; ++i)
            {
                g.BGXRefInternal[i] = saved[i].x;
                g.BGYRefInternal[i] = saved[i].y;
                g.BGRotA[i] = saved[i].a;
                g.BGRotC[i] = saved[i].c;
            }
        }
    } restore(g);
    if (GPU.GPU3D.KartMapEnabled())
    {
        auto& map = static_cast<SoftRenderer2D*>(Rend2D_B.get())->KartMap;
        const unsigned row = GPU.VCount;
        // Kart can toggle the extended BG palette while scrolling. Palette
        // selection affects color, not the affine origin. Compare only
        // the geometry mode when deciding whether the origin is valid.
        const u32 mapMode = g.DispCnt & ~(1u << 30);
        if (row >= 192 || !g.Enabled || g.ForcedBlank || EngineAOnly ||
            (mapMode != 0x11405u && mapMode != 0x11c05u) ||
            g.BGCnt[2] != 0x8412 || (g.BGCnt[3] != 0x8813 && g.BGCnt[3] != 0xa813) ||
            (g.LayerEnable & 15) != ((mapMode >> 8) & 15))
            map.next = 0;
        else
        {
            // The race map uses extended BG palettes. Its register update
            // briefly disables the palette while the map remains visible.
            // Render this row with the same palette as adjacent rows, then
            // restore the register before the next emulated access.
            if (!(g.DispCnt & (1u << 30)))
            {
                restore.restorePalette = true;
                g.DispCnt |= 1u << 30;
                PreparedLineStateLine = ~0u;
                ExternalLineCacheReuse[1] = false;
            }
            const unsigned count = (g.LayerEnable & 8) ? 2 : 1;
            auto read = [&](unsigned i) -> Map::Transform {
                return {g.BGXRefInternal[i], g.BGYRefInternal[i], g.BGRotA[i],
                        g.BGRotB[i], g.BGRotC[i], g.BGRotD[i]};
            };
            if (!row)
            {
                map.display = mapMode;
                map.control = g.BGCnt[3];
                for (unsigned i=0; i<count; ++i) map.bg[i] = read(i);
                map.next = 1;
            }
            else if (row == map.next && map.display == mapMode && map.control == g.BGCnt[3])
            {
                ++map.next;
                for (unsigned i=0; i<count; ++i)
                {
                    const auto& t = map.bg[i];
                    restore.saved[i] = read(i);
                    const s32 x = t.x + s32(row)*t.b;
                    const s32 y = t.y + s32(row)*t.d;
                    if (g.BGXRefInternal[i] == x && g.BGYRefInternal[i] == y &&
                        g.BGRotA[i] == t.a && g.BGRotC[i] == t.c) continue;
                    restore.count = i+1;
                    g.BGXRefInternal[i] = x;
                    g.BGYRefInternal[i] = y;
                    g.BGRotA[i] = t.a;
                    g.BGRotC[i] = t.c;
                }
                if (restore.count)
                {
                    // Earlier sprite lookahead captured uncorrected inputs.
                    PreparedLineStateLine = ~0u;
                    ExternalLineCacheReuse[1] = false;
                }
            }
            else map.next = 0;
        }
    }

    // The split-video renderer supplies only the missing GPU2D-B screen.
    // Keep its physical top/bottom routing through the ordinary ScreenSwap
    // mapping above, but do not touch engine A or the independent 3D worker.
    if (EngineBOnly)
    {
        line = GPU.VCount;
        if (line < 192)
        {
            if (EngineBPixelsEnabled)
            {
                // Movie playback can redraw an unchanged auxiliary screen
                // while engine A streams new LCDC pixels. Reuse B only when
                // its complete register/map state and memory revision match.
                // Capture and tracing retain the ordinary rendering path.
                const bool cacheEligible = LineCache && PackedOutput &&
                    PreparedBSpritesValid && PreparedBSprites.Line == line &&
                    GPU.ScreensEnabled && !GPU.CaptureEnable &&
                    !NDS4MiSTer::Trace2DEnabled() &&
                    !NDS4MiSTer::CompositeLineEnabled() &&
                    ((GPU.GPU2D_B.DispCnt >> 16) & 1u) == 1u;
                EngineLineState currentState {};
                bool reuseB = false;
                if (cacheEligible)
                {
                    currentState = CaptureLineState(1);
                    reuseB = LineCacheStateValid[1][line] &&
                        ExternalLineCacheValid[1][line] &&
                        memcmp(&CachedBSprites[line], &PreparedBSprites,
                               sizeof(PreparedSpriteKey)) == 0 &&
                        memcmp(&LineCacheState[1][line], &currentState,
                               sizeof(EngineLineState)) == 0;
                }
                LastExternalLineCacheReuse[0] = false;
                LastExternalLineCacheReuse[1] = reuseB;
                const auto engineBStarted = profileStarted(StageProfileEnabled);
                if (reuseB)
                {
                    // Keep flat VRAM, windows and mosaic state coherent even
                    // when the resulting pixels are already known. Sprites
                    // still run at their normal preceding-line phase.
                    if (GPU.GPU2D_B.Enabled && !GPU.GPU2D_B.ForcedBlank)
                        static_cast<SoftRenderer2D*>(Rend2D_B.get())
                            ->AdvanceLineCacheState();
                }
                else
                    Rend2D_B->DrawScanline(line);
                if (StageProfileEnabled)
                {
                    if (!reuseB) ++StageProfile.EngineBPixelLines;
                    StageProfile.EngineBNs += profileElapsedNs(engineBStarted);
                }
                const auto compositeBStarted =
                    profileStarted(StageProfileEnabled);
                if (reuseB)
                    memcpy(dstB, ExternalLineCache[1][line], 256*sizeof(u32));
                else
                    DrawScanlineB(line, dstB);
                if (StageProfileEnabled)
                    StageProfile.CompositeBNs +=
                        profileElapsedNs(compositeBStarted);
                if (cacheEligible)
                {
                    if (!reuseB)
                        memcpy(ExternalLineCache[1][line], dstB, 256*sizeof(u32));
                    LineCacheState[1][line] = currentState;
                    CachedBSprites[line] = PreparedBSprites;
                    LineCacheStateValid[1][line] = true;
                    ExternalLineCacheValid[1][line] = true;
                }
                else
                {
                    LineCacheStateValid[1][line] = false;
                    ExternalLineCacheValid[1][line] = false;
                }
                if (!GPU.ScreensEnabled)
                    memset(dstB, 0, 256 * sizeof(u32));
            }
            else
            {
                LineCacheStateValid[1][line] = false;
                ExternalLineCacheValid[1][line] = false;
                LastExternalLineCacheReuse[0] = false;
                LastExternalLineCacheReuse[1] = false;
            }

            // Display capture writes Engine A/3D/FIFO/VRAM output back into
            // VRAM even though this auxiliary renderer publishes only Engine
            // B. Reconstruct source A only for capture modes that consume it;
            // source-B-only capture must not wake the omitted Engine A/3D
            // paths. The destination VRAM can feed Engine B later in this or
            // a following frame, so skipping this side effect leaves stale
            // pixels even when the rendered Engine-B scanline itself is
            // otherwise correct.
            if (GPU.CaptureEnable)
            {
                const u32 captureSource = (GPU.CaptureCnt >> 29) & 0x3;
                if (captureSource != 1)
                {
                    const bool sourceAIs3D = GPU.CaptureCnt & (1 << 24);
                    const bool sourceAScreenUses3D =
                        !sourceAIs3D &&
                        (GPU.GPU2D_A.DispCnt & (1 << 3)) &&
                        (GPU.GPU2D_A.LayerEnable & 1);
                    if (sourceAIs3D || sourceAScreenUses3D)
                    {
                        const auto output3DStarted =
                            profileStarted(StageProfileEnabled);
                        Output3D = Rend3D->GetLine(line);
                        if (StageProfileEnabled)
                            StageProfile.Output3DNs +=
                                profileElapsedNs(output3DStarted);
                    }
                    if (!sourceAIs3D)
                    {
                        const auto engineAStarted =
                            profileStarted(StageProfileEnabled);
                        Rend2D_A->DrawScanline(line);
                        if (StageProfileEnabled)
                            StageProfile.EngineANs +=
                                profileElapsedNs(engineAStarted);
                    }
                }
                DoCapture(line);
            }
        }
        if (StageProfileEnabled)
        {
            ++StageProfile.Scanlines;
            StageProfile.ScanlineTotalNs += profileElapsedNs(scanlineStarted);
        }
        return;
    }

    // the position used for drawing operations is based on VCOUNT
    line = GPU.VCount;
    if (line < 192)
    {
        // retrieve 3D output. DrawSprites may already have waited for this
        // line while deciding whether all sprite work can be skipped.
        const auto output3DStarted = profileStarted(StageProfileEnabled);
        if (Prepared3DLine != line)
            Output3D = Rend3D->GetLine(line);
        Prepared3DLine = ~0u;
        if (StageProfileEnabled)
            StageProfile.Output3DNs += profileElapsedNs(output3DStarted);

        if (EngineAOnly)
        {
            // Use the same A renderer, final display-mode selection, master
            // brightness and capture path as dual-screen output. B has no
            // input to DS display capture (capture source B means VRAM/FIFO).
            LastExternalLineCacheReuse[0] = false;
            LastExternalLineCacheReuse[1] = false;
            const auto engineStarted = profileStarted(StageProfileEnabled);
            Rend2D_A->DrawScanline(line);
            if (StageProfileEnabled)
                StageProfile.EngineANs += profileElapsedNs(engineStarted);
            const auto compositeStarted = profileStarted(StageProfileEnabled);
            DrawScanlineA(line, dstA);
            memcpy(dstB, dstA, 256 * sizeof(u32));
            if (StageProfileEnabled)
                StageProfile.CompositeANs += profileElapsedNs(compositeStarted);
            if (GPU.CaptureEnable)
                DoCapture(line);
        }
        else
        {
        const auto cacheDecisionStarted = profileStarted(StageProfileEnabled);
        const bool cacheCommon =
            PackedOutput && GPU.ScreensEnabled &&
            !GPU.CaptureEnable && !NDS4MiSTer::Trace2DEnabled() &&
            !NDS4MiSTer::CompositeLineEnabled();
        const bool externalCacheLine = ExternalLineCacheLine == line;
        const bool cacheEligible = cacheCommon &&
            (LineCache || externalCacheLine);
        EngineLineState currentLineState[2] {};
        bool automaticReuse[2] {};
        if (cacheCommon && LineCache)
        {
            if (PreparedLineStateLine == line)
            {
                currentLineState[0] = PreparedLineState[0];
                currentLineState[1] = PreparedLineState[1];
            }
            else
            {
                currentLineState[0] = CaptureLineState(0);
                currentLineState[1] = CaptureLineState(1);
            }
            automaticReuse[0] =
                ((GPU.GPU2D_A.DispCnt >> 16) & 3u) == 1u &&
                LineCacheStateValid[0][line] &&
                memcmp(&LineCacheState[0][line], &currentLineState[0],
                       sizeof(EngineLineState)) == 0;
            automaticReuse[1] =
                ((GPU.GPU2D_B.DispCnt >> 16) & 1u) == 1u &&
                LineCacheStateValid[1][line] &&
                memcmp(&LineCacheState[1][line], &currentLineState[1],
                       sizeof(EngineLineState)) == 0;
        }
        // Match the sprite phase independently from the current composition
        // state. OAM/OBJ writes between those phases must not identify a row
        // prepared from different inputs as equal. Never request 3D here:
        // Output3D already belongs to the normal current-line completion fence.
        const bool pairedAEligible = PairedACache && cacheCommon &&
            GPU.GPU2D_A.Enabled && PreparedASpritesValid &&
            PreparedASprites.Line == line &&
            ((GPU.GPU2D_A.DispCnt >> 16) & 3u) == 1u;
        EngineLineState pairedAState {};
        bool pairedAReuse = false;
        if (pairedAEligible)
        {
            pairedAState = CaptureLineState(0);
            pairedAReuse = LineCacheStateValid[0][line] &&
                ExternalLineCacheValid[0][line] &&
                memcmp(&CachedASprites[line], &PreparedASprites,
                       sizeof(PreparedSpriteKey)) == 0 &&
                memcmp(&LineCacheState[0][line], &pairedAState,
                       sizeof(EngineLineState)) == 0 &&
                (!((GPU.GPU2D_A.DispCnt & (1u << 3)) &&
                   (GPU.GPU2D_A.LayerEnable & 1u)) ||
                 (ExternalLineCache3DValid[line] &&
                  memcmp(ExternalLineCache3D[line], Output3D,
                         256 * sizeof(u32)) == 0));
        }
        const bool reuseA = pairedAReuse || (cacheEligible &&
            (automaticReuse[0] ||
             (externalCacheLine && ExternalLineCacheReuse[0])) &&
            ExternalLineCacheValid[0][line] &&
            (!((GPU.GPU2D_A.DispCnt & (1u<<3)) &&
               (GPU.GPU2D_A.LayerEnable & 1u)) ||
             (ExternalLineCache3DValid[line] &&
              memcmp(ExternalLineCache3D[line],Output3D,
                     256*sizeof(u32))==0)));
        // B has no 3D input. Reuse its composition without full-video
        // lookahead, preserving the OBJ inputs latched at the preceding
        // sprite phase separately from the current composition registers.
        const bool pairedBEligible = PairedBCache && cacheCommon &&
            (!PreparedSpriteLineReuse || GPU.GPU2D_B.Enabled) &&
            PreparedBSpritesValid && PreparedBSprites.Line == line &&
            ((GPU.GPU2D_B.DispCnt >> 16) & 1u) == 1u;
        EngineLineState pairedBState {};
        auto* preparedB = static_cast<SoftRenderer2D*>(Rend2D_B.get());
        auto* spriteIdentity = BSpriteIdentity ? &(*BSpriteIdentity)[line] : nullptr;
        // Another line, an invalid stamp, OBJ windows or mosaic can read
        // scratch pixels even on a composition hit. Restore before those uses.
        if (BRowStamps && BRowStamps->Borrowed < 192 &&
            (BRowStamps->Borrowed != line || !preparedStamp ||
             preparedStamp != BRowStamps->Cached[line] ||
             (GPU.GPU2D_B.DispCnt & 0x8000u) || GPU.GPU2D_B.OBJMosaicSize[0]))
            MaterializeDawnRow();
        bool pairedBReuse = false;
        if (pairedBEligible)
        {
            pairedBState = CaptureLineState(1,
                PreparedSpriteLineReuse);
            pairedBReuse = LineCacheStateValid[1][line] &&
                ExternalLineCacheValid[1][line] &&
                memcmp(&CachedBSprites[line], &PreparedBSprites,
                       sizeof(PreparedSpriteKey)) == 0 &&
                memcmp(&LineCacheState[1][line], &pairedBState,
                       sizeof(EngineLineState)) == 0 &&
                (!spriteIdentity || (spriteIdentity->Valid &&
                 spriteIdentity->Count == preparedB->NumSprites &&
                 // An enabled zero-count preparation cleared both buffers.
                 (!preparedB->NumSprites ||
                  (preparedStamp && BRowStamps->Cached[line] == preparedStamp) ||
                  (memcmp(spriteIdentity->Pixels, preparedB->OBJLine,
                          sizeof(spriteIdentity->Pixels)) == 0 &&
                   memcmp(spriteIdentity->Window, preparedB->OBJWindow,
                          sizeof(spriteIdentity->Window)) == 0))));
        }
        if (!pairedBReuse) MaterializeDawnRow();
        // Snapshot raw inputs before DrawScanline/AdvanceLineCacheState can
        // apply X mosaic. A snapshot is valid only after its output commits.
        if (spriteIdentity && !pairedBReuse)
        {
            spriteIdentity->Valid = false;
            if (pairedBEligible)
            {
                if (preparedB->NumSprites)
                {
                    memcpy(spriteIdentity->Pixels, preparedB->OBJLine,
                           sizeof(spriteIdentity->Pixels));
                    memcpy(spriteIdentity->Window, preparedB->OBJWindow,
                           sizeof(spriteIdentity->Window));
                }
                spriteIdentity->Count = preparedB->NumSprites;
            }
        }
        const bool reuseB = pairedBReuse || (cacheEligible &&
            (automaticReuse[1] ||
             (externalCacheLine && ExternalLineCacheReuse[1])) &&
            ExternalLineCacheValid[1][line]);

        // A cache decision made before DrawSprites is revalidated here. If
        // any input changed between the two calls, rebuild the sprite line
        // before normal composition instead of observing stale OBJ buffers.
        if (SpriteCacheLine == line)
        {
            if (SpriteDrawSkipped[0] && !reuseA)
                Rend2D_A->DrawSprites(line);
            if (SpriteDrawSkipped[1] && !reuseB)
                Rend2D_B->DrawSprites(line);
        }
        SpriteCacheLine = ~0u;
        PreparedLineStateLine = ~0u;
        SpriteDrawSkipped[0] = false;
        SpriteDrawSkipped[1] = false;
        if (StageProfileEnabled)
            StageProfile.CacheDecisionNs +=
                profileElapsedNs(cacheDecisionStarted);

        LastExternalLineCacheReuse[0] = reuseA;
        LastExternalLineCacheReuse[1] = reuseB;
        // Coherency tracking is a renderer state transition, not pixel work.
        // It must run even when an externally proven-identical engine line is
        // reused, otherwise a later cache miss can observe stale flat VRAM.
        if (reuseA && GPU.GPU2D_A.Enabled && !GPU.GPU2D_A.ForcedBlank)
            static_cast<SoftRenderer2D*>(Rend2D_A.get())
                ->AdvanceLineCacheState();
        if (reuseB && GPU.GPU2D_B.Enabled && !GPU.GPU2D_B.ForcedBlank)
            static_cast<SoftRenderer2D*>(Rend2D_B.get())
                ->AdvanceLineCacheState();

        // A changed cache entry invalidates all copies, including detached slots.
        if (!pairedBReuse)
            RetainedBRows[line] = 0;

        // draw BG/OBJ layers
        if (Parallel2D && !reuseA && !reuseB)
        {
            StartParallel2DTask(Parallel2DTask::Scanline, line, dstB);
            const auto engineStarted = profileStarted(StageProfileEnabled);
            Rend2D_A->DrawScanline(line);
            if (StageProfileEnabled)
                StageProfile.EngineANs += profileElapsedNs(engineStarted);
            const auto compositeStarted = profileStarted(StageProfileEnabled);
            DrawScanlineA(line, dstA);
            if (StageProfileEnabled)
                StageProfile.CompositeANs += profileElapsedNs(compositeStarted);
            const auto waitStarted = profileStarted(StageProfileEnabled);
            WaitParallel2DTask();
            if (StageProfileEnabled)
            {
                const u64 elapsed = profileElapsedNs(waitStarted);
                StageProfile.ParallelWaitNs += elapsed;
                StageProfile.ParallelWaitMaxNs = std::max(
                    StageProfile.ParallelWaitMaxNs, elapsed);
            }
        }
        else
        {
            if (!reuseA)
            {
                const auto started = profileStarted(StageProfileEnabled);
                Rend2D_A->DrawScanline(line);
                if (StageProfileEnabled)
                    StageProfile.EngineANs += profileElapsedNs(started);
            }
            if (!reuseB)
            {
                const auto started = profileStarted(StageProfileEnabled);
                Rend2D_B->DrawScanline(line);
                if (StageProfileEnabled)
                    StageProfile.EngineBNs += profileElapsedNs(started);
            }

            // draw the final screen output
            if (reuseA)
                memcpy(dstA, ExternalLineCache[0][line], 256*sizeof(u32));
            else
            {
                const auto started = profileStarted(StageProfileEnabled);
                DrawScanlineA(line, dstA);
                if (StageProfileEnabled)
                    StageProfile.CompositeANs += profileElapsedNs(started);
            }
            if (reuseB)
            {
                const bool alreadyPresent = pairedBReuse && line == destinationLine &&
                    (previousPlanes & physicalBit);
                if (!alreadyPresent)
                    memcpy(dstB, ExternalLineCache[1][line], 256*sizeof(u32));
            }
            else
            {
                const auto started = profileStarted(StageProfileEnabled);
                DrawScanlineB(line, dstB);
                if (StageProfileEnabled)
                    StageProfile.CompositeBNs += profileElapsedNs(started);
            }
        }

        const auto cacheCommitStarted = profileStarted(StageProfileEnabled);
        if (cacheEligible)
        {
            if (!reuseA)
            {
                memcpy(ExternalLineCache[0][line], dstA, 256*sizeof(u32));
                ExternalLineCacheValid[0][line] = true;
            }
            if ((GPU.GPU2D_A.DispCnt & (1u<<3)) &&
                (GPU.GPU2D_A.LayerEnable & 1u))
            {
                memcpy(ExternalLineCache3D[line],Output3D,
                       256*sizeof(u32));
                ExternalLineCache3DValid[line] = true;
            }
            else
                ExternalLineCache3DValid[line] = false;
            if (LineCache)
            {
                LineCacheState[0][line] = currentLineState[0];
                LineCacheStateValid[0][line] = true;
            }
        }
        else
        {
            ExternalLineCacheValid[0][line] = false;
            ExternalLineCache3DValid[line] = false;
            LineCacheStateValid[0][line] = false;
        }
        if (pairedAEligible)
        {
            if (!pairedAReuse)
                memcpy(ExternalLineCache[0][line], dstA, 256*sizeof(u32));
            LineCacheState[0][line] = pairedAState;
            CachedASprites[line] = PreparedASprites;
            LineCacheStateValid[0][line] = true;
            ExternalLineCacheValid[0][line] = true;
            const bool uses3D = (GPU.GPU2D_A.DispCnt & (1u << 3)) &&
                (GPU.GPU2D_A.LayerEnable & 1u);
            if (uses3D)
                memcpy(ExternalLineCache3D[line], Output3D, 256*sizeof(u32));
            ExternalLineCache3DValid[line] = uses3D;
        }
        if (pairedBEligible)
        {
            // A paired hit already proved both saved snapshots and the output valid.
            if (!pairedBReuse)
            {
                memcpy(ExternalLineCache[1][line], dstB, 256*sizeof(u32));
                LineCacheState[1][line] = pairedBState;
                CachedBSprites[line] = PreparedBSprites;
                LineCacheStateValid[1][line] = true;
                ExternalLineCacheValid[1][line] = true;
                if (spriteIdentity) spriteIdentity->Valid = true;
            }
            // A fresh composition changes identity, even when the new
            // pixels happen to match. A cache hit copies the exact row.
            if (!pairedBReuse)
                CachedBottomIds[line] = BottomOutput && NextBottomId != ~std::uint64_t(0)
                    ? ++NextBottomId : 0;
            if (BottomOutput && GPU.ScreenSwap && line == destinationLine)
                (*BottomOutput)[line] = CachedBottomIds[line];
            if (BRowStamps) BRowStamps->Cached[line] = preparedStamp;
            if (physicalBit && line == destinationLine)
                RetainedBRows[line] |= physicalBit;
        }
        else if (cacheEligible)
        {
            if (!reuseB)
            {
                memcpy(ExternalLineCache[1][line], dstB, 256*sizeof(u32));
                ExternalLineCacheValid[1][line] = true;
            }
            if (LineCache)
            {
                LineCacheState[1][line] = currentLineState[1];
                LineCacheStateValid[1][line] = true;
            }
        }
        else
        {
            ExternalLineCacheValid[1][line] = false;
            LineCacheStateValid[1][line] = false;
        }
        if (StageProfileEnabled)
            StageProfile.CacheCommitNs += profileElapsedNs(cacheCommitStarted);

        // perform display capture if enabled
        if (GPU.CaptureEnable)
            DoCapture(line);
        }
    }
    else
    {
        // if scanlines outside VCOUNT range 0..191 were to be visible, fill them white
        // this may happen if VCOUNT is written to during active display
        // the actual hardware behavior depends on the screen model, and suggests that
        // no video signal is output for such scanlines

        for (int i = 0; i < 256; i++)
        {
            dstA[i] = 0x3F3F3F;
            dstB[i] = 0x3F3F3F;
        }
    }

    ExternalLineCacheReuse[0] = false;
    ExternalLineCacheReuse[1] = false;
    ExternalLineCacheLine = ~0u;

    if (GPU.ScreensEnabled)
    {
        NDS4MiSTer::EmitOutputLine(GPU.NDS.NumFrames, static_cast<u16>(line),
            GPU.ScreenSwap ? dstA : dstB, GPU.ScreenSwap ? dstB : dstA);
        // MiSTer's full-frame scanout can repack the renderer's native 6-bit
        // channel words directly. Avoid expanding every pixel only for that
        // explicit mode; ordinary melonDS frontends retain BGRA8888 output.
        if (!PackedOutput)
        {
            ExpandColor(dstA);
            ExpandColor(dstB);
        }
    }
    else
    {
        // if the screens are disabled: fill the framebuffer black
        for (int i = 0; i < 256; i++)
        {
            dstA[i] = 0xFF000000;
            dstB[i] = 0xFF000000;
        }
        NDS4MiSTer::EmitOutputLine(GPU.NDS.NumFrames, static_cast<u16>(line),
            GPU.ScreenSwap ? dstA : dstB, GPU.ScreenSwap ? dstB : dstA);
    }

    if (NDS4MiSTer::Trace2DEnabled() && line < 192)
        NDS4MiSTer::EmitTraceFramebufferScanline(GPU.NDS.NumFrames, static_cast<u16>(line),
            GPU.ScreenSwap ? dstA : dstB, GPU.ScreenSwap ? dstB : dstA);

    if (StageProfileEnabled)
    {
        ++StageProfile.Scanlines;
        StageProfile.ScanlineTotalNs += profileElapsedNs(scanlineStarted);
    }
}

void SoftRenderer::DrawSprites(u32 line)
{
    // A disabled engine keeps the last prepared buffers. A new enabled
    // preparation overwrites them completely, including empty rows.
    if (BRowStamps && BRowStamps->Borrowed < 192) {
        if (!GPU.GPU2D_B.Enabled) MaterializeDawnRow();
        else BRowStamps->Borrowed = 192;
    }
    if (BRowStamps) BRowStamps->Prepared = 0;
    if (EngineBOnly)
    {
        const u32 captureSource = (GPU.CaptureCnt >> 29) & 0x3;
        const bool captureUsesEngineA =
            (GPU.CaptureEnable || (GPU.CaptureCnt & (1 << 31))) &&
            captureSource != 1 && !(GPU.CaptureCnt & (1 << 24));
        if (captureUsesEngineA)
        {
            const auto spritesStarted = profileStarted(StageProfileEnabled);
            Rend2D_A->DrawSprites(line);
            if (StageProfileEnabled)
                StageProfile.SpritesANs +=
                    profileElapsedNs(spritesStarted);
        }
        if (EngineBPixelsEnabled)
        {
            const auto spritesStarted = profileStarted(StageProfileEnabled);
            Rend2D_B->DrawSprites(line);
            // DrawSprites has completed flat-OBJ coherency, so this epoch
            // covers mapping and direct-flat changes as well as VRAM writes.
            // Its inputs are OAM, OBJ VRAM, DispCnt, OBJEnable, line and the
            // latched Y-mosaic line. Palette lookup, windows, blending and
            // X-mosaic occur at composition and stay in CaptureLineState.
            PreparedBSpritesValid = LineCache && line < 192 &&
                GPU.GPU2D_B.Enabled;
            if (PreparedBSpritesValid)
                PreparedBSprites = {
                    std::max(GPU.ExternalRenderOAMRevision[2],
                             GPU.ExternalRenderOAMRevision[3]),
                    GPU.BOBJCoherencyEpoch, GPU.GPU2D_B.DispCnt,
                    GPU.GPU2D_B.OBJMosaicLine, line, GPU.GPU2D_B.OBJEnable};
            // A disabled engine retains old OBJ buffers; do not infer their
            // potentially post-composition contents from current registers.
            if (StageProfileEnabled)
            {
                ++StageProfile.EngineBSpriteLines;
                StageProfile.SpritesBNs += profileElapsedNs(spritesStarted);
            }
        }
        return;
    }
    if (EngineAOnly)
    {
        PreparedASpritesValid = false;
        PreparedBSpritesValid = false;
        const auto started = profileStarted(StageProfileEnabled);
        Rend2D_A->DrawSprites(line);
        if (StageProfileEnabled)
            StageProfile.SpritesANs += profileElapsedNs(started);
        return;
    }
    SpriteCacheLine = ~0u;
    PreparedLineStateLine = ~0u;
    SpriteDrawSkipped[0] = false;
    SpriteDrawSkipped[1] = false;

    const bool cacheCommon =
        LineCache && PackedOutput && line < 192 &&
        GPU.ScreensEnabled && !GPU.CaptureEnable &&
        !NDS4MiSTer::Trace2DEnabled() &&
        !NDS4MiSTer::CompositeLineEnabled();
    if (cacheCommon)
    {
        PreparedLineState[0] = CaptureLineState(0);
        PreparedLineState[1] = CaptureLineState(1);
        PreparedLineStateLine = line;
        const EngineLineState& stateA = PreparedLineState[0];
        const EngineLineState& stateB = PreparedLineState[1];
        Output3D = Rend3D->GetLine(line);
        Prepared3DLine = line;
        SpriteCacheLine = line;
        SpriteDrawSkipped[0] =
            ((GPU.GPU2D_A.DispCnt >> 16) & 3u) == 1u &&
            LineCacheStateValid[0][line] &&
            ExternalLineCacheValid[0][line] &&
            memcmp(&LineCacheState[0][line], &stateA,
                   sizeof(EngineLineState)) == 0 &&
            (!((GPU.GPU2D_A.DispCnt & (1u << 3)) &&
               (GPU.GPU2D_A.LayerEnable & 1u)) ||
             (ExternalLineCache3DValid[line] &&
              memcmp(ExternalLineCache3D[line], Output3D,
                     256 * sizeof(u32)) == 0));
        SpriteDrawSkipped[1] =
            ((GPU.GPU2D_B.DispCnt >> 16) & 1u) == 1u &&
            LineCacheStateValid[1][line] &&
            ExternalLineCacheValid[1][line] &&
            memcmp(&LineCacheState[1][line], &stateB,
                   sizeof(EngineLineState)) == 0;
    }

    if (Parallel2D && !SpriteDrawSkipped[0] && !SpriteDrawSkipped[1])
    {
        StartParallel2DTask(Parallel2DTask::Sprites, line);
        const auto spritesStarted = profileStarted(StageProfileEnabled);
        Rend2D_A->DrawSprites(line);
        if (StageProfileEnabled)
            StageProfile.SpritesANs += profileElapsedNs(spritesStarted);
        const auto waitStarted = profileStarted(StageProfileEnabled);
        WaitParallel2DTask();
        if (StageProfileEnabled)
        {
            const u64 elapsed = profileElapsedNs(waitStarted);
            StageProfile.ParallelWaitNs += elapsed;
            StageProfile.ParallelWaitMaxNs = std::max(
                StageProfile.ParallelWaitMaxNs, elapsed);
        }
    }
    else
    {
        if (!SpriteDrawSkipped[0])
        {
            const auto started = profileStarted(StageProfileEnabled);
            Rend2D_A->DrawSprites(line);
            if (StageProfileEnabled)
                StageProfile.SpritesANs += profileElapsedNs(started);
        }
        if (!SpriteDrawSkipped[1])
        {
            const auto started = profileStarted(StageProfileEnabled);
            if (!BRowStamps || !BorrowDawnRow(line))
                Rend2D_B->DrawSprites(line);
            if (StageProfileEnabled)
                StageProfile.SpritesBNs += profileElapsedNs(started);
        }
    }
    if (PairedACache)
    {
        PreparedASpritesValid = line < 192 && GPU.GPU2D_A.Enabled;
        if (PreparedASpritesValid)
            PreparedASprites = {
                std::max(GPU.ExternalRenderOAMRevision[0],
                         GPU.ExternalRenderOAMRevision[1]),
                GPU.AOBJCoherencyEpoch, GPU.GPU2D_A.DispCnt,
                GPU.GPU2D_A.OBJMosaicLine, line, GPU.GPU2D_A.OBJEnable};
    }
    if (PairedBCache)
    {
        // All OBJ work has completed (including a parallel worker, if used).
        // No GetLine call belongs here: matched 3D starts only at line zero.
        PreparedBSpritesValid = line < 192 && GPU.GPU2D_B.Enabled;
        if (PreparedBSpritesValid)
        {
            if (BRowStamps)
            {
                auto& engine = *static_cast<SoftRenderer2D*>(Rend2D_B.get());
                if (GPU.SpriteOAMWritesTracked && !SpriteDrawSkipped[1] &&
                    GPU.GPU2D_B.OBJEnable && engine.SpriteSetup && engine.SpriteSetup->Valid &&
                    engine.SpriteRowIndex && !engine.SpriteCache &&
                    !GPU.CaptureEnable && !(GPU.CaptureCnt & (1u << 31)) &&
                    !NDS4MiSTer::Trace2DEnabled() && !NDS4MiSTer::CompositeLineEnabled())
                {
                    const auto& setup = *engine.SpriteSetup;
                    BRowStamps->Update(setup.OAM.data(), setup.ObservedWriteEpoch);
                    BRowStamps->Prepared = BRowStamps->Current[line];
                }
                else BRowStamps->Valid = false;
            }
            PreparedBSprites = {
                PreparedSpriteLineReuse ? 0 : std::max(GPU.ExternalRenderOAMRevision[2],
                                     GPU.ExternalRenderOAMRevision[3]),
                GPU.BOBJCoherencyEpoch, GPU.GPU2D_B.DispCnt,
                GPU.GPU2D_B.OBJMosaicLine, line, GPU.GPU2D_B.OBJEnable};
        }
    }
}

void SoftRenderer::DrawScanlineA(u32 line, u32* dst)
{
    u32 dispcnt = GPU.GPU2D_A.DispCnt;
    switch ((dispcnt >> 16) & 0x3)
    {
    case 0: // screen off
        {
            for (int i = 0; i < 256; i++)
                dst[i] = 0x3F3F3F;
        }
        return;

    case 1: // regular display
        {
            for (int i = 0; i < 256; i+=2)
                *(u64*)&dst[i] = *(u64*)&Output2D[0][i];
        }
        break;

    case 2: // VRAM display
        {
            u32 vrambank = (dispcnt >> 18) & 0x3;
            if (GPU.VRAMMap_LCDC & (1<<vrambank))
            {
                u16* vram = (u16*)GPU.VRAM[vrambank];
                vram = &vram[line * 256];

                for (int i = 0; i < 256; i++)
                {
                    u16 color = vram[i];
                    u8 r = (color & 0x001F) << 1;
                    u8 g = (color & 0x03E0) >> 4;
                    u8 b = (color & 0x7C00) >> 9;

                    dst[i] = r | (g << 8) | (b << 16);
                }
            }
            else
            {
                for (int i = 0; i < 256; i++)
                    dst[i] = 0;
            }
        }
        break;

    case 3: // FIFO display
        {
            for (int i = 0; i < 256; i++)
            {
                u16 color = GPU.DispFIFOBuffer[i];
                u8 r = (color & 0x001F) << 1;
                u8 g = (color & 0x03E0) >> 4;
                u8 b = (color & 0x7C00) >> 9;

                dst[i] = r | (g << 8) | (b << 16);
            }
        }
        break;
    }

    ApplyMasterBrightness(GPU.MasterBrightnessA, dst);
}

void SoftRenderer::DrawScanlineB(u32 line, u32* dst)
{
    u32 dispcnt = GPU.GPU2D_B.DispCnt;
    switch ((dispcnt >> 16) & 0x1)
    {
    case 0: // screen off
        {
            for (int i = 0; i < 256; i++)
                dst[i] = 0xFF3F3F3F;
        }
        return;

    case 1: // regular display
        {
            for (int i = 0; i < 256; i+=2)
                *(u64*)&dst[i] = *(u64*)&Output2D[1][i];
        }
        break;
    }

    ApplyMasterBrightness(GPU.MasterBrightnessB, dst);
}

#if defined(__ARM_NEON) && defined(__ARMEL__)
// The two Kart preview modes copy all 256 engine-A pixels into LCDC.
// Keep bits 1..5 per channel and set bit 15 for any nonzero alpha.
static inline void PackKartCamera(u16* dst, const u32* src)
{
    for (unsigned i = 0; i < 256; i += 8)
    {
        const auto rgba = vld4_u8(reinterpret_cast<const u8*>(src+i));
        const auto r = vshrq_n_u16(vmovl_u8(rgba.val[0]), 1);
        const auto g = vshrq_n_u16(vmovl_u8(rgba.val[1]), 1);
        const auto b = vshrq_n_u16(vmovl_u8(rgba.val[2]), 1);
        const auto a = vmovl_u8(vcgt_u8(rgba.val[3], vdup_n_u8(0)));
        auto value = vsliq_n_u16(r, g, 5);
        value = vsliq_n_u16(value, b, 10);
        vst1q_u16(dst+i, vsliq_n_u16(value, a, 15));
    }
}
#endif

void SoftRenderer::DoCapture(u32 line)
{
    u32 captureCnt = GPU.CaptureCnt;

    u32 width, height;
    u32 sz = (captureCnt >> 20) & 0x3;
    if (sz == 0)
    {
        width = 128;
        height = 128;
    }
    else
    {
        width = 256;
        height = 64 * sz;
    }

    if (line >= height)
        return;

    u32 dstvram = (captureCnt >> 16) & 0x3;
    if (!(GPU.VRAMMap_LCDC & (1<<dstvram)))
        return;

    u16* dst = (u16*)GPU.VRAM[dstvram];
    u32 dstaddr = (((captureCnt >> 18) & 0x3) << 14) + (line * width);
    dst += (dstaddr & 0xFFFF);

    u32* srcA;
    if (captureCnt & (1<<24))
        srcA = Output3D;
    else
        srcA = Output2D[0];

    u16* srcB = nullptr;
    if (captureCnt & (1<<25))
        srcB = GPU.DispFIFOBuffer;
    else
    {
        u32 dispcnt = GPU.GPU2D_A.DispCnt;
        u32 srcvram = (dispcnt >> 18) & 0x3;
        if (GPU.VRAMMap_LCDC & (1<<srcvram))
        {
            srcB = (u16*)GPU.VRAM[srcvram];

            u32 offset = line * 256;
            if (((dispcnt >> 16) & 0x3) != 2)
                offset += (((captureCnt >> 26) & 0x3) << 14);

            srcB += (offset & 0xFFFF);
        }
    }

    static_assert(VRAMDirtyGranularity == 512);
    GPU.VRAMDirty[dstvram][(dstaddr * 2) / VRAMDirtyGranularity] = true;

    switch ((captureCnt >> 29) & 0x3)
    {
    case 0: // source A
        {
#if defined(__ARM_NEON) && defined(__ARMEL__)
            if ((captureCnt == 0x80320010u || captureCnt == 0x80330010u) &&
                GPU.GPU3D.KartMapEnabled())
            {
                PackKartCamera(dst, srcA);
                break;
            }
#endif
            for (u32 i = 0; i < width; i++)
            {
                u32 val = srcA[i];

                u32 r = (val >> 1) & 0x1F;
                u32 g = (val >> 9) & 0x1F;
                u32 b = (val >> 17) & 0x1F;
                u32 a = ((val >> 24) != 0) ? 0x8000 : 0;

                dst[i] = r | (g << 5) | (b << 10) | a;
            }
        }
        break;

    case 1: // source B
        {
            if (srcB)
            {
                for (u32 i = 0; i < width; i++)
                    dst[i] = srcB[i];
            }
            else
            {
                for (u32 i = 0; i < width; i++)
                    dst[i] = 0;
            }
        }
        break;

    case 2: // sources A+B
    case 3:
        {
            u32 eva = captureCnt & 0x1F;
            u32 evb = (captureCnt >> 8) & 0x1F;

            // checkme
            if (eva > 16) eva = 16;
            if (evb > 16) evb = 16;

            if (srcB)
            {
                for (u32 i = 0; i < width; i++)
                {
                    u32 val = srcA[i];

                    u32 rA = (val >> 1) & 0x1F;
                    u32 gA = (val >> 9) & 0x1F;
                    u32 bA = (val >> 17) & 0x1F;
                    u32 aA = ((val >> 24) != 0) ? 1 : 0;

                    val = srcB[i];

                    u32 rB = val & 0x1F;
                    u32 gB = (val >> 5) & 0x1F;
                    u32 bB = (val >> 10) & 0x1F;
                    u32 aB = val >> 15;

                    u32 rD = ((rA * aA * eva) + (rB * aB * evb) + 8) >> 4;
                    u32 gD = ((gA * aA * eva) + (gB * aB * evb) + 8) >> 4;
                    u32 bD = ((bA * aA * eva) + (bB * aB * evb) + 8) >> 4;
                    u32 aD = (eva>0 ? aA : 0) | (evb>0 ? aB : 0);

                    if (rD > 0x1F) rD = 0x1F;
                    if (gD > 0x1F) gD = 0x1F;
                    if (bD > 0x1F) bD = 0x1F;

                    dst[i] = rD | (gD << 5) | (bD << 10) | (aD << 15);
                }
            }
            else
            {
                for (u32 i = 0; i < width; i++)
                {
                    u32 val = srcA[i];

                    u32 rA = (val >> 1) & 0x1F;
                    u32 gA = (val >> 9) & 0x1F;
                    u32 bA = (val >> 17) & 0x1F;
                    u32 aA = ((val >> 24) != 0) ? 1 : 0;

                    u32 rD = ((rA * aA * eva) + 8) >> 4;
                    u32 gD = ((gA * aA * eva) + 8) >> 4;
                    u32 bD = ((bA * aA * eva) + 8) >> 4;
                    u32 aD = (eva>0 ? aA : 0);

                    dst[i] = rD | (gD << 5) | (bD << 10) | (aD << 15);
                }
            }
        }
        break;
    }
}

void SoftRenderer::ApplyMasterBrightness(u16 regval, u32* dst)
{
    u16 mode = regval >> 14;
    if (mode == 1)
    {
        // up
        u32 factor = regval & 0x1F;
        if (factor > 16) factor = 16;

        for (int i = 0; i < 256; i++)
            dst[i] = ColorBrightnessUp(dst[i], factor, 0x0);
    }
    else if (mode == 2)
    {
        // down
        u32 factor = regval & 0x1F;
        if (factor > 16) factor = 16;

        for (int i = 0; i < 256; i++)
            dst[i] = ColorBrightnessDown(dst[i], factor, 0xF);
    }
}

void SoftRenderer::ExpandColor(u32* dst)
{
    // convert to 32-bit BGRA
    // note: 32-bit RGBA would be more straightforward, but
    // BGRA seems to be more compatible (Direct2D soft, cairo...)
    for (int i = 0; i < 256; i+=2)
    {
        u64 c = *(u64*)&dst[i];

        u64 r = (c << 18) & 0xFC000000FC0000;
        u64 g = (c << 2) & 0xFC000000FC00;
        u64 b = (c >> 14) & 0xFC000000FC;
        c = r | g | b;

        *(u64*)&dst[i] = c | ((c & 0x00C0C0C000C0C0C0) >> 6) | 0xFF000000FF000000;
    }
}


bool SoftRenderer::GetFramebuffers(void** top, void** bottom)
{
    int frontbuf = BackBuffer ^ 1;
    *top = Framebuffer[frontbuf][0];
    *bottom = Framebuffer[frontbuf][1];
    return true;
}

void SoftRenderer::BSpriteRowStamps::MarkSprite(const u16* attributes)
{
    static constexpr unsigned widths[] =
        {8,16,8,8,16,32,8,8,32,32,16,8,64,64,32,8};
    static constexpr unsigned heights[] =
        {8,8,16,8,16,8,32,8,32,16,32,8,64,32,64,8};
    const unsigned a0 = attributes[0], a1 = attributes[1];
    const unsigned type = (a0 >> 8) & 3;
    const unsigned size = (a0 >> 14) | ((a1 & 0xC000) >> 12);
    const int x = int(a1 & 255) - ((a1 & 256) ? 256 : 0);
    if (type == 2 || x + int(widths[size] << (type == 3)) <= 0)
        return;
    const unsigned height = heights[size] << (type == 3);
    for (unsigned dy=0; dy<height; ++dy)
    {
        const unsigned line = (a0 + dy) & 255;
        if (line < Current.size()) Current[line] = Generation;
    }
}

void SoftRenderer::BSpriteRowStamps::Update(const u8* oam, u64 writeEpoch)
{
    if (Valid && writeEpoch == WriteEpoch) return;
    WriteEpoch = writeEpoch;
    if (Valid && std::memcmp(OAM.data(), oam, sizeof(OAM)) == 0) return;
    if (!Valid || ++Generation == 0)
    {
        Generation = 1;
        Current.fill(Generation);
        Cached.fill(0);
        std::memcpy(OAM.data(), oam, sizeof(OAM));
        Valid = true;
        return;
    }

    std::array<u16,512> next;
    std::memcpy(next.data(), oam, sizeof(next));
    u32 changedMatrices = 0;
    for (unsigned n=0; n<128; ++n)
        if (OAM[4*n+3] != next[4*n+3])
            changedMatrices |= 1u << (n/4);
    for (unsigned n=0; n<128; ++n)
    {
        const u16* before = &OAM[n*4];
        const u16* after = &next[n*4];
        const bool changed = before[0] != after[0] || before[1] != after[1] ||
            before[2] != after[2];
        // A matrix is stored in the fourth words of four OAM entries and can
        // be used by a sprite elsewhere in the table, including a moving one.
        for (const u16* obj : {before,after})
            if (changed || ((obj[0] & 256) && (changedMatrices & (1u << ((obj[1] >> 9) & 31)))))
                MarkSprite(obj);
    }
    OAM = next;
}

}
