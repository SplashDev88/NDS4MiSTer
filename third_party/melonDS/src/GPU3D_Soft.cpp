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

#include <limits>
#include "GPU3D_Soft.h"
#include "../../../tools/fpga3d/compact_renderer.h"
#include "../../../tools/fpga3d/packed_perspective.h"
#include "NDS4MiSTerBackgroundRows.h"
#include "NDS4MiSTerBackgroundSpans.h"
#include "GPU3D_Diagnostic.h"
#include "NDS4MiSTerSolidSpan.h"
#include "NDS4MiSTerApproxFactor.h"
#include "NDS4MiSTerNeutralWhite.h"
#include <ctime>

#include <algorithm>
#if defined(__ARM_NEON)
#include <arm_neon.h>
#endif
#include <cassert>
#include <chrono>
#include <cstdlib>
#include <sstream>
#include <stdio.h>
#include <string.h>
#include <thread>
#if defined(__linux__)
#include <pthread.h>
#include <sched.h>
#endif
#include "NDS.h"
#include "GPU.h"
#include "GPU_Soft.h"

namespace melonDS
{

namespace
{
using Renderer3DProfileClock = std::chrono::steady_clock;

Renderer3DProfileClock::time_point renderer3DProfileStarted(bool enabled)
{
    return enabled ? Renderer3DProfileClock::now() :
        Renderer3DProfileClock::time_point {};
}

u64 renderer3DProfileElapsedNs(
    Renderer3DProfileClock::time_point started)
{
    return static_cast<u64>(std::chrono::duration_cast<std::chrono::nanoseconds>(
        Renderer3DProfileClock::now() - started).count());
}

u64 renderer3DClockNowNs()
{
    return static_cast<u64>(std::chrono::duration_cast<std::chrono::nanoseconds>(
        Renderer3DProfileClock::now().time_since_epoch()).count());
}

// For NSMB, put polygon setup on the CPU that will block waiting for
// its output. The packet reader shares CPU0 with the shorter worker.
// Capture each worker's established placement for subsequent cartridges.
struct CastlePlacement {
#if defined(__linux__)
    cpu_set_t saved{};
    bool moved=false;
    void apply(bool castle, unsigned cpu) {
        if (moved == castle) return;
        cpu_set_t set;
        if (castle) {
            if (pthread_getaffinity_np(pthread_self(),sizeof(saved),&saved)) return;
            CPU_ZERO(&set);
            CPU_SET(cpu,&set);
        } else set=saved;
        if (!pthread_setaffinity_np(pthread_self(),sizeof(set),&set)) {
            moved=castle;
            std::fprintf(stderr,"NSMB raster placement %u active=%u\n",cpu,unsigned(moved));
        }
    }
#else
    void apply(bool,unsigned) {}
#endif
};

void bindParallelRasterToSecondCpu()
{
#if defined(__linux__)
    cpu_set_t affinity;
    CPU_ZERO(&affinity);
    CPU_SET(1, &affinity);
    // Affinity is an optimization, not a correctness requirement. Desktop
    // tests and unusual Linux hosts may expose only one CPU; let their normal
    // scheduler run the deterministic worker instead of failing startup.
    (void)pthread_setaffinity_np(
        pthread_self(), sizeof(affinity), &affinity);
#endif
}

// FPGA command preparation does not use the parallel software raster worker.
// Let it use CPU1 while CPU0 services the guest and packet intake. Restore the
// caller's placement before returning to software rendering or waiting for a
// new frame; otherwise software fallback would put both raster workers on CPU1.
class FpgaPreparationAffinity
{
public:
    FpgaPreparationAffinity()
    {
#if defined(__linux__) && defined(__arm__)
        if (pthread_getaffinity_np(pthread_self(), sizeof(previous), &previous))
            return;
        cpu_set_t target;
        CPU_ZERO(&target);
        CPU_SET(1, &target);
        changed = !CPU_EQUAL(&previous, &target) &&
            pthread_setaffinity_np(pthread_self(), sizeof(target), &target) == 0;
#endif
    }
    ~FpgaPreparationAffinity()
    {
#if defined(__linux__) && defined(__arm__)
        if (changed)
            (void)pthread_setaffinity_np(pthread_self(), sizeof(previous), &previous);
#endif
    }
    FpgaPreparationAffinity(const FpgaPreparationAffinity&) = delete;
    FpgaPreparationAffinity& operator=(const FpgaPreparationAffinity&) = delete;
private:
#if defined(__linux__) && defined(__arm__)
    cpu_set_t previous;
    bool changed = false;
#endif
};
}

void RenderThreadFunc();


void SoftRenderer3D::StopRenderThread()
{
    if (RenderThreadRunning.load(std::memory_order_relaxed))
    {
        // Tell the render thread to stop drawing new frames, and finish up the current one.
        RenderThreadRunning = false;

        Platform::Semaphore_Post(Sema_RenderStart);

        Platform::Thread_Wait(RenderThread);
        Platform::Thread_Free(RenderThread);
        RenderThread = nullptr;
    }

    // Keep the band worker alive until the primary renderer has completed or
    // abandoned its current frame. The primary may be waiting for this exact
    // worker at the raster join when shutdown is requested.
    if (ParallelRasterThreadRunning.load(std::memory_order_relaxed))
    {
        ParallelRasterThreadRunning = false;
        Platform::Semaphore_Post(Sema_ParallelRasterStart);
        Platform::Thread_Wait(ParallelRasterThread);
        Platform::Thread_Free(ParallelRasterThread);
        ParallelRasterThread = nullptr;
    }
}

void SoftRenderer3D::SetupRenderThread()
{
    if (Threaded)
    {
        if (DualCoreRaster &&
            !ParallelRasterThreadRunning.load(std::memory_order_relaxed))
        {
            ParallelRasterThreadRunning = true;
            ParallelRasterThread = Platform::Thread_Create([this]() {
                ParallelRasterThreadFunc();
            });
        }
        if (!RenderThreadRunning.load(std::memory_order_relaxed))
        { // If the render thread isn't already running...
            RenderThreadRunning = true; // "Time for work, render thread!"
            RenderThread = Platform::Thread_Create([this]() {
                RenderThreadFunc();
            });
        }

        // "Be on standby, but don't start rendering until I tell you to!"
        Platform::Semaphore_Reset(Sema_RenderStart);

        // "Oh, sorry, were you already in the middle of a frame from the last iteration?"
        if (RenderThreadRendering)
            // "Tell me when you're done, I'll wait here."
            Platform::Semaphore_Wait(Sema_RenderDone);

        // "All good? Okay, let me give you your training."
        // "(Maybe you're still the same thread, but I have to tell you this stuff anyway.)"

        // "This is the signal you'll send when you're done with a frame."
        // "I'll listen for it when I need to show something to the frontend."
        Platform::Semaphore_Reset(Sema_RenderDone);

        // "This is the signal I'll send when I want you to start rendering."
        // "Don't do anything until you get the message."
        Platform::Semaphore_Reset(Sema_RenderStart);

        // "This is the signal you'll send every time you finish drawing a line."
        // "I might need some of your scanlines before you finish the whole buffer,"
        // "so let me know as soon as you're done with each one."
        Platform::Semaphore_Reset(Sema_ScanlineCount);
        if (DualCoreRaster)
        {
            Platform::Semaphore_Reset(Sema_ParallelRasterStart);
            Platform::Semaphore_Reset(Sema_ParallelRasterDone);
        }
    }
    else
    {
        StopRenderThread();
    }
}

void SoftRenderer3D::EnableRenderThread()
{
    DeferredWhiteRaster = false;
    // Restart/load/settings callers have joined the preceding job. They did
    // not pass through RenderFrame, so never inherit its reuse mask.
    InvalidateBackgroundRows();
    if (Threaded && Sema_RenderStart)
    {
        RenderFrameFinished = false;
        Platform::Semaphore_Post(Sema_RenderStart);
    }
}

SoftRenderer3D::SoftRenderer3D(melonDS::GPU3D& gpu3D, SoftRenderer& parent) noexcept
    : Renderer3D(gpu3D), Parent(parent),
      TextureCache(gpu3D.GPU, SoftTexcacheLoader())
{
    if(const char* v=std::getenv("NDS4MISTER_TEXTURE_HISTORY"))
        TextureHistoryEnabled=std::strcmp(v,"1")==0;
    // Opt-in quality experiments affect only the software renderer. Keep the
    // guest register and latched geometry state intact (including reuse checks).
    const auto enabled = [](const char* name) {
        const char* value = std::getenv(name);
        return value && std::strcmp(value, "1") == 0;
    };
    PositionalDamageProbe = enabled("NDS4MISTER_POSITIONAL_DAMAGE_PROBE");
    DisabledEffectBits =
        (enabled("NDS4MISTER_DISABLE_3D_AA") ? (1u << 4) : 0) |
        (enabled("NDS4MISTER_DISABLE_3D_EDGE") ? (1u << 5) : 0) |
        (enabled("NDS4MISTER_DISABLE_3D_FOG") ? (1u << 7) : 0);
    DropShadowsRequested = enabled("NDS4MISTER_DISABLE_3D_SHADOWS");
    DropShadows = DropShadowsRequested;
    if (const char* choice = std::getenv("NDS4MISTER_NEUTRAL_WHITE"))
        NeutralWhiteOverride = std::strcmp(choice, "auto") == 0 ? -1 :
            (std::strcmp(choice, "1") == 0 ? 1 : 0);
    if (const char* choice = std::getenv("NDS4MISTER_APPROX_FACTORS"))
        ApproximateFactorsOverride = std::strcmp(choice, "auto") == 0 ? -1 :
            (std::strcmp(choice, "1") == 0 ? 1 : 0);
    // Read the diagnostic override once; cartridge policy follows each session.
    if (const char* choice = std::getenv("NDS4MISTER_SOLID_SPANS"))
        SolidSpansOverride = std::strcmp(choice, "auto") == 0 ? -1 :
            (std::strcmp(choice, "1") == 0 ? 1 : 0);
    AlternateRowsRequested = enabled("NDS4MISTER_ALTERNATE_3D_ROWS");
    Sema_RenderStart = Platform::Semaphore_Create();
    Sema_RenderDone = Platform::Semaphore_Create();
    Sema_ScanlineCount = Platform::Semaphore_Create();
    Sema_ParallelRasterStart = Platform::Semaphore_Create();
    Sema_ParallelRasterDone = Platform::Semaphore_Create();

    RenderThreadRunning = false;
    RenderThreadRendering = false;
    RenderThread = nullptr;
    ParallelRasterThreadRunning = false;
    ParallelRasterThread = nullptr;
    const char* dualCoreRaster = std::getenv("NDS4MISTER_DUAL_CORE_3D");
    DualCoreRaster = dualCoreRaster && strcmp(dualCoreRaster, "0") != 0;
    const char* parallelClear = std::getenv("NDS4MISTER_PARALLEL_CLEAR");
    ParallelClear = parallelClear && strcmp(parallelClear, "1") == 0;
    const char* parallelFinal = std::getenv("NDS4MISTER_PARALLEL_FINAL_PASS");
    ParallelFinalPass = parallelFinal && strcmp(parallelFinal, "1") == 0;
    const char* adaptiveRasterSplit =
        std::getenv("NDS4MISTER_ADAPTIVE_RASTER_SPLIT");
    AdaptiveRasterSplit = DualCoreRaster && adaptiveRasterSplit &&
        strcmp(adaptiveRasterSplit, "0") != 0;
    const char* rasterBandQueue =
        std::getenv("NDS4MISTER_RASTER_BAND_QUEUE");
    RasterBandQueue = DualCoreRaster && rasterBandQueue &&
        strcmp(rasterBandQueue, "0") != 0;
    const char* weightedRasterBands =
        std::getenv("NDS4MISTER_WEIGHTED_RASTER_BANDS");
    WeightedRasterBands = RasterBandQueue && weightedRasterBands &&
        strcmp(weightedRasterBands, "1") == 0;
    const char* rasterXPartition =
        std::getenv("NDS4MISTER_RASTER_X_PARTITION");
    RasterXPartition = DualCoreRaster &&
        rasterXPartition && strcmp(rasterXPartition, "0") != 0;
    const char* rasterBandQueueTestDelay =
        std::getenv("NDS4MISTER_RASTER_BAND_TEST_DELAY_WORKER");
    RasterBandQueueTestDelayWorker = RasterBandQueue &&
        rasterBandQueueTestDelay &&
        strcmp(rasterBandQueueTestDelay, "1") == 0;
    if (DualCoreRaster)
        ParallelPolygonList = std::make_unique<RendererPolygon[]>(
            MaxRendererPolygons);
    const char* rectangleX = getenv("NDS4MISTER_RECTANGLE_TEXTURE_X");
    if (rectangleX)
        RectangleTextureXOverride = strcmp(rectangleX, "auto") == 0 ? -1 :
            strcmp(rectangleX, "1") == 0 ? 1 : 0;
    const char* paletteExpansion = getenv("NDS4MISTER_NCOLOR8_PALETTE");
    if (paletteExpansion)
        NColor8PaletteOverride = strcmp(paletteExpansion, "auto") == 0 ? -1 :
            strcmp(paletteExpansion, "1") == 0 ? 1 : 0;
    const char* rangeHashReuse = std::getenv("NDS4MISTER_TEXTURE_RANGE_HASH_REUSE");
    if (rangeHashReuse)
        TextureRangeHashOverride = strcmp(rangeHashReuse, "auto") == 0 ? -1 :
            strcmp(rangeHashReuse, "1") == 0 ? 1 : 0;
    UseTextureCache = std::getenv("NDS4MISTER_DISABLE_SOFT_TEXTURE_CACHE") == nullptr;
    const char* uploadSnapshot = std::getenv("NDS4MISTER_H3D_UPLOAD_SNAPSHOT");
    PreserveUploadSnapshot = uploadSnapshot && strcmp(uploadSnapshot, "1") == 0;
    const char* uploadTrace = std::getenv("NDS4MISTER_BLACK_EVENT_TRACE");
    UploadTraceEnabled = uploadTrace && strcmp(uploadTrace, "1") == 0;
    SparseClearEnabled =
        std::getenv("NDS4MISTER_DISABLE_SPARSE_3D_CLEAR") == nullptr;
}

void SoftRenderer3D::GetNativeBufferHashes(u64 hashes[3]) const noexcept
{
    const auto hashWords = [](const u32* words, size_t count) {
        u64 hash = 1469598103934665603ULL;
        for (size_t index = 0; index < count; ++index)
        {
            hash ^= words[index];
            hash *= 1099511628211ULL;
        }
        return hash;
    };
    hashes[0] = hashWords(ColorBuffer, BufferSize * 2);
    hashes[1] = hashWords(DepthBuffer, BufferSize * 2);
    hashes[2] = hashWords(AttrBuffer, BufferSize * 2);
}

SoftRenderer3D::~SoftRenderer3D()
{
    StopRenderThread();
    if (BackgroundRowFrames)
        std::fprintf(stderr, "H3D_BACKGROUND_ROWS frames=%llu reused_rows=%llu\n",
            (unsigned long long)BackgroundRowFrames,
            (unsigned long long)BackgroundCachedRows);
    const char* report=std::getenv("NDS4MISTER_RENDER_CACHE_STATS");
    if(report && std::strcmp(report,"1")==0 && TextureHistoryFrames)
        if(FILE* f=std::fopen("/tmp/nds-render-cache-stats.jsonl","a"))
        {
            std::fprintf(f,"{\"render_frames\":%llu,\"texture_hits\":%llu,\"texture_misses\":%llu}\n",
                (unsigned long long)TextureHistoryFrames,
                (unsigned long long)TextureCache.ContentHistoryHits,
                (unsigned long long)TextureCache.ContentHistoryMisses);
            std::fclose(f);
        }

    TextureCache.Reset();

    Platform::Semaphore_Free(Sema_RenderStart);
    Platform::Semaphore_Free(Sema_RenderDone);
    Platform::Semaphore_Free(Sema_ScanlineCount);
    Platform::Semaphore_Free(Sema_ParallelRasterStart);
    Platform::Semaphore_Free(Sema_ParallelRasterDone);
}

void SoftRenderer3D::Reset()
{
    TransparentBorderReady = false;
    FpgaKeptClearMetadata = false;
    FpgaColorClearPending = false;
    RasterTileHistoryValid = false;
    CollectRasterTileCosts = false;
    TextureCache.Reset();

    memset(ColorBuffer, 0, BufferSize * 2 * 4);
    memset(DepthBuffer, 0, BufferSize * 2 * 4);
    memset(AttrBuffer, 0, BufferSize * 2 * 4);

    SparseClearStateValid = false;

    PrevIsShadowMask = false;

    SetupRenderThread();
    ClearAtRaster = false;
    // Reset cleared the output; no previous-frame reuse hint remains valid.
    FrameIdentical = false;
    EffectiveDispCnt = GPU3D.RenderDispCnt & ~CurrentEffectMask();
    UpdateAlternateRows();
    // SetupRenderThread joins any prior job before controller state is
    // rewritten, keeping reset free of a worker-thread data race.
    FpgaAdmission.reset();
    FpgaProfile.reset();
    RasterBalance.Reset();
    MapGeometryBuckets.fill(0);
    RasterBandQueueActive = false;
    RasterBandHeavyFrames = 0;
    RasterBandLightFrames = 0;
    RenderCancelRequested.store(false, std::memory_order_relaxed);
    RenderFrameCanceled.store(false, std::memory_order_relaxed);
    RenderForceNextFrame.store(false, std::memory_order_relaxed);
    EnableRenderThread();
}

bool SoftRenderer3D::RequestFrameCancellation() noexcept
{
    // The hybrid service consumes only complete 3D planes. Ordinary melonDS
    // scanline consumers cannot abandon a frame because they may already be
    // waiting on its per-line semaphore tokens.
    if (!FullFrameCompletion ||
        !RenderThreadRunning.load(std::memory_order_acquire) ||
        RenderFrameFinished)
        return false;

    RenderCancelRequested.store(true, std::memory_order_relaxed);
    if (Parent.StageProfileEnabled)
        ++Parent.StageProfile.ThreeDRasterCancelRequests;
    return true;
}

bool SoftRenderer3D::CancelRasterIfRequested() noexcept
{
    if (!RenderCancelRequested.load(std::memory_order_relaxed)) return false;
    RenderFrameCanceled.store(true, std::memory_order_relaxed);
    // GPU3D may classify the successor as identical to this architectural
    // frame. Because this frame's pixels will not be published, one complete
    // recovery raster is mandatory before identical-plane reuse is safe.
    RenderForceNextFrame.store(true, std::memory_order_relaxed);
    return true;
}

u32* SoftTexcacheLoader::GenerateTexture(
    u32 width, u32 height, u32 layers)
{
    // Each decoded layer owns one maximum-alpha word per texture row.
    // Qualified opacity metadata appends an opacity flag and, for
    // selected repeating textures, a bit per group of 4 by 2 texels.
    // It is refreshed with the pixels by the existing cache invalidation.
    return new u32[LayerStride(width, height) * layers];
}

void SoftTexcacheLoader::UploadTexture(
    u32* handle, u32 width, u32 height, u32 layer, void* data)
{
    const size_t pixels = static_cast<size_t>(width) * height;
    u32* destination = handle + LayerStride(width, height) * layer;
    if (CacheTileTints && width == 16 && height == 16)
        destination[pixels + height + unsigned(TrackOpacity)] = ~0u;
    InvalidateRevision();
    memcpy(destination, data, pixels * sizeof(u32));
    if (TrackOpacity)
    {
        u32 combinedAlpha = 31;
        for (u32 y = 0; y < height; ++y)
        {
            u32 maximum = 0;
            for (u32 x = 0; x < width; ++x)
            {
                const u32 alpha = destination[y * width + x] >> 24;
                maximum = std::max(maximum, alpha);
                combinedAlpha &= alpha;
            }
            destination[pixels + y] = maximum;
        }
        // Decoded alpha is 0..31: AND stays 31 only for fully opaque textures.
        destination[pixels + height] = combinedAlpha == 31;
        if (CellWords(width, height))
        {
            u32* cells = destination + pixels + height + 1;
            for (u32 y = 0; y < height; y += 2)
            {
                const u32* p = destination + y * 128;
                u32 bits = 0;
                for (u32 i = 0; i < 32; ++i, p += 4)
                {
                    const u32 any = p[0] | p[1] | p[2] | p[3] |
                                    p[128] | p[129] | p[130] | p[131];
                    if (any >> 24) bits |= 1u << i;
                }
                cells[y >> 1] = bits;
            }
        }
    }
    else
    {
        for (u32 y = 0; y < height; ++y)
        {
            u32 maximum = 0;
            for (u32 x = 0; x < width; ++x)
                maximum = std::max(maximum, destination[y * width + x] >> 24);
            destination[pixels + y] = maximum;
        }
    }
}

// Only the polygon setup thread writes this extension. The source belongs to this loader.
const u32* SoftTexcacheLoader::PrepareTinted16(const u32* pixels, u32 tint) const
{
    u32* key = const_cast<u32*>(pixels) + 256 + 16 + unsigned(TrackOpacity);
    u32* colors = key + 1;
    if (*key == tint) return colors;
    // A second tint must use the regular path. Earlier polygons can still reference this copy.
    if (*key != ~0u) return nullptr;
    for (unsigned i = 0; i < 256; ++i)
        colors[i] = (pixels[i] & 0xff000000u) |
                    (NDS4MiSTerModulateCachedOpaquePixel(pixels[i], tint) & 0x00ffffffu);
    *key = tint;
    return colors;
}

void SoftTexcacheLoader::DeleteTexture(u32* handle)
{
    InvalidateRevision();
    delete[] handle;
}

void SoftRenderer3D::SetThreaded(bool threaded) noexcept
{
    if (Threaded != threaded)
    {
        Threaded = threaded;
        SetupRenderThread();
        const u32 next = GPU3D.RenderDispCnt & ~CurrentEffectMask();
        if (next != EffectiveDispCnt) FrameIdentical = false;
        EffectiveDispCnt = next;
        UpdateAlternateRows();
        EnableRenderThread();
    }
}

void SoftRenderer3D::TextureLookup(
    const RendererPolygon::PixelShaderState& state,
    s16 s, s16 t, u16* color, u8* alpha) const
{
    // TODO: consider using texture cache
    // however, I like the idea of having a "hardware accurate" path

    u32 vramaddr = state.TextureBase;
    const s32 width = state.TextureWidth;
    const s32 height = state.TextureHeight;

    s >>= 4;
    t >>= 4;

    // texture wrapping
    // TODO: optimize this somehow
    // testing shows that it's hardly worth optimizing, actually

    if (state.TextureWrapFlags & 0x1)
    {
        if (state.TextureWrapFlags & 0x4)
        {
            if (s & width) s = (width-1) - (s & (width-1));
            else           s = (s & (width-1));
        }
        else
            s &= width-1;
    }
    else
    {
        if (s < 0) s = 0;
        else if (s >= width) s = width-1;
    }

    if (state.TextureWrapFlags & 0x2)
    {
        if (state.TextureWrapFlags & 0x8)
        {
            if (t & height) t = (height-1) - (t & (height-1));
            else            t = (t & (height-1));
        }
        else
            t &= height-1;
    }
    else
    {
        if (t < 0) t = 0;
        else if (t >= height) t = height-1;
    }

    const u8 alpha0 = state.Alpha0;

    switch (state.TextureFormat)
    {
    case 1: // A3I5
        {
            vramaddr += ((t * width) + s);
            u8 pixel = GPU.ReadVRAMFlat_Texture<u8>(vramaddr);

            *color = GPU.ReadVRAMFlat_TexPal<u16>(
                state.TexturePaletteBase + ((pixel&0x1F)<<1));
            *alpha = ((pixel >> 3) & 0x1C) + (pixel >> 6);
        }
        break;

    case 2: // 4-color
        {
            vramaddr += (((t * width) + s) >> 2);
            u8 pixel = GPU.ReadVRAMFlat_Texture<u8>(vramaddr);
            pixel >>= ((s & 0x3) << 1);
            pixel &= 0x3;

            *color = GPU.ReadVRAMFlat_TexPal<u16>(
                state.TexturePaletteBase + (pixel<<1));
            *alpha = (pixel==0) ? alpha0 : 31;
        }
        break;

    case 3: // 16-color
        {
            vramaddr += (((t * width) + s) >> 1);
            u8 pixel = GPU.ReadVRAMFlat_Texture<u8>(vramaddr);
            if (s & 0x1) pixel >>= 4;
            else         pixel &= 0xF;

            *color = GPU.ReadVRAMFlat_TexPal<u16>(
                state.TexturePaletteBase + (pixel<<1));
            *alpha = (pixel==0) ? alpha0 : 31;
        }
        break;

    case 4: // 256-color
        {
            vramaddr += ((t * width) + s);
            u8 pixel = GPU.ReadVRAMFlat_Texture<u8>(vramaddr);

            *color = GPU.ReadVRAMFlat_TexPal<u16>(
                state.TexturePaletteBase + (pixel<<1));
            *alpha = (pixel==0) ? alpha0 : 31;
        }
        break;

    case 5: // compressed
        {
            vramaddr += ((t & 0x3FC) * (width>>2)) + (s & 0x3FC);
            vramaddr += (t & 0x3);
            vramaddr &= 0x7FFFF; // address used for all calcs wraps around after slot 3

            u32 slot1addr = 0x20000 + ((vramaddr & 0x1FFFC) >> 1);
            if (vramaddr >= 0x40000)
                slot1addr += 0x10000;

            u8 val;
            if (vramaddr >= 0x20000 && vramaddr < 0x40000) // reading slot 1 for texels should always read 0
                val = 0;
            else
            {
                val = GPU.ReadVRAMFlat_Texture<u8>(vramaddr);
                val >>= (2 * (s & 0x3));
            }

            u16 palinfo = GPU.ReadVRAMFlat_Texture<u16>(slot1addr);
            u32 paloffset = (palinfo & 0x3FFF) << 2;
            const u32 texpal = state.TexturePaletteBase;

            switch (val & 0x3)
            {
            case 0:
                *color = GPU.ReadVRAMFlat_TexPal<u16>(texpal + paloffset);
                *alpha = 31;
                break;

            case 1:
                *color = GPU.ReadVRAMFlat_TexPal<u16>(texpal + paloffset + 2);
                *alpha = 31;
                break;

            case 2:
                if ((palinfo >> 14) == 1)
                {
                    u16 color0 = GPU.ReadVRAMFlat_TexPal<u16>(texpal + paloffset);
                    u16 color1 = GPU.ReadVRAMFlat_TexPal<u16>(texpal + paloffset + 2);

                    u32 r0 = color0 & 0x001F;
                    u32 g0 = color0 & 0x03E0;
                    u32 b0 = color0 & 0x7C00;
                    u32 r1 = color1 & 0x001F;
                    u32 g1 = color1 & 0x03E0;
                    u32 b1 = color1 & 0x7C00;

                    u32 r = (r0 + r1) >> 1;
                    u32 g = ((g0 + g1) >> 1) & 0x03E0;
                    u32 b = ((b0 + b1) >> 1) & 0x7C00;

                    *color = r | g | b;
                }
                else if ((palinfo >> 14) == 3)
                {
                    u16 color0 = GPU.ReadVRAMFlat_TexPal<u16>(texpal + paloffset);
                    u16 color1 = GPU.ReadVRAMFlat_TexPal<u16>(texpal + paloffset + 2);

                    u32 r0 = color0 & 0x001F;
                    u32 g0 = color0 & 0x03E0;
                    u32 b0 = color0 & 0x7C00;
                    u32 r1 = color1 & 0x001F;
                    u32 g1 = color1 & 0x03E0;
                    u32 b1 = color1 & 0x7C00;

                    u32 r = (r0*5 + r1*3) >> 3;
                    u32 g = ((g0*5 + g1*3) >> 3) & 0x03E0;
                    u32 b = ((b0*5 + b1*3) >> 3) & 0x7C00;

                    *color = r | g | b;
                }
                else
                    *color = GPU.ReadVRAMFlat_TexPal<u16>(texpal + paloffset + 4);
                *alpha = 31;
                break;

            case 3:
                if ((palinfo >> 14) == 2)
                {
                    *color = GPU.ReadVRAMFlat_TexPal<u16>(texpal + paloffset + 6);
                    *alpha = 31;
                }
                else if ((palinfo >> 14) == 3)
                {
                    u16 color0 = GPU.ReadVRAMFlat_TexPal<u16>(texpal + paloffset);
                    u16 color1 = GPU.ReadVRAMFlat_TexPal<u16>(texpal + paloffset + 2);

                    u32 r0 = color0 & 0x001F;
                    u32 g0 = color0 & 0x03E0;
                    u32 b0 = color0 & 0x7C00;
                    u32 r1 = color1 & 0x001F;
                    u32 g1 = color1 & 0x03E0;
                    u32 b1 = color1 & 0x7C00;

                    u32 r = (r0*3 + r1*5) >> 3;
                    u32 g = ((g0*3 + g1*5) >> 3) & 0x03E0;
                    u32 b = ((b0*3 + b1*5) >> 3) & 0x7C00;

                    *color = r | g | b;
                    *alpha = 31;
                }
                else
                {
                    *color = 0;
                    *alpha = 0;
                }
                break;
            }
        }
        break;

    case 6: // A5I3
        {
            vramaddr += ((t * width) + s);
            u8 pixel = GPU.ReadVRAMFlat_Texture<u8>(vramaddr);

            *color = GPU.ReadVRAMFlat_TexPal<u16>(
                state.TexturePaletteBase + ((pixel&0x7)<<1));
            *alpha = (pixel >> 3);
        }
        break;

    case 7: // direct color
        {
            vramaddr += (((t * width) + s) << 1);
            *color = GPU.ReadVRAMFlat_Texture<u16>(vramaddr);
            *alpha = (*color & 0x8000) ? 31 : 0;
        }
        break;
    }
}

// depth test is 'less or equal' instead of 'less than' under the following conditions:
// * when drawing a front-facing pixel over an opaque back-facing pixel
// * when drawing wireframe edges, under certain conditions (TODO)
//
// range is different based on depth-buffering mode
// Z-buffering: +-0x200
// W-buffering: +-0xFF

bool DepthTest_Equal_Z(s32 dstz, s32 z, u32 dstattr)
{
    s32 diff = dstz - z;
    if ((u32)(diff + 0x200) <= 0x400)
        return true;

    return false;
}

bool DepthTest_Equal_W(s32 dstz, s32 z, u32 dstattr)
{
    s32 diff = dstz - z;
    if ((u32)(diff + 0xFF) <= 0x1FE)
        return true;

    return false;
}

bool DepthTest_LessThan(s32 dstz, s32 z, u32 dstattr)
{
    if (z < dstz)
        return true;

    return false;
}

bool DepthTest_LessThan_FrontFacing(s32 dstz, s32 z, u32 dstattr)
{
    if ((dstattr & 0x00400010) == 0x00000010) // opaque, back facing
    {
        if (z <= dstz)
            return true;
    }
    else
    {
        if (z < dstz)
            return true;
    }

    return false;
}

inline bool RunDepthTest(
    bool (*test)(s32, s32, u32), s32 dstz, s32 z, u32 dstattr)
{
    // Front-facing, less-than depth testing is overwhelmingly the common
    // raster path. Avoid an indirect call for it while retaining the exact
    // specialized functions for the uncommon modes.
    if (test == DepthTest_LessThan_FrontFacing)
        return z < dstz ||
            (z == dstz && (dstattr & 0x00400010) == 0x00000010);
    // Live Mario Kart profiling found ordinary back-facing less-than spans to
    // be the second depth mode (13.8% of polygon scanlines). Keep that exact
    // comparison direct as well; equal-Z/equal-W retain the generic fallback.
    if (test == DepthTest_LessThan)
        return z < dstz;
    return test(dstz, z, dstattr);
}

u32 SoftRenderer3D::AlphaBlend(u32 srccolor, u32 dstcolor, u32 alpha) const noexcept
{
    u32 dstalpha = dstcolor >> 24;

    if (dstalpha == 0)
        return srccolor;

    u32 srcR = srccolor & 0x3F;
    u32 srcG = (srccolor >> 8) & 0x3F;
    u32 srcB = (srccolor >> 16) & 0x3F;

    if (EffectiveDispCnt & (1<<3))
    {
        u32 dstR = dstcolor & 0x3F;
        u32 dstG = (dstcolor >> 8) & 0x3F;
        u32 dstB = (dstcolor >> 16) & 0x3F;

        alpha++;
        srcR = NDS4MiSTerAlphaBlendChannel(srcR, dstR, alpha);
        srcG = NDS4MiSTerAlphaBlendChannel(srcG, dstG, alpha);
        srcB = NDS4MiSTerAlphaBlendChannel(srcB, dstB, alpha);
        alpha--;
    }

    if (alpha > dstalpha)
        dstalpha = alpha;

    return srcR | (srcG << 8) | (srcB << 16) | (dstalpha << 24);
}

u32 SoftRenderer3D::RenderPixelSlow(
    const RendererPolygon::PixelShaderState& state,
    u8 vr, u8 vg, u8 vb, s16 s, s16 t) const
{
    u8 r, g, b, a;

    const u32 blendmode = state.BlendMode;
    const u32 polyalpha = state.PolyAlpha;

    if (blendmode == 2)
    {
        if (state.Highlight)
        {
            // highlight mode: color is calculated normally
            // except all vertex color components are set
            // to the red component
            // the toon color is added to the final color

            vg = vr;
            vb = vr;
        }
        else
        {
            // toon mode: vertex color is replaced by toon color

            u16 tooncolor = GPU3D.RenderToonTable[vr >> 1];

            vr = (tooncolor << 1) & 0x3E; if (vr) vr++;
            vg = (tooncolor >> 4) & 0x3E; if (vg) vg++;
            vb = (tooncolor >> 9) & 0x3E; if (vb) vb++;
        }
    }

    if (state.TextureEnabled)
    {
        u8 tr, tg, tb, talpha;
        if (state.TexturePixels)
        {
            const s32 width = state.TextureWidth;
            const s32 height = state.TextureHeight;
            const s32 widthMask = state.TextureWidthMask;
            const s32 heightMask = state.TextureHeightMask;

            s >>= 4;
            t >>= 4;

            if (state.TextureWrapFlags & 0x1)
            {
                if (state.TextureWrapFlags & 0x4)
                {
                    if (s & width) s = widthMask - (s & widthMask);
                    else           s &= widthMask;
                }
                else
                    s &= widthMask;
            }
            else
            {
                if (s < 0) s = 0;
                else if (s >= width) s = widthMask;
            }

            if (state.TextureWrapFlags & 0x2)
            {
                if (state.TextureWrapFlags & 0x8)
                {
                    if (t & height) t = heightMask - (t & heightMask);
                    else            t &= heightMask;
                }
                else
                    t &= heightMask;
            }
            else
            {
                if (t < 0) t = 0;
                else if (t >= height) t = heightMask;
            }

            const u32 texel = state.TexturePixels[
                (static_cast<u32>(t) << state.TextureWidthShift) +
                    static_cast<u32>(s)];
            tr = texel & 0x3F;
            tg = (texel >> 8) & 0x3F;
            tb = (texel >> 16) & 0x3F;
            talpha = texel >> 24;
        }
        else
        {
            u16 tcolor;
            TextureLookup(state, s, t, &tcolor, &talpha);
            tr = (tcolor << 1) & 0x3E; if (tr) tr++;
            tg = (tcolor >> 4) & 0x3E; if (tg) tg++;
            tb = (tcolor >> 9) & 0x3E; if (tb) tb++;
        }

        if (blendmode & 0x1)
        {
            // decal

            if (talpha == 0)
            {
                r = vr;
                g = vg;
                b = vb;
            }
            else if (talpha == 31)
            {
                r = tr;
                g = tg;
                b = tb;
            }
            else
            {
                r = ((tr * talpha) + (vr * (31-talpha))) >> 5;
                g = ((tg * talpha) + (vg * (31-talpha))) >> 5;
                b = ((tb * talpha) + (vb * (31-talpha))) >> 5;
            }
            a = polyalpha;
        }
        else
        {
            // modulate

            r = ((tr+1) * (vr+1) - 1) >> 6;
            g = ((tg+1) * (vg+1) - 1) >> 6;
            b = ((tb+1) * (vb+1) - 1) >> 6;
            a = ((talpha+1) * (polyalpha+1) - 1) >> 5;
        }
    }
    else
    {
        r = vr;
        g = vg;
        b = vb;
        a = polyalpha;
    }

    if (state.Highlight)
    {
        u16 tooncolor = GPU3D.RenderToonTable[vr >> 1];

        vr = (tooncolor << 1) & 0x3E; if (vr) vr++;
        vg = (tooncolor >> 4) & 0x3E; if (vg) vg++;
        vb = (tooncolor >> 9) & 0x3E; if (vb) vb++;

        r += vr;
        g += vg;
        b += vb;

        if (r > 63) r = 63;
        if (g > 63) g = 63;
        if (b > 63) b = 63;
    }

    // checkme: can wireframe polygons use texture alpha?
    if (state.Wireframe) a = 31;

    return r | (g << 8) | (b << 16) | (a << 24);
}

[[gnu::always_inline, gnu::hot]] inline u32
SoftRenderer3D::LookupCachedTexel(
    const RendererPolygon::PixelShaderState& state,
    s16 s, s16 t)
{
    return state.TexturePixels[NDS4MiSTerCachedTextureIndex(
        s, t, state.TextureWidth, state.TextureHeight,
        state.TextureWidthMask, state.TextureHeightMask,
        state.TextureWrapFlags, state.TextureWidthShift)];
}

[[gnu::always_inline, gnu::hot]] inline u32
SoftRenderer3D::RenderPixelCachedModulate(
    const RendererPolygon::PixelShaderState& state,
    u32 vertexColor, s16 s, s16 t)
{
    static_assert([] {
        for (u32 textureAlpha = 0; textureAlpha <= 31; ++textureAlpha)
            if ((((textureAlpha + 1) * 32 - 1) >> 5) != textureAlpha)
                return false;
        return true;
    }(), "opaque polygon modulation must preserve all DS texture alphas");

    const u32 texel = LookupCachedTexel(state, s, t);
    return NDS4MiSTerModulateCachedPixel(
        texel, vertexColor, state.PolyAlpha);
}

#if defined(__arm__) && defined(__ARM_NEON)
[[gnu::always_inline, gnu::hot]] inline uint32x4_t
SoftRenderer3D::LookupCachedTexels4(
    const RendererPolygon::PixelShaderState& state,
    const s16* textureS, const s16* textureT)
{
    alignas(16) u32 indices[4];
    NDS4MiSTerTextureIndices4(
        textureS, textureT,
        state.TextureWidth, state.TextureHeight,
        state.TextureWidthMask, state.TextureHeightMask,
        state.TextureWrapFlags, state.TextureWidthShift, indices);
    return NDS4MiSTerGatherCachedTexels4(state.TexturePixels, indices);
}
#endif

void SoftRenderer3D::PlotTranslucentPixel(u32 pixeladdr, u32 color, u32 z, u32 polyattr, u32 shadow)
{
    u32 dstattr = AttrBuffer[pixeladdr];
    u32 attr = NDS4MiSTerComposeTranslucentAttr(polyattr, dstattr);

    if (shadow)
    {
        // for shadows, opaque pixels are also checked
        if (dstattr & (1<<22))
        {
            if ((dstattr & 0x007F0000) == (attr & 0x007F0000))
                return;
        }
        else
        {
            if ((dstattr & 0x3F000000) == (polyattr & 0x3F000000))
                return;
        }
    }
    else
    {
        // skip if translucent polygon IDs are equal
        if ((dstattr & 0x007F0000) == (attr & 0x007F0000))
            return;
    }

    // fog flag
    if (!(dstattr & (1<<15)))
        attr &= ~(1<<15);

    color = AlphaBlend(color, ColorBuffer[pixeladdr], color>>24);

    if (z != -1)
        DepthBuffer[pixeladdr] = z;

    ColorBuffer[pixeladdr] = color;
    AttrBuffer[pixeladdr] = attr;
}

void SoftRenderer3D::SetupPolygonLeftEdge(SoftRenderer3D::RendererPolygon* rp, s32 y) const
{
    Polygon* polygon = rp->PolyData;

    while (y >= polygon->Vertices[rp->NextVL]->FinalPosition[1] && rp->CurVL != polygon->VBottom)
    {
        rp->CurVL = rp->NextVL;

        if (polygon->FacingView)
        {
            rp->NextVL = rp->CurVL + 1;
            if (rp->NextVL >= polygon->NumVertices)
                rp->NextVL = 0;
        }
        else
        {
            rp->NextVL = rp->CurVL - 1;
            if ((s32)rp->NextVL < 0)
                rp->NextVL = polygon->NumVertices - 1;
        }
    }

    rp->XL = rp->SlopeL.Setup(RasterX(polygon->Vertices[rp->CurVL]), RasterX(polygon->Vertices[rp->NextVL]),
                              polygon->Vertices[rp->CurVL]->FinalPosition[1], polygon->Vertices[rp->NextVL]->FinalPosition[1],
                              polygon->FinalW[rp->CurVL], polygon->FinalW[rp->NextVL], y, polygon->WBuffer);
}

void SoftRenderer3D::SetupPolygonRightEdge(SoftRenderer3D::RendererPolygon* rp, s32 y) const
{
    Polygon* polygon = rp->PolyData;

    while (y >= polygon->Vertices[rp->NextVR]->FinalPosition[1] && rp->CurVR != polygon->VBottom)
    {
        rp->CurVR = rp->NextVR;

        if (polygon->FacingView)
        {
            rp->NextVR = rp->CurVR - 1;
            if ((s32)rp->NextVR < 0)
                rp->NextVR = polygon->NumVertices - 1;
        }
        else
        {
            rp->NextVR = rp->CurVR + 1;
            if (rp->NextVR >= polygon->NumVertices)
                rp->NextVR = 0;
        }
    }

    rp->XR = rp->SlopeR.Setup(RasterX(polygon->Vertices[rp->CurVR]), RasterX(polygon->Vertices[rp->NextVR]),
                              polygon->Vertices[rp->CurVR]->FinalPosition[1], polygon->Vertices[rp->NextVR]->FinalPosition[1],
                              polygon->FinalW[rp->CurVR], polygon->FinalW[rp->NextVR], y, polygon->WBuffer);
}

void SoftRenderer3D::SetNextEdgeY(RendererPolygon* rp)
{
    const auto* poly = rp->PolyData;
    constexpr s32 end = std::numeric_limits<s32>::max();
    const s32 left = rp->CurVL == poly->VBottom ? end : poly->Vertices[rp->NextVL]->FinalPosition[1];
    const s32 right = rp->CurVR == poly->VBottom ? end : poly->Vertices[rp->NextVR]->FinalPosition[1];
    rp->NextEdgeY = std::min(left, right);
}

void SoftRenderer3D::AdvancePolygonEdges(RendererPolygon* rp, s32 y) const
{
    const auto* poly = rp->PolyData;
    if (rp->CurVL != poly->VBottom && y >= poly->Vertices[rp->NextVL]->FinalPosition[1])
        SetupPolygonLeftEdge(rp, y);
    if (rp->CurVR != poly->VBottom && y >= poly->Vertices[rp->NextVR]->FinalPosition[1])
        SetupPolygonRightEdge(rp, y);
    SetNextEdgeY(rp);
}

void SoftRenderer3D::SetupPolygon(
    SoftRenderer3D::RendererPolygon* rp, Polygon* polygon,
    TextureBindingCache& textureBinding)
{
    u32 nverts = polygon->NumVertices;

    u32 vtop = polygon->VTop, vbot = polygon->VBottom;
    s32 ytop = polygon->YTop, ybot = polygon->YBottom;

    rp->PolyData = polygon;

    const u32 textureFormat = (polygon->TexParam >> 26) & 0x7;
    auto& pixelState = rp->PixelState;
    pixelState.TextureBase = (polygon->TexParam & 0xFFFF) << 3;
    pixelState.TextureWidth = 8 << ((polygon->TexParam >> 20) & 0x7);
    pixelState.TextureHeight = 8 << ((polygon->TexParam >> 23) & 0x7);
    pixelState.TextureWidthMask = pixelState.TextureWidth - 1;
    pixelState.TextureHeightMask = pixelState.TextureHeight - 1;
    pixelState.TextureWidthShift = static_cast<u8>(
        3 + ((polygon->TexParam >> 20) & 0x7));
    pixelState.TextureFormat = static_cast<u8>(textureFormat);
    pixelState.TextureWrapFlags =
        static_cast<u8>((polygon->TexParam >> 16) & 0xF);
    pixelState.TexturePaletteBase = polygon->TexPalette <<
        (textureFormat == 2 ? 3 : 4);
    pixelState.BlendMode = static_cast<u8>((polygon->Attr >> 4) & 0x3);
    pixelState.PolyAlpha = static_cast<u8>((polygon->Attr >> 16) & 0x1F);
    pixelState.Alpha0 = (polygon->TexParam & (1<<29)) ? 0 : 31;
    pixelState.TextureEnabled =
        (EffectiveDispCnt & (1<<0)) && textureFormat != 0;
    pixelState.TexturePixels = nullptr;
    if (pixelState.TextureEnabled && UseTextureCache)
    {
        const u32* cachedPixels = textureBinding.Pixels;
        // These side-effect-free terms are intentionally evaluated together
        // so ARM can overlap both key-word loads before their comparisons.
        const bool bindingMatches = NDS4MiSTerTextureBindingMatches(
            textureBinding.TexParam, textureBinding.TexPalette,
            polygon->TexParam, polygon->TexPalette);
        if (__builtin_expect(bindingMatches, 1))
        {
            pixelState.TexturePixels = cachedPixels;
        }
        else
        {
            u32* textureArray;
            u32 textureLayer;
            u32* textureHelper;
            TextureCache.GetTexture(
                polygon->TexParam, polygon->TexPalette,
                textureArray, textureLayer, textureHelper);
            pixelState.TexturePixels = textureArray +
                static_cast<size_t>(textureLayer) *
                    TextureCache.Loader().LayerStride(pixelState.TextureWidth, pixelState.TextureHeight);
            textureBinding.Pixels = pixelState.TexturePixels;
            textureBinding.TexParam = polygon->TexParam;
            textureBinding.TexPalette = polygon->TexPalette;
        }
    }
    pixelState.Highlight =
        pixelState.BlendMode == 2 && (EffectiveDispCnt & (1<<1));
    pixelState.Wireframe = pixelState.PolyAlpha == 0;
    pixelState.CachedModulate = pixelState.TexturePixels &&
        pixelState.BlendMode == 0 && !pixelState.Highlight &&
        !pixelState.Wireframe;

    // Equal vertex colors stay equal through both edge and span interpolation.
    pixelState.LinearTriangle = false;
    // Check once per polygon so every covered row can reuse the exact input.
    pixelState.ConstantVertexColor = true;
    const auto* firstColor = polygon->Vertices[0]->FinalColor;
    for (u32 i = 1; i < nverts; ++i)
    {
        const auto* color = polygon->Vertices[i]->FinalColor;
        if (color[0] != firstColor[0] || color[1] != firstColor[1] ||
            color[2] != firstColor[2])
        {
            pixelState.ConstantVertexColor = false;
            break;
        }
    }

    rp->PolyAttr = polygon->Attr & 0x3F008000;
    if (!polygon->FacingView) rp->PolyAttr |= (1<<4);
    if (polygon->Attr & (1<<14))
        rp->DepthTest = polygon->WBuffer ? DepthTest_Equal_W : DepthTest_Equal_Z;
    else if (polygon->FacingView)
        rp->DepthTest = DepthTest_LessThan_FrontFacing;
    else
        rp->DepthTest = DepthTest_LessThan;

    if (Parent.StageProfileEnabled)
    {
        const u64 visibleScanlines = static_cast<u64>(std::max(
            0, std::min(polygon->YBottom, VisibleScanlines) -
                std::max(polygon->YTop, 0)));
        unsigned mode = 0;
        if (polygon->IsShadowMask) mode = 2;
        else if (polygon->IsShadow) mode = 3;
        else if (pixelState.PolyAlpha < 31 || pixelState.Wireframe) mode = 1;
        ++Parent.StageProfile.ThreeDModePolygons[mode];
        Parent.StageProfile.ThreeDModeScanlines[mode] += visibleScanlines;

        ++Parent.StageProfile.ThreeDTextureFormatPolygons[textureFormat];
        Parent.StageProfile.ThreeDTextureFormatScanlines[textureFormat] +=
            visibleScanlines;
        ++Parent.StageProfile.ThreeDBlendModePolygons[pixelState.BlendMode];
        Parent.StageProfile.ThreeDBlendModeScanlines[pixelState.BlendMode] +=
            visibleScanlines;

        unsigned depthMode = 0;
        if (rp->DepthTest == DepthTest_LessThan) depthMode = 1;
        else if (rp->DepthTest == DepthTest_Equal_Z) depthMode = 2;
        else if (rp->DepthTest == DepthTest_Equal_W) depthMode = 3;
        ++Parent.StageProfile.ThreeDDepthModePolygons[depthMode];
        Parent.StageProfile.ThreeDDepthModeScanlines[depthMode] +=
            visibleScanlines;

        if (pixelState.CachedModulate)
        {
            ++Parent.StageProfile.ThreeDCachedModulatePolygons;
            Parent.StageProfile.ThreeDCachedModulateScanlines +=
                visibleScanlines;
        }
        Parent.StageProfile.ThreeDAntiAliasPolygons +=
            (EffectiveDispCnt >> 4) & 1;
        Parent.StageProfile.ThreeDEdgeMarkingPolygons +=
            (EffectiveDispCnt >> 5) & 1;
        Parent.StageProfile.ThreeDFogPolygons +=
            ((EffectiveDispCnt >> 7) & 1) &&
            ((polygon->Attr >> 15) & 1);
    }

    s32 firstX = 0, lastX = 0;
    bool verticalQuad = false;
    int forwardTop = 0, forwardBottom = 1, reverseTop = 3, reverseBottom = 2;
    if (UseSpriteRasterSpans && nverts == 4 && vtop == 0 && ytop < ybot)
    {
        const auto* const* v = polygon->Vertices;
        if ((vbot == 1 || vbot == 2) &&
            v[0]->FinalPosition[1] == ytop && v[3]->FinalPosition[1] == ytop &&
            v[1]->FinalPosition[1] == ybot && v[2]->FinalPosition[1] == ybot)
        {
            firstX = RasterX(v[0]);
            lastX = RasterX(v[3]);
            verticalQuad = firstX == RasterX(v[1]) && lastX == RasterX(v[2]);
        }
        else if (GPU3D.HorizontalFirstQuadsEnabled() && (vbot == 2 || vbot == 3) &&
                 v[0]->FinalPosition[1] == ytop && v[1]->FinalPosition[1] == ytop &&
                 v[2]->FinalPosition[1] == ybot && v[3]->FinalPosition[1] == ybot)
        {
            // Forward traversal crosses the flat top from vertex zero to one.
            // Reverse traversal goes straight down from zero to three.
            forwardTop = 1; forwardBottom = 2;
            reverseTop = 0; reverseBottom = 3;
            firstX = RasterX(v[forwardTop]);
            lastX = RasterX(v[reverseTop]);
            verticalQuad = firstX == RasterX(v[forwardBottom]) &&
                           lastX == RasterX(v[reverseBottom]);
        }
    }
    if (verticalQuad)
    {
        const bool forwardLeft = polygon->FacingView;
        rp->CurVL = forwardLeft ? forwardTop : reverseTop;
        rp->NextVL = forwardLeft ? forwardBottom : reverseBottom;
        rp->CurVR = forwardLeft ? reverseTop : forwardTop;
        rp->NextVR = forwardLeft ? reverseBottom : forwardBottom;
        const s32 left = forwardLeft ? firstX : lastX;
        const s32 right = forwardLeft ? lastX : firstX;
        rp->XL = rp->SlopeL.Setup(left, left, ytop, ybot,
            polygon->FinalW[rp->CurVL], polygon->FinalW[rp->NextVL], ytop, polygon->WBuffer);
        rp->XR = rp->SlopeR.Setup(right, right, ytop, ybot,
            polygon->FinalW[rp->CurVR], polygon->FinalW[rp->NextVR], ytop, polygon->WBuffer);
        rp->NextEdgeY = ybot;
    }
    else
    {
        rp->CurVL = vtop;
        rp->CurVR = vtop;

        if (polygon->FacingView)
        {
            rp->NextVL = rp->CurVL + 1;
            if (rp->NextVL >= nverts) rp->NextVL = 0;
            rp->NextVR = rp->CurVR - 1;
            if ((s32)rp->NextVR < 0) rp->NextVR = nverts - 1;
        }
        else
        {
            rp->NextVL = rp->CurVL - 1;
            if ((s32)rp->NextVL < 0) rp->NextVL = nverts - 1;
            rp->NextVR = rp->CurVR + 1;
            if (rp->NextVR >= nverts) rp->NextVR = 0;
        }

        if (ybot == ytop)
        {
            vtop = 0; vbot = 0;
            int i;

            i = 1;
            if (RasterX(polygon->Vertices[i]) < RasterX(polygon->Vertices[vtop])) vtop = i;
            if (RasterX(polygon->Vertices[i]) > RasterX(polygon->Vertices[vbot])) vbot = i;

            i = nverts - 1;
            if (RasterX(polygon->Vertices[i]) < RasterX(polygon->Vertices[vtop])) vtop = i;
            if (RasterX(polygon->Vertices[i]) > RasterX(polygon->Vertices[vbot])) vbot = i;

            rp->CurVL = vtop; rp->NextVL = vtop;
            rp->CurVR = vbot; rp->NextVR = vbot;

            rp->XL = rp->SlopeL.SetupDummy(RasterX(polygon->Vertices[rp->CurVL]), polygon->WBuffer);
            rp->XR = rp->SlopeR.SetupDummy(RasterX(polygon->Vertices[rp->CurVR]), polygon->WBuffer);
            rp->NextEdgeY = std::numeric_limits<s32>::max();
        }
        else
        {
            SetupPolygonLeftEdge(rp, ytop);
            SetupPolygonRightEdge(rp, ytop);
            SetNextEdgeY(rp);
        }
    }
    // Prove all corners and their order: a quad bounding box alone also
    // accepts crossed or degenerate polygons. The session policy limits
    // this specialization to the qualified Castlevania cartridge.
    rp->TileFirstRow = nullptr;
    rp->TintedTileRow = nullptr;
    rp->TileFirstAlphaRow = nullptr;
    pixelState.TileColorsPrepared = false;
    rp->PixelState.TileRunLength = 0;
    pixelState.RectangleTextureX = nullptr;
    pixelState.FlatRectangle = false;
    pixelState.PreparedRectangle = false;
    pixelState.GrayRectangle = false;
    pixelState.OverlayRowBase = 0;
    const bool white = (firstColor[0] >> 3) == 63 && (firstColor[1] >> 3) == 63 &&
                       (firstColor[2] >> 3) == 63;
#if defined(__ARM_NEON)
    const s32 spriteWidth = rp->XR - rp->XL;
    const bool translucentSprite = pixelState.PolyAlpha > 0 && pixelState.PolyAlpha < 31 &&
        (EffectiveDispCnt & (1u << 3)) && (spriteWidth == 24 || spriteWidth == 32) &&
        GPU3D.IntegralTextureSpansEnabled() &&
        (pixelState.TextureFormat == 3 || pixelState.TextureFormat == 4);
#else
    constexpr bool translucentSprite = false;
#endif
    const bool blendedTile = GPU3D.BlendedTilesEnabled() && pixelState.PolyAlpha > 0 &&
        pixelState.PolyAlpha < 31 && (EffectiveDispCnt & (1u << 3));
    const s32 tileWidth = rp->XR - rp->XL;
    const bool narrowTile = GPU3D.NarrowTintedTilesEnabled() && tileWidth > 1 && tileWidth < 16;
    const bool tintedTile = GPU3D.TintedRectanglesEnabled() && !white &&
        (pixelState.PolyAlpha == 31 || blendedTile) && (tileWidth == 16 || narrowTile) &&
        !pixelState.TextureWrapFlags && GPU3D.RenderAlphaRef < 31 &&
        (pixelState.TextureFormat == 3 || pixelState.TextureFormat == 4);
    if ((UseSpriteRasterSpans || tintedTile) && nverts == 4 &&
        ytop < ybot && rp->XL < rp->XR &&
        pixelState.CachedModulate && (pixelState.PolyAlpha == 31 || translucentSprite || blendedTile) &&
        pixelState.ConstantVertexColor &&
        ((white && pixelState.PolyAlpha == 31) || translucentSprite || tintedTile) &&
        !polygon->IsShadow && !polygon->IsShadowMask &&
        (rp->DepthTest == DepthTest_LessThan_FrontFacing ||
         rp->DepthTest == DepthTest_LessThan) &&
        !(polygon->FinalW[0] & 0x7F) &&
        rp->SlopeL.Increment == 0 && rp->SlopeR.Increment == 0)
    {
        bool rectangle = true;
        bool constantDepth = true;
        if (verticalQuad)
        {
            // The two vertical edges and the strict XL < XR test above
            // already establish four distinct corners in cyclic order.
            const auto* w = polygon->FinalW;
            const auto* z = polygon->FinalZ;
            rectangle = w[0] == w[1] && w[0] == w[2] && w[0] == w[3];
            constantDepth = z[0] == z[1] && z[0] == z[2] && z[0] == z[3];
        }
        else
        {
            unsigned corners = 0;
            for (u32 i = 0; i < 4; ++i)
            {
                const auto* v = polygon->Vertices[i];
                const auto* next = polygon->Vertices[(i + 1) & 3];
                const s32 x = RasterX(v), y = v->FinalPosition[1];
                rectangle &= (x == rp->XL || x == rp->XR) && (y == ytop || y == ybot);
                rectangle &= (x == RasterX(next)) != (y == next->FinalPosition[1]);
                rectangle &= polygon->FinalW[i] == polygon->FinalW[0];
                constantDepth &= polygon->FinalZ[i] == polygon->FinalZ[0];
                corners |= 1u << ((x == rp->XR ? 1 : 0) | (y == ybot ? 2 : 0));
            }
            rectangle &= polygon->Vertices[rp->CurVL]->FinalPosition[1] == ytop &&
                         polygon->Vertices[rp->CurVR]->FinalPosition[1] == ytop &&
                         polygon->Vertices[rp->NextVL]->FinalPosition[1] == ybot &&
                         polygon->Vertices[rp->NextVR]->FinalPosition[1] == ybot;
            rectangle &= corners == 15;
        }
        const bool equalRowDepth =
            polygon->FinalZ[rp->CurVL] == polygon->FinalZ[rp->CurVR] &&
            polygon->FinalZ[rp->NextVL] == polygon->FinalZ[rp->NextVR];
        if (rectangle &&
            (constantDepth || (GPU3D.RowDepthRectanglesEnabled() && equalRowDepth)))
        {
            const auto* tl = polygon->Vertices[rp->CurVL]->TexCoords;
            const auto* bl = polygon->Vertices[rp->NextVL]->TexCoords;
            const auto* tr = polygon->Vertices[rp->CurVR]->TexCoords;
            const auto* br = polygon->Vertices[rp->NextVR]->TexCoords;
            if (tintedTile)
            {
#if defined(__ARM_NEON)
                // The full source rectangle must fit the decoded atlas. The
                // integer corner differences prove an exact 1:1 sample map.
                const int height = ybot - ytop;
                const int firstX = tl[0] >> 4, firstY = tl[1] >> 4;
                const int deltaT = int(bl[1]) - tl[1];
                const int lastY = firstY + (deltaT > 0 ? height - 1 : 1 - height);
                if (constantDepth && tl[0] == bl[0] && tr[0] == br[0] &&
                    tl[1] == tr[1] && bl[1] == br[1] && int(tr[0]) - tl[0] == 16 * tileWidth &&
                    (deltaT == 16 * height || deltaT == -16 * height) &&
                    firstX >= 0 && firstX + tileWidth <= pixelState.TextureWidth &&
                    firstY >= 0 && firstY < pixelState.TextureHeight &&
                    lastY >= 0 && lastY < pixelState.TextureHeight)
                {
                    const u32* tile = pixelState.TexturePixels;
                    if (GPU3D.SkipEmptyTintedRowsEnabled())
                        rp->TileFirstAlphaRow = tile + size_t(pixelState.TextureWidth) * pixelState.TextureHeight + firstY;
                    if (TextureCache.Loader().CacheTileTints && pixelState.TextureWidth == 16 &&
                        pixelState.TextureHeight == 16)
                    {
                        const u32 tint = (u32(firstColor[0]) >> 3) | ((u32(firstColor[1]) >> 3) << 8) |
                                         ((u32(firstColor[2]) >> 3) << 16);
                        if (const u32* colors = TextureCache.Loader().PrepareTinted16(tile, tint))
                        {
                            tile = colors;
                            pixelState.TileColorsPrepared = true;
                        }
                    }
                    rp->TintedTileRow = tile + firstY * pixelState.TextureWidth + firstX;
                    rp->TileRowStride = deltaT > 0 ? s32(pixelState.TextureWidth) : -s32(pixelState.TextureWidth);
                    pixelState.FlatRectangle = true;
                }
#endif
                return;
            }
            // A one-pixel rectangle has overlapping left/right boundaries.
            // The fallback can revisit that pixel through its empty interior
            // dispatch, affecting the hidden AA layer even when visible color
            // is identical. Keep that established ordering unchanged.
            pixelState.PreparedRectangle =
                rp->XR - rp->XL > 1 &&
                NDS4MiSTerPrepareRectangleTextureStep(
                    tl[0], bl[0], tr[0], br[0], rp->XR - rp->XL,
                    rp->RectangleStepS) &&
                NDS4MiSTerPrepareRectangleTextureStep(
                    tl[1], bl[1], tr[1], br[1], rp->XR - rp->XL,
                    rp->RectangleStepT);
#if defined(__ARM_NEON)
            // A native 16-pixel sprite can address every row directly when
            // both texture axes advance by exactly one texel per pixel.
            const s32 height = ybot - ytop;
            const s32 deltaT = static_cast<s32>(bl[1]) - tl[1];
            if (pixelState.PreparedRectangle && constantDepth &&
                UseSpriteTiles && (translucentSprite || rp->XR - rp->XL == 16) &&
                !pixelState.TextureWrapFlags &&
                (pixelState.TextureFormat == 3 || pixelState.TextureFormat == 4) &&
                GPU3D.RenderAlphaRef < 31 && tl[0] == bl[0] &&
                rp->RectangleStepT == 0 &&
                (rp->RectangleStepS == 16 || rp->RectangleStepS == -16) &&
                (deltaT == 16 * height || deltaT == -16 * height))
            {
                const s32 width = rp->XR - rp->XL;
                const s32 firstX = (tl[0] >> 4) - (rp->RectangleStepS < 0 ? width - 1 : 0);
                const s32 firstY = tl[1] >> 4;
                const s32 lastY = firstY + (deltaT > 0 ? height - 1 : 1 - height);
                if (firstX >= 0 && firstX + width <= pixelState.TextureWidth &&
                    firstY >= 0 && firstY < pixelState.TextureHeight &&
                    lastY >= 0 && lastY < pixelState.TextureHeight)
                {
                    rp->TileFirstRow = pixelState.TexturePixels +
                        firstY * pixelState.TextureWidth + firstX;
                    rp->TileRowStride = deltaT > 0 ? s32(pixelState.TextureWidth)
                                                  : -s32(pixelState.TextureWidth);
                }
            }
#endif
            // The general rectangle shortcut assumes one depth for the whole
            // polygon. Only the prepared scanline path supports a changing Z.
            if (translucentSprite)
            {
                // Only admit a translucent sprite after proving its full source footprint.
                // Other rectangle paths assume white RGB.
                pixelState.FlatRectangle = rp->TileFirstRow != nullptr;
                pixelState.PreparedRectangle = false;
            }
            else pixelState.FlatRectangle = constantDepth || pixelState.PreparedRectangle;
        }
    }
    // Restrict the affine path to opaque NSMB triangle materials, with
    // some texels still allowed to be transparent or translucent.
    if (nverts == 3 && GPU3D.NarrowOverlaySpansEnabled() && GPU3D.FixedWProjectionEnabled() &&
        !Quarter && !Tiny && !AlternateRows && !LowerLayerBufferSize &&
        !(EffectiveDispCnt & 0x30u) && !pixelState.Wireframe && !pixelState.FlatRectangle &&
        !polygon->WBuffer && !polygon->IsShadow && !polygon->IsShadowMask &&
        pixelState.CachedModulate && pixelState.PolyAlpha == 31 &&
        rp->DepthTest == DepthTest_LessThan_FrontFacing)
    {
        const auto& w = polygon->FinalW;
        pixelState.LinearTriangle = w[0] == w[1] && w[1] == w[2] && !(w[0] & 127);
    }

    // NSMB uses many adjacent strips to animate the lava surface. The
    // first row can be slanted. Once both sides are vertical, T advances
    // by exactly 12 units per row on each side of these two-pixel strips.
    pixelState.VerticalPair = false;
    if (GPU3D.FixedWProjectionEnabled() && GPU3D.NarrowOverlaySpansEnabled() &&
        !Quarter && !Tiny && !AlternateRows &&
        (!pixelState.FlatRectangle || (pixelState.PreparedRectangle &&
            rp->RectangleStepS == 16 && rp->RectangleStepT == 0)) &&
        !LowerLayerBufferSize && !(EffectiveDispCnt & 16u) && nverts == 4 &&
        pixelState.CachedModulate && pixelState.TextureFormat == 1 &&
        pixelState.PolyAlpha == 31 && white && pixelState.ConstantVertexColor &&
        !polygon->IsShadow && !polygon->IsShadowMask && !polygon->WBuffer &&
        polygon->FacingView && rp->DepthTest == DepthTest_LessThan_FrontFacing)
    {
        const auto& v = polygon->Vertices;
        const auto& z = polygon->FinalZ;
        const auto& w = polygon->FinalW;
        const s32 x = v[0]->FinalPosition[0];
        const s32 a = v[0]->FinalPosition[1], b = v[3]->FinalPosition[1];
        pixelState.VerticalPair =
            u32(x) <= 254 && v[1]->FinalPosition[0] == x &&
            v[2]->FinalPosition[0] == x + 2 && v[3]->FinalPosition[0] == x + 2 &&
            a < ybot && b < ybot && std::min(a, b) == ytop &&
            v[1]->FinalPosition[1] == ybot && v[2]->FinalPosition[1] == ybot &&
            v[0]->TexCoords[0] == v[1]->TexCoords[0] &&
            v[2]->TexCoords[0] == v[3]->TexCoords[0] &&
            v[2]->TexCoords[0] - v[0]->TexCoords[0] == 32 &&
            v[0]->TexCoords[1] == 0 && v[3]->TexCoords[1] == 0 &&
            v[1]->TexCoords[1] == 12 * (ybot-a) && v[2]->TexCoords[1] == 12 * (ybot-b) &&
            w[0] == 32768 && w[1] == w[0] && w[2] == w[0] && w[3] == w[0] &&
            z[0] == z[1] && z[0] == z[2] && z[0] == z[3];
    }

    // For a scrolling overlay with vertical sides, both endpoints use
    // exactly the same T interpolation on every line. The decoded layer
    // already holds the max alpha of each row, including on cache reload.
    // TileFirstAlphaRow is otherwise only read by the flat tile renderer.
    if (GPU3D.NarrowOverlaySpansEnabled() && !pixelState.FlatRectangle &&
        !LowerLayerBufferSize && !(EffectiveDispCnt & 16u) && nverts == 4 &&
        pixelState.TextureFormat == 2 && pixelState.TextureWrapFlags == 3 &&
        pixelState.CachedModulate && !polygon->IsShadow && !polygon->IsShadowMask &&
        rp->SlopeL.Increment == 0 && rp->SlopeR.Increment == 0 && rp->XL <= rp->XR &&
        ytop < ybot && rp->NextEdgeY == ybot && !(polygon->FinalW[0] & 127) &&
        polygon->FinalW[0] == polygon->FinalW[1] &&
        polygon->FinalW[0] == polygon->FinalW[2] &&
        polygon->FinalW[0] == polygon->FinalW[3])
    {
        const auto& v = polygon->Vertices;
        const auto* a = v[rp->CurVL];
        const auto* b = v[rp->CurVR];
        const auto* c = v[rp->NextVL];
        const auto* d = v[rp->NextVR];
        if (a->FinalPosition[1] == ytop && b->FinalPosition[1] == ytop &&
            c->FinalPosition[1] == ybot && d->FinalPosition[1] == ybot &&
            a->TexCoords[1] == b->TexCoords[1] && c->TexCoords[1] == d->TexCoords[1])
        {
            rp->TileFirstAlphaRow = pixelState.TexturePixels +
                size_t(pixelState.TextureWidth) * pixelState.TextureHeight;
            // The raster excludes ybot. A positive one-unit remainder in
            // this vertical texture step rounds down on every sampled row.
            const s32 delta = c->TexCoords[1] - a->TexCoords[1];
            if (GPU3D.FixedWProjectionEnabled() && !Quarter && !Tiny && !AlternateRows &&
                !polygon->WBuffer && polygon->FinalW[0] == 32768 &&
                ytop >= 0 && ybot <= VisibleScanlines &&
                u32(delta - 16 * (ybot - ytop)) <= 1u &&
                RasterX(a) == RasterX(c) && RasterX(b) == RasterX(d) &&
                RasterX(a) == rp->XL && RasterX(b) == rp->XR)
                pixelState.OverlayRowBase = 1 +
                    (u32((a->TexCoords[1] >> 4) - ytop) & pixelState.TextureHeightMask);
        }
    }

    // Dawn of Sorrow's full-screen gray gradient is untextured and
    // translucent. Prove its actual corners, depth and equal RGB channels;
    // a bounding box alone would also accept crossed or slanted quads.
    // Alpha blending guarantees filled edges for this translucent path.
    if (UseSpriteRasterSpans && nverts == 4 &&
        ytop < ybot && rp->XR - rp->XL > 1 &&
        !pixelState.TextureEnabled && pixelState.BlendMode == 0 &&
        pixelState.PolyAlpha > 0 && pixelState.PolyAlpha < 31 &&
        (EffectiveDispCnt & (1 << 3)) &&
        !polygon->IsShadow && !polygon->IsShadowMask &&
        (rp->DepthTest == DepthTest_LessThan_FrontFacing ||
         rp->DepthTest == DepthTest_LessThan) &&
        !(polygon->FinalW[0] & 0x7F) &&
        rp->SlopeL.Increment == 0 && rp->SlopeR.Increment == 0)
    {
        bool rectangle = true;
        unsigned corners = 0;
        for (u32 i = 0; i < 4; ++i)
        {
            const auto* v = polygon->Vertices[i];
            const auto* next = polygon->Vertices[(i + 1) & 3];
            const s32 x = RasterX(v), y = v->FinalPosition[1];
            rectangle &= (x == rp->XL || x == rp->XR) && (y == ytop || y == ybot);
            rectangle &= (x == RasterX(next)) != (y == next->FinalPosition[1]);
            rectangle &= polygon->FinalW[i] == polygon->FinalW[0] &&
                         polygon->FinalZ[i] == polygon->FinalZ[0];
            rectangle &= v->FinalColor[0] >= 0 && v->FinalColor[0] <= 511 &&
                         v->FinalColor[0] == v->FinalColor[1] &&
                         v->FinalColor[0] == v->FinalColor[2];
            corners |= 1u << ((x == rp->XR ? 1 : 0) | (y == ybot ? 2 : 0));
        }
        rectangle &= polygon->Vertices[rp->CurVL]->FinalPosition[1] == ytop &&
                     polygon->Vertices[rp->CurVR]->FinalPosition[1] == ytop &&
                     polygon->Vertices[rp->NextVL]->FinalPosition[1] == ybot &&
                     polygon->Vertices[rp->NextVR]->FinalPosition[1] == ybot;
        pixelState.GrayRectangle = rectangle && corners == 15;
        // Reuse the established rectangle dispatch. Adding a second test to
        // every generic polygon row measurably regressed NSMB on Cortex-A9.
        pixelState.FlatRectangle |= pixelState.GrayRectangle;
    }
}

// W-buffer shadow masks carry no interpolated color or UV channels.
// The caller checked the complete packed field ranges and clipped X.
static inline void EncodeKartWMask(fpga3d::PackedCommand& p, unsigned first,
    unsigned end, unsigned width, unsigned dx, unsigned wl, unsigned wr,
    unsigned zl, unsigned zr, unsigned flags, unsigned alpha, unsigned ref)
{
    using fpga3d::put;
    p = fpga3d::PackedCommand{};
    put<0,3>(p,2);
    put<3,8>(p,first);
    put<11,8>(p,end);
    put<19,8>(p,width);
    put<27,8>(p,dx);
    put<35,6>(p,flags);
    put<41,5>(p,ref);
    put<46,5>(p,alpha);
    put<54,24>(p,zl);
    put<78,24>(p,zr);
    put<102,32>(p,wl | (wr<<16));
    put<167,1>(p,flags>>4);
    put<169,21>(p,31);
    put<190,21>(p,31);
    put<220,9>(p,256);
    put<495,2>(p,2);
}

void SoftRenderer3D::RenderShadowMaskScanline(
    RendererPolygon* rp, s32 y, bool& prevIsShadowMask,
    u8* stencilBuffer, s32 clipStartX, s32 clipEndX)
{
    Polygon* polygon = rp->PolyData;

    const u32 polyattr = rp->PolyAttr;
    u32 polyalpha = rp->PixelState.PolyAlpha;
    const bool wireframe = rp->PixelState.Wireframe;
    const auto fnDepthTest = rp->DepthTest;

    if (!prevIsShadowMask)
    {
        if(FpgaEmitting)FpgaFrame.append(fpga3d::stencilClear(y));
        else memset(&stencilBuffer[256 * (y&0x1)], 0, 256);
    }

    prevIsShadowMask = true;

    if (y >= rp->NextEdgeY)
        AdvancePolygonEdges(rp, y);

    Vertex *vlcur, *vlnext, *vrcur, *vrnext;
    s32 xstart, xend;
    bool l_filledge, r_filledge;
    s32 l_edgelen, r_edgelen;
    s32 l_edgecov, r_edgecov;
    Interpolator<1>* interp_start;
    Interpolator<1>* interp_end;

    xstart = rp->XL;
    xend = rp->XR;

    s32 wl = rp->SlopeL.Interp.Interpolate(polygon->FinalW[rp->CurVL], polygon->FinalW[rp->NextVL]);
    s32 wr = rp->SlopeR.Interp.Interpolate(polygon->FinalW[rp->CurVR], polygon->FinalW[rp->NextVR]);

    s32 zl = rp->SlopeL.Interp.InterpolateZ(polygon->FinalZ[rp->CurVL], polygon->FinalZ[rp->NextVL]);
    s32 zr = rp->SlopeR.Interp.InterpolateZ(polygon->FinalZ[rp->CurVR], polygon->FinalZ[rp->NextVR]);

    // right vertical edges are pushed 1px to the left as long as either:
    // the left edge slope is not 0, or the span is not 0 pixels wide, and it is not at the leftmost pixel of the screen
    if (rp->SlopeR.Increment==0 && (rp->SlopeL.Increment!=0 || xstart != xend) && (xend != 0))
        xend--;

    // if the left and right edges are swapped, render backwards.
    if (xstart > xend)
    {
        vlcur = polygon->Vertices[rp->CurVR];
        vlnext = polygon->Vertices[rp->NextVR];
        vrcur = polygon->Vertices[rp->CurVL];
        vrnext = polygon->Vertices[rp->NextVL];

        interp_start = &rp->SlopeR.Interp;
        interp_end = &rp->SlopeL.Interp;

        rp->SlopeR.EdgeParams<true>(&l_edgelen, &l_edgecov);
        rp->SlopeL.EdgeParams<true>(&r_edgelen, &r_edgecov);

        std::swap(xstart, xend);
        std::swap(wl, wr);
        std::swap(zl, zr);

        // CHECKME: edge fill rules for swapped opaque shadow mask polygons
        if ((EffectiveDispCnt & ((1<<4)|(1<<5))) || ((polyalpha < 31) && (EffectiveDispCnt & (1<<3))) || wireframe)
        {
            l_filledge = true;
            r_filledge = true;
        }
        else
        {
            l_filledge = (rp->SlopeR.Negative || !rp->SlopeR.XMajor)
                || (y == polygon->YBottom-1) && rp->SlopeR.XMajor && (RasterX(vlnext) != RasterX(vrnext));
            r_filledge = (!rp->SlopeL.Negative && rp->SlopeL.XMajor)
                || (!(rp->SlopeL.Negative && rp->SlopeL.XMajor) && rp->SlopeR.Increment==0)
                || (y == polygon->YBottom-1) && rp->SlopeL.XMajor && (RasterX(vlnext) != RasterX(vrnext));
        }
    }
    else
    {
        vlcur = polygon->Vertices[rp->CurVL];
        vlnext = polygon->Vertices[rp->NextVL];
        vrcur = polygon->Vertices[rp->CurVR];
        vrnext = polygon->Vertices[rp->NextVR];

        interp_start = &rp->SlopeL.Interp;
        interp_end = &rp->SlopeR.Interp;

        rp->SlopeL.EdgeParams<false>(&l_edgelen, &l_edgecov);
        rp->SlopeR.EdgeParams<false>(&r_edgelen, &r_edgecov);

        // CHECKME: edge fill rules for unswapped opaque shadow mask polygons
        if ((EffectiveDispCnt & ((1<<4)|(1<<5))) || ((polyalpha < 31) && (EffectiveDispCnt & (1<<3))) || wireframe)
        {
            l_filledge = true;
            r_filledge = true;
        }
        else
        {
            l_filledge = ((rp->SlopeL.Negative || !rp->SlopeL.XMajor)
                || (y == polygon->YBottom-1) && rp->SlopeL.XMajor && (RasterX(vlnext) != RasterX(vrnext)))
                || (rp->SlopeL.Increment == rp->SlopeR.Increment) && (xstart+l_edgelen == xend+1);
            r_filledge = (!rp->SlopeR.Negative && rp->SlopeR.XMajor) || (rp->SlopeR.Increment==0)
                || (y == polygon->YBottom-1) && rp->SlopeR.XMajor && (RasterX(vlnext) != RasterX(vrnext));
        }
    }

    // color/texcoord attributes aren't needed for shadow masks
    // all the pixels are guaranteed to have the same alpha
    // even if a texture is used (decal blending is used for shadows)
    // similarly, we can perform alpha test early (checkme)

    if (wireframe) polyalpha = 31;
    if (polyalpha <= GPU3D.RenderAlphaRef) return;

    if(FpgaEmitting)
    {
        const auto clampX=[](s32 x){return std::clamp(x,0,256);};
        const s32 leftEnd=clampX(std::min(xstart+l_edgelen,xend+1));
        const s32 interiorEnd=clampX(std::min(xend-r_edgelen+1,xend+1));
        const s32 begin=l_filledge?clampX(xstart):leftEnd;
        s32 finish=std::max(begin,interiorEnd);
        if(l_filledge)finish=std::max(finish,leftEnd);
        if(r_filledge)finish=std::max(finish,clampX(xend+1));
        if(begin<finish && FpgaFrame.valid){
            const unsigned flags = ((wl==wr && !(wl&127))?fpga3d::Linear:0)|(polygon->WBuffer?fpga3d::WBuffer:0)|
                (rp->DepthTest==DepthTest_LessThan_FrontFacing?fpga3d::Front:0)|((rp->PolyAttr&16)?fpga3d::Back:0)|
                ((rp->DepthTest==DepthTest_Equal_Z || rp->DepthTest==DepthTest_Equal_W)?fpga3d::Equal:0);
            const int width = xend+1-xstart;
            if (fpga3d::kartTextureBanks && EffectiveDispCnt == 0x0d &&
                FpgaFrame.recyclePublished && polygon->WBuffer &&
                width > 0 && width <= 256 && begin >= xstart && finish <= xend+1 &&
                (u32(wl)|u32(wr)) <= 65535 && (u32(zl)|u32(zr)) <= 0xffffff &&
                polyalpha <= 31 && GPU3D.RenderAlphaRef <= 31)
            {
                fpga3d::PackedCommand mask;
                EncodeKartWMask(mask,begin,finish,width,begin-xstart,wl,wr,zl,zr,
                                flags,polyalpha,GPU3D.RenderAlphaRef);
                FpgaFrame.appendPacked(mask);
                rp->XL=rp->SlopeL.Step();rp->XR=rp->SlopeR.Step();return;
            }
            fpga3d::Span sp;sp.first=begin;sp.end=finish;sp.origin=xstart;sp.width=xend+1-xstart;
            sp.w0=wl;sp.w1=wr;sp.z0=zl;sp.z1=zr;sp.mode=2;sp.polyAlpha=polyalpha;sp.alphaRef=GPU3D.RenderAlphaRef;
            sp.flags=flags;
            try {
                if (fpga3d::kartTextureBanks && FpgaFrame.recyclePublished && (EffectiveDispCnt & (1u<<7)))
                    FpgaFrame.appendPacked(fpga3d::packedKartMask(sp));
                else
                    FpgaFrame.append(fpga3d::span(sp));
            } catch(const std::invalid_argument&) {
                FpgaFrame.valid=false;
                FpgaFrame.failure=fpga3d::Outcome::Span;
            }
        }
        rp->XL=rp->SlopeL.Step();rp->XR=rp->SlopeR.Step();return;
    }

    // in wireframe mode, there are special rules for equal Z (TODO)

    int yedge = 0;
    if (y == polygon->YTop)           yedge = 0x4;
    else if (y == polygon->YBottom-1) yedge = 0x8;
    int edge;

    s32 x = xstart;
    Interpolator<0> interpX(xstart, xend+1, wl, wr, polygon->WBuffer);

    if (x < clipStartX) x = clipStartX;
    s32 xlimit;

    // for shadow masks: set stencil bits where the depth test fails.
    // draw nothing.

    // part 1: left edge
    edge = yedge | 0x1;
    xlimit = xstart+l_edgelen;
    if (xlimit > xend+1) xlimit = xend+1;
    if (xlimit < clipStartX) xlimit = clipStartX;
    if (xlimit > clipEndX) xlimit = clipEndX;

    if (!l_filledge) x = xlimit;
    else
    for (; x < xlimit; x++)
    {
        u32 pixeladdr = FirstPixelOffset + (y*ScanlineWidth) + x;

        interpX.SetX(x);

        s32 z = interpX.InterpolateZ(zl, zr);
        u32 dstattr = AttrBuffer[pixeladdr];

        if (!RunDepthTest(fnDepthTest, DepthBuffer[pixeladdr], z, dstattr))
            stencilBuffer[256*(y&0x1) + x] = 1;

        if ((dstattr & 0xF)
#if NDS4MISTER_NATIVE_SHADOW_SINGLE_LAYER
            && LowerLayerBufferSize
#endif
           )
        {
            pixeladdr += BufferSize;
            if (!RunDepthTest(fnDepthTest, DepthBuffer[pixeladdr], z, AttrBuffer[pixeladdr]))
                stencilBuffer[256*(y&0x1) + x] |= 0x2;
        }
    }

    // part 2: polygon inside
    edge = yedge;
    xlimit = xend-r_edgelen+1;
    if (xlimit > xend+1) xlimit = xend+1;
    if (xlimit < clipStartX) xlimit = clipStartX;
    if (xlimit > clipEndX) xlimit = clipEndX;
    if (wireframe && !edge) x = std::max(x, xlimit);
    else for (; x < xlimit; x++)
    {
        u32 pixeladdr = FirstPixelOffset + (y*ScanlineWidth) + x;

        interpX.SetX(x);

        s32 z = interpX.InterpolateZ(zl, zr);
        u32 dstattr = AttrBuffer[pixeladdr];

        if (!RunDepthTest(fnDepthTest, DepthBuffer[pixeladdr], z, dstattr))
            stencilBuffer[256*(y&0x1) + x] = 1;

        if ((dstattr & 0xF)
#if NDS4MISTER_NATIVE_SHADOW_SINGLE_LAYER
            && LowerLayerBufferSize
#endif
           )
        {
            pixeladdr += BufferSize;
            if (!RunDepthTest(fnDepthTest, DepthBuffer[pixeladdr], z, AttrBuffer[pixeladdr]))
                stencilBuffer[256*(y&0x1) + x] |= 0x2;
        }
    }

    // part 3: right edge
    edge = yedge | 0x2;
    xlimit = xend+1;
    if (xlimit < clipStartX) xlimit = clipStartX;
    if (xlimit > clipEndX) xlimit = clipEndX;

    if (r_filledge)
    for (; x < xlimit; x++)
    {
        u32 pixeladdr = FirstPixelOffset + (y*ScanlineWidth) + x;

        interpX.SetX(x);

        s32 z = interpX.InterpolateZ(zl, zr);
        u32 dstattr = AttrBuffer[pixeladdr];

        if (!RunDepthTest(fnDepthTest, DepthBuffer[pixeladdr], z, dstattr))
            stencilBuffer[256*(y&0x1) + x] = 1;

        if ((dstattr & 0xF)
#if NDS4MISTER_NATIVE_SHADOW_SINGLE_LAYER
            && LowerLayerBufferSize
#endif
           )
        {
            pixeladdr += BufferSize;
            if (!RunDepthTest(fnDepthTest, DepthBuffer[pixeladdr], z, AttrBuffer[pixeladdr]))
                stencilBuffer[256*(y&0x1) + x] |= 0x2;
        }
    }

    rp->XL = rp->SlopeL.Step();
    rp->XR = rp->SlopeR.Step();
}



#if defined(__arm__) && defined(__ARM_NEON)
// Default perspective factors remain scalar and exact. W-depth and attributes can
// batch four pixels. Select W-depth specialization once per span so Z-buffer
// pixels retain the original loop without a runtime batching-mode branch.
// Rendering and writes remain in X order.
template<int dir>
[[gnu::always_inline]] inline void
SoftRenderer3D::Interpolator<dir>::GetApproximateFactors4(
    s32 firstX, u32* factors) const noexcept
{
    static_assert(dir == 0);
    NDS4MiSTerApproximateFactors4(firstX - x0, xdiff, w0n, w1d, factors);
}

// W depths use factors in [0,256]. With x in [0,width], the
// denominator fits 24 bits even if (w0-w1) wraps in the multiply-add.
// ARMv7 VRECPE on the A9 is within 0.731 quotient units across this range.
// Recover the exact integer quotient from one signed remainder.
[[gnu::always_inline]] inline void ExactWGroup4(
    u32 x, u32 width, u32 w0, u32 w1, u32* factors) noexcept
{
    assert(x+3<=width && width<=256 && w0<=65535 && w1<=65535);
    const uint32x4_t lanes = {0,1,2,3};
    const auto xx = vaddq_u32(vdupq_n_u32(x),lanes);
    const auto num = vmulq_n_u32(xx,w0<<8);
    const auto den = vmaxq_u32(vdupq_n_u32(1),
        vmlaq_n_u32(vdupq_n_u32(width*w1),xx,w0-w1));
    const auto inv = vrecpeq_f32(vcvtq_f32_u32(den));
    const auto q = vcvtq_u32_f32(vmulq_f32(vcvtq_f32_u32(num),inv));
    // q may differ by one. The exact residual lies in [-den,2*den),
    // so both comparisons are signed even if q*den wraps modulo 2^32.
    const auto diff = vreinterpretq_s32_u32(vmlsq_u32(num,q,den));
    const auto high = vreinterpretq_u32_s32(vshrq_n_s32(diff,31));
    const auto low = vcgeq_s32(diff,vreinterpretq_s32_u32(den));
    vst1q_u32(factors,vsubq_u32(vaddq_u32(q,high),low));
}

template<int dir>
[[gnu::always_inline]] inline void
SoftRenderer3D::Interpolator<dir>::GetCorrectedFactors4(s32 firstX, u32* factors) const noexcept
{
    static_assert(dir == 0);
    if (wbuffer)
        ExactWGroup4(firstX - x0, xdiff, w0n, w1d, factors);
    else
        NDS4MiSTerReciprocalFactors4<true>(firstX - x0, xdiff, w0n, w1d, factors);
}

template<bool Mirror>
[[gnu::hot,gnu::noinline]] s32 SoftRenderer3D::DrawColumnRun(
    RendererPolygon* rp, s32 y, s32 firstX, s32 endX, Interpolator<0>& x,
    Interpolator<0>::SpanDepthInterpolator& spanDepth, u32 tint,
    s32 s, s32 t, s32 dt)
{
    const auto& ps = rp->PixelState;
    const u32 polyattr = rp->PolyAttr;
    const u32 ref = GPU3D.RenderAlphaRef;
    const u32 pitch = ps.TextureWidth;
    const u32 row = FirstPixelOffset + y*ScanlineWidth;
    const auto fold = [](s32 value) -> u32 {
        const u32 v = u32(value);
        return (v ^ (Mirror && (v & 128u) ? 127u : 0u)) & 127u;
    };
    const u32 column = Mirror ? fold(s) : (u32(s)&(pitch-1));
    const u32* base = ps.TexturePixels+column;
    uint32x4_t step;
    uint32x4_t depth = spanDepth.BeginDepthRun(x.UnitWFactor(firstX),step);
    const bool writeDepth = rp->PolyData->Attr & (1<<11);
    for (; firstX+3<endX; firstX+=4,t+=4*dt,depth=vaddq_u32(depth,step))
    {
        const u32 a = row+firstX;
        const u32 texels[4] = {base[pitch*fold(t>>12)],
            base[pitch*fold((t+dt)>>12)],base[pitch*fold((t+2*dt)>>12)],
            base[pitch*fold((t+3*dt)>>12)]};
        if (Mirror && !((texels[0]|texels[1]|texels[2]|texels[3])>>24)) continue;
        const uint32x4_t src = vld1q_u32(texels);
        const uint32x4_t z = vshrq_n_u32(depth,8);
        const uint32x4_t pass = vcltq_s32(vreinterpretq_s32_u32(z),
            vreinterpretq_s32_u32(vld1q_u32(DepthBuffer+a)));
        const uint32x4_t color=NDS4MiSTerModulateCachedOpaqueVector4(src,vdupq_n_u32(tint));
        if (vget_lane_u64(vreinterpret_u64_u32(vand_u32(
                vget_low_u32(pass),vget_high_u32(pass))),0)==~u64(0) &&
            NDS4MiSTerAllCachedTexelsOpaque4(color))
        {
            vst1q_u32(DepthBuffer+a,z);
            vst1q_u32(ColorBuffer+a,color);
            vst1q_u32(AttrBuffer+a,vdupq_n_u32(polyattr));
            continue;
        }
        alignas(16) u32 colors[4],zs[4];
        vst1q_u32(colors,color);
        vst1q_u32(zs,z);
        for (u32 i=0;i<4;++i)
        {
            u32 at=a+i;
            const u32 alpha=colors[i]>>24;
            if (alpha<=ref || !NDS4MiSTerSelectCachedDepthPixel(
                    DepthBuffer,AttrBuffer,LowerLayerBufferSize,zs[i],at)) continue;
            if (alpha==31)
            {
                DepthBuffer[at]=zs[i];
                ColorBuffer[at]=colors[i];
                AttrBuffer[at]=polyattr;
            }
            else
            {
                const s32 outZ=writeDepth?s32(zs[i]):-1;
                const bool lower=(AttrBuffer[at]&0xF) && at<LowerLayerBufferSize;
                PlotTranslucentPixel(at,colors[i],outZ,polyattr,0);
                if (lower) PlotTranslucentPixel(at+BufferSize,colors[i],outZ,polyattr,0);
            }
        }
    }
    x.SetPerspectiveBatchX(firstX-1,x.UnitWFactor(firstX-1));
    x.FinishPerspectiveBatch();
    return firstX;
}

template<bool BatchWDepth, bool OpaquePolygon, bool Approximate, bool Corrected, bool DirectZ>
[[gnu::hot, gnu::noinline]] s32
SoftRenderer3D::RenderCachedModulatePerspectiveInteriorBatch4(
    RendererPolygon* rp, s32 y, s32 firstX, s32 endX,
    Interpolator<0>& interpX,
    Interpolator<0>::SpanDepthInterpolator& spanDepth,
    Interpolator<0>::SpanInterpolator& spanAttributes)
{
    assert(OpaquePolygon ? rp->PixelState.PolyAlpha == 31 :
        rp->PixelState.PolyAlpha >= 1 && rp->PixelState.PolyAlpha < 31);
    Polygon* polygon = rp->PolyData;
    const auto& pixelState = rp->PixelState;
    const u32 polyattr = rp->PolyAttr;
    const u32 alphaRef = GPU3D.RenderAlphaRef;
    const bool textureFullyOpaque = OpaquePolygon &&
        TextureCache.Loader().TrackOpacity && pixelState.TexturePixels[
            pixelState.TextureWidth * pixelState.TextureHeight +
            pixelState.TextureHeight];
    const bool writeTranslucentDepth = polygon->Attr & (1<<11);
    const u32 rowAddress = FirstPixelOffset + y * ScanlineWidth;
    // Classify and pack once per span, not once per lane. Only S/T need
    // perspective interpolation when all three color endpoints agree.
    u32 packedSpanColor = 0;
    const bool constantColor =
        spanAttributes.GetConstantColor(packedSpanColor);
    // Exact Z batches preserve all texture channels when vertex modulation is white.
    const bool neutralColor = OpaquePolygon && (NeutralWhite || Corrected) && constantColor &&
        packedSpanColor == 0x003f3f3fu;
    const auto coefficients = spanAttributes.PreparePerspectiveBatch();
    const s32 initialX = firstX;
    static_assert(!Approximate || (BatchWDepth && OpaquePolygon));
    const bool plainRepeat = Approximate && pixelState.TextureWrapFlags == 3;
    NDS4MiSTerRepeatTextureCoordinates4 preparedRepeat;
    if constexpr (Approximate)
        preparedRepeat = NDS4MiSTerPrepareRepeatTextureCoordinates4(
            pixelState.TexturePixels,pixelState.TextureWidthMask,
            pixelState.TextureHeightMask,pixelState.TextureWidthShift);


    alignas(16) u32 factors[4];
    for (; firstX + 3 < endX; firstX += 4)
    {
        u32 pixelAddresses[4];
        s32 depths[4];
        u32 passingPixels = 0;
        bool allFront = true;
        static_assert(!DirectZ || (OpaquePolygon && Corrected && !BatchWDepth));
        if constexpr ((BatchWDepth || DirectZ) && Corrected && OpaquePolygon)
        {
            if constexpr (DirectZ)
            {
                if (!spanDepth.GetNativeZFour(firstX,depths))
                    break;
            }
            else
            {
                interpX.GetCorrectedFactors4(firstX,factors);
                spanDepth.InterpolatePerspectiveDepthBatch4(factors,depths);
            }
            const u32 first=rowAddress+firstX;
            const auto oldZ=vreinterpretq_s32_u32(vld1q_u32(DepthBuffer+first));
            auto front=vcltq_s32(vld1q_s32(depths),oldZ);
            if constexpr (DirectZ)
            {
                // Single-layer front-facing depth test, including the opaque
                // backface tie. Empty groups need no texture fetch or shading.
                const auto equal=vceqq_s32(vld1q_s32(depths),oldZ);
                const auto back=vceqq_u32(vandq_u32(vld1q_u32(AttrBuffer+first),
                    vdupq_n_u32(0x00400010)),vdupq_n_u32(0x10));
                front=vorrq_u32(front,vandq_u32(equal,back));
                // Z advances independently. Derive perspective factors only
                // for visible groups and the final group needed by the scalar
                // tail. W mode is invariant throughout this span.
                const bool hidden=!vget_lane_u64(vreinterpret_u64_u32(vorr_u32(
                    vget_low_u32(front),vget_high_u32(front))),0);
                if (hidden && firstX+7 < endX) continue;
                interpX.GetCorrectedFactors4(firstX,factors);
                if (firstX+7 >= endX)
                    interpX.SetPerspectiveBatchX(firstX+3, factors[3]);
                if (hidden) continue;
            }
            // A hidden group cannot reach either the alpha or blend path
            // with the lower layer disabled. Ties need the native edge test.
            if (!DirectZ && GPU3D.ColumnRunsEnabled() && !LowerLayerBufferSize && pixelState.TextureWrapFlags!=15)
            {
                const auto behind=vcgtq_s32(vld1q_s32(depths),
                    vreinterpretq_s32_u32(vld1q_u32(DepthBuffer+first)));
                if (vget_lane_u64(vreinterpret_u64_u32(vand_u32(
                        vget_low_u32(behind),vget_high_u32(behind))),0)==~u64(0))
                    continue;
            }
            // No scalar state is consumed until the four-wide loop finishes.
            const auto f=vreinterpretq_s32_u32(vld1q_u32(factors));
            const auto component=[&](unsigned i){
                return vmlaq_n_s32(vdupq_n_s32(coefficients.Origin256[i]),
                    f,coefficients.SignedDelta[i]);
            };
            // Coordinates are signed 12.4. For plain repeat, the low
            // masked bits survive the combined arithmetic shift exactly.
            uint32x4_t tex;
            if (pixelState.TextureWrapFlags==3)
            {
                const auto s=vand_u16(vreinterpret_u16_s16(vshrn_n_s32(component(3),12)),
                    vdup_n_u16(pixelState.TextureWidthMask));
                const auto t=vand_u16(vreinterpret_u16_s16(vshrn_n_s32(component(4),12)),
                    vdup_n_u16(pixelState.TextureHeightMask));
                alignas(16) u32 offsets[4];
                vst1q_u32(offsets,vmlal_n_u16(vmovl_u16(s),t,pixelState.TextureWidth));
                tex=NDS4MiSTerGatherCachedTexels4(pixelState.TexturePixels,offsets);
            }
            else
            {
                s16 s[4],t[4];
                vst1_s16(s,vshrn_n_s32(component(3),8));
                vst1_s16(t,vshrn_n_s32(component(4),8));
                tex=LookupCachedTexels4(pixelState,s,t);
            }
            // Modulation with polygon alpha 31 leaves texture alpha intact.
            // These lanes can never contribute to either layer.
            const auto pair=vorr_u32(vget_low_u32(tex),vget_high_u32(tex));
            if (!(vget_lane_u32(vorr_u32(pair,vrev64_u32(pair)),0)&0xff000000u))
                continue;
            const auto channel=[&](unsigned i){
                return vshrq_n_u32(vreinterpretq_u32_s32(vshrq_n_s32(component(i),8)),3);
            };
            const auto vertex=constantColor ? vdupq_n_u32(packedSpanColor) :
                vorrq_u32(channel(0),vorrq_u32(vshlq_n_u32(channel(1),8),
                                             vshlq_n_u32(channel(2),16)));
            const auto colors=neutralColor ? NDS4MiSTerNeutralWhiteModulate4(tex) :
                NDS4MiSTerModulateCachedOpaqueVector4(tex,vertex);
            alignas(16) u32 rgba[4];
            const auto opaque = vceqq_u32(vshrq_n_u32(colors,24),vdupq_n_u32(31));
            const auto accepted = vandq_u32(front,opaque);
            if (alphaRef < 31 && vget_lane_u64(vreinterpret_u64_u32(vand_u32(
                vget_low_u32(accepted),vget_high_u32(accepted))),0)==~u64(0))
            {
                vst1q_u32(DepthBuffer+first,vreinterpretq_u32_s32(vld1q_s32(depths)));
                vst1q_u32(ColorBuffer+first,colors);
                vst1q_u32(AttrBuffer+first,vdupq_n_u32(polyattr));
                continue;
            }
            // Preserve draw order and the original equal-depth and edge rules.
            vst1q_u32(rgba,colors);
            for (unsigned i=0;i<4;++i)
            {
                const u32 alpha=rgba[i]>>24;
                u32 addr=first+i;
                if constexpr (DirectZ)
                {
                    if (alpha<=alphaRef || !front[i]) continue;
                }
                else if (alpha<=alphaRef || !NDS4MiSTerSelectCachedDepthPixel(
                             DepthBuffer,AttrBuffer,LowerLayerBufferSize,depths[i],addr))
                    continue;
                if (alpha==31)
                {
                    DepthBuffer[addr]=depths[i];
                    ColorBuffer[addr]=rgba[i];
                    AttrBuffer[addr]=polyattr;
                }
                else
                {
                    const u32 dstattr=AttrBuffer[addr];
                    const s32 z=writeTranslucentDepth ? depths[i] : -1;
                    PlotTranslucentPixel(addr,rgba[i],z,polyattr,0);
                    if ((dstattr&0xf) && addr<LowerLayerBufferSize)
                        PlotTranslucentPixel(addr+BufferSize,rgba[i],z,polyattr,0);
                }
            }
            continue;
        }

        if constexpr (Corrected && !BatchWDepth)
        {
            static_assert(!BatchWDepth && OpaquePolygon && !Approximate);
            interpX.GetCorrectedFactors4(firstX, factors);
            if (spanDepth.GetNativeZFour(firstX, depths))
                interpX.SetPerspectiveBatchX(firstX + 3, factors[3]);
            else
            {
                for (u32 lane = 0; lane < 4; ++lane)
                {
                    interpX.SetPerspectiveBatchX(firstX + lane, factors[lane]);
                    depths[lane] = spanDepth.Interpolate();
                }
            }
        }

        if constexpr (BatchWDepth)
        {
            if constexpr (Approximate)
            {
                interpX.GetApproximateFactors4(firstX, factors);
#ifdef NDS4MISTER_APPROX_FACTOR_TEST
                ApproxFactorTestPixels.fetch_add(4, std::memory_order_relaxed);
#endif
            }
            else if constexpr (Corrected)
            {
                // The integer correction recovers the native quotient for all four lanes.
                interpX.GetCorrectedFactors4(firstX, factors);
                interpX.SetPerspectiveBatchX(firstX + 3, factors[3]);
            }
            else
                for (unsigned lane = 0; lane < 4; ++lane)
                {
                    interpX.SetXFast<true>(firstX + lane);
                    factors[lane] = interpX.PerspectiveFactor();
                }
            spanDepth.InterpolatePerspectiveDepthBatch4(factors, depths);
        }

        for (u32 lane = 0; lane < 4; ++lane)
        {
            const s32 x = firstX + static_cast<s32>(lane);
            const u32 frontAddress = rowAddress + x;
            u32 pixeladdr = frontAddress;

            s32 z;
            if constexpr (BatchWDepth || Corrected)
                z = depths[lane];
            else
            {
                interpX.SetXFast<true>(x);
                factors[lane] = interpX.PerspectiveFactor();
                z = spanDepth.Interpolate();
            }

            // A strictly nearer pixel does not depend on destination
            // attributes. Share the scalar path's exact lazy selection;
            // equal depth and lower-layer fallback still consult them.
            if (!NDS4MiSTerSelectCachedDepthPixel(
                    DepthBuffer, AttrBuffer, LowerLayerBufferSize, z, pixeladdr))
            {
                allFront = false;
                continue;
            }
            if (pixeladdr != frontAddress)
                allFront = false;

            pixelAddresses[lane] = pixeladdr;
            depths[lane] = z;
            passingPixels |= 1u << lane;
        }

        if (passingPixels == 0)
            continue;

        alignas(16) u32 vertexColors[4];
        s16 textureS[4];
        s16 textureT[4];
        spanAttributes.InterpolatePerspectiveBatch4(
            factors, vertexColors, textureS, textureT,
            constantColor, packedSpanColor, coefficients);

        const bool fullDepthPass = passingPixels == 0xFu;
        alignas(16) u32 texels[4];
        if (fullDepthPass)
        {
            uint32x4_t sourceVector;
            if constexpr (Approximate)
                sourceVector = plainRepeat ? NDS4MiSTerRepeatTextureLookup4(preparedRepeat, textureS, textureT) :
                    LookupCachedTexels4(pixelState, textureS, textureT);
            else
                sourceVector = LookupCachedTexels4(pixelState, textureS, textureT);
            uint32x4_t colorVector;
            if constexpr (OpaquePolygon)
            {
#ifdef NDS4MISTER_NEUTRAL_WHITE_TEST
                NeutralWhiteConsideredPixels.fetch_add(4, std::memory_order_relaxed);
                if (neutralColor)
                    NeutralWhiteBypassedPixels.fetch_add(4, std::memory_order_relaxed);
#endif
                colorVector = neutralColor ?
                    NDS4MiSTerNeutralWhiteModulate4(sourceVector) :
                    NDS4MiSTerModulateCachedOpaqueVector4(
                        sourceVector, vld1q_u32(vertexColors));
            }
            else
                colorVector = NDS4MiSTerModulateCachedTranslucentVector4(
                    sourceVector, vld1q_u32(vertexColors), pixelState.PolyAlpha);
            // Four fully opaque adjacent front-layer pixels have no blend
            // dependencies. Preserve exactly the scalar color/depth/attr
            // writes, but commit each plane as one unaligned-safe vector.
            if (OpaquePolygon && allFront && alphaRef < 31 &&
                (textureFullyOpaque || NDS4MiSTerAllCachedTexelsOpaque4(colorVector)))
            {
                const u32 address = rowAddress + firstX;
                vst1q_u32(DepthBuffer + address,
                    vreinterpretq_u32_s32(vld1q_s32(depths)));
                vst1q_u32(ColorBuffer + address, colorVector);
                vst1q_u32(AttrBuffer + address, vdupq_n_u32(polyattr));
                continue;
            }
            // Only the scalar alpha/blend fallback needs an addressable array.
            vst1q_u32(texels, colorVector);
        }

        for (u32 lane = 0; lane < 4; ++lane)
        {
            if (!(passingPixels & (1u << lane)))
                continue;

            const u32 pixeladdr = pixelAddresses[lane];
            s32 z = depths[lane];
            const u32 color = fullDepthPass ?
                texels[lane] :
                RenderPixelCachedModulate(
                    pixelState, vertexColors[lane],
                    textureS[lane], textureT[lane]);
            const u8 alpha = color >> 24;

            if (alpha <= alphaRef)
                continue;

            if (alpha == 31)
            {
                DepthBuffer[pixeladdr] = z;
                ColorBuffer[pixeladdr] = color;
                AttrBuffer[pixeladdr] = polyattr;
            }
            else
            {
                // Preserve the pre-blend value: PlotTranslucentPixel may
                // update it. Rejected and opaque pixels never need this load.
                const u32 dstattr = AttrBuffer[pixeladdr];
                if (!writeTranslucentDepth)
                    z = -1;
                PlotTranslucentPixel(pixeladdr, color, z, polyattr, 0);

                if ((dstattr & 0xF) && (pixeladdr < LowerLayerBufferSize))
                    PlotTranslucentPixel(
                        pixeladdr + BufferSize, color, z, polyattr, 0);
            }
        }
    }

    if constexpr (Corrected)
        if (firstX != initialX)
        {
            if constexpr (BatchWDepth && OpaquePolygon)
                interpX.SetPerspectiveBatchX(firstX-1,factors[3]);
            interpX.FinishPerspectiveBatch();
        }
    if constexpr (Approximate)
        if (firstX != initialX)
            interpX.RestoreExactPerspectiveX(firstX - 1);
    return firstX;
}
#endif

// Translucent paletted effects have no opaque writes. Fetch alpha before
// touching the frame buffers. The two windings use different depth ties.
void SoftRenderer3D::RenderDawnEffectSpan(
        const RendererPolygon* rp, s32 y, s32 firstX, s32 endX, s32 depth,
        u32 tint, Interpolator<0>::SpanInterpolator::LinearTexture uv)
{
    const auto& fx = rp->PixelState;
    const bool front = rp->DepthTest == DepthTest_LessThan_FrontFacing;
    const u32 alphaRef = GPU3D.RenderAlphaRef;
    const u32 z = (rp->PolyData->Attr & (1u << 11)) ? u32(depth) : ~0u;
    const u32 row = FirstPixelOffset + y * ScanlineWidth;
    const u32 attr = rp->PolyAttr;
    const u32 alpha = fx.PolyAlpha;
    if (alpha <= alphaRef) return;
    for (s32 x = firstX; x < endX; ++x)
    {
        const u32 texel = fx.TexturePixels[NDS4MiSTerCachedTextureIndexForMode<0>(
            s16(uv.S >> 16), s16(uv.T >> 16), fx.TextureWidth, fx.TextureHeight,
            fx.TextureWidthMask, fx.TextureHeightMask, 0, fx.TextureWidthShift)];
        uv.S += uv.StepS;
        uv.T += uv.StepT;
        if (!(texel >> 24)) continue;
        const u32 addr = row + x;
        const s32 oldZ = s32(DepthBuffer[addr]);
        if (!(depth < oldZ || (front && depth == oldZ && (AttrBuffer[addr] & 0x00400010u) == 0x10u)))
            continue;
        u32 color;
        if (tint == 0x003f3f3fu && (texel >> 24) == 31)
            color = (texel & 0x003f3f3fu) | (alpha << 24);
        else if (!NDS4MiSTerModulateVisibleCachedPixel(texel, tint, alpha, alphaRef, color))
            continue;
        PlotTranslucentPixel(addr, color, z, attr, 0);
    }
}

[[gnu::hot, gnu::noinline]] void
SoftRenderer3D::RenderCachedModulateInteriorSpan(
    RendererPolygon* rp, s32 y, s32 firstX, s32 endX,
    Interpolator<0>& interpX,
    Interpolator<0>::SpanDepthInterpolator& spanDepth,
    Interpolator<0>::SpanInterpolator& spanAttributes)
{
    s16 constantTextureT;
    const bool constantTextureTSpan = spanAttributes.GetConstantTextureT(constantTextureT);
    if (constantTextureTSpan)
    {
        const auto& state = rp->PixelState;
        const u32 row = NDS4MiSTerCachedTextureIndex(
            0, constantTextureT, state.TextureWidth, state.TextureHeight,
            state.TextureWidthMask, state.TextureHeightMask,
            state.TextureWrapFlags, state.TextureWidthShift) >> state.TextureWidthShift;
        const u32 maximumTextureAlpha = state.TexturePixels[
            state.TextureWidth * state.TextureHeight + row];
        const u32 maximumAlpha =
            ((maximumTextureAlpha + 1) * (state.PolyAlpha + 1) - 1) >> 5;
        // Modulate spans cannot exceed the row's maximum alpha, regardless
        // of S, depth, color or perspective. A wholly rejected row changes
        // none of the color/depth/attribute planes or interpolation history.
        if (maximumAlpha <= GPU3D.RenderAlphaRef) return;
    }
#if defined(__arm__) && defined(__ARM_NEON)
    // Batch independent depth/attributes and shade work. Translucent polygons
    // use the exact polygon*texture alpha kernel; alpha test and framebuffer
    // blending still run in the same X order, including lower-layer writes.
    // Four-pixel kernels leave all interpolation state untouched when their
    // loop is empty. Let the existing scalar tail handle shorter spans.
    if (!AvoidEmptyPerspectiveBatches || firstX + 3 < endX)
    {
        if (rp->PixelState.PolyAlpha == 31 && spanAttributes.IsPerspective())
        {
            const auto& ps=rp->PixelState;
            s32 s,t,dt;
            u32 tint;
            if (GPU3D.ColumnRunsEnabled() && endX-firstX>=192 && GPU3D.RenderAlphaRef<31 &&
                ps.TextureHeight==128 && ((ps.TextureWrapFlags==15 && ps.TextureWidth==128) ||
                (ps.TextureWrapFlags==3 && (ps.TextureWidth==64 || ps.TextureWidth==256))) &&
                spanDepth.CanBatchPerspectiveDepth4() && interpX.UnitWSpan(firstX,endX) &&
                spanAttributes.GetConstantColor(tint) &&
                spanAttributes.ColumnStep(interpX.UnitWFactor(firstX),s,t,dt))
            {
                firstX=ps.TextureWrapFlags==15 ?
                    DrawColumnRun<true>(rp,y,firstX,endX,interpX,spanDepth,tint,s,t,dt) :
                    DrawColumnRun<false>(rp,y,firstX,endX,interpX,spanDepth,tint,s,t,dt);
            }
            else if (ApproximateFactors && !(EffectiveDispCnt & 16) && !AlternateRows &&
                !Quarter && !Tiny && !rp->PolyData->IsShadow && !rp->PolyData->IsShadowMask &&
                spanDepth.CanBatchPerspectiveDepth4() &&
                interpX.CanBatchPerspectiveFactors(firstX, endX))
                firstX = RenderCachedModulatePerspectiveInteriorBatch4<true, true, true>(
                    rp, y, firstX, endX, interpX, spanDepth, spanAttributes);
            else if ((GPU3D.VectorWDepthEnabled() ||
                      (GPU3D.ColumnRunsEnabled() && !LowerLayerBufferSize &&
                       !(EffectiveDispCnt & 16) && !AlternateRows && !Quarter && !Tiny)) &&
                     firstX + 3 < endX && spanDepth.CanBatchPerspectiveDepth4() &&
                     interpX.CanBatchPerspectiveFactors(firstX, endX))
                firstX = RenderCachedModulatePerspectiveInteriorBatch4<true, true, false, true>(
                    rp, y, firstX, endX, interpX, spanDepth, spanAttributes);
            else if (spanDepth.CanBatchPerspectiveDepth4())
                firstX = RenderCachedModulatePerspectiveInteriorBatch4<true>(
                    rp, y, firstX, endX, interpX, spanDepth, spanAttributes);
            else if (firstX + 3 < endX && interpX.CanBatchPerspectiveFactors(firstX, endX))
            {
                if (!rp->PolyData->WBuffer && GPU3D.IsPositionalDamageProbeEligible() &&
                    GPU3D.OccludedSpanCullingEnabled() && !LowerLayerBufferSize && EffectiveDispCnt == 9)
                    firstX = RenderCachedModulatePerspectiveInteriorBatch4<false, true, false, true, true>(
                        rp, y, firstX, endX, interpX, spanDepth, spanAttributes);
                else
                    firstX = RenderCachedModulatePerspectiveInteriorBatch4<false, true, false, true>(
                    rp, y, firstX, endX, interpX, spanDepth, spanAttributes);
            }
            else
                firstX = RenderCachedModulatePerspectiveInteriorBatch4<false>(
                    rp, y, firstX, endX, interpX, spanDepth, spanAttributes);
        }
        else if (spanAttributes.IsPerspective())
        {
            if (spanDepth.CanBatchPerspectiveDepth4())
                firstX = RenderCachedModulatePerspectiveInteriorBatch4<true, false>(
                    rp, y, firstX, endX, interpX, spanDepth, spanAttributes);
            else
                firstX = RenderCachedModulatePerspectiveInteriorBatch4<false, false>(
                    rp, y, firstX, endX, interpX, spanDepth, spanAttributes);
        }
    }
#endif

    // Select once per scalar span, never once per pixel. Equal RGB endpoints
    // imply invariant exact DS color in both linear and perspective modes.
    u32 packedSpanColor = 0;
    const bool constantColor = spanAttributes.GetConstantColor(packedSpanColor);
    s32 constantSpanDepth = 0;
    const bool constantLinearDepth = constantColor &&
        spanDepth.GetLinearConstantDepth(constantSpanDepth);
    const bool neutralOpaque = constantLinearDepth &&
        packedSpanColor == 0x003f3f3fu && rp->PixelState.PolyAlpha == 31;
    // NSMB uses a mirrored A3I5 texture for the closing silhouette. Its
    // clipped fan has constant depth and color, including the early fade.
    // Use the exact linear interpolator and reuse modulation across equal
    // texels. Keep the ordinary edge, depth, alpha and blend rules.
    const auto& mask = rp->PixelState;
    if (constantLinearDepth && endX - firstX >= 8 && mask.TextureFormat == 1 &&
        mask.TextureWidth == 128 && mask.TextureHeight == 128 &&
        mask.TextureWrapFlags == 15 && !LowerLayerBufferSize &&
        GPU3D.NarrowOverlaySpansEnabled() && GPU3D.FixedWProjectionEnabled())
    {
        Interpolator<0>::SpanInterpolator::LinearTexture uv;
        if (spanAttributes.PrepareLinearTexture(firstX, endX, uv))
        {
            const u32 alphaRef = GPU3D.RenderAlphaRef;
            const u32 attr = rp->PolyAttr;
            const bool zwrite = (rp->PolyData->Attr & (1u << 11)) != 0;
            const auto mirror = [](u32 v) {
                const u32 index = v >> 20;
                return (index ^ (0u - ((index >> 7) & 1u))) & 127u;
            };
            const u32 row = FirstPixelOffset + y * ScanlineWidth;
            u32 prior = 0, color = 0;
            for (int i=firstX; i<endX; ++i)
            {
                const auto texel = mask.TexturePixels[(mirror(uv.T)<<7) | mirror(uv.S)];
                uv.S += uv.StepS;
                uv.T += uv.StepT;
                if (texel != prior)
                {
                    prior = texel;
                    if (!NDS4MiSTerModulateVisibleCachedPixel(
                            texel, packedSpanColor, mask.PolyAlpha, alphaRef, color))
                        color = 0;
                }
                u32 address = row + i;
                if (!color || !NDS4MiSTerSelectCachedDepthPixel(DepthBuffer, AttrBuffer,
                        0, constantSpanDepth, address)) continue;
                if ((color >> 24) == 31)
                {
                    DepthBuffer[address] = constantSpanDepth;
                    ColorBuffer[address] = color;
                    AttrBuffer[address] = attr;
                }
                else PlotTranslucentPixel(address, color, zwrite ? constantSpanDepth : -1, attr, 0);
            }
            interpX.SetLinearX(endX-1);
            return;
        }
    }
    switch (rp->PixelState.TextureWrapFlags)
    {
    case 0x0u:
        if (neutralOpaque && UseSpriteRasterSpans)
            RenderCachedModulateIntegralTextureDispatch<0x0u>(
                rp, y, firstX, endX, interpX, spanDepth, spanAttributes,
                packedSpanColor, constantSpanDepth);
        else if (neutralOpaque)
            RenderCachedModulateInteriorSpanMode<0x0u, true, true, true>(
                rp, y, firstX, endX, interpX, spanDepth, spanAttributes,
                packedSpanColor, constantSpanDepth);
        else if (constantLinearDepth && constantTextureTSpan)
            RenderCachedModulateInteriorSpanMode<0x0u, true, true, false, true>(
                rp, y, firstX, endX, interpX, spanDepth, spanAttributes,
                packedSpanColor, constantSpanDepth);
        else if (constantLinearDepth)
            RenderCachedModulateInteriorSpanMode<0x0u, true, true>(
                rp, y, firstX, endX, interpX, spanDepth, spanAttributes,
                packedSpanColor, constantSpanDepth);
        else if (constantColor)
            RenderCachedModulateInteriorSpanMode<0x0u, true>(
                rp, y, firstX, endX, interpX, spanDepth, spanAttributes, packedSpanColor);
        else
            RenderCachedModulateInteriorSpanMode<0x0u>(
                rp, y, firstX, endX, interpX, spanDepth, spanAttributes);
        return;
    case 0x3u:
        if (neutralOpaque && UseSpriteRasterSpans)
            RenderCachedModulateIntegralTextureDispatch<0x3u>(
                rp, y, firstX, endX, interpX, spanDepth, spanAttributes,
                packedSpanColor, constantSpanDepth);
        else if (neutralOpaque)
            RenderCachedModulateInteriorSpanMode<0x3u, true, true, true>(
                rp, y, firstX, endX, interpX, spanDepth, spanAttributes,
                packedSpanColor, constantSpanDepth);
        else if (constantLinearDepth && constantTextureTSpan)
            RenderCachedModulateInteriorSpanMode<0x3u, true, true, false, true>(
                rp, y, firstX, endX, interpX, spanDepth, spanAttributes,
                packedSpanColor, constantSpanDepth);
        else if (constantLinearDepth)
            RenderCachedModulateInteriorSpanMode<0x3u, true, true>(
                rp, y, firstX, endX, interpX, spanDepth, spanAttributes,
                packedSpanColor, constantSpanDepth);
        else if (constantColor)
            RenderCachedModulateInteriorSpanMode<0x3u, true>(
                rp, y, firstX, endX, interpX, spanDepth, spanAttributes, packedSpanColor);
        else
            RenderCachedModulateInteriorSpanMode<0x3u>(
                rp, y, firstX, endX, interpX, spanDepth, spanAttributes);
        return;
    default:
        if (neutralOpaque && UseSpriteRasterSpans)
            RenderCachedModulateIntegralTextureDispatch<0xFFu>(
                rp, y, firstX, endX, interpX, spanDepth, spanAttributes,
                packedSpanColor, constantSpanDepth);
        else if (neutralOpaque)
            RenderCachedModulateInteriorSpanMode<0xFFu, true, true, true>(
                rp, y, firstX, endX, interpX, spanDepth, spanAttributes,
                packedSpanColor, constantSpanDepth);
        else if (constantLinearDepth && constantTextureTSpan)
            RenderCachedModulateInteriorSpanMode<0xFFu, true, true, false, true>(
                rp, y, firstX, endX, interpX, spanDepth, spanAttributes,
                packedSpanColor, constantSpanDepth);
        else if (constantLinearDepth)
            RenderCachedModulateInteriorSpanMode<0xFFu, true, true>(
                rp, y, firstX, endX, interpX, spanDepth, spanAttributes,
                packedSpanColor, constantSpanDepth);
        else if (constantColor)
            RenderCachedModulateInteriorSpanMode<0xFFu, true>(
                rp, y, firstX, endX, interpX, spanDepth, spanAttributes, packedSpanColor);
        else
            RenderCachedModulateInteriorSpanMode<0xFFu>(
                rp, y, firstX, endX, interpX, spanDepth, spanAttributes);
        return;
    }
}

template<u8 WrapMode, bool ConstantColor, bool ConstantLinearDepth, bool NeutralOpaque, bool ConstantTextureT>
[[gnu::hot, gnu::noinline]] void
SoftRenderer3D::RenderCachedModulateInteriorSpanMode(
    RendererPolygon* rp, s32 y, s32 firstX, s32 endX,
    Interpolator<0>& interpX,
    Interpolator<0>::SpanDepthInterpolator& spanDepth,
    Interpolator<0>::SpanInterpolator& spanAttributes,
    u32 packedSpanColor, s32 constantSpanDepth)
{
    Polygon* polygon = rp->PolyData;
    const auto& pixelState = rp->PixelState;
    const u32 polyattr = rp->PolyAttr;
    const u32 polyAlpha = pixelState.PolyAlpha;
    const u32 alphaRef = GPU3D.RenderAlphaRef;
    const bool writeTranslucentDepth = polygon->Attr & (1<<11);
    const u32 rowAddress = FirstPixelOffset + y * ScanlineWidth;

    Interpolator<0>::SpanInterpolator::LinearTexture linear{};
    Interpolator<0>::SpanInterpolator::LinearColorTexture colorTexture;
    NDS4MiSTerZSpanInterpolator::FixedStep linearDepth;
    auto draw = [&](auto policy) {
        constexpr bool fixed = decltype(policy)::value == 1;
        constexpr bool allFixed = decltype(policy)::value >= 2;
        constexpr bool fixedDepth = decltype(policy)::value == 3;
        for (s32 x = firstX; x < endX; ++x)
        {
            u32 pixeladdr = rowAddress + x;

            u32 vertexColor = packedSpanColor;
            s16 textureS, textureT;
            s32 z;
            if constexpr (fixedDepth)
                z = linearDepth.Next();
            else if constexpr (fixed)
                z = constantSpanDepth;
            else if constexpr (ConstantLinearDepth)
            {
                interpX.SetLinearX(x);
                z = constantSpanDepth;
            }
            else
            {
                interpX.SetXFast(x);
                z = spanDepth.Interpolate();
            }

            if constexpr (fixed)
            {
                textureS = static_cast<s16>(linear.S >> 16);
                textureT = static_cast<s16>(linear.T >> 16);
                linear.S += linear.StepS;
                linear.T += linear.StepT;
            }
            if constexpr (allFixed)
            {
                const u32* value = colorTexture.value;
                vertexColor = (value[0] >> 19) | ((value[1] >> 19) << 8) |
                              ((value[2] >> 19) << 16);
                textureS = static_cast<s16>(value[3] >> 16);
                textureT = static_cast<s16>(value[4] >> 16);
                for (unsigned i = 0; i < 5; ++i)
                    colorTexture.value[i] += colorTexture.step[i];
            }
            if (!NDS4MiSTerSelectCachedDepthPixel(
                    DepthBuffer, AttrBuffer, LowerLayerBufferSize, z, pixeladdr))
                continue;

            if constexpr (!fixed && !allFixed)
                spanAttributes.InterpolateCachedPixel<ConstantColor, ConstantLinearDepth, ConstantTextureT>(
                vertexColor, textureS, textureT, packedSpanColor);
            const u32 texel = pixelState.TexturePixels[
                NDS4MiSTerCachedTextureIndexForMode<WrapMode>(
                    textureS, textureT,
                    pixelState.TextureWidth, pixelState.TextureHeight,
                    pixelState.TextureWidthMask, pixelState.TextureHeightMask,
                    pixelState.TextureWrapFlags,
                    pixelState.TextureWidthShift)];
            u32 color;
            if constexpr (NeutralOpaque)
            {
                static_assert(ConstantColor && ConstantLinearDepth);
                if (!NDS4MiSTerNeutralOpaqueCachedPixel(texel, alphaRef, color))
                    continue;
            }
            else if (!NDS4MiSTerModulateVisibleCachedPixel(
                    texel, vertexColor, polyAlpha, alphaRef, color))
                continue;
            const u8 alpha = color >> 24;

            if (alpha == 31)
            {
                DepthBuffer[pixeladdr] = z;
                ColorBuffer[pixeladdr] = color;
                AttrBuffer[pixeladdr] = polyattr;
            }
            else
            {
                if (!writeTranslucentDepth) z = -1;
                PlotTranslucentPixel(pixeladdr, color, z, polyattr, 0);

                if (NDS4MiSTerCachedPixelHasLowerLayer(
                        AttrBuffer, LowerLayerBufferSize, pixeladdr))
                    PlotTranslucentPixel(
                        pixeladdr + BufferSize, color, z, polyattr, 0);
            }
        }
    };
    if constexpr (NeutralOpaque)
    {
        if (GPU3D.NiNoKuniRendererEnabled() && endX - firstX >= 4 &&
            spanAttributes.PrepareLinearTexture(firstX, endX, linear))
        {
            draw(std::true_type{});
            interpX.SetLinearX(endX - 1);
            return;
        }
    }
    if constexpr (WrapMode == 3 && !ConstantColor && !ConstantLinearDepth)
    {
        if (GPU3D.LinearColorSpansEnabled() && endX - firstX >= 8 &&
            spanAttributes.PrepareLinearColorTexture(firstX, endX, colorTexture))
        {
            if (GPU3D.LinearDepthSpansEnabled() && spanDepth.StartLinearDepth(firstX, linearDepth))
            {
                draw(std::integral_constant<int, 3>{});
                interpX.SetLinearX(endX - 1);
            }
            else draw(std::integral_constant<int, 2>{});
            return;
        }
    }
    draw(std::false_type{});
}

template<bool FrontFacing>
[[gnu::hot, gnu::noinline]] void
SoftRenderer3D::RenderCachedContiguousTextureSpan(
    RendererPolygon* rp, s32 y, s32 firstX, s32 endX,
    const u32* texture, s32 constantSpanDepth)
{
    const u32 polyattr = rp->PolyAttr;
    const u32 alphaRef = GPU3D.RenderAlphaRef;
    const bool writeTranslucentDepth = rp->PolyData->Attr & (1u << 11);
    const u32 rowAddress = FirstPixelOffset + y * ScanlineWidth;
    while (firstX < endX)
    {
        const s32 count = std::min<s32>(4, endX - firstX);
#if defined(__arm__) && defined(__ARM_NEON)
        if (count == 4 && alphaRef < 31)
        {
            const u32 address = rowAddress + firstX;
            const uint32x4_t texels = vld1q_u32(texture);
            const uint32x4_t depthPass = vcgtq_s32(
                vreinterpretq_s32_u32(vld1q_u32(DepthBuffer + address)),
                vdupq_n_s32(constantSpanDepth));
            const uint32x4_t opaque = vceqq_u32(
                vshrq_n_u32(texels, 24), vdupq_n_u32(31));
            const uint32x4_t passing = vandq_u32(depthPass, opaque);
            uint32x2_t all = vand_u32(vget_low_u32(passing), vget_high_u32(passing));
            all = vand_u32(all, vrev64_u32(all));
            if (vget_lane_u32(all, 0) == 0xffffffffu)
            {
                // Every lane writes only its own opaque front pixel. There
                // is no alpha blend or edge push in an interior span.
                vst1q_u32(ColorBuffer + address,
                    vandq_u32(texels, vdupq_n_u32(0xff3f3f3fu)));
                vst1q_u32(DepthBuffer + address,
                    vreinterpretq_u32_s32(vdupq_n_s32(constantSpanDepth)));
                vst1q_u32(AttrBuffer + address, vdupq_n_u32(polyattr));
                firstX += 4;
                texture += 4;
                continue;
            }
        }
#endif
        // Equal depth, transparency and both AA layers retain the exact
        // original selection and blend sequence, in increasing X order.
        for (s32 lane = 0; lane < count; ++lane, ++firstX, ++texture)
        {
            u32 pixeladdr = rowAddress + firstX;
            s32 z = constantSpanDepth;
            if (!NDS4MiSTerSelectIntegralDepthPixel<FrontFacing>(
                    DepthBuffer, AttrBuffer, LowerLayerBufferSize, z, pixeladdr))
                continue;
            u32 color;
            if (!NDS4MiSTerNeutralOpaqueCachedPixel(*texture, alphaRef, color))
                continue;
            if ((color >> 24) == 31)
            {
                DepthBuffer[pixeladdr] = z;
                ColorBuffer[pixeladdr] = color;
                AttrBuffer[pixeladdr] = polyattr;
            }
            else
            {
                if (!writeTranslucentDepth) z = -1;
                PlotTranslucentPixel(pixeladdr, color, z, polyattr, 0);
                if (NDS4MiSTerCachedPixelHasLowerLayer(
                        AttrBuffer, LowerLayerBufferSize, pixeladdr))
                    PlotTranslucentPixel(
                        pixeladdr + BufferSize, color, z, polyattr, 0);
            }
        }
    }
}


template<u8 WrapMode>
[[gnu::hot, gnu::noinline]] void
SoftRenderer3D::RenderCachedModulateIntegralTextureDispatch(
    RendererPolygon* rp, s32 y, s32 firstX, s32 endX,
    Interpolator<0>& interpX,
    Interpolator<0>::SpanDepthInterpolator& spanDepth,
    Interpolator<0>::SpanInterpolator& spanAttributes,
    u32 packedSpanColor, s32 constantSpanDepth)
{
    s32 textureS, textureT, stepS, stepT;
    if (spanAttributes.PrepareIntegralTextureSpan(
            firstX, textureS, textureT, stepS, stepT))
        RenderCachedModulateIntegralTextureSpan<WrapMode>(
            rp, y, firstX, endX, textureS, textureT, stepS, stepT,
            constantSpanDepth);
    else
        RenderCachedModulateInteriorSpanMode<WrapMode, true, true, true>(
            rp, y, firstX, endX, interpX, spanDepth, spanAttributes,
            packedSpanColor, constantSpanDepth);
}

template<u8 WrapMode, bool FrontFacing>
[[gnu::hot, gnu::noinline]] void
SoftRenderer3D::RenderCachedModulateIntegralTextureSpan(
    RendererPolygon* rp, s32 y, s32 firstX, s32 endX,
    s32 textureS, s32 textureT, s32 stepS, s32 stepT,
    s32 constantSpanDepth)
{
    Polygon* polygon = rp->PolyData;
    const auto& pixelState = rp->PixelState;
    const u32 polyattr = rp->PolyAttr;
    const u32 alphaRef = GPU3D.RenderAlphaRef;
    const bool writeTranslucentDepth = polygon->Attr & (1<<11);
    const u32 rowAddress = FirstPixelOffset + y * ScanlineWidth;

    // The qualified game path already proved exact integral S/T steps.
    // An in-bounds, forward unit S step is a contiguous decoded texture row:
    // no wrap/clamp boundary or signed texcoord rollover is crossed.
    const s32 textureX = static_cast<s16>(textureS) >> 4;
    if (stepS == 16 && stepT == 0 && endX - firstX >= 4 &&
        textureX >= 0 && textureX + (endX - firstX) <= pixelState.TextureWidth)
    {
        const u32 textureIndex = NDS4MiSTerCachedTextureIndexForMode<WrapMode>(
            static_cast<s16>(textureS), static_cast<s16>(textureT),
            pixelState.TextureWidth, pixelState.TextureHeight,
            pixelState.TextureWidthMask, pixelState.TextureHeightMask,
            pixelState.TextureWrapFlags, pixelState.TextureWidthShift);
        RenderCachedContiguousTextureSpan<FrontFacing>(
            rp, y, firstX, endX, pixelState.TexturePixels + textureIndex,
            constantSpanDepth);
        return;
    }

    for (s32 x = firstX; x < endX; ++x, textureS += stepS, textureT += stepT)
    {
        u32 pixeladdr = rowAddress + x;

        s32 z = constantSpanDepth;

        if (!NDS4MiSTerSelectIntegralDepthPixel<FrontFacing>(
                DepthBuffer, AttrBuffer, LowerLayerBufferSize, z, pixeladdr))
            continue;

        const u32 texel = pixelState.TexturePixels[
            NDS4MiSTerCachedTextureIndexForMode<WrapMode>(
                static_cast<s16>(textureS), static_cast<s16>(textureT),
                pixelState.TextureWidth, pixelState.TextureHeight,
                pixelState.TextureWidthMask, pixelState.TextureHeightMask,
                pixelState.TextureWrapFlags,
                pixelState.TextureWidthShift)];
        u32 color;
        if (!NDS4MiSTerNeutralOpaqueCachedPixel(texel, alphaRef, color))
            continue;
        const u8 alpha = color >> 24;

        if (alpha == 31)
        {
            DepthBuffer[pixeladdr] = z;
            ColorBuffer[pixeladdr] = color;
            AttrBuffer[pixeladdr] = polyattr;
        }
        else
        {
            if (!writeTranslucentDepth) z = -1;
            PlotTranslucentPixel(pixeladdr, color, z, polyattr, 0);

            if (NDS4MiSTerCachedPixelHasLowerLayer(
                    AttrBuffer, LowerLayerBufferSize, pixeladdr))
                PlotTranslucentPixel(
                    pixeladdr + BufferSize, color, z, polyattr, 0);
        }
    }
}

[[gnu::hot, gnu::noinline]] bool
SoftRenderer3D::TryRenderBackfaceRectangleInterior(
    RendererPolygon* rp, s32 y, s32 firstX, s32 endX,
    Interpolator<0>::SpanInterpolator& spanAttributes)
{
    s32 textureS, textureT, stepS, stepT;
    if (!spanAttributes.PrepareIntegralTextureSpan(
            firstX, textureS, textureT, stepS, stepT))
        return false;
    const auto& state = rp->PixelState;
    if (stepT == 0)
    {
        const u32 row = NDS4MiSTerCachedTextureIndex(
            0, static_cast<s16>(textureT), state.TextureWidth, state.TextureHeight,
            state.TextureWidthMask, state.TextureHeightMask,
            state.TextureWrapFlags, state.TextureWidthShift) >> state.TextureWidthShift;
        if (state.TexturePixels[state.TextureWidth * state.TextureHeight + row] <=
            GPU3D.RenderAlphaRef)
            return true;
    }
    // SetupPolygon proved constant white RGB, alpha 31 and equal depth/W.
    // Nonintegral interpolation and boundary scanlines retain the old loop.
    switch (state.TextureWrapFlags)
    {
    case 0x0u:
        RenderCachedModulateIntegralTextureSpan<0x0u, false>(
            rp, y, firstX, endX, textureS, textureT, stepS, stepT, rp->PolyData->FinalZ[0]);
        break;
    case 0x3u:
        RenderCachedModulateIntegralTextureSpan<0x3u, false>(
            rp, y, firstX, endX, textureS, textureT, stepS, stepT, rp->PolyData->FinalZ[0]);
        break;
    default:
        RenderCachedModulateIntegralTextureSpan<0xFFu, false>(
            rp, y, firstX, endX, textureS, textureT, stepS, stepT, rp->PolyData->FinalZ[0]);
        break;
    }
    return true;
}

// An incoming pixel cannot pass either less-than depth test if its
// nearest possible depth is strictly behind every destination it could use.
static bool HiddenByExistingDepth(const u32* depth, const u32* attr,
                                  const u32* lower, int i, u32 nearest)
{
    return depth[i] < nearest && (!lower || !(attr[i] & 15u) || lower[i] < nearest);
}
#if defined(__arm__) && defined(__ARM_NEON)
// A group is hidden only if all four pixels fail on every eligible layer.
// Leave the first mixed group to the scalar scan to keep exact boundaries.
static inline bool FourHiddenByExistingDepth(const u32* depth, const u32* attr,
                                             const u32* lower, int i, u32 nearest)
{
    const auto limit = vdupq_n_u32(nearest);
    auto visible = vcgeq_u32(vld1q_u32(depth + i), limit);
    if (lower) {
        const auto edge = vtstq_u32(vld1q_u32(attr + i), vdupq_n_u32(15));
        const auto lowerVisible = vcgeq_u32(vld1q_u32(lower + i), limit);
        visible = vorrq_u32(visible, vandq_u32(edge, lowerVisible));
    }
    const auto pair = vorr_u32(vget_low_u32(visible), vget_high_u32(visible));
    return (vget_lane_u32(pair, 0) | vget_lane_u32(pair, 1)) == 0;
}
#endif


// Fixed-W triangles in NSMB often cover only one or two pixels per row.
// Compute attributes at the positions actually drawn, without constructing
// five horizontal recurrence objects or preparing antialiasing coverage.
[[gnu::hot, gnu::noinline]]
bool SoftRenderer3D::RenderLinearTriangle(
    RendererPolygon* rp, s32 y, s32 clipStartX, s32 clipEndX,
    u16* finalPassMinX, u16* finalPassMaxX)
{
    const Polygon& p = *rp->PolyData;
    const s32 first = rp->XL;
    s32 last = rp->XR;
    const auto& l = rp->SlopeL;
    const auto& r = rp->SlopeR;
    if (!r.Increment && (l.Increment || first != last) && last)
        --last;
    const s32 width = last + 1 - first;
    // Wide, reversed or clipped spans retain the general implementation.
    if (u32(width - 1) >= 64 || first < clipStartX || last >= clipEndX)
        return false;
    s32 llen, rlen, unused;
    l.EdgeParams<false>(&llen, &unused);
    r.EdgeParams<false>(&rlen, &unused);
    if (u32(rlen) > u32(width) || llen < 0)
        return false;
    s32 ql, qr;
    if (!l.Interp.LinearTriangleScale(ql) || !r.Interp.LinearTriangleScale(qr))
        return false;
    const auto* const lv = p.Vertices[rp->CurVL];
    const auto* const le = p.Vertices[rp->NextVL];
    const auto* const rv = p.Vertices[rp->CurVR];
    const auto* const re = p.Vertices[rp->NextVR];
    const bool bottom = y == p.YBottom - 1 && RasterX(le) != RasterX(re);
    const bool fillLeft = l.Negative || !l.XMajor || bottom ||
        (l.Increment == r.Increment && llen == width);
    const bool fillRight = (!r.Negative && r.XMajor) || !r.Increment ||
        (bottom && r.XMajor);
    const u32 rowBits = y == p.YTop ? 4u : y == p.YBottom - 1 ? 8u : 0u;
    const s32 left = std::min(llen, width);
    const s32 right = width - rlen;
    finalPassMinX[y] = std::min<u16>(finalPassMinX[y], first);
    finalPassMaxX[y] = std::max<u16>(finalPassMaxX[y], last + 1);

    // On nonterminal rows the cached interior hands off at 'right', even
    // if the two edges overlap. A shared pixel can be visited twice.
    const s32 restart = rowBits ? std::max(left, right) : right;
    const s32 begin = fillLeft ? 0 : left;
    const s32 stop = fillRight ? width : std::max(left, right);
    if (begin >= stop && !(fillRight && restart < width))
        return true;
    const s32 zl = l.Interp.InterpolateZ(p.FinalZ[rp->CurVL], p.FinalZ[rp->NextVL]);
    const s32 zr = r.Interp.InterpolateZ(p.FinalZ[rp->CurVR], p.FinalZ[rp->NextVR]);
    const s32 zbase = std::min(zl, zr);
    const u64 zstep = u64(u32(std::max(zl, zr) - zbase) >> 9) * NDS4MiSTerRasterReciprocal22[width];
    const u32 addr = FirstPixelOffset + y * ScanlineWidth + first;
    // For d <= 255, Q31 differs from the exact fraction by at most 64.
    // An attribute delta fits in 16 bits. The bias exceeds that error,
    // but their sum is less than one fractional step (2^31 / 255).
    // Attributes are 9-bit RGB or signed 16-bit UV. Scaling their delta
    // by 512 fits a signed word. SMMULR then returns the top word of
    // (delta * 512 * q + 2^31). Shifting by 8 keeps precisely the original
    // (delta * q + 2^22) >> 31, including negative UV differences.
    const auto weighted = [](s32 delta, s32 q) {
#if defined(__arm__) && defined(__ARM_FEATURE_DSP)
        s32 high;
        asm("smmulr %0, %1, %2" : "=r"(high) : "r"(delta * 512), "r"(q));
        return high >> 8;
#else
        return s32((s64(delta) * q + (1 << 22)) >> 31);
#endif
    };
    const auto mix = [&](s32 a, s32 b, s32 q) {
        return a + weighted(b - a, q);
    };
    const auto depth = [&](s32 i) {
        return zbase + s32((zstep * u32(zl < zr ? i : width - i)) >> 13);
    };
    const bool single = begin == 0 && (stop == 1 || (left == 1 && right == 1 && !fillRight));
    if (single && !DepthTest_LessThan_FrontFacing(DepthBuffer[addr], depth(0), AttrBuffer[addr]))
        return true;
    const s32 red = mix(lv->FinalColor[0], le->FinalColor[0], ql);
    const s32 green = mix(lv->FinalColor[1], le->FinalColor[1], ql);
    const s32 blue = mix(lv->FinalColor[2], le->FinalColor[2], ql);
    const s32 s = mix(lv->TexCoords[0], le->TexCoords[0], ql);
    const s32 t = mix(lv->TexCoords[1], le->TexCoords[1], ql);
    // At column zero the five horizontal offsets are exactly zero.
    // A nonterminal overlapping right edge can revisit this pixel, so
    // leave that case to the original ordered loop.
    if (single && !(fillRight && left && restart == 0))
    {
        const u32 vertex = u32(red >> 3) | (u32(green >> 3) << 8) |
            (u32(blue >> 3) << 16);
        const u32 color = RenderPixelCachedModulate(rp->PixelState, vertex, s, t);
        const u32 alpha = color >> 24;
        if (alpha <= GPU3D.RenderAlphaRef) return true;
        const s32 z = depth(0);
        if (alpha == 31)
        {
            const u32 side = left ? 1u : right ? 0u : 2u;
            ColorBuffer[addr] = color;
            DepthBuffer[addr] = z;
            AttrBuffer[addr] = rp->PolyAttr | rowBits | side;
        }
        else
            PlotTranslucentPixel(addr, color, (p.Attr & (1u << 11)) ? z : -1, rp->PolyAttr, false);
        return true;
    }
    s32 dr = 0, dg = 0, db = 0, ds = 0, dt = 0;
    if (!single)
    {
        dr = mix(rv->FinalColor[0], re->FinalColor[0], qr) - red;
        dg = mix(rv->FinalColor[1], re->FinalColor[1], qr) - green;
        db = mix(rv->FinalColor[2], re->FinalColor[2], qr) - blue;
        ds = mix(rv->TexCoords[0], re->TexCoords[0], qr) - s;
        dt = mix(rv->TexCoords[1], re->TexCoords[1], qr) - t;
    }
    const u32 reciprocal = NDS4MiSTerRasterMagic[width];
    // Preserve the original left, interior, right traversal, including
    // the depth and alpha checks on any repeated right-edge fragment.
    s32 i = begin;
    bool onRight = false;
    for (;;)
    {
        if (!onRight && i >= std::max(left, right))
        {
            if (!fillRight) break;
            onRight = true;
            i = restart;
        }
        if (i >= width) break;
        const u32 side = onRight ? 2u : i < left ? 1u : 0u;
        const u32 dst = addr + i;
        const s32 z = depth(i);
        const s32 q = s32((u32(i++) * reciprocal + 128u) >> 1);
        if (!DepthTest_LessThan_FrontFacing(DepthBuffer[dst], z, AttrBuffer[dst]))
            continue;
        const auto offset = [&](s32 delta) { return weighted(delta, q); };
        const u32 color = RenderPixelCachedModulate(rp->PixelState,
            u32((red + offset(dr)) >> 3) | (u32((green + offset(dg)) >> 3) << 8) |
            (u32((blue + offset(db)) >> 3) << 16), s + offset(ds), t + offset(dt));
        const u32 alpha = color >> 24;
        if (alpha <= GPU3D.RenderAlphaRef) continue;
        if (alpha == 31)
        {
            ColorBuffer[dst] = color;
            DepthBuffer[dst] = z;
            AttrBuffer[dst] = rp->PolyAttr | rowBits | side;
        }
        else
            PlotTranslucentPixel(dst, color, (p.Attr & (1u << 11)) ? z : -1, rp->PolyAttr, false);
    }
    return true;
}

void SoftRenderer3D::RenderPolygonScanline(
    RendererPolygon* rp, s32 y, bool& prevIsShadowMask,
    u8* stencilBuffer, s32 clipStartX, s32 clipEndX,
    u16* finalPassMinX, u16* finalPassMaxX)
{
    // Keep the FPGA producer's hot code and stack separate from the software
    // pixel loops, while retaining one source for edge and coverage math.
    if (FpgaEmitting)
        RenderFpgaPolygonScanline(rp,y,prevIsShadowMask,stencilBuffer,
            clipStartX,clipEndX,finalPassMinX,finalPassMaxX);
    else
    {
        if (rp->PixelState.LinearTriangle)
        {
            if (y >= rp->NextEdgeY) AdvancePolygonEdges(rp, y);
            if (RenderLinearTriangle(rp, y, clipStartX, clipEndX, finalPassMinX, finalPassMaxX))
            {
                prevIsShadowMask = false;
                rp->XL = rp->SlopeL.Step();
                rp->XR = rp->SlopeR.Step();
                return;
            }
        }
        // The same two samples cover the whole flat strip when both
        // vertical edges begin together. A later shadow can re-enable
        // the lower layer, in which case use the full rectangle path.
        if (rp->PixelState.VerticalPair &&
            (!rp->PixelState.FlatRectangle || !LowerLayerBufferSize))
        {
            if (y >= rp->NextEdgeY) AdvancePolygonEdges(rp, y);
            if (rp->CurVL == 0 && rp->NextVL == 1 && rp->CurVR == 3 && rp->NextVR == 2 &&
                rp->XL >= clipStartX && rp->XR == rp->XL + 2 && rp->XR <= clipEndX)
            {
                prevIsShadowMask = false;
                const auto* p = rp->PolyData;
                const auto& v = p->Vertices;
                const u32 x = rp->XL;
                const u32 address = FirstPixelOffset + y * ScanlineWidth + x;
                const s32 depth = p->FinalZ[0];
                const u32 flags = rp->PolyAttr |
                    (y == p->YTop ? 4u : y == p->YBottom-1 ? 8u : 0u);
                const auto plot = [&](u32 i, s16 s, s16 t, u32 side) {
                    if (!DepthTest_LessThan_FrontFacing(DepthBuffer[i], depth, AttrBuffer[i])) return;
                    // Opaque white modulation preserves the decoded texel.
                    const u32 color = LookupCachedTexel(rp->PixelState, s, t) & 0xff3f3f3fu;
                    const u32 alpha = color >> 24;
                    if (alpha <= GPU3D.RenderAlphaRef) return;
                    if (alpha == 31)
                    {
                        ColorBuffer[i] = color;
                        DepthBuffer[i] = depth;
                        AttrBuffer[i] = flags | side;
                    }
                    else PlotTranslucentPixel(i,color,(p->Attr & (1u << 11)) ? depth : -1,rp->PolyAttr,false);
                };
                const s32 leftT = 12 * (y - v[0]->FinalPosition[1]);
                const s32 rightT = 12 * (y - v[3]->FinalPosition[1]);
                const s32 s = v[0]->TexCoords[0];
                plot(address,s,leftT,1);
                plot(address+1,s+16,(leftT+rightT)/2,2);
                finalPassMinX[y] = std::min<u16>(finalPassMinX[y],x);
                finalPassMaxX[y] = std::max<u16>(finalPassMaxX[y],x+2);
                rp->XL = rp->SlopeL.Step();
                rp->XR = rp->SlopeR.Step();
                return;
            }
        }
        if (rp->TileFirstAlphaRow && !rp->PixelState.FlatRectangle &&
            GPU3D.NarrowOverlaySpansEnabled() && y < rp->NextEdgeY)
        {
            const auto& v = rp->PolyData->Vertices;
            const s16 t = rp->SlopeL.Interp.Interpolate(
                v[rp->CurVL]->TexCoords[1], v[rp->NextVL]->TexCoords[1]);
            const u32 line = (t >> 4) & rp->PixelState.TextureHeightMask;
            if (rp->TileFirstAlphaRow[line] == 0)
            {
                // A zero-width vertical seam can cover one pixel. Preserve
                // the bounds of the ordinary AA-off renderer, even at x=256.
                const s32 start = std::max(0, rp->XL);
                const s32 end = std::min(256, rp->XR + (rp->XL == rp->XR));
                if (!OmitEmptyOverlayDamage && start < end)
                {
                    finalPassMinX[y] = std::min<u16>(finalPassMinX[y], start);
                    finalPassMaxX[y] = std::max<u16>(finalPassMaxX[y], end);
                }
                prevIsShadowMask = false;
                rp->XL = rp->SlopeL.Step();
                rp->XR = rp->SlopeR.Step();
                return;
            }
        }
        RenderPolygonScanlineImpl<false>(rp,y,prevIsShadowMask,stencilBuffer,
            clipStartX,clipEndX,finalPassMinX,finalPassMaxX);
    }
}

template<bool EmitFpga, bool Grouped, bool Dawn>
void SoftRenderer3D::RenderPolygonScanlineImpl(
    RendererPolygon* rp, s32 y, bool& prevIsShadowMask,
    u8* stencilBuffer, s32 clipStartX, s32 clipEndX,
    u16* finalPassMinX, u16* finalPassMaxX,
    std::vector<fpga3d::PackedCommand>* stripRow, u8* zBounds)
{
    if (rp->PixelState.FlatRectangle && !EmitFpga)
    {
        if (rp->DepthTest == DepthTest_LessThan_FrontFacing)
            RenderFlatRectangleScanline<true>(rp, y, prevIsShadowMask, stencilBuffer,
                clipStartX, clipEndX, finalPassMinX, finalPassMaxX);
        else
            RenderFlatRectangleScanline<false>(rp, y, prevIsShadowMask, stencilBuffer,
                clipStartX, clipEndX, finalPassMinX, finalPassMaxX);
        return;
    }
    Polygon* polygon = rp->PolyData;
    // The Dawn full-row path has already checked these invariants once
    // per worker. Keep the shared coverage, depth and edge math below.
    static_assert(!Dawn || (!EmitFpga && !Grouped));
    const bool shadowMask = !Dawn && polygon->IsShadowMask;
    const bool shadow = !Dawn && polygon->IsShadow;
    const u32 display = Dawn ? 9u : EffectiveDispCnt;
    const u32 lowerSize = Dawn ? 0u : LowerLayerBufferSize;
    const bool columns = !Dawn && GPU3D.ColumnRunsEnabled();
    const bool vectorW = !Dawn && GPU3D.VectorWDepthEnabled();
    const bool narrow = !Dawn && GPU3D.NarrowOverlaySpansEnabled();

    const u32 polyattr = rp->PolyAttr;
    const u32 polyalpha = rp->PixelState.PolyAlpha;
    const bool wireframe = rp->PixelState.Wireframe;
    const auto fnDepthTest = rp->DepthTest;

    prevIsShadowMask = false;

    if (y >= rp->NextEdgeY)
        AdvancePolygonEdges(rp, y);

    Vertex *vlcur, *vlnext, *vrcur, *vrnext;
    s32 xstart, xend;
    bool l_filledge, r_filledge;
    s32 l_edgelen, r_edgelen;
    s32 l_edgecov, r_edgecov;
    Interpolator<1>* interp_start;
    Interpolator<1>* interp_end;

    xstart = rp->XL;
    xend = rp->XR;

    s32 wl = rp->SlopeL.Interp.Interpolate(polygon->FinalW[rp->CurVL], polygon->FinalW[rp->NextVL]);
    s32 wr = rp->SlopeR.Interp.Interpolate(polygon->FinalW[rp->CurVR], polygon->FinalW[rp->NextVR]);

    s32 zl = rp->SlopeL.Interp.InterpolateZ(polygon->FinalZ[rp->CurVL], polygon->FinalZ[rp->NextVL]);
    s32 zr = rp->SlopeR.Interp.InterpolateZ(polygon->FinalZ[rp->CurVR], polygon->FinalZ[rp->NextVR]);

    // right vertical edges are pushed 1px to the left as long as either:
    // the left edge slope is not 0, or the span is not 0 pixels wide, and it is not at the leftmost pixel of the screen
    if (rp->SlopeR.Increment==0 && (rp->SlopeL.Increment!=0 || xstart != xend) && (xend != 0))
        xend--;

    // if the left and right edges are swapped, render backwards.
    // on hardware, swapped edges seem to break edge length calculation,
    // causing X-major edges to be rendered wrong when filled,
    // and resulting in buggy looking anti-aliasing on X-major edges

    if (xstart > xend)
    {
        vlcur = polygon->Vertices[rp->CurVR];
        vlnext = polygon->Vertices[rp->NextVR];
        vrcur = polygon->Vertices[rp->CurVL];
        vrnext = polygon->Vertices[rp->NextVL];

        interp_start = &rp->SlopeR.Interp;
        interp_end = &rp->SlopeL.Interp;

        rp->SlopeR.EdgeParams<true>(&l_edgelen, &l_edgecov);
        rp->SlopeL.EdgeParams<true>(&r_edgelen, &r_edgecov);

        std::swap(xstart, xend);
        std::swap(wl, wr);
        std::swap(zl, zr);

        // edge fill rules for swapped opaque edges:
        // * right edge is filled if slope > 1, or if the left edge = 0, but is never filled if it is < -1
        // * left edge is filled if slope <= 1
        // * the bottom-most pixel of negative x-major slopes are filled if they are next to a flat bottom edge
        // edges are always filled if antialiasing/edgemarking are enabled,
        // if the pixels are translucent and alpha blending is enabled, or if the polygon is wireframe
        // checkme: do swapped line polygons exist?
        if ((display & ((1<<4)|(1<<5))) || ((polyalpha < 31) && (display & (1<<3))) || wireframe)
        {
            l_filledge = true;
            r_filledge = true;
        }
        else
        {
            l_filledge = (rp->SlopeR.Negative || !rp->SlopeR.XMajor)
                || (y == polygon->YBottom-1) && rp->SlopeR.XMajor && (RasterX(vlnext) != RasterX(vrnext));
            r_filledge = (!rp->SlopeL.Negative && rp->SlopeL.XMajor)
                || (!(rp->SlopeL.Negative && rp->SlopeL.XMajor) && rp->SlopeR.Increment==0)
                || (y == polygon->YBottom-1) && rp->SlopeL.XMajor && (RasterX(vlnext) != RasterX(vrnext));
        }
    }
    else
    {
        vlcur = polygon->Vertices[rp->CurVL];
        vlnext = polygon->Vertices[rp->NextVL];
        vrcur = polygon->Vertices[rp->CurVR];
        vrnext = polygon->Vertices[rp->NextVR];

        interp_start = &rp->SlopeL.Interp;
        interp_end = &rp->SlopeR.Interp;

        rp->SlopeL.EdgeParams<false>(&l_edgelen, &l_edgecov);
        rp->SlopeR.EdgeParams<false>(&r_edgelen, &r_edgecov);

        // edge fill rules for unswapped opaque edges:
        // * right edge is filled if slope > 1
        // * left edge is filled if slope <= 1
        // * edges with slope = 0 are always filled
        // * the bottom-most pixel of negative x-major slopes are filled if they are next to a flat bottom edge
        // * edges are filled if both sides are identical and fully overlapping
        // edges are always filled if antialiasing/edgemarking are enabled,
        // if the pixels are translucent and alpha blending is enabled, or if the polygon is wireframe
        if ((display & ((1<<4)|(1<<5))) || ((polyalpha < 31) && (display & (1<<3))) || wireframe)
        {
            l_filledge = true;
            r_filledge = true;
        }
        else
        {
            l_filledge = ((rp->SlopeL.Negative || !rp->SlopeL.XMajor)
                || (y == polygon->YBottom-1) && rp->SlopeL.XMajor && (RasterX(vlnext) != RasterX(vrnext)))
                || (rp->SlopeL.Increment == rp->SlopeR.Increment) && (xstart+l_edgelen == xend+1);
            r_filledge = (!rp->SlopeR.Negative && rp->SlopeR.XMajor) || (rp->SlopeR.Increment==0)
                || (y == polygon->YBottom-1) && rp->SlopeR.XMajor && (RasterX(vlnext) != RasterX(vrnext));
        }
    }

    if constexpr (!EmitFpga)
    {
        const s32 begin = std::max(xstart, clipStartX);
        const s32 end = std::min(xend + 1, clipEndX);
        // Narrow cached interiors can revisit the right edge to the left of
        // the original interval. Leave these and extrapolated factors alone.
        if (GPU3D.OccludedSpanCullingEnabled() && begin < end && xend - r_edgelen + 1 >= xstart &&
            xend - xstart < 256 && u32(wl) <= 65535 && u32(wr) <= 65535 &&
            !ApproximateFactors && !shadow && !shadowMask &&
            (fnDepthTest == DepthTest_LessThan_FrontFacing || fnDepthTest == DepthTest_LessThan))
        {
            const u32 nearest = static_cast<u32>(std::min(zl, zr));
            const int at = FirstPixelOffset + y * ScanlineWidth + begin;
            if (std::min(zl, zr) >= 0)
            {
                const u32* depth = DepthBuffer + at;
                const u32* attr = AttrBuffer + at;
                const u32* lower = lowerSize ? depth + BufferSize : nullptr;
                const int length = end - begin;
                int first = 0;
#if defined(__arm__) && defined(__ARM_NEON)
                if (length >= 5 && HiddenByExistingDepth(depth, attr, lower, 0, nearest)) {
                    first = 1;
                    while (length - first >= 4 && FourHiddenByExistingDepth(depth, attr, lower, first, nearest))
                        first += 4;
                }
#endif
                while (first < length && HiddenByExistingDepth(depth, attr, lower, first, nearest))
                    ++first;
                if (first == length)
                {
                    finalPassMinX[y] = std::min<u16>(finalPassMinX[y], std::max(0, xstart));
                    finalPassMaxX[y] = std::max<u16>(finalPassMaxX[y], std::min(256, xend + 1));
                    rp->XL = rp->SlopeL.Step();
                    rp->XR = rp->SlopeR.Step();
                    return;
                }
                if (first) clipStartX = begin + first;
                int last = length;
#if defined(__arm__) && defined(__ARM_NEON)
                if (last - first >= 6 && HiddenByExistingDepth(depth, attr, lower, last - 1, nearest)) {
                    --last;
                    while (last - first >= 5 && FourHiddenByExistingDepth(depth, attr, lower, last - 4, nearest))
                        last -= 4;
                }
#endif
                while (last > first + 1 && HiddenByExistingDepth(depth, attr, lower, last - 1, nearest))
                    --last;
                if (last < length) clipEndX = begin + last;
            }
        }
    }

    // A clipped row ending at the left pixel has no horizontal
    // interpolation. Preserve repeated right-edge draws on narrow spans.
    if constexpr (!EmitFpga)
    {
        if (columns && !lowerSize && !(display&16) &&
            l_filledge && l_edgelen>0 && xstart>=clipStartX && xstart<clipEndX &&
            (l_edgelen==1 || xstart==xend || xstart+1==clipEndX) &&
            (xend-r_edgelen<=xstart || xstart+1==clipEndX) &&
            (!r_filledge || ((xend==xstart || xstart+1==clipEndX) &&
                (xend-r_edgelen>=xstart || y==polygon->YTop || y==polygon->YBottom-1))) &&
            !wireframe && polygon->WBuffer && wr>0 && wl>0 &&
            rp->PixelState.CachedModulate && polyalpha==31 &&
            !shadow && !shadowMask &&
            fnDepthTest==DepthTest_LessThan_FrontFacing)
        {
            const u32 addr=FirstPixelOffset+y*ScanlineWidth+xstart;
            if (DepthTest_LessThan_FrontFacing(DepthBuffer[addr],zl,AttrBuffer[addr]))
            {
                const s16 s=interp_start->Interpolate(vlcur->TexCoords[0],vlnext->TexCoords[0]);
                const s16 t=interp_start->Interpolate(vlcur->TexCoords[1],vlnext->TexCoords[1]);
                const u32 texel=LookupCachedTexel(rp->PixelState,s,t);
                const u32 alpha=texel>>24;
                if (alpha>GPU3D.RenderAlphaRef)
                {
                    const auto channel=[&](unsigned i) {
                        return u32(interp_start->Interpolate(vlcur->FinalColor[i],vlnext->FinalColor[i]))>>3;
                    };
                    const u32 vertex=channel(0)|(channel(1)<<8)|(channel(2)<<16);
                    const u32 color=NDS4MiSTerModulateCachedOpaquePixel(texel,vertex);
                    if (alpha==31)
                    {
                        DepthBuffer[addr]=zl;
                        AttrBuffer[addr]=polyattr|1u|(y==polygon->YTop?4u:y==polygon->YBottom-1?8u:0u);
                        ColorBuffer[addr]=color;
                    }
                    else PlotTranslucentPixel(addr,color,(polygon->Attr&(1<<11))?zl:-1,polyattr,0);
                }
            }
            finalPassMinX[y]=std::min<u16>(finalPassMinX[y],xstart);
            finalPassMaxX[y]=std::max<u16>(finalPassMaxX[y],std::min(256,xend+1));
            rp->XL=rp->SlopeL.Step();
            rp->XR=rp->SlopeR.Step();
            return;
        }
    }

    // interpolate attributes along Y

    s32 rl, gl, bl, rr, gr, br, sl, tl, sr, tr;
    s32 fl, fr;
    if (EmitFpga && MapEdgesActive && !rp->PixelState.ConstantVertexColor &&
        interp_start->MapFraction(fl) && interp_end->MapFraction(fr))
    {
        Interpolator<1>::MapAttributes(fl, *vlcur, *vlnext, rl, gl, bl, sl, tl);
        Interpolator<1>::MapAttributes(fr, *vrcur, *vrnext, rr, gr, br, sr, tr);
    }
    else
    {
        if (rp->PixelState.ConstantVertexColor)
        {
            rl = rr = vlcur->FinalColor[0];
            gl = gr = vlcur->FinalColor[1];
            bl = br = vlcur->FinalColor[2];
        }
        else
        {
            rl = interp_start->Interpolate(vlcur->FinalColor[0], vlnext->FinalColor[0]);
            gl = interp_start->Interpolate(vlcur->FinalColor[1], vlnext->FinalColor[1]);
            bl = interp_start->Interpolate(vlcur->FinalColor[2], vlnext->FinalColor[2]);
            rr = interp_end->Interpolate(vrcur->FinalColor[0], vrnext->FinalColor[0]);
            gr = interp_end->Interpolate(vrcur->FinalColor[1], vrnext->FinalColor[1]);
            br = interp_end->Interpolate(vrcur->FinalColor[2], vrnext->FinalColor[2]);
        }

        sl = interp_start->Interpolate(vlcur->TexCoords[0], vlnext->TexCoords[0]);
        tl = interp_start->Interpolate(vlcur->TexCoords[1], vlnext->TexCoords[1]);

        sr = interp_end->Interpolate(vrcur->TexCoords[0], vrnext->TexCoords[0]);
        tr = interp_end->Interpolate(vrcur->TexCoords[1], vrnext->TexCoords[1]);
    }

    // Translucent particles blend both edges. At equal Z the depth
    // comparison is constant across the row. With no lower layer, shadow
    // or shared fragment, all three regions have exactly the same shader.
    if constexpr (!EmitFpga)
    {
        const s32 width=xend+1-xstart;
        if (polyalpha<31 && rp->PixelState.ConstantVertexColor &&
            fnDepthTest==DepthTest_LessThan && !lowerSize &&
            zl==zr && wl==wr && !(wl&127) && !polygon->WBuffer &&
            rp->PixelState.CachedModulate && l_filledge && r_filledge &&
            !shadow && !shadowMask &&
            (display&0x38)==8 && u32(width-2)<127 &&
            xstart>=clipStartX && xend<clipEndX &&
            l_edgelen>=0 && r_edgelen>=0 && l_edgelen+r_edgelen<=width &&
            GPU3D.FixedWProjectionEnabled() && narrow)
        {
            finalPassMinX[y]=std::min<u16>(finalPassMinX[y],xstart);
            finalPassMaxX[y]=std::max<u16>(finalPassMaxX[y],xend+1);
            const u32 addr=FirstPixelOffset + y*ScanlineWidth + xstart;
            const u32 vertex=u32(rl>>3) | (u32(gl>>3)<<8) | (u32(bl>>3)<<16);
            const u32 written=(polygon->Attr&(1u<<11)) ? u32(zl) : ~0u;
            const u32 limit=GPU3D.RenderAlphaRef;
            const u32 step=NDS4MiSTerRasterMagic[width];
            const auto& state=rp->PixelState;
            // The Q31 weight here is the same as RenderLinearTriangle.
            // 128 columns and 16-bit deltas bound the rounding error.
            for (s32 i=0; i<width; ++i)
            {
                if (DepthBuffer[addr+i]<=zl) continue;
                const s32 q=s32((u32(i)*step+128u)>>1);
                const auto offset=[q](s32 delta) {
                    return s32((s64(delta)*q+(1<<22))>>31);
                };
                const u32 texel=LookupCachedTexel(state,sl+offset(sr-sl),tl+offset(tr-tl));
                u32 color;
                if (NDS4MiSTerModulateVisibleCachedPixel(texel,vertex,polyalpha,limit,color))
                    PlotTranslucentPixel(addr+i,color,written,polyattr,false);
            }
            rp->XL=rp->SlopeL.Step();
            rp->XR=rp->SlopeR.Step();
            return;
        }
    }

    // A full two-pixel linear span draws its left endpoint and midpoint.
    // Skip the five recurrence setups, preserving signed floor rounding.
    // Revisit a single overlapped edge exactly when the cached interior
    // below resets x to the right edge at a nonterminal scanline.
    if constexpr (!EmitFpga)
    {
        if (narrow && u32(xend - xstart) <= 1 &&
            xstart >= clipStartX && xend < clipEndX && l_edgelen == 1 && r_edgelen == 1 &&
            l_filledge && r_filledge && !lowerSize && !(display & 16u) &&
            wl == wr && !(wl & 127) && zl == zr && !polygon->WBuffer &&
            rp->PixelState.CachedModulate && rp->PixelState.ConstantVertexColor &&
            !shadow && !shadowMask &&
            fnDepthTest == DepthTest_LessThan_FrontFacing)
        {
            const u32 vertex = (u32(rl) >> 3) | ((u32(gl) >> 3) << 8) | ((u32(bl) >> 3) << 16);
            const u32 ybits = y == polygon->YTop ? 4u : y == polygon->YBottom - 1 ? 8u : 0u;
            const u32 row = FirstPixelOffset + y * ScanlineWidth;
            const auto plot = [&](u32 addr, s16 s, s16 t, u32 side) {
                if (!DepthTest_LessThan_FrontFacing(DepthBuffer[addr], zl, AttrBuffer[addr])) return;
                const u32 color = RenderPixelCachedModulate(rp->PixelState, vertex, s, t);
                const u32 alpha = color >> 24;
                if (alpha <= GPU3D.RenderAlphaRef) return;
                if (alpha == 31)
                {
                    ColorBuffer[addr] = color;
                    DepthBuffer[addr] = zl;
                    AttrBuffer[addr] = polyattr | ybits | side;
                }
                else
                    PlotTranslucentPixel(addr, color, (polygon->Attr & (1u << 11)) ? zl : -1, polyattr, false);
            };
            plot(row + xstart, sl, tl, 1u);
            if (xstart != xend)
                plot(row + xend, (sl + sr) >> 1, (tl + tr) >> 1, 2u);
            else if (!ybits)
                plot(row + xstart, sl, tl, 2u);
            finalPassMinX[y] = std::min<u16>(finalPassMinX[y], xstart);
            finalPassMaxX[y] = std::max<u16>(finalPassMaxX[y], xend + 1);
            rp->XL = rp->SlopeL.Step();
            rp->XR = rp->SlopeR.Step();
            return;
        }
    }

    // Single-plane camera. Keep the capture active even though this 3D
    // layer is black. Only replace the ordinary pixel loop on an exact
    // full-width opaque row with an unobstructed depth buffer.
    if constexpr (!EmitFpga)
    {
        if (fpga3d::prepareFieldWords && CurrentPolygonCount==1 &&
            GPU3D.RenderNumPolygons==1 && FullFrameCompletion &&
            !AlternateRows && !Quarter && !Tiny && !lowerSize &&
            display==9 && !wireframe && !shadow &&
            !shadowMask && polygon->WBuffer && polyattr==0 &&
            polyalpha==31 && GPU3D.RenderAlphaRef<31 &&
            !rp->PixelState.TextureEnabled && rp->PixelState.BlendMode==0 &&
            fnDepthTest==DepthTest_LessThan_FrontFacing &&
            polygon->YTop==0 && polygon->YBottom==192 &&
            clipStartX==0 && clipEndX==256 && xstart==0 && xend==255 &&
            l_filledge && r_filledge && l_edgelen==1 && r_edgelen==1 &&
            wl==0x4000 && wr==wl && zl==0x400000 && zr==zl &&
            !(rl|gl|bl|rr|gr|br))
        {
            const u32 at=FirstPixelOffset+y*ScanlineWidth;
            const u32 *z=DepthBuffer+at;
            if (*std::min_element(z,z+256)>u32(zl))
            {
                const u32 edge=y==0?4u:y==191?8u:0u;
                std::fill_n(ColorBuffer+at,256,0x1f000000u);
                std::fill_n(DepthBuffer+at,256,u32(zl));
                std::fill_n(AttrBuffer+at,256,edge);
                AttrBuffer[at]|=1u;
                AttrBuffer[at+255]|=2u;
                finalPassMinX[y]=0;
                finalPassMaxX[y]=256;
                rp->XL=rp->SlopeL.Step();
                rp->XR=rp->SlopeR.Step();
                FieldFilledRows[y]=1;
                return;
            }
        }
    }

    // A few pixels of fur can cost more to set up than to shade. On a
    // short nonoverlapping W span evaluate each used coordinate directly.
    if constexpr (!EmitFpga)
    {
        if (columns && u32(xend-xstart-1)<3 &&
            !lowerSize && !(display&16) && !ApproximateFactors &&
            l_edgelen>=0 && r_edgelen>=0 && xstart+l_edgelen<=xend+1-r_edgelen &&
            !wireframe && polygon->WBuffer && u32(wl-1)<65535 && u32(wr-1)<65535 &&
            (wl!=wr || (wl&127)) && polyalpha==31 && (u32(zl)|u32(zr))<=0xffffffu &&
            NDS4MiSTerUseCachedModulateInterior(0,rp->PixelState.CachedModulate,polyalpha,
                shadow,shadowMask,fnDepthTest==DepthTest_LessThan_FrontFacing))
        {
            const s32 left=xstart+l_edgelen, right=xend+1-r_edgelen;
            const s32 first=std::max(clipStartX,l_filledge?xstart:left);
            const s32 end=std::min(clipEndX,r_filledge?xend+1:right);
            const u32 row=FirstPixelOffset+y*ScanlineWidth;
            const u32 tag=polyattr|(y==polygon->YTop?4u:y==polygon->YBottom-1?8u:0u);
            for(s32 p=first;p<end;++p)
            {
                const u32 offset=p-xstart;
                const u32 num=offset*wl;
                const u32 factor=offset?NDS4MiSTerDivideU32Exact(num<<8,num+(xend+1-p)*wr):0;
                const u32 addr=row+p;
                const s32 depth=((u32(zl)<<8)+(u32(zr)-u32(zl))*factor)>>8;
                if (!DepthTest_LessThan_FrontFacing(DepthBuffer[addr],depth,AttrBuffer[addr])) continue;
                const auto value=[&](s32 a,s32 b) {return a+(((b-a)*s32(factor))>>8);};
                const u32 texel=LookupCachedTexel(rp->PixelState,s16(value(sl,sr)),s16(value(tl,tr)));
                const u32 alpha=texel>>24;
                if (alpha<=GPU3D.RenderAlphaRef) continue;
                const u32 rgb=(u32(value(rl,rr))>>3)|((u32(value(gl,gr))>>3)<<8)|((u32(value(bl,br))>>3)<<16);
                const u32 color=NDS4MiSTerModulateCachedOpaquePixel(texel,rgb);
                if (alpha==31)
                {
                    ColorBuffer[addr]=color;
                    AttrBuffer[addr]=tag|(p<left?1u:p>=right?2u:0u);
                    DepthBuffer[addr]=depth;
                }
                else PlotTranslucentPixel(addr,color,(polygon->Attr&(1<<11))?depth:-1,polyattr,0);
            }
            const int low=std::max(0,xstart), high=std::min(256,xend+1);
            if (low<high)
            {
                finalPassMinX[y]=std::min<u16>(finalPassMinX[y],low);
                finalPassMaxX[y]=std::max<u16>(finalPassMaxX[y],high);
            }
            rp->XL=rp->SlopeL.Step();
            rp->XR=rp->SlopeR.Step();
            return;
        }
    }

    if constexpr (EmitFpga)
    {
        const auto clampX = [](s32 x) { return std::clamp(x, 0, 256); };
        const s32 nativeStart=clampX(xstart),nativeEnd=clampX(xend+1);
        if(nativeStart<nativeEnd){
            finalPassMinX[y]=std::min<u16>(finalPassMinX[y],nativeStart);
            finalPassMaxX[y]=std::max<u16>(finalPassMaxX[y],nativeEnd);
        }
        s32 begin = clampX(xstart);
        s32 finish = begin;
        const s32 leftEnd = clampX(std::min(xstart + l_edgelen, xend + 1));
        if (l_filledge) finish = std::max(finish, leftEnd);
        else begin = finish = leftEnd;
        finish = std::max(finish, clampX(std::min(xend-r_edgelen+1, xend+1)));
        if (r_filledge) finish = std::max(finish, clampX(xend+1));
        const s32 interiorEnd=clampX(std::min(xend-r_edgelen+1,xend+1));
        const u32 spanYEdge=y==polygon->YTop?4:y==polygon->YBottom-1?8:0;
        // The cached software interior assigns x=xlimit even when empty.
        // Preserve that revisit on narrow polygons: it changes the AA layer.
        const bool rewindRight=r_filledge && interiorEnd<leftEnd &&
            NDS4MiSTerUseCachedModulateInterior(spanYEdge,rp->PixelState.CachedModulate,
                polyalpha,shadow,shadowMask,
                fnDepthTest==DepthTest_LessThan_FrontFacing);
        // Coverage, both edge walks and the end-of-row range are preserved.
        // The test only applies to uncached, modulated 8x8 textures whose
        // entire live decode was checked at the start of this submission.
        const auto& ps=rp->PixelState;
        const bool empty=FpgaFrame.emptyFieldTexture && ps.TextureEnabled &&
            ps.TexturePixels==FpgaFrame.emptyFieldTexture && ps.TextureWidth==8 &&
            ps.TextureHeight==8 && ps.CachedModulate && ps.BlendMode==0 &&
            !shadow && !shadowMask;
        if (!empty && (begin < finish || rewindRight) && FpgaFrame.valid)
        {
            // Only the private strip producer passes an output row. Each
            // encoder writes there directly, including general spans and
            // off-edge pixels. EmitPolygonStrip checks the combined limit
            // before the first publish. Keep individual limits here too.
            auto& out = Grouped ? *stripRow : FpgaFrame.packedCommands;
            auto room = [&]() {
                if constexpr (Grouped)
                    return out.size() < FpgaFrame.commandCapacity;
                return FpgaFrame.commandCount() < FpgaFrame.commandCapacity;
            };
            auto packed = [&](const fpga3d::PackedCommand& c) {
                if constexpr (!Grouped) FpgaFrame.appendPacked(c);
                else if (room()) out.push_back(c);
                else {
                    FpgaFrame.valid = false;
                    FpgaFrame.failure = fpga3d::Outcome::CommandCapacity;
                }
            };
            auto ordinary = [&](const fpga3d::Command& c) {
                if constexpr (Grouped) packed(fpga3d::pack(c));
                else FpgaFrame.append(c);
            };
            const bool inRow = FieldCommandsActive && !rewindRight &&
                (MapEdgesActive || fpga3d::prepareDepthWords) &&
                FpgaFrame.recyclePublished && room();
            fpga3d::PackedCommand scratch;
            auto& direct = inRow ? out.emplace_back(fpga3d::PackedCommand::ForOverwrite{}) : scratch;
            if (FieldCommandsActive && !rewindRight &&
                FieldCommands[rp-PolygonList].encode(direct,begin,finish,xstart,xend+1-xstart,
                    wl,wr,zl,zr,spanYEdge,l_edgecov,r_edgecov,leftEnd,std::max(leftEnd,interiorEnd),
                    rl,gl,bl,sl,tl,rr,gr,br,sr,tr))
            {
                if constexpr (Grouped)
                {
                    if (zBounds && inRow)
                    {
                        // A normal Z pass cannot move the front depth farther
                        // away. The encoded reciprocal rounds down, so both
                        // endpoints bound even a descending, clipped span.
                        // Saturate the near range and never reject a tie.
                        auto bin = [](s32 z) { return std::max(0,z-0xfc0000) >> 10; };
                        // An opaque pixel can only tighten the bound. Reuse
                        // the loads for both min and max on wide spans. The
                        // last vector may overlap the previous one, so read
                        // it before updating anything.
                        const int length = finish - begin;
                        auto* const at = zBounds + begin;
                        const bool opaque = ps.PolyAlpha==31 && ps.CachedModulate &&
                            ps.TexturePixels[ps.TextureWidth*ps.TextureHeight+ps.TextureHeight];
                        const int farBin=bin(std::max(zl,zr));
                        if (length >= 32)
                        {
#if defined(__ARM_NEON)
                            uint8x16_t peak=vld1q_u8(at+length-16);
                            const auto fill=vdupq_n_u8(farBin);
                            const auto tail=vminq_u8(peak,fill);
                            if (opaque)
                            {
                                for (int x=0; x<length-16; x+=16)
                                {
                                    const auto before=vld1q_u8(at+x);
                                    peak=vmaxq_u8(peak,before);
                                    vst1q_u8(at+x,vminq_u8(before,fill));
                                }
                                vst1q_u8(at+length-16,tail);
                            }
                            else
                            {
                                for (int x=0; x<length-16; x+=16)
                                    peak=vmaxq_u8(peak,vld1q_u8(at+x));
                            }
                            auto v=vmax_u8(vget_low_u8(peak),vget_high_u8(peak));
                            v=vpmax_u8(v,v);
                            v=vpmax_u8(v,v);
                            const int farthest=vget_lane_u8(vpmax_u8(v,v),0);
#else
                            const int farthest=*std::max_element(at,at+length);
                            if (opaque)
                                for (int x=0; x<length; ++x)
                                    at[x]=std::min<int>(at[x],farBin);
#endif
                            if (farthest < bin(std::min(zl,zr))) out.pop_back();
                        }
                        else if (opaque)
                        {
                            // An overwrite is conservative even if it loses a
                            // closer bound. Keep tiny spans cheap to record.
                            std::memset(at,farBin,length);
                        }
                    }
                }
                if (!inRow) packed(direct);
                if (MapEdgesActive)
                {
                    if (y+1 < polygon->YBottom)
                        AdvanceMapRow(rp, y+1);
                }
                else if (polygon->WBuffer && (fpga3d::spiritShadowStrips ||
                    (Grouped && fpga3d::kartTextureBanks && display == 0x0d)))
                {
                    // Finish a used Kart edge by setting up its successor
                    // directly. The other edge still advances normally.
                    if (Grouped && fpga3d::kartTextureBanks && display == 0x0d && y+1 >= rp->NextEdgeY)
                    {
                        // Prepare a successor only if another raster row can consume it.
                        if (y+1 < polygon->YBottom) AdvanceMapRow<true>(rp,y+1);
                    }
                    else
                    {
                        rp->XL=rp->SlopeL.StepMap<true>();
                        rp->XR=rp->SlopeR.StepMap<true>();
                    }
                }
                else
                {
                    rp->XL=rp->SlopeL.Step();
                    rp->XR=rp->SlopeR.Step();
                }
                return;
            }
            // Undo the provisional slot if encoding needs a general span.
            if (inRow) out.pop_back();
            fpga3d::Span sp;
            sp.first=begin;sp.end=finish;sp.origin=xstart;sp.width=xend+1-xstart;
            sp.w0=wl;sp.w1=wr;sp.z0=zl;sp.z1=zr;
            sp.left={rl,gl,bl,sl,tl};sp.right={rr,gr,br,sr,tr};
            sp.flags=((wl==wr && !(wl&127))?fpga3d::Linear:0) |
                (polygon->WBuffer?fpga3d::WBuffer:0) |
                (rp->DepthTest==DepthTest_LessThan_FrontFacing?fpga3d::Front:0) |
                ((rp->PolyAttr&16)?fpga3d::Back:0) |
                ((rp->DepthTest==DepthTest_Equal_Z || rp->DepthTest==DepthTest_Equal_W)?fpga3d::Equal:0);
            sp.alphaRef=GPU3D.RenderAlphaRef;
            sp.mode=shadow?3:rp->PixelState.BlendMode==2?4:(rp->PixelState.BlendMode&1)?1:0;
            sp.polyAttr=polyattr;sp.polyAlpha=polyalpha;sp.depthWrite=(polygon->Attr&(1u<<11))!=0;
            sp.yEdge=spanYEdge;sp.leftCov=l_edgecov;sp.rightCov=r_edgecov;
            sp.leftEnd=leftEnd;sp.rightBegin=std::max(leftEnd,interiorEnd);
            if(rp->PixelState.TextureEnabled)
            {
                sp.flags|=fpga3d::Textured;
                sp.texture=FpgaFrame.textureOffsets.at(rp->PixelState.TexturePixels);
                sp.shiftS=rp->PixelState.TextureWidthShift;
                sp.shiftT=__builtin_ctz(static_cast<unsigned>(rp->PixelState.TextureHeight));
                sp.wrap=rp->PixelState.TextureWrapFlags;
            }
            try {
                const auto emitSpan=[&](const fpga3d::Span& value){
                    if(value.first>=value.origin && value.end<=value.origin+value.width)
                    {
                        if (FpgaFrame.recyclePublished && fpga3d::kartTextureBanks && !(EffectiveDispCnt & (1u << 7)) &&
                            !(value.flags & fpga3d::Linear))
                            packed(fpga3d::packedKartPerspective(value));
                        else if (FpgaFrame.recyclePublished && GPU3D.CompressedPaletteRangeEnabled())
                            packed(fpga3d::packedPerspectiveW(value));
                        else
                            ordinary(fpga3d::span(value));
                        return;
                    }
                    // Narrow cached interiors can revisit pixels outside the
                    // perspective denominator. Preserve the native unsigned
                    // factor wrap and signed depth in CPU setup, then let the
                    // FPGA perform texture lookup, depth, blending and coverage.
                    // Coverage continues across these single-pixel descriptors.
                    if(value.width<1 || value.width>512)
                        throw std::invalid_argument("extrapolated span width");
                    Interpolator<0> exact(value.origin,value.origin+value.width,
                        value.w0,value.w1,(value.flags&fpga3d::WBuffer)!=0);
                    for(int pixel=value.first;pixel<value.end && FpgaFrame.valid;pixel++)
                    {
                        exact.SetX(pixel);
                        std::array<int32_t,5> attributes;
                        bool colorOutside=false;
                        for(unsigned k=0;k<5;k++){
                            const auto a=exact.Interpolate(value.left[k],value.right[k]);
                            colorOutside|=k<3 && (a<0 || a>511);
                            attributes[k]=k<3?a:int16_t(a);
                        }
                        if(colorOutside){
                            if(!rp->PixelState.CachedModulate)
                                throw std::invalid_argument("extrapolated vertex color");
                            // The native cached shader packs unsigned shifted
                            // components with OR, then uses each byte's low
                            // six bits. Preserve cross-component overflow too;
                            // independently clamping or masking RGB is wrong.
                            u32 packed; s16 unusedS,unusedT;
                            NDS4MiSTerPackCachedSpanValues(attributes.data(),packed,unusedS,unusedT);
                            for(unsigned k=0;k<3;k++)attributes[k]=((packed>>(8*k))&63u)<<3;
                            ++FpgaFrame.canonicalizedColors;
                        }
                        ordinary(fpga3d::literalPixel(value,pixel,
                            exact.InterpolateZ(value.z0,value.z1),attributes,pixel!=value.first));
                    }
                };
                if(rewindRight) {
                    sp.end=leftEnd;
                    if(sp.first<sp.end)emitSpan(sp);
                    sp.first=interiorEnd;sp.end=clampX(xend+1);
                    sp.leftEnd=0;sp.rightBegin=interiorEnd;
                    if(sp.first<sp.end)emitSpan(sp);
                } else emitSpan(sp);
            }
            catch(const std::invalid_argument& error) {
                if(fpga3d::profileEnabled && FpgaProfile.counts[unsigned(fpga3d::Outcome::Span)]<8)
                    std::fprintf(stderr,"FPGA3D_SPAN_REJECT reason=%s first=%d end=%d origin=%d width=%d w0=%d w1=%d z0=%d z1=%d flags=%x\n",
                        error.what(),sp.first,sp.end,sp.origin,sp.width,sp.w0,sp.w1,sp.z0,sp.z1,sp.flags);
                FpgaFrame.valid=false;FpgaFrame.failure=fpga3d::Outcome::Span;
            }
        }
        rp->XL = rp->SlopeL.Step();
        rp->XR = rp->SlopeR.Step();
        return;
    }

    // in wireframe mode, there are special rules for equal Z (TODO)

    int yedge = 0;
    if (y == polygon->YTop)           yedge = 0x4;
    else if (y == polygon->YBottom-1) yedge = 0x8;
    int edge;

    s32 x = xstart;
    Interpolator<0> interpX(xstart, xend+1, wl, wr, polygon->WBuffer);
    Interpolator<0>::SpanDepthInterpolator spanDepth(interpX, zl, zr);
    Interpolator<0>::SpanInterpolator spanAttributes(
        interpX, rl, rr, gl, gr, bl, br, sl, sr, tl, tr,
        !EmitFpga && narrow);
    // Equal RGB endpoints make color invariant across this entire row,
    // including antialiased edges and the generic/shadow pixel paths. The
    // cached interior already skips these three interpolators; keep the
    // same exact optimization when returning to either edge. RGB recurrence
    // state stays at its constant base, so skipped/depth-rejected pixels and
    // transitions between generic and cached spans need no resynchronizing.
    const bool constantSpanColor = rl == rr && gl == gr && bl == br;
    s32 spanValues[5] = {rl, gl, bl, 0, 0};
    const auto interpolateSpanValues = [&]()
    {
        if (constantSpanColor)
            spanAttributes.Interpolate<3>(spanValues);
        else
            spanAttributes.Interpolate(spanValues);
    };
    s32 constantDepth = 0;
    const bool constantLinearDepth = spanDepth.GetLinearConstantDepth(constantDepth);
    const auto interpolateSpanDepth = [&](s32 pixelX) -> s32
    {
        // Linear attributes and equal depth endpoints never consume the
        // perspective factor, even on antialiased/shadow edge pixels.
        // Invalidate it exactly as the cached interior does, so the next
        // consumer that needs it takes the normal exact resync path.
        if (constantLinearDepth)
        {
            interpX.SetLinearX(pixelX);
            return constantDepth;
        }
        interpX.SetX(pixelX);
        return spanDepth.Interpolate();
    };
    // White constant RGB and opaque polygon alpha leave cached texels
    // unchanged, including their texture alpha. Apply the same identity
    // used by the interior span to generic top/bottom and side-edge pixels.
    // Coverage, alpha rejection, blending and both depth layers below are
    // still handled by the original edge paths.
    const bool neutralCachedSpan = rp->PixelState.CachedModulate &&
        constantSpanColor && polyalpha == 31 &&
        (rl >> 3) == 63 && (gl >> 3) == 63 && (bl >> 3) == 63;
    const bool reuseFlatTexel = GPU3D.SpanTexelReuseEnabled() && constantSpanColor;
    u32 previousTexel = ~0u, previousColor = 0;
    const auto renderSpanPixel = [this, rp, neutralCachedSpan, reuseFlatTexel, &previousTexel, &previousColor](
        u32 vr, u32 vg, u32 vb, s16 s, s16 t)
        __attribute__((always_inline)) -> u32
    {
        if (rp->PixelState.CachedModulate)
        {
            if (neutralCachedSpan)
                return LookupCachedTexel(rp->PixelState, s, t) & 0xff3f3f3fu;
            const u32 vertexColor = (vr >> 3) |
                ((vg >> 3) << 8) | ((vb >> 3) << 16);
            if (reuseFlatTexel)
            {
                const u32 texel = LookupCachedTexel(rp->PixelState, s, t);
                if (texel != previousTexel)
                {
                    previousColor = NDS4MiSTerModulateCachedPixel(texel, vertexColor, rp->PixelState.PolyAlpha);
                    previousTexel = texel;
                }
                return previousColor;
            }
            return RenderPixelCachedModulate(
                rp->PixelState, vertexColor, s, t);
        }
        return RenderPixel(
            rp->PixelState, vr >> 3, vg >> 3, vb >> 3, s, t);
    };
    const bool cachedModulateInterior =
        NDS4MiSTerUseCachedModulateInterior(
            yedge, rp->PixelState.CachedModulate, polyalpha,
            shadow, shadowMask,
            fnDepthTest == DepthTest_LessThan_FrontFacing);

    const s32 visibleStart = std::max<s32>(xstart, 0);
    const s32 visibleEnd = std::min<s32>(xend + 1, 256);
    if (visibleStart < visibleEnd)
    {
        finalPassMinX[y] = std::min<u16>(
            finalPassMinX[y], static_cast<u16>(visibleStart));
        finalPassMaxX[y] = std::max<u16>(
            finalPassMaxX[y], static_cast<u16>(visibleEnd));
    }

    if (x < clipStartX) x = clipStartX;
    s32 xlimit;

#if defined(__arm__) && defined(__ARM_NEON)
    // In the single-layer W renderer the left, middle and right fragments
    // share the same shading. Tag the opaque edge lanes as they are stored.
    // Overlapping edges may need a second pass and stay on the scalar path.
    if constexpr (!EmitFpga)
    {
        const s32 end=std::min(xend+1,clipEndX);
        const s32 left=xstart+l_edgelen;
        const s32 right=xend+1-r_edgelen;
        if (vectorW && !ApproximateFactors &&
            !(display&16) && !lowerSize && !wireframe &&
            l_filledge && r_filledge && left<=right && x+4<=end &&
            wl>0 && wr>0 && polyalpha==31 && rp->PixelState.TextureWrapFlags==3 &&
            NDS4MiSTerUseCachedModulateInterior(0,rp->PixelState.CachedModulate,polyalpha,
                shadow,shadowMask,fnDepthTest==DepthTest_LessThan_FrontFacing) &&
            spanDepth.CanBatchPerspectiveDepth4() && interpX.CanBatchPerspectiveFactors(x,end))
        {
            const auto drawRow=[&](s32 begin,s32 limit) __attribute__((noinline,target("arm"),optimize("no-unswitch-loops"))) {
                const auto& pixelState=rp->PixelState;
                const u32 alphaRef=GPU3D.RenderAlphaRef;
                const bool writeTranslucentDepth=polygon->Attr & (1<<11);
                const u32 rowAddress=FirstPixelOffset+y*ScanlineWidth;
                u32 packedSpanColor=0;
                const bool constantColor=spanAttributes.GetConstantColor(packedSpanColor);
                const bool neutralColor=constantColor && packedSpanColor==0x003f3f3fu;
                const auto coefficients=spanAttributes.PreparePerspectiveBatch();
                const u32 rowAttr=polyattr|yedge;
                alignas(16) u32 factors[4];
                for (s32 cursor=begin; cursor<limit; cursor+=4)
                {
                    // Anchor a partial last group on the final pixel, but skip
                    // every earlier lane so blending can never happen twice.
                    const s32 firstX=std::min(cursor,limit-4);
                    s32 depths[4];
                    interpX.GetCorrectedFactors4(firstX,factors);
                    const auto f=vreinterpretq_s32_u32(vld1q_u32(factors));
                    const auto component=[&](unsigned i){
                        return vmlaq_n_s32(vdupq_n_s32(coefficients.Origin256[i]),
                            f,coefficients.SignedDelta[i]);
                    };
                    const auto s=vand_u16(vreinterpret_u16_s16(vshrn_n_s32(component(3),12)),
                        vdup_n_u16(pixelState.TextureWidthMask));
                    const auto t=vand_u16(vreinterpret_u16_s16(vshrn_n_s32(component(4),12)),
                        vdup_n_u16(pixelState.TextureHeightMask));
                    alignas(16) u32 offsets[4];
                    vst1q_u32(offsets,vmlal_n_u16(vmovl_u16(s),t,pixelState.TextureWidth));
                    const u32* pixels=pixelState.TexturePixels;
                    const u32 a=pixels[offsets[0]], b=pixels[offsets[1]];
                    const u32 c=pixels[offsets[2]], d=pixels[offsets[3]];
                    if (!((a|b|c|d)>>24)) continue;
                    const uint32x4_t tex={a,b,c,d};
                    // With endpoints bounded to 24 bits and factors in [0,256],
                    // the scaled depth fits uint32 even on a descending row.
                    const auto weighted=vmlaq_n_u32(vdupq_n_u32(u32(zl)<<8),
                        vreinterpretq_u32_s32(f),u32(zr)-u32(zl));
                    vst1q_s32(depths,vreinterpretq_s32_u32(vshrq_n_u32(weighted,8)));
                    const u32 first=rowAddress+firstX;
                    const auto front=vcltq_s32(vld1q_s32(depths),
                        vreinterpretq_s32_u32(vld1q_u32(DepthBuffer+first)));
                    const auto channel=[&](unsigned i){
                        return vshrq_n_u32(vreinterpretq_u32_s32(vshrq_n_s32(component(i),8)),3);
                    };
                    const auto vertex=constantColor ? vdupq_n_u32(packedSpanColor) :
                        vorrq_u32(channel(0),vorrq_u32(vshlq_n_u32(channel(1),8),
                                                     vshlq_n_u32(channel(2),16)));
                    const auto colors=neutralColor ? NDS4MiSTerNeutralWhiteModulate4(tex) :
                        NDS4MiSTerModulateCachedOpaqueVector4(tex,vertex);
                    const auto opaque=vceqq_u32(vshrq_n_u32(colors,24),vdupq_n_u32(31));
                    const auto accepted=vandq_u32(front,opaque);
                    if (cursor==firstX && alphaRef < 31 && vget_lane_u64(vreinterpret_u64_u32(
                        vand_u32(vget_low_u32(accepted),vget_high_u32(accepted))),0)==~u64(0))
                    {
                        auto attr=vdupq_n_u32(rowAttr);
                        if (firstX<left || firstX+3>=right)
                        {
                            const int32x4_t lanes={0,1,2,3};
                            const auto positions=vaddq_s32(vdupq_n_s32(firstX),lanes);
                            attr=vorrq_u32(attr,vandq_u32(vcltq_s32(positions,vdupq_n_s32(left)),vdupq_n_u32(1)));
                            attr=vorrq_u32(attr,vandq_u32(vcgeq_s32(positions,vdupq_n_s32(right)),vdupq_n_u32(2)));
                        }
                        vst1q_u32(DepthBuffer+first,vreinterpretq_u32_s32(vld1q_s32(depths)));
                        vst1q_u32(ColorBuffer+first,colors);
                        vst1q_u32(AttrBuffer+first,attr);
                        continue;
                    }
                    alignas(16) u32 rgba[4];
                    vst1q_u32(rgba,colors);
                    for (s32 i=cursor-firstX;i<4;++i)
                    {
                        const u32 alpha=rgba[i]>>24;
                        u32 addr=first+i;
                        if (alpha<=alphaRef || !NDS4MiSTerSelectCachedDepthPixel(
                                DepthBuffer,AttrBuffer,0,depths[i],addr)) continue;
                        if (alpha==31)
                        {
                            DepthBuffer[addr]=depths[i];
                            ColorBuffer[addr]=rgba[i];
                            AttrBuffer[addr]=rowAttr|(firstX+i<left?1u:firstX+i>=right?2u:0u);
                        }
                        else PlotTranslucentPixel(addr,rgba[i],writeTranslucentDepth?depths[i]:-1,polyattr,0);
                    }
                }
            };
            drawRow(x,end);
            rp->XL=rp->SlopeL.Step();
            rp->XR=rp->SlopeR.Step();
            return;
        }
    }
#endif

    // Opaque untextured gradient rectangles are constant along each row.
    // Reuse the original Y interpolation and edge limits, but broadcast the
    // row's exact color/depth rather than shading every pixel separately.
    if (SolidSpans && !lowerSize &&
        !(display & (1u << 4)) && !wireframe &&
        !shadow && !shadowMask &&
        NDS4MiSTerUsePlainUntexturedPixel(
            rp->PixelState.TextureEnabled, rp->PixelState.BlendMode) &&
        polyalpha == 31 && constantSpanColor && constantLinearDepth &&
        fnDepthTest == DepthTest_LessThan_FrontFacing)
    {
        const u32 color = renderSpanPixel(rl, gl, bl, 0, 0);
        const u32 row = FirstPixelOffset + y * ScanlineWidth;
        const auto draw = [&](s32 end, u32 edgeBits)
        {
            if (x < end)
            {
                if ((color >> 24) > GPU3D.RenderAlphaRef)
                    NDS4MiSTerDrawSolidSpan(ColorBuffer + row + x,
                        DepthBuffer + row + x, AttrBuffer + row + x,
                        end - x, constantDepth, color, polyattr | edgeBits);
                x = end;
            }
        };
        xlimit = std::clamp(std::min(xstart + l_edgelen, xend + 1),
                            clipStartX, clipEndX);
        if (l_filledge) draw(xlimit, yedge | 1u);
        else x = xlimit;
        xlimit = std::clamp(std::min(xend - r_edgelen + 1, xend + 1),
                            clipStartX, clipEndX);
        draw(xlimit, yedge);
        xlimit = std::clamp(xend + 1, clipStartX, clipEndX);
        if (r_filledge) draw(xlimit, yedge | 2u);
        rp->XL = rp->SlopeL.Step();
        rp->XR = rp->SlopeR.Step();
        return;
    }

    s32 xcov = 0;

    // part 1: left edge
    edge = yedge | 0x1;
    xlimit = xstart+l_edgelen;
    if (xlimit > xend+1) xlimit = xend+1;
    if (xlimit < clipStartX) xlimit = clipStartX;
    if (xlimit > clipEndX) xlimit = clipEndX;
    if (l_edgecov & (1<<31))
    {
        xcov = (l_edgecov >> 12) & 0x3FF;
        if (xcov == 0x3FF) xcov = 0;
    }

    if (!l_filledge) x = xlimit;
    else
    for (; x < xlimit; x++)
    {
        u32 pixeladdr = FirstPixelOffset + (y*ScanlineWidth) + x;
        u32 dstattr = AttrBuffer[pixeladdr];

        // check stencil buffer for shadows
        if (shadow)
        {
            u8 stencil = stencilBuffer[256*(y&0x1) + x];
#if NDS4MISTER_NATIVE_SHADOW_SINGLE_LAYER
            // Backing-only stencil coverage cannot affect the visible layer.
            if (!lowerSize) stencil &= 1u;
#endif
            if (!stencil)
                continue;
            if (!(stencil & 0x1))
                pixeladdr += BufferSize;
            if (!(stencil & 0x2))
                dstattr &= ~0xF; // quick way to prevent drawing the shadow under antialiased edges
        }

        s32 z = interpolateSpanDepth(x);

        // if depth test against the topmost pixel fails, test
        // against the pixel underneath
        if (!RunDepthTest(fnDepthTest, DepthBuffer[pixeladdr], z, dstattr))
        {
            if (!(dstattr & 0xF) || pixeladdr >= lowerSize) continue;

            pixeladdr += BufferSize;
            dstattr = AttrBuffer[pixeladdr];
            if (!RunDepthTest(fnDepthTest, DepthBuffer[pixeladdr], z, dstattr))
                continue;
        }

        interpolateSpanValues();
        const u32 vr = spanValues[0];
        const u32 vg = spanValues[1];
        const u32 vb = spanValues[2];
        const s16 s = spanValues[3];
        const s16 t = spanValues[4];

        u32 color = renderSpanPixel(vr, vg, vb, s, t);
        u8 alpha = color >> 24;

        // alpha test
        if (alpha <= GPU3D.RenderAlphaRef) continue;

        if (alpha == 31)
        {
            u32 attr = polyattr | edge;

            if (display & (1<<4))
            {
                // anti-aliasing: all edges are rendered

                // calculate coverage
                s32 cov = l_edgecov;
                if (cov & (1<<31))
                {
                    cov = xcov >> 5;
                    if (cov > 31) cov = 31;
                    xcov += (l_edgecov & 0x3FF);
                }
                attr |= (cov << 8);

                // push old pixel down if needed
                if (pixeladdr < lowerSize)
                {
                    ColorBuffer[pixeladdr+BufferSize] = ColorBuffer[pixeladdr];
                    DepthBuffer[pixeladdr+BufferSize] = DepthBuffer[pixeladdr];
                    AttrBuffer[pixeladdr+BufferSize] = AttrBuffer[pixeladdr];
                }
            }

            DepthBuffer[pixeladdr] = z;
            ColorBuffer[pixeladdr] = color;
            AttrBuffer[pixeladdr] = attr;
        }
        else
        {
            if (!(polygon->Attr & (1<<11))) z = -1;
            PlotTranslucentPixel(pixeladdr, color, z, polyattr, shadow);

            // blend with bottom pixel too, if needed
            if ((dstattr & 0xF) && (pixeladdr < lowerSize))
                PlotTranslucentPixel(pixeladdr+BufferSize, color, z, polyattr, shadow);
        }
    }

    // part 2: polygon inside
    edge = yedge;
    xlimit = xend-r_edgelen+1;
    if (xlimit > xend+1) xlimit = xend+1;
    if (xlimit < clipStartX) xlimit = clipStartX;
    if (xlimit > clipEndX) xlimit = clipEndX;

    // The affine UV step is exact only within the original polygon span.
    // Leave clipped edges, shadows, depth equality and AA on their usual paths.
    Interpolator<0>::SpanInterpolator::LinearTexture uv;
    if (wireframe && !edge) x = std::max(x, xlimit);
    else if (!EmitFpga && !edge && polyalpha > 0 && polyalpha < 31 &&
             constantSpanColor && constantLinearDepth && xlimit - x >= 6 &&
             !shadow && !shadowMask && !lowerSize && display == 9 &&
             rp->PixelState.CachedModulate && !rp->PixelState.TextureWrapFlags &&
             (rp->PixelState.TextureFormat == 3 || rp->PixelState.TextureFormat == 4) &&
             (fnDepthTest == DepthTest_LessThan_FrontFacing || fnDepthTest == DepthTest_LessThan) &&
             GPU3D.IsPositionalDamageProbeEligible() &&
             spanAttributes.PrepareLinearTexture(x, xlimit, uv))
    {
        const u32 tint = (rl >> 3) | ((gl >> 3) << 8) | ((bl >> 3) << 16);
        RenderDawnEffectSpan(rp, y, x, xlimit, constantDepth, tint, uv);
        interpX.SetLinearX(xlimit - 1);
        x = xlimit;
    }
    else if (cachedModulateInterior)
    {
        RenderCachedModulateInteriorSpan(
            rp, y, x, xlimit, interpX, spanDepth,
            spanAttributes);
        x = xlimit;
    }
    else
    for (; x < xlimit; x++)
    {
        u32 pixeladdr = FirstPixelOffset + (y*ScanlineWidth) + x;
        u32 dstattr = AttrBuffer[pixeladdr];

        // check stencil buffer for shadows
        if (shadow)
        {
            u8 stencil = stencilBuffer[256*(y&0x1) + x];
#if NDS4MISTER_NATIVE_SHADOW_SINGLE_LAYER
            // Backing-only stencil coverage cannot affect the visible layer.
            if (!lowerSize) stencil &= 1u;
#endif
            if (!stencil)
                continue;
            if (!(stencil & 0x1))
                pixeladdr += BufferSize;
            if (!(stencil & 0x2))
                dstattr &= ~0xF; // quick way to prevent drawing the shadow under antialiased edges
        }

        s32 z = interpolateSpanDepth(x);

        // if depth test against the topmost pixel fails, test
        // against the pixel underneath
        if (!RunDepthTest(fnDepthTest, DepthBuffer[pixeladdr], z, dstattr))
        {
            if (!(dstattr & 0xF) || pixeladdr >= lowerSize) continue;

            pixeladdr += BufferSize;
            dstattr = AttrBuffer[pixeladdr];
            if (!RunDepthTest(fnDepthTest, DepthBuffer[pixeladdr], z, dstattr))
                continue;
        }

        interpolateSpanValues();
        const u32 vr = spanValues[0];
        const u32 vg = spanValues[1];
        const u32 vb = spanValues[2];
        const s16 s = spanValues[3];
        const s16 t = spanValues[4];

        u32 color = renderSpanPixel(vr, vg, vb, s, t);
        u8 alpha = color >> 24;

        // alpha test
        if (alpha <= GPU3D.RenderAlphaRef) continue;

        if (alpha == 31)
        {
            u32 attr = polyattr | edge;

            if ((display & (1<<4)) && (attr & 0xF))
            {
                // anti-aliasing: all edges are rendered

                // set coverage to avoid black lines from anti-aliasing
                attr |= (0x1F << 8);

                // push old pixel down if needed
                if (pixeladdr < lowerSize)
                {
                    ColorBuffer[pixeladdr+BufferSize] = ColorBuffer[pixeladdr];
                    DepthBuffer[pixeladdr+BufferSize] = DepthBuffer[pixeladdr];
                    AttrBuffer[pixeladdr+BufferSize] = AttrBuffer[pixeladdr];
                }
            }

            DepthBuffer[pixeladdr] = z;
            ColorBuffer[pixeladdr] = color;
            AttrBuffer[pixeladdr] = attr;
        }
        else
        {
            if (!(polygon->Attr & (1<<11))) z = -1;
            PlotTranslucentPixel(pixeladdr, color, z, polyattr, shadow);

            // blend with bottom pixel too, if needed
            if ((dstattr & 0xF) && (pixeladdr < lowerSize))
                PlotTranslucentPixel(pixeladdr+BufferSize, color, z, polyattr, shadow);
        }
    }

    // part 3: right edge
    edge = yedge | 0x2;
    xlimit = xend+1;
    if (xlimit < clipStartX) xlimit = clipStartX;
    if (xlimit > clipEndX) xlimit = clipEndX;
    if (r_edgecov & (1<<31))
    {
        xcov = (r_edgecov >> 12) & 0x3FF;
        if (xcov == 0x3FF) xcov = 0;
    }

    if (r_filledge)
    for (; x < xlimit; x++)
    {
        u32 pixeladdr = FirstPixelOffset + (y*ScanlineWidth) + x;
        u32 dstattr = AttrBuffer[pixeladdr];

        // check stencil buffer for shadows
        if (shadow)
        {
            u8 stencil = stencilBuffer[256*(y&0x1) + x];
#if NDS4MISTER_NATIVE_SHADOW_SINGLE_LAYER
            // Backing-only stencil coverage cannot affect the visible layer.
            if (!lowerSize) stencil &= 1u;
#endif
            if (!stencil)
                continue;
            if (!(stencil & 0x1))
                pixeladdr += BufferSize;
            if (!(stencil & 0x2))
                dstattr &= ~0xF; // quick way to prevent drawing the shadow under antialiased edges
        }

        s32 z = interpolateSpanDepth(x);

        // if depth test against the topmost pixel fails, test
        // against the pixel underneath
        if (!RunDepthTest(fnDepthTest, DepthBuffer[pixeladdr], z, dstattr))
        {
            if (!(dstattr & 0xF) || pixeladdr >= lowerSize) continue;

            pixeladdr += BufferSize;
            dstattr = AttrBuffer[pixeladdr];
            if (!RunDepthTest(fnDepthTest, DepthBuffer[pixeladdr], z, dstattr))
                continue;
        }

        interpolateSpanValues();
        const u32 vr = spanValues[0];
        const u32 vg = spanValues[1];
        const u32 vb = spanValues[2];
        const s16 s = spanValues[3];
        const s16 t = spanValues[4];

        u32 color = renderSpanPixel(vr, vg, vb, s, t);
        u8 alpha = color >> 24;

        // alpha test
        if (alpha <= GPU3D.RenderAlphaRef) continue;

        if (alpha == 31)
        {
            u32 attr = polyattr | edge;

            if (display & (1<<4))
            {
                // anti-aliasing: all edges are rendered

                // calculate coverage
                s32 cov = r_edgecov;
                if (cov & (1<<31))
                {
                    cov = 0x1F - (xcov >> 5);
                    if (cov < 0) cov = 0;
                    xcov += (r_edgecov & 0x3FF);
                }
                attr |= (cov << 8);

                // push old pixel down if needed
                if (pixeladdr < lowerSize)
                {
                    ColorBuffer[pixeladdr+BufferSize] = ColorBuffer[pixeladdr];
                    DepthBuffer[pixeladdr+BufferSize] = DepthBuffer[pixeladdr];
                    AttrBuffer[pixeladdr+BufferSize] = AttrBuffer[pixeladdr];
                }
            }

            DepthBuffer[pixeladdr] = z;
            ColorBuffer[pixeladdr] = color;
            AttrBuffer[pixeladdr] = attr;
        }
        else
        {
            if (!(polygon->Attr & (1<<11))) z = -1;
            PlotTranslucentPixel(pixeladdr, color, z, polyattr, shadow);

            // blend with bottom pixel too, if needed
            if ((dstattr & 0xF) && (pixeladdr < lowerSize))
                PlotTranslucentPixel(pixeladdr+BufferSize, color, z, polyattr, shadow);
        }
    }

    rp->XL = rp->SlopeL.Step();
    rp->XR = rp->SlopeR.Step();
}

// A translucent untextured gray rectangle needs one color recurrence and no
// texture or depth interpolation. Keep both original vertical interpolators,
// and retain the existing blend operation and lower-AA-layer ordering.
// Keep the cartridge-specific body out of the explicitly hot function group.
// Its larger blend loop otherwise displaces shared span routines on ARM.
#if defined(__arm__) && defined(__ARM_NEON)
template<bool FrontFacing>
[[gnu::noinline]] void SoftRenderer3D::RenderGrayPowerOfTwoScanline(
    RendererPolygon* rp, s32 y, bool& prevIsShadowMask,
    s32 clipStartX, s32 clipEndX,
    u16* finalPassMinX, u16* finalPassMaxX)
{
    const auto* polygon = rp->PolyData;
    prevIsShadowMask = false;
    const s32 xstart = rp->XL, xend = rp->XR;
    const s32 visibleStart = std::max<s32>(xstart, 0);
    const s32 visibleEnd = std::min<s32>(xend, 256);
    if (visibleStart < visibleEnd)
    {
        finalPassMinX[y] = std::min<u16>(finalPassMinX[y], visibleStart);
        finalPassMaxX[y] = std::max<u16>(finalPassMaxX[y], visibleEnd);
    }
    const s32 first = std::max(xstart, clipStartX);
    const s32 end = std::min(xend, clipEndX);
    const u32 alpha = rp->PixelState.PolyAlpha;
    if (first < end && alpha > GPU3D.RenderAlphaRef)
    {
        const s32 left = rp->SlopeL.Interp.Interpolate(
            polygon->Vertices[rp->CurVL]->FinalColor[0],
            polygon->Vertices[rp->NextVL]->FinalColor[0]);
        const s32 right = rp->SlopeR.Interp.Interpolate(
            polygon->Vertices[rp->CurVR]->FinalColor[0],
            polygon->Vertices[rp->NextVR]->FinalColor[0]);
        NDS4MiSTerGrayPowerOfTwoSpan gray4(left, right, xend - xstart, first - xstart);
        const s32 depth = polygon->FinalZ[0];
        const u32 writeDepth = polygon->Attr & (1 << 11) ? depth : u32(-1);
        const u32 rowAddress = FirstPixelOffset + y * ScanlineWidth;
        const u32 polyattr = rp->PolyAttr;
        const u32 translucentId = ((polyattr >> 8) & 0x003F0000u) | (1u << 22);
        const auto plotGray = [&](u32 address, u32 dstattr, u32 shade)
        {
            // This path's setup proof excludes shadows and disabled blending.
            // Reuse the already-loaded pre-blend attributes for both the ID
            // rejection and the caller's lower-AA-layer decision.
            if ((dstattr & 0x007F0000u) == translucentId)
                return;
            u32 attr = NDS4MiSTerComposeTranslucentAttr(polyattr, dstattr);
            if (!(dstattr & (1u << 15)))
                attr &= ~(1u << 15);
            const u32 color = NDS4MiSTerBlendGrayPixel(
                shade, ColorBuffer[address], alpha);
            if (writeDepth != u32(-1))
                DepthBuffer[address] = writeDepth;
            ColorBuffer[address] = color;
            AttrBuffer[address] = attr;
        };
        // Fog survives only when both pixels enable it. Polygon ID and
        // the other incoming attribute fields are constant across this span.
        const uint32x4_t keepAttributes = vdupq_n_u32(
            ~0x00FFE0F0u | (polyattr & (1u << 15)));
        const uint32x4_t writeAttributes = vdupq_n_u32(
            (polyattr & 0x60F0u) | ((polyattr >> 24) << 16) | (1u << 22));
        const auto overlayAttributes = [&](uint32x4_t destinationAttr) {
            return vorrq_u32(vandq_u32(destinationAttr, keepAttributes), writeAttributes);
        };
        s32 x = first;
        if (polygon == FrontOverlay && !FpgaEmitting && !LowerLayerBufferSize &&
            (y < FrontOverlayRiskFirst || y >= FrontOverlayRiskEnd))
        {
            for (; end - x >= 4; x += 4, gray4.Advance())
            {
                const u32 address = rowAddress + x;
                const auto oldAttr = vld1q_u32(AttrBuffer + address);
                const auto oldColor = vld1q_u32(ColorBuffer + address);
                vst1q_u32(ColorBuffer + address, NDS4MiSTerBlendGrayPixels4(gray4.Get(), oldColor, alpha));
                vst1q_u32(AttrBuffer + address, overlayAttributes(oldAttr));
            }
        }
        for (; x < end; x += 4, gray4.Advance())
        {
            u32 address = rowAddress + x;
            if (x + 3 < end)
            {
                const uint32x4_t destinationAttr = vld1q_u32(AttrBuffer + address);
                const uint32x2_t edgePairs = vorr_u32(vget_low_u32(destinationAttr),
                                                     vget_high_u32(destinationAttr));
                // Edges need ordered lower-layer work only when the frame
                // keeps that backing layer. Native AA-off nonshadow frames
                // consume only the top pixels, so they can stay in SIMD here.
                if (!LowerLayerBufferSize ||
                    !((vget_lane_u32(edgePairs, 0) | vget_lane_u32(edgePairs, 1)) & 15))
                {
                    const int32x4_t sourceDepth = vdupq_n_s32(depth);
                    const uint32x4_t destinationDepth = vld1q_u32(DepthBuffer + address);
                    uint32x4_t passed = vcltq_s32(sourceDepth,
                        vreinterpretq_s32_u32(destinationDepth));
                    if constexpr (FrontFacing)
                        passed = vorrq_u32(passed, vandq_u32(
                            vceqq_s32(sourceDepth, vreinterpretq_s32_u32(destinationDepth)),
                            vceqq_u32(vandq_u32(destinationAttr, vdupq_n_u32(0x00400010)),
                                      vdupq_n_u32(0x10))));
                    passed = vbicq_u32(passed, vceqq_u32(
                        vandq_u32(destinationAttr, vdupq_n_u32(0x007F0000)),
                        vdupq_n_u32(translucentId)));
                    const auto attr = overlayAttributes(destinationAttr);
                    const uint32x4_t destinationColor = vld1q_u32(ColorBuffer + address);
                    const uint32x4_t color = NDS4MiSTerBlendGrayPixels4(
                        gray4.Get(), destinationColor, alpha);
                    vst1q_u32(ColorBuffer + address, vbslq_u32(passed, color, destinationColor));
                    vst1q_u32(AttrBuffer + address, vbslq_u32(passed, attr, destinationAttr));
                    if (writeDepth != u32(-1))
                        vst1q_u32(DepthBuffer + address, vbslq_u32(passed,
                            vreinterpretq_u32_s32(sourceDepth), destinationDepth));
                    continue;
                }
            }
            u32 shades[4];
            vst1q_u32(shades, gray4.Get());
            for (s32 lane = 0; lane < std::min<s32>(4, end - x); ++lane)
            {
                address = rowAddress + x + lane;
            if (!NDS4MiSTerSelectIntegralDepthPixel<FrontFacing>(
                    DepthBuffer, AttrBuffer, LowerLayerBufferSize, depth, address))
                continue;
            const u32 dstattr = AttrBuffer[address];
            const u32 shade = shades[lane];
            plotGray(address, dstattr, shade);
            if ((dstattr & 0xF) && address < LowerLayerBufferSize)
                plotGray(address + BufferSize, AttrBuffer[address + BufferSize], shade);
            }
        }
    }
    rp->XL = rp->SlopeL.Step();
    rp->XR = rp->SlopeR.Step();
}

#endif

template<bool FrontFacing>
[[gnu::noinline]] void SoftRenderer3D::RenderGrayRectangleScanline(
    RendererPolygon* rp, s32 y, bool& prevIsShadowMask,
    s32 clipStartX, s32 clipEndX,
    u16* finalPassMinX, u16* finalPassMaxX)
{
#if defined(__arm__) && defined(__ARM_NEON)
    const s32 width = rp->XR - rp->XL;
    if (width >= 16 && width <= 1024 && !(width & (width - 1)))
    {
        RenderGrayPowerOfTwoScanline<FrontFacing>(rp, y, prevIsShadowMask,
            clipStartX, clipEndX, finalPassMinX, finalPassMaxX);
        return;
    }
#endif
    const auto* polygon = rp->PolyData;
    prevIsShadowMask = false;
    const s32 xstart = rp->XL, xend = rp->XR;
    const s32 visibleStart = std::max<s32>(xstart, 0);
    const s32 visibleEnd = std::min<s32>(xend, 256);
    if (visibleStart < visibleEnd)
    {
        finalPassMinX[y] = std::min<u16>(finalPassMinX[y], visibleStart);
        finalPassMaxX[y] = std::max<u16>(finalPassMaxX[y], visibleEnd);
    }
    const s32 first = std::max(xstart, clipStartX);
    const s32 end = std::min(xend, clipEndX);
    const u32 alpha = rp->PixelState.PolyAlpha;
    if (first < end && alpha > GPU3D.RenderAlphaRef)
    {
        const s32 left = rp->SlopeL.Interp.Interpolate(
            polygon->Vertices[rp->CurVL]->FinalColor[0],
            polygon->Vertices[rp->NextVL]->FinalColor[0]);
        const s32 right = rp->SlopeR.Interp.Interpolate(
            polygon->Vertices[rp->CurVR]->FinalColor[0],
            polygon->Vertices[rp->NextVR]->FinalColor[0]);
        NDS4MiSTerGraySpan gray(left, right, xend - xstart, first - xstart);
        const s32 depth = polygon->FinalZ[0];
        const u32 writeDepth = polygon->Attr & (1 << 11) ? depth : u32(-1);
        const u32 rowAddress = FirstPixelOffset + y * ScanlineWidth;
        const u32 polyattr = rp->PolyAttr;
        const u32 translucentId = ((polyattr >> 8) & 0x003F0000u) | (1u << 22);
        const auto plotGray = [&](u32 address, u32 dstattr, u32 shade)
        {
            // This path's setup proof excludes shadows and disabled blending.
            // Reuse the already-loaded pre-blend attributes for both the ID
            // rejection and the caller's lower-AA-layer decision.
            if ((dstattr & 0x007F0000u) == translucentId)
                return;
            u32 attr = NDS4MiSTerComposeTranslucentAttr(polyattr, dstattr);
            if (!(dstattr & (1u << 15)))
                attr &= ~(1u << 15);
            const u32 color = NDS4MiSTerBlendGrayPixel(
                shade, ColorBuffer[address], alpha);
            if (writeDepth != u32(-1))
                DepthBuffer[address] = writeDepth;
            ColorBuffer[address] = color;
            AttrBuffer[address] = attr;
        };
        for (s32 x = first; x < end; ++x, gray.Advance())
        {
            u32 address = rowAddress + x;
#if defined(__arm__) && defined(__ARM_NEON)
            if (x + 3 < end)
            {
                const uint32x4_t destinationAttr = vld1q_u32(AttrBuffer + address);
                const uint32x2_t edgePairs = vorr_u32(vget_low_u32(destinationAttr),
                                                     vget_high_u32(destinationAttr));
                // Edges need ordered lower-layer work only when the frame
                // keeps that backing layer. Native AA-off nonshadow frames
                // consume only the top pixels, so they can stay in SIMD here.
                if (!LowerLayerBufferSize ||
                    !((vget_lane_u32(edgePairs, 0) | vget_lane_u32(edgePairs, 1)) & 15))
                {
                    u32 shades[4];
                    for (unsigned lane = 0; lane < 4; ++lane)
                    {
                        shades[lane] = u32(gray.Get()) >> 3;
                        if (lane != 3) gray.Advance();
                    }
                    const int32x4_t sourceDepth = vdupq_n_s32(depth);
                    const uint32x4_t destinationDepth = vld1q_u32(DepthBuffer + address);
                    uint32x4_t passed = vcltq_s32(sourceDepth,
                        vreinterpretq_s32_u32(destinationDepth));
                    if constexpr (FrontFacing)
                        passed = vorrq_u32(passed, vandq_u32(
                            vceqq_s32(sourceDepth, vreinterpretq_s32_u32(destinationDepth)),
                            vceqq_u32(vandq_u32(destinationAttr, vdupq_n_u32(0x00400010)),
                                      vdupq_n_u32(0x10))));
                    passed = vbicq_u32(passed, vceqq_u32(
                        vandq_u32(destinationAttr, vdupq_n_u32(0x007F0000)),
                        vdupq_n_u32(translucentId)));
                    uint32x4_t attr = veorq_u32(destinationAttr, vandq_u32(
                        veorq_u32(destinationAttr, vdupq_n_u32(polyattr)),
                        vdupq_n_u32(0xE0F0)));
                    attr = vorrq_u32(vandq_u32(attr, vdupq_n_u32(0xFF00FFFF)),
                        vdupq_n_u32(((polyattr >> 24) << 16) | (1u << 22)));
                    attr = vandq_u32(attr, vorrq_u32(destinationAttr,
                                                    vdupq_n_u32(~(1u << 15))));
                    const uint32x4_t destinationColor = vld1q_u32(ColorBuffer + address);
                    const uint32x4_t color = NDS4MiSTerBlendGrayPixels4(
                        vld1q_u32(shades), destinationColor, alpha);
                    vst1q_u32(ColorBuffer + address, vbslq_u32(passed, color, destinationColor));
                    vst1q_u32(AttrBuffer + address, vbslq_u32(passed, attr, destinationAttr));
                    if (writeDepth != u32(-1))
                        vst1q_u32(DepthBuffer + address, vbslq_u32(passed,
                            vreinterpretq_u32_s32(sourceDepth), destinationDepth));
                    x += 3;
                    continue;
                }
            }
#endif
            if (!NDS4MiSTerSelectIntegralDepthPixel<FrontFacing>(
                    DepthBuffer, AttrBuffer, LowerLayerBufferSize, depth, address))
                continue;
            const u32 dstattr = AttrBuffer[address];
            const u32 shade = u32(gray.Get()) >> 3;
            plotGray(address, dstattr, shade);
            if ((dstattr & 0xF) && address < LowerLayerBufferSize)
                plotGray(address + BufferSize, AttrBuffer[address + BufferSize], shade);
        }
    }
    rp->XL = rp->SlopeL.Step();
    rp->XR = rp->SlopeR.Step();
}

#if defined(__ARM_NEON)
// Stamp eight adjacent paletted texels, including the two DS polygon edges.
// The caller has proved one-layer depth, binary texture alpha and full clipping.
template<bool FrontFacing, bool LeftEdge = true, bool RightEdge = true, bool Tinted = false>
static inline void DrawEightTilePixels(
    const u32* texture, bool reverse, s32 depth, u32 rowAttr,
    u32* colors, u32* depths, u32* attrs, u32 tint = 0)
{
    uint32x4_t left = vld1q_u32(texture);
    uint32x4_t right = vld1q_u32(texture + 4);
    if (reverse)
    {
        const auto reverseFour = [](uint32x4_t values)
        {
            values = vrev64q_u32(values);
            return vcombine_u32(vget_high_u32(values), vget_low_u32(values));
        };
        const uint32x4_t temp = reverseFour(right);
        right = reverseFour(left);
        left = temp;
    }
    const auto drawFour = [&](unsigned offset, uint32x4_t texels, uint32x4_t edgeAttrs)
    {
        const uint32x4_t oldDepth = vld1q_u32(depths + offset);
        const uint32x4_t oldAttr = vld1q_u32(attrs + offset);
        const int32x4_t sourceZ = vdupq_n_s32(depth);
        uint32x4_t pass = vcgtq_s32(vreinterpretq_s32_u32(oldDepth), sourceZ);
        if constexpr (FrontFacing)
        {
            const uint32x4_t back = vceqq_u32(
                vandq_u32(oldAttr, vdupq_n_u32(0x00400010u)), vdupq_n_u32(0x10u));
            pass = vorrq_u32(pass, vandq_u32(back,
                vceqq_s32(vreinterpretq_s32_u32(oldDepth), sourceZ)));
        }
        pass = vandq_u32(pass, vceqq_u32(vshrq_n_u32(texels, 24), vdupq_n_u32(31)));
        const uint32x4_t color = Tinted ? NDS4MiSTerModulateCachedOpaqueVector4(texels, vdupq_n_u32(tint))
                                       : vandq_u32(texels, vdupq_n_u32(0xff3f3f3fu));
        vst1q_u32(colors + offset, vbslq_u32(pass, color, vld1q_u32(colors + offset)));
        vst1q_u32(depths + offset, vbslq_u32(pass, vreinterpretq_u32_s32(sourceZ), oldDepth));
        vst1q_u32(attrs + offset, vbslq_u32(pass, edgeAttrs, oldAttr));
    };
    const uint32x4_t attr = vdupq_n_u32(rowAttr);
    drawFour(0, left, LeftEdge ? vsetq_lane_u32(rowAttr | 1u, attr, 0) : attr);
    drawFour(4, right, RightEdge ? vsetq_lane_u32(rowAttr | 2u, attr, 3) : attr);
}

template<bool FrontFacing, bool Tinted = false>
static inline void DrawSixteenTilePixels(
    const u32* texels, bool reverse, s32 depth, u32 rowAttr,
    u32* colors, u32* depths, u32* attrs, u32 tint = 0)
{
    // Front-facing polygons may win equal depth against opaque back faces.
    const auto hidden = [depth](s32 destination)
    {
        if constexpr (FrontFacing) return destination < depth;
        else return destination <= depth;
    };
    if (hidden(static_cast<s32>(depths[0])))
    {
        const int32x4_t first = vmaxq_s32(vreinterpretq_s32_u32(vld1q_u32(depths)),
                                          vreinterpretq_s32_u32(vld1q_u32(depths + 4)));
        const int32x4_t last = vmaxq_s32(vreinterpretq_s32_u32(vld1q_u32(depths + 8)),
                                         vreinterpretq_s32_u32(vld1q_u32(depths + 12)));
        const int32x4_t maximum = vmaxq_s32(first, last);
        const int32x2_t pairs = vmax_s32(vget_low_s32(maximum), vget_high_s32(maximum));
        if (hidden(vget_lane_s32(vpmax_s32(pairs, pairs), 0))) return;
    }
    DrawEightTilePixels<FrontFacing, true, false, Tinted>(
        texels + (reverse ? 8 : 0), reverse, depth, rowAttr, colors, depths, attrs, tint);
    DrawEightTilePixels<FrontFacing, false, true, Tinted>(
        texels + (reverse ? 0 : 8), reverse, depth, rowAttr,
        colors + 8, depths + 8, attrs + 8, tint);
}
#endif

#if defined(__ARM_NEON)
// A constant clear starts with no translucent ID. Outside the Y ranges of
// possible blockers, every earlier fragment has a different ID and a constant
// depth strictly farther than the overlay. Both workers see the same proof.
void SoftRenderer3D::PrepareFrontOverlay(int index)
{
    const auto& overlay = *PolygonList[index].PolyData;
    const s32 depth = overlay.FinalZ[0];
    const s32 clearDepth = ((GPU3D.RenderClearAttr2 & 0x7fff) << 9) | 0x1ff;
    if (depth >= clearDepth || (overlay.Attr & (1u << 11))) return;

    s32 firstRisk = VisibleScanlines, endRisk = 0;
    for (int i = 0; i < index;)
    {
        const auto& prepared = PolygonList[i];
        const auto& prior = *prepared.PolyData;
        // PrepareTileRuns has already grouped this prefix. Every member
        // shares its Y bounds, polygon ID and constant depth with the first.
        i += std::max(1, int(prepared.PixelState.TileRunLength));
        const s32 top = std::max<s32>({0, overlay.YTop, prior.YTop});
        const s32 end = std::min<s32>({VisibleScanlines, overlay.YBottom,
                                      prior.YBottom + (prior.YBottom == prior.YTop)});
        if (top >= end) continue;

        if (((prior.Attr ^ overlay.Attr) & 0x3f000000u) && prior.FinalZ[0] > depth &&
            (prepared.TileFirstRow ||
             std::all_of(prior.FinalZ + 1, prior.FinalZ + prior.NumVertices,
                         [&](s32 z) { return z == prior.FinalZ[0]; })))
            continue;
        firstRisk = std::min(firstRisk, top);
        endRisk = std::max(endRisk, end);
    }
    FrontOverlay = &overlay;
    FrontOverlayRiskFirst = firstRisk;
    FrontOverlayRiskEnd = endRisk;
}

// Walk submitted polygons backwards. A later opaque tile can hide complete
// rows of an earlier, farther tile. Keep four rectangles to bound setup cost.
void SoftRenderer3D::PrepareCoveredTileRows(int count)
{
    struct Rect { s32 left, right, top, end, depth; };
    Rect later[4];
    int used = 0;
    for (int i = count; i-- > 0;)
    {
        const auto& rp = PolygonList[i];
        const auto& ps = rp.PixelState;
        const auto& poly = *rp.PolyData;
        const int top = poly.YTop, end = std::max(top + 1, int(poly.YBottom));
        const bool normalDepth = rp.DepthTest == DepthTest_LessThan ||
                                 rp.DepthTest == DepthTest_LessThan_FrontFacing;
        // A blend, stencil or equal-depth test can depend on an earlier
        // fragment even if an opaque tile is submitted later. Forget all
        // covering rectangles on its scanlines.
        if (!ps.CachedModulate || ps.PolyAlpha != 31 || ps.Wireframe ||
            (ps.TextureFormat != 3 && ps.TextureFormat != 4) ||
            poly.IsShadow || poly.IsShadowMask || !normalDepth)
        {
            for (int j = 0; j < used;)
            {
                if (later[j].top < end && top < later[j].end)
                    later[j] = later[--used];
                else ++j;
            }
            continue;
        }
        if (!rp.TileFirstRow || !ps.PreparedRectangle || rp.XR - rp.XL != 16 ||
            rp.XL < 0 || rp.XR > 256 || end - top > 32)
            continue;

        const s32 z = poly.FinalZ[0];
        u32 rows = 0;
        for (int j = 0; j < used; ++j)
        {
            const auto& r = later[j];
            if (r.depth >= z || r.left > rp.XL || r.right < rp.XR)
                continue;
            const int lo = std::max(r.top, top) - top;
            const int hi = std::min(r.end, end) - top;
            if (lo < hi) rows |= (~0u >> (32 - (hi - lo))) << lo;
        }
        TileSources[i].HiddenRows = rows;

        if (!ps.TexturePixels[ps.TextureWidth * ps.TextureHeight + ps.TextureHeight])
            continue;
        int j = 0;
        while (j < used)
        {
            auto& r = later[j];
            if (r.top == top && r.end == end && r.depth == z &&
                r.left <= rp.XR && rp.XL <= r.right)
            {
                r.left = std::min(r.left, s32(rp.XL));
                r.right = std::max(r.right, s32(rp.XR));
                break;
            }
            ++j;
        }
        if (j == used)
        {
            used = std::min(used + 1, 4);
            for (j = used - 1; j > 0; --j) later[j] = later[j-1];
            later[0] = {rp.XL, rp.XR, top, end, z};
        }
    }
}

void SoftRenderer3D::PrepareTileRuns(int count, bool findOverlay)
{
    for (int i = 0; i < count;)
    {
        const auto& first = PolygonList[i];
        if (findOverlay && first.PixelState.GrayRectangle)
        {
            PrepareFrontOverlay(i);
            findOverlay = false;
        }
        const int limit = std::min(count, (i | 31) + 1);
        int end = i + 1;
        if (first.TileFirstRow && first.PixelState.PreparedRectangle && first.XL >= 0 && first.XR <= 256)
        {
            while (end < limit)
            {
                const auto& next = PolygonList[end];
                if (!next.TileFirstRow || !next.PixelState.PreparedRectangle ||
                    next.XL != PolygonList[end-1].XR || next.XR > 256 ||
                    next.PolyData->YTop != first.PolyData->YTop ||
                    next.PolyData->YBottom != first.PolyData->YBottom ||
                    next.PolyData->FinalZ[0] != first.PolyData->FinalZ[0] ||
                    next.PolyAttr != first.PolyAttr || next.DepthTest != first.DepthTest ||
                    next.RectangleStepS != first.RectangleStepS)
                    break;
                ++end;
            }
            if (end - i > 1)
            {
                PolygonList[i].PixelState.TileRunLength = end - i;
                for (int j = i; j < end; ++j)
                    TileSources[j] = {PolygonList[j].TileFirstRow, PolygonList[j].TileRowStride, 0};
            }
        }
        i = end;
    }
}

template<bool FrontFacing, bool Reverse>
void SoftRenderer3D::DrawTileRun(const RendererPolygon* first, int index, s32 y, bool fullRow)
{
    const auto* polygon = first->PolyData;
    const s32 dy = y - s32(polygon->YTop);
    const u32 rowAttr = first->PolyAttr | (dy == 0 ? 4u : y == s32(polygon->YBottom) - 1 ? 8u : 0u);
    const s32 z = polygon->FinalZ[0];
    u32 address = FirstPixelOffset + y * ScanlineWidth + first->XL;
    for (int i = 0; i < first->PixelState.TileRunLength; ++i, address += 16)
    {
        if (fullRow && (TileSources[index + i].HiddenRows & (1u << (dy & 31)))) continue;
        if (i + 2 < first->PixelState.TileRunLength)
        {
            const auto& next = TileSources[index + i + 2];
            const u32* nextRow = next.FirstRow + dy * next.RowStride;
            __builtin_prefetch(nextRow, 0, 1);
            __builtin_prefetch(nextRow + 8, 0, 1);
        }
        const auto& tile = TileSources[index + i];
        DrawSixteenTilePixels<FrontFacing>(
            tile.FirstRow + dy * tile.RowStride, Reverse, z, rowAttr,
            ColorBuffer + address, DepthBuffer + address, AttrBuffer + address);
    }
}
#endif

// The setup proof fixes both horizontal texture steps for the whole polygon.
// Keep the original vertical interpolator and its signed rounding, but avoid
// rebuilding five attribute recurrences and depth/X interpolators per row.
template<bool FrontFacing>
void SoftRenderer3D::RenderPreparedRectangleScanline(
    RendererPolygon* rp, s32 y, bool& prevIsShadowMask,
    s32 clipStartX, s32 clipEndX,
    u16* finalPassMinX, u16* finalPassMaxX)
{
    const auto* polygon = rp->PolyData;
    const auto& state = rp->PixelState;
    prevIsShadowMask = false;
    const s32 xstart = rp->XL, xend = rp->XR;
    const s32 visibleStart = std::max<s32>(xstart, 0);
    const s32 visibleEnd = std::min<s32>(xend, 256);
    if (visibleStart < visibleEnd)
    {
        finalPassMinX[y] = std::min<u16>(finalPassMinX[y], visibleStart);
        finalPassMaxX[y] = std::max<u16>(finalPassMaxX[y], visibleEnd);
    }
#if defined(__ARM_NEON)
    // Index by absolute scanline so a second raster worker can start midway
    // through the tile. A later shadow polygon can enable the lower layer.
    if (rp->TileFirstRow && !LowerLayerBufferSize)
    {
        const u32* texels = rp->TileFirstRow + (y - polygon->YTop) * rp->TileRowStride;
        const bool reverse = rp->RectangleStepS < 0;
        const s32 depth = polygon->FinalZ[0];
        const u32 row = FirstPixelOffset + y * ScanlineWidth;
        const u32 yedge = y == polygon->YTop ? 4 : y == polygon->YBottom - 1 ? 8 : 0;
        const u32 rowAttr = rp->PolyAttr | yedge;
        if (xstart >= clipStartX && xend <= clipEndX)
        {
            const u32 address = row + xstart;
            DrawSixteenTilePixels<FrontFacing>(
                texels, reverse, depth, rowAttr,
                ColorBuffer + address, DepthBuffer + address, AttrBuffer + address);
        }
        else
        {
            const s32 first = std::max(xstart, clipStartX);
            const s32 end = std::min(xend, clipEndX);
            for (s32 x = first; x < end; ++x)
            {
                const u32 address = row + x;
                const u32 texel = texels[reverse ? xend - 1 - x : x - xstart];
                if (!(texel >> 24) || !rp->DepthTest(DepthBuffer[address], depth, AttrBuffer[address]))
                    continue;
                ColorBuffer[address] = texel & 0xff3f3f3fu;
                DepthBuffer[address] = depth;
                AttrBuffer[address] = rowAttr | (x == xstart ? 1u : x == xend-1 ? 2u : 0u);
            }
        }
        // Both vertical edges are stationary. Full, clipped, and skipped
        // rows all address this tile by screen Y throughout the raster pass.
        return;
    }
#endif
    const auto* top = polygon->Vertices[rp->CurVL]->TexCoords;
    const auto* bottom = polygon->Vertices[rp->NextVL]->TexCoords;
    const s32 sl = rp->SlopeL.Interp.Interpolate(top[0], bottom[0]);
    const s32 tl = rp->SlopeL.Interp.Interpolate(top[1], bottom[1]);
    const s32 stepS = rp->RectangleStepS, stepT = rp->RectangleStepT;
    // Both vertical edges start and end at the same respective depths.
    // The native edge interpolator supplies the common Z for this row.
    const s32 topDepth = polygon->FinalZ[rp->CurVL];
    const s32 bottomDepth = polygon->FinalZ[rp->NextVL];
    const s32 depth = topDepth == bottomDepth ? topDepth :
        rp->SlopeL.Interp.InterpolateZ(topDepth, bottomDepth);
    const u32 polyattr = rp->PolyAttr;
    const u32 rowAddress = FirstPixelOffset + y * ScanlineWidth;
    const bool antialias = EffectiveDispCnt & (1 << 4);
    const bool writeTranslucentDepth = polygon->Attr & (1 << 11);
    const u32 yedge = y == polygon->YTop ? 4 : y == polygon->YBottom - 1 ? 8 : 0;
    s32 x = std::max(xstart, clipStartX);
    const s32 end = std::min(xend, clipEndX);

#if defined(__ARM_NEON)
    const s32 tileWidth = xend - xstart;
    const bool eightPixelTile = tileWidth == 8 && GPU3D.RowDepthRectanglesEnabled();
    const bool sixteenPixelTile = tileWidth == 16 && UseSpriteTiles;
    if ((eightPixelTile || sixteenPixelTile) &&
        x == xstart && end == xend && !antialias && !LowerLayerBufferSize &&
        !state.TextureWrapFlags && (state.TextureFormat == 3 || state.TextureFormat == 4) &&
        GPU3D.RenderAlphaRef < 31 && stepT == 0 && (stepS == 16 || stepS == -16))
    {
        const s32 textureX = (static_cast<s16>(sl) >> 4) - (stepS < 0 ? tileWidth - 1 : 0);
        if (textureX >= 0 && textureX + tileWidth <= state.TextureWidth)
        {
            const s32 textureY = std::clamp<s32>(static_cast<s16>(tl) >> 4, 0, state.TextureHeight - 1);
            const u32* texels = state.TexturePixels + textureY * state.TextureWidth + textureX;
            const u32 address = rowAddress + xstart;
            if (sixteenPixelTile)
            {
                DrawSixteenTilePixels<FrontFacing>(
                    texels, stepS < 0, depth, polyattr | yedge,
                    ColorBuffer + address, DepthBuffer + address, AttrBuffer + address);
            }
            else
            {
                DrawEightTilePixels<FrontFacing>(texels, stepS < 0, depth, polyattr | yedge,
                    ColorBuffer + address, DepthBuffer + address, AttrBuffer + address);
            }
            rp->XL = rp->SlopeL.Step();
            rp->XR = rp->SlopeR.Step();
            return;
        }
    }
#endif
    // This is the same full-coverage boundary rule as the rectangle fallback,
    // including the lower layer and translucent polygon-ID/depth semantics.
    const auto edgePixel = [&](s32 pixelX, u32 edge)
    {
        u32 address = rowAddress + pixelX;
        if (!NDS4MiSTerSelectIntegralDepthPixel<FrontFacing>(
                DepthBuffer, AttrBuffer, LowerLayerBufferSize, depth, address))
            return;
        const u32 dstattr = AttrBuffer[address];
        const s16 s = static_cast<s16>(sl + (pixelX - xstart) * stepS);
        const s16 t = static_cast<s16>(tl + (pixelX - xstart) * stepT);
        const u32 color = LookupCachedTexel(state, s, t) & 0xff3f3f3fu;
        const u32 alpha = color >> 24;
        if (alpha <= GPU3D.RenderAlphaRef) return;
        if (alpha == 31)
        {
            u32 attr = polyattr | edge;
            if (antialias)
            {
                attr |= 31 << 8;
                if (address < LowerLayerBufferSize)
                {
                    ColorBuffer[address + BufferSize] = ColorBuffer[address];
                    DepthBuffer[address + BufferSize] = DepthBuffer[address];
                    AttrBuffer[address + BufferSize] = AttrBuffer[address];
                }
            }
            DepthBuffer[address] = depth;
            ColorBuffer[address] = color;
            AttrBuffer[address] = attr;
        }
        else
        {
            const s32 z = writeTranslucentDepth ? depth : -1;
            PlotTranslucentPixel(address, color, z, polyattr, false);
            if ((dstattr & 0xF) && address < LowerLayerBufferSize)
                PlotTranslucentPixel(address + BufferSize, color, z, polyattr, false);
        }
    };

    bool emptyRow = false;
    if (stepT == 0)
    {
        const u32 row = NDS4MiSTerCachedTextureIndex(
            0, static_cast<s16>(tl), state.TextureWidth, state.TextureHeight,
            state.TextureWidthMask, state.TextureHeightMask,
            state.TextureWrapFlags, state.TextureWidthShift) >> state.TextureWidthShift;
        emptyRow = state.TexturePixels[state.TextureWidth * state.TextureHeight + row] <=
            GPU3D.RenderAlphaRef;
    }
    if (!emptyRow)
    {
        if (x < std::min(xstart + 1, end)) edgePixel(x++, yedge | 1);
        const s32 insideEnd = std::min(xend - 1, end);
        if (yedge)
            for (; x < insideEnd; ++x) edgePixel(x, yedge);
        else if (x < insideEnd)
        {
            const s32 s = sl + (x - xstart) * stepS;
            const s32 t = tl + (x - xstart) * stepT;
            switch (state.TextureWrapFlags)
            {
            case 0:
                RenderCachedModulateIntegralTextureSpan<0, FrontFacing>(
                    rp, y, x, insideEnd, s, t, stepS, stepT, depth);
                break;
            case 3:
                RenderCachedModulateIntegralTextureSpan<3, FrontFacing>(
                    rp, y, x, insideEnd, s, t, stepS, stepT, depth);
                break;
            default:
                RenderCachedModulateIntegralTextureSpan<0xFF, FrontFacing>(
                    rp, y, x, insideEnd, s, t, stepS, stepT, depth);
                break;
            }
            x = insideEnd;
        }
        for (; x < end; ++x) edgePixel(x, yedge | 2);
    }
    rp->XL = rp->SlopeL.Step();
    rp->XR = rp->SlopeR.Step();
}

// Only selected for verified linear textured or gray translucent rectangles.
// The three pixel loops below retain the generic edge/layer/blending rules.
// Keep the fallback's compiled body separate: a shared templated body passed
// output tests but regressed NSMB by about 5% on the stock Cortex-A9.
// Changes to these loops require the cross-build full-buffer oracle and the
// live-scene/other-game controls; a synthetic visible-only check is insufficient.
// Scaled axis-aligned sprites repeat the same horizontal sampling on every
// row. Precompute only the native X indices, once per polygon and frame.
// Vertical sampling and both boundary scanlines retain the original code.
void SoftRenderer3D::PrepareRectangleTextureX(RendererPolygon* rp)
{
    auto& state = rp->PixelState;
    const auto* polygon = rp->PolyData;
    if (!state.FlatRectangle || rp->TintedTileRow || state.PreparedRectangle || state.GrayRectangle || rp->TileFirstRow ||
        polygon->YBottom - polygon->YTop < 16 || rp->XR - rp->XL <= 1 ||
        RectangleTextureXCount == MaxRectangleTextureXRows)
        return;
    const auto* tl = polygon->Vertices[rp->CurVL]->TexCoords;
    const auto* bl = polygon->Vertices[rp->NextVL]->TexCoords;
    const auto* tr = polygon->Vertices[rp->CurVR]->TexCoords;
    const auto* br = polygon->Vertices[rp->NextVR]->TexCoords;
    // No shear/rotation: S is invariant vertically and T horizontally.
    if (tl[0] != bl[0] || tr[0] != br[0] || tl[1] != tr[1] || bl[1] != br[1])
        return;
    const s32 first = std::max<s32>(0, rp->XL);
    const s32 end = std::min<s32>(256, rp->XR);
    if (first >= end) return;
    auto& indices = RectangleTextureXRows[RectangleTextureXCount++];
    NDS4MiSTerGraySpan coordinate(tl[0], tr[0], rp->XR - rp->XL, first - rp->XL);
    for (s32 x = first; x < end; ++x, coordinate.Advance())
        indices[x] = NDS4MiSTerCachedTextureIndex(
            static_cast<s16>(coordinate.Get()), 0,
            state.TextureWidth, state.TextureHeight,
            state.TextureWidthMask, state.TextureHeightMask,
            state.TextureWrapFlags, state.TextureWidthShift) & state.TextureWidthMask;
    state.RectangleTextureX = indices.data();
}

template<bool FrontFacing>
[[gnu::hot, gnu::noinline]] void
SoftRenderer3D::RenderRectangleTextureXSpan(
    RendererPolygon* rp, s32 y, s32 firstX, s32 endX, s16 textureT)
{
    const auto& state = rp->PixelState;
    const u32 row = NDS4MiSTerCachedTextureIndex(0, textureT,
        state.TextureWidth, state.TextureHeight,
        state.TextureWidthMask, state.TextureHeightMask,
        state.TextureWrapFlags, state.TextureWidthShift) >> state.TextureWidthShift;
    const u32 alphaRef = GPU3D.RenderAlphaRef;
    if (state.TexturePixels[state.TextureWidth * state.TextureHeight + row] <= alphaRef)
        return;
    const u32* texels = state.TexturePixels + (row << state.TextureWidthShift);
    const u16* indices = state.RectangleTextureX;
    const u32 rowAddress = FirstPixelOffset + y * ScanlineWidth;
    const u32 polyattr = rp->PolyAttr;
    const s32 depth = rp->PolyData->FinalZ[0];
    const bool writeTranslucentDepth = rp->PolyData->Attr & (1u << 11);
    for (s32 x = firstX; x < endX; ++x)
    {
        u32 pixeladdr = rowAddress + x;
        s32 z = depth;
        if (!NDS4MiSTerSelectIntegralDepthPixel<FrontFacing>(
                DepthBuffer, AttrBuffer, LowerLayerBufferSize, z, pixeladdr))
            continue;
        u32 color;
        if (!NDS4MiSTerNeutralOpaqueCachedPixel(texels[indices[x]], alphaRef, color))
            continue;
        if ((color >> 24) == 31)
        {
            DepthBuffer[pixeladdr] = z;
            ColorBuffer[pixeladdr] = color;
            AttrBuffer[pixeladdr] = polyattr;
        }
        else
        {
            if (!writeTranslucentDepth) z = -1;
            PlotTranslucentPixel(pixeladdr, color, z, polyattr, 0);
            if (NDS4MiSTerCachedPixelHasLowerLayer(
                    AttrBuffer, LowerLayerBufferSize, pixeladdr))
                PlotTranslucentPixel(pixeladdr + BufferSize, color, z, polyattr, 0);
        }
    }
}

#if defined(__ARM_NEON)
template<bool FrontFacing, bool PreparedColors = false, typename Plot>
static inline void DrawTranslucentSpriteSpan(const u32* texels, int width, bool reverse,
    u32 tint, u32 alpha, s32 z, bool writeDepth, u32 polygonAttr, int left, int end,
    u32 address, u32 layerSize, u32 lowerSize, const u32* depths, const u32* attrs,
    const Plot& plot)
{
    const auto passes = [&](u32 pixel) {
        if constexpr (FrontFacing) return DepthTest_LessThan_FrontFacing(depths[pixel], z, attrs[pixel]);
        else return DepthTest_LessThan(depths[pixel], z, attrs[pixel]);
    };
    const u32 plotDepth = writeDepth ? u32(z) : ~0u;
    for (int group = left & ~7; group < end; group += 8)
    {
        const int begin = std::max(left, group), stop = std::min(end, group + 8);
#if __BYTE_ORDER__ == __ORDER_LITTLE_ENDIAN__
        if (!lowerSize && begin == group && stop == group + 8)
        {
            const u32 firstPixel = address + group - left;
            const u32* source = texels + (reverse ? width - group - 8 : group);
            const auto laneMask = [&](int offset)
            {
                uint32x4_t tex = vld1q_u32(source + (reverse ? 4 - offset : offset));
                if (reverse)
                {
                    tex = vrev64q_u32(tex);
                    tex = vcombine_u32(vget_high_u32(tex), vget_low_u32(tex));
                }
                const int32x4_t oldDepth = vreinterpretq_s32_u32(vld1q_u32(depths + firstPixel + offset));
                const uint32x4_t oldAttr = vld1q_u32(attrs + firstPixel + offset);
                uint32x4_t accepted = vcgtq_s32(oldDepth, vdupq_n_s32(z));
                if constexpr (FrontFacing)
                {
                    const uint32x4_t tie = vceqq_u32(vandq_u32(oldAttr, vdupq_n_u32(0x00400010u)),
                                                     vdupq_n_u32(16));
                    accepted = vorrq_u32(accepted, vandq_u32(tie, vceqq_s32(oldDepth, vdupq_n_s32(z))));
                }
                const uint32x4_t sameID = vceqq_u32(vandq_u32(oldAttr, vdupq_n_u32(0x007f0000u)),
                    vdupq_n_u32(((polygonAttr >> 24) | 64u) << 16));
                const uint32x4_t hasAlpha = vcgtq_u32(tex, vdupq_n_u32(0x00ffffffu));
                return vmovn_u32(vandq_u32(vbicq_u32(accepted, sameID), hasAlpha));
            };
            // After narrowing, one byte corresponds to one pixel in screen order.
            // Consume only nonempty bytes. Palette modulation can follow all tests.
            const uint8x8_t lanes = vmovn_u16(vcombine_u16(laneMask(0), laneMask(4)));
            u64 visible = vget_lane_u64(vreinterpret_u64_u8(lanes), 0);
            while (visible)
            {
                const unsigned lane = __builtin_ctzll(visible) / 8;
                visible &= ~(0xffull << (lane * 8));
                const u32 tex = source[reverse ? 7 - lane : lane];
                const u32 rgb = (PreparedColors ? tex : NDS4MiSTerModulateCachedOpaquePixel(tex, tint)) & 0x00ffffffu;
                plot(firstPixel + lane, rgb | (alpha << 24), plotDepth, polygonAttr);
            }
            continue;
        }
#endif
        // A clipped sprite may end partway through this group at the atlas boundary.
        if (group + 8 <= width)
        {
            const u32* block = texels + (reverse ? width - group - 8 : group);
            const uint32x4_t any = vorrq_u32(vld1q_u32(block), vld1q_u32(block + 4));
            const uint32x2_t pairs = vorr_u32(vget_low_u32(any), vget_high_u32(any));
            if (!(vget_lane_u64(vreinterpret_u64_u32(pairs), 0) & 0xff000000ff000000ull)) continue;
        }

        for (int x = begin; x < stop; ++x)
        {
            const u32 texel = texels[reverse ? width - 1 - x : x];
            if (!(texel >> 24)) continue;
            u32 pixel = address + (x - left);
            if (!passes(pixel))
            {
                if (pixel >= lowerSize || !(attrs[pixel] & 15)) continue;
                pixel += layerSize;
                if (!passes(pixel)) continue;
            }
            const bool blendLower = pixel < lowerSize && (attrs[pixel] & 15);
            const u32 rgb = (PreparedColors ? texel : NDS4MiSTerModulateCachedOpaquePixel(texel, tint)) & 0x00ffffffu;
            const u32 color = rgb | (alpha << 24);
            plot(pixel, color, plotDepth, polygonAttr);
            if (blendLower) plot(pixel + layerSize, color, plotDepth, polygonAttr);
        }
    }
}
#endif
template<bool FrontFacing>
void SoftRenderer3D::RenderFlatRectangleScanline(
    RendererPolygon* rp, s32 y, bool& prevIsShadowMask,
    u8* stencilBuffer, s32 clipStartX, s32 clipEndX,
    u16* finalPassMinX, u16* finalPassMaxX)
{
#if defined(__ARM_NEON)
    if (rp->TintedTileRow)
    {
        const auto* polygon = rp->PolyData;
        const s32 dy = y - polygon->YTop;
        const u32* texels = rp->TintedTileRow + dy * rp->TileRowStride;
        const auto* rgb = polygon->Vertices[0]->FinalColor;
        const u32 tint = (u32(rgb[0]) >> 3) | ((u32(rgb[1]) >> 3) << 8) | ((u32(rgb[2]) >> 3) << 16);
        const s32 z = polygon->FinalZ[0];
        const u32 yedge = !dy ? 4u : y == polygon->YBottom - 1 ? 8u : 0u;
        const u32 rowAttr = rp->PolyAttr | yedge;
        const u32 row = FirstPixelOffset + y * ScanlineWidth;
        prevIsShadowMask = false;
        const s32 first = std::max<s32>(rp->XL, 0), end = std::min<s32>(rp->XR, 256);
        if (first < end)
        {
            finalPassMinX[y] = std::min<u16>(finalPassMinX[y], first);
            finalPassMaxX[y] = std::max<u16>(finalPassMaxX[y], end);
        }
        // UploadTexture stores the largest alpha on each decoded source row.
        // The validated texture coordinates already guarantee an in-bounds row.
        if (rp->TileFirstAlphaRow && !rp->TileFirstAlphaRow[rp->TileRowStride > 0 ? dy : -dy])
            return;
        if (rp->PixelState.PolyAlpha < 31)
        {
            const int left = std::max(rp->XL, clipStartX), right = std::min(rp->XR, clipEndX);
            if (left < right && rp->PixelState.PolyAlpha > GPU3D.RenderAlphaRef)
            {
                const auto plot = [this](u32 address, u32 color, u32 depth, u32 attr)
                {
                    PlotTranslucentPixel(address, color, depth, attr, 0);
                };
                if (rp->PixelState.TileColorsPrepared)
                    DrawTranslucentSpriteSpan<FrontFacing, true>(texels, rp->XR - rp->XL, false, tint, rp->PixelState.PolyAlpha,
                    z, polygon->Attr & (1u << 11), rp->PolyAttr, left - rp->XL, right - rp->XL,
                    row + left, BufferSize, LowerLayerBufferSize, DepthBuffer, AttrBuffer, plot);
                else
                    DrawTranslucentSpriteSpan<FrontFacing>(texels, rp->XR - rp->XL, false, tint, rp->PixelState.PolyAlpha,
                    z, polygon->Attr & (1u << 11), rp->PolyAttr, left - rp->XL, right - rp->XL,
                    row + left, BufferSize, LowerLayerBufferSize, DepthBuffer, AttrBuffer, plot);
            }
        }
        else if (rp->XR - rp->XL == 16 && !LowerLayerBufferSize && !(EffectiveDispCnt & 16) && rp->XL >= clipStartX && rp->XR <= clipEndX)
        {
            const u32 address = row + rp->XL;
            if (rp->PixelState.TileColorsPrepared)
                DrawSixteenTilePixels<FrontFacing>(texels, false, z, rowAttr,
                ColorBuffer + address, DepthBuffer + address, AttrBuffer + address, tint);
            else
                DrawSixteenTilePixels<FrontFacing, true>(texels, false, z, rowAttr,
                ColorBuffer + address, DepthBuffer + address, AttrBuffer + address, tint);
        }
        else
        {
            for (s32 x = std::max(rp->XL, clipStartX); x < std::min(rp->XR, clipEndX); ++x)
            {
                const u32 texel = texels[x - rp->XL];
                u32 address = row + x;
                if (!(texel >> 24) || !NDS4MiSTerSelectIntegralDepthPixel<FrontFacing>(
                        DepthBuffer, AttrBuffer, LowerLayerBufferSize, z, address)) continue;
                const u32 edge = yedge | (x == rp->XL ? 1u : x == rp->XR - 1 ? 2u : 0u);
                u32 attr = rp->PolyAttr | edge;
                if (edge && (EffectiveDispCnt & 16))
                {
                    attr |= 31u << 8;
                    if (address < LowerLayerBufferSize)
                    {
                        ColorBuffer[address + BufferSize] = ColorBuffer[address];
                        DepthBuffer[address + BufferSize] = DepthBuffer[address];
                        AttrBuffer[address + BufferSize] = AttrBuffer[address];
                    }
                }
                ColorBuffer[address] = rp->PixelState.TileColorsPrepared ? texel : NDS4MiSTerModulateCachedOpaquePixel(texel, tint);
                DepthBuffer[address] = z;
                AttrBuffer[address] = attr;
            }
        }
        return;
    }
#endif
    if (rp->PixelState.GrayRectangle)
    {
        RenderGrayRectangleScanline<FrontFacing>(rp, y, prevIsShadowMask,
            clipStartX, clipEndX, finalPassMinX, finalPassMaxX);
        return;
    }
    if (rp->PixelState.PreparedRectangle)
    {
        RenderPreparedRectangleScanline<FrontFacing>(
            rp, y, prevIsShadowMask, clipStartX, clipEndX,
            finalPassMinX, finalPassMaxX);
        return;
    }
#if defined(__ARM_NEON)
    if (rp->TileFirstRow)
    {
        // Prepared opaque tiles already dispatched. This paletted quad maps a
        // contiguous source row to the screen with a proved unit texture step.
        prevIsShadowMask = false;
        const auto* sprite = rp->PolyData;
        const s32 first = std::max<s32>(rp->XL, 0), end = std::min<s32>(rp->XR, 256);
        if (first < end)
        {
            finalPassMinX[y] = std::min<u16>(finalPassMinX[y], first);
            finalPassMaxX[y] = std::max<u16>(finalPassMaxX[y], end);
        }
        const s32 left = std::max(rp->XL, clipStartX), right = std::min(rp->XR, clipEndX);
        if (left < right && rp->PixelState.PolyAlpha > GPU3D.RenderAlphaRef)
        {
            const u32 dy = y - sprite->YTop;
            const auto* c = sprite->Vertices[0]->FinalColor;
            const u32 tint = (u32(c[0]) >> 3) | ((u32(c[1]) >> 3) << 8) | ((u32(c[2]) >> 3) << 16);
            const auto plot = [this](u32 address, u32 color, u32 depth, u32 attr)
            {
                PlotTranslucentPixel(address, color, depth, attr, 0);
            };
            DrawTranslucentSpriteSpan<FrontFacing>(rp->TileFirstRow + s32(dy) * rp->TileRowStride,
                rp->XR - rp->XL, rp->RectangleStepS < 0, tint, rp->PixelState.PolyAlpha,
                sprite->FinalZ[0], sprite->Attr & (1u << 11), rp->PolyAttr,
                left - rp->XL, right - rp->XL, FirstPixelOffset + y * ScanlineWidth + left,
                BufferSize, LowerLayerBufferSize, DepthBuffer, AttrBuffer, plot);
        }
        return;
    }
#endif
    Polygon* polygon = rp->PolyData;
    const u32 polyattr = rp->PolyAttr;
    constexpr u32 polyalpha = 31;
    constexpr bool wireframe = false;
    const auto fnDepthTest = FrontFacing ? DepthTest_LessThan_FrontFacing : DepthTest_LessThan;
    prevIsShadowMask = false;
    const s32 xstart = rp->XL, xend = rp->XR - 1;
    constexpr bool l_filledge = true, r_filledge = true;
    constexpr s32 l_edgelen = 1, r_edgelen = 1;
    constexpr s32 l_edgecov = 31, r_edgecov = 31;
    const auto* vlcur = polygon->Vertices[rp->CurVL];
    const auto* vlnext = polygon->Vertices[rp->NextVL];
    const auto* vrcur = polygon->Vertices[rp->CurVR];
    const auto* vrnext = polygon->Vertices[rp->NextVR];
    const auto* interp_start = &rp->SlopeL.Interp;
    const auto* interp_end = &rp->SlopeR.Interp;
    const s32 wl = polygon->FinalW[0], wr = wl;
    const s32 zl = polygon->FinalZ[0], zr = zl;
    const s32 rl = vlcur->FinalColor[0], rr = rl;
    const s32 gl = vlcur->FinalColor[1], gr = gl;
    const s32 bl = vlcur->FinalColor[2], br = bl;
    const s32 sl = interp_start->Interpolate(vlcur->TexCoords[0], vlnext->TexCoords[0]);
    const s32 tl = interp_start->Interpolate(vlcur->TexCoords[1], vlnext->TexCoords[1]);
    const s32 sr = interp_end->Interpolate(vrcur->TexCoords[0], vrnext->TexCoords[0]);
    const s32 tr = interp_end->Interpolate(vrcur->TexCoords[1], vrnext->TexCoords[1]);

    // in wireframe mode, there are special rules for equal Z (TODO)

    int yedge = 0;
    if (y == polygon->YTop)           yedge = 0x4;
    else if (y == polygon->YBottom-1) yedge = 0x8;
    int edge;

    s32 x = xstart;
    Interpolator<0> interpX(xstart, xend+1, wl, wr, polygon->WBuffer);
    Interpolator<0>::SpanDepthInterpolator spanDepth(interpX, zl, zr);
    Interpolator<0>::SpanInterpolator spanAttributes(
        interpX, rl, rr, gl, gr, bl, br, sl, sr, tl, tr);
    // Equal RGB endpoints make color invariant across this entire row,
    // including antialiased edges and the generic/shadow pixel paths. The
    // cached interior already skips these three interpolators; keep the
    // same exact optimization when returning to either edge. RGB recurrence
    // state stays at its constant base, so skipped/depth-rejected pixels and
    // transitions between generic and cached spans need no resynchronizing.
    constexpr bool constantSpanColor = true;
    s32 spanValues[5] = {rl, gl, bl, 0, 0};
    const auto interpolateSpanValues = [&]()
    {
        if (constantSpanColor)
            spanAttributes.Interpolate<3>(spanValues);
        else
            spanAttributes.Interpolate(spanValues);
    };
    const s32 constantDepth = polygon->FinalZ[0];
    constexpr bool constantLinearDepth = true;
    const auto interpolateSpanDepth = [&](s32 pixelX) -> s32
    {
        // Linear attributes and equal depth endpoints never consume the
        // perspective factor, even on antialiased/shadow edge pixels.
        // Invalidate it exactly as the cached interior does, so the next
        // consumer that needs it takes the normal exact resync path.
        if (constantLinearDepth)
        {
            interpX.SetLinearX(pixelX);
            return constantDepth;
        }
        interpX.SetX(pixelX);
        return spanDepth.Interpolate();
    };
    const auto renderSpanPixel = [this, rp](u32, u32, u32, s16 s, s16 t)
        __attribute__((always_inline)) -> u32
    {
        return LookupCachedTexel(rp->PixelState, s, t) & 0xff3f3f3fu;
    };
    const bool cachedModulateInterior = FrontFacing && yedge == 0;

    const s32 visibleStart = std::max<s32>(xstart, 0);
    const s32 visibleEnd = std::min<s32>(xend + 1, 256);
    if (visibleStart < visibleEnd)
    {
        finalPassMinX[y] = std::min<u16>(
            finalPassMinX[y], static_cast<u16>(visibleStart));
        finalPassMaxX[y] = std::max<u16>(
            finalPassMaxX[y], static_cast<u16>(visibleEnd));
    }

    if (x < clipStartX) x = clipStartX;
    s32 xlimit;

    s32 xcov = 0;

    // part 1: left edge
    edge = yedge | 0x1;
    xlimit = xstart+l_edgelen;
    if (xlimit > xend+1) xlimit = xend+1;
    if (xlimit < clipStartX) xlimit = clipStartX;
    if (xlimit > clipEndX) xlimit = clipEndX;
    if (l_edgecov & (1<<31))
    {
        xcov = (l_edgecov >> 12) & 0x3FF;
        if (xcov == 0x3FF) xcov = 0;
    }

    if (!l_filledge) x = xlimit;
    else
    for (; x < xlimit; x++)
    {
        u32 pixeladdr = FirstPixelOffset + (y*ScanlineWidth) + x;
        u32 dstattr = AttrBuffer[pixeladdr];

        // check stencil buffer for shadows
        if (false)
        {
            u8 stencil = stencilBuffer[256*(y&0x1) + x];
#if NDS4MISTER_NATIVE_SHADOW_SINGLE_LAYER
            // Backing-only stencil coverage cannot affect the visible layer.
            if (!LowerLayerBufferSize) stencil &= 1u;
#endif
            if (!stencil)
                continue;
            if (!(stencil & 0x1))
                pixeladdr += BufferSize;
            if (!(stencil & 0x2))
                dstattr &= ~0xF; // quick way to prevent drawing the shadow under antialiased edges
        }

        s32 z = interpolateSpanDepth(x);

        // if depth test against the topmost pixel fails, test
        // against the pixel underneath
        if (!RunDepthTest(fnDepthTest, DepthBuffer[pixeladdr], z, dstattr))
        {
            if (!(dstattr & 0xF) || pixeladdr >= LowerLayerBufferSize) continue;

            pixeladdr += BufferSize;
            dstattr = AttrBuffer[pixeladdr];
            if (!RunDepthTest(fnDepthTest, DepthBuffer[pixeladdr], z, dstattr))
                continue;
        }

        interpolateSpanValues();
        const u32 vr = spanValues[0];
        const u32 vg = spanValues[1];
        const u32 vb = spanValues[2];
        const s16 s = spanValues[3];
        const s16 t = spanValues[4];

        u32 color = renderSpanPixel(vr, vg, vb, s, t);
        u8 alpha = color >> 24;

        // alpha test
        if (alpha <= GPU3D.RenderAlphaRef) continue;

        if (alpha == 31)
        {
            u32 attr = polyattr | edge;

            if (EffectiveDispCnt & (1<<4))
            {
                // anti-aliasing: all edges are rendered

                // calculate coverage
                s32 cov = l_edgecov;
                if (cov & (1<<31))
                {
                    cov = xcov >> 5;
                    if (cov > 31) cov = 31;
                    xcov += (l_edgecov & 0x3FF);
                }
                attr |= (cov << 8);

                // push old pixel down if needed
                if (pixeladdr < LowerLayerBufferSize)
                {
                    ColorBuffer[pixeladdr+BufferSize] = ColorBuffer[pixeladdr];
                    DepthBuffer[pixeladdr+BufferSize] = DepthBuffer[pixeladdr];
                    AttrBuffer[pixeladdr+BufferSize] = AttrBuffer[pixeladdr];
                }
            }

            DepthBuffer[pixeladdr] = z;
            ColorBuffer[pixeladdr] = color;
            AttrBuffer[pixeladdr] = attr;
        }
        else
        {
            if (!(polygon->Attr & (1<<11))) z = -1;
            PlotTranslucentPixel(pixeladdr, color, z, polyattr, false);

            // blend with bottom pixel too, if needed
            if ((dstattr & 0xF) && (pixeladdr < LowerLayerBufferSize))
                PlotTranslucentPixel(pixeladdr+BufferSize, color, z, polyattr, false);
        }
    }

    // part 2: polygon inside
    edge = yedge;
    xlimit = xend-r_edgelen+1;
    if (xlimit > xend+1) xlimit = xend+1;
    if (xlimit < clipStartX) xlimit = clipStartX;
    if (xlimit > clipEndX) xlimit = clipEndX;

    if (wireframe && !edge) x = std::max(x, xlimit);
    else if (yedge == 0 && rp->PixelState.RectangleTextureX)
    {
        RenderRectangleTextureXSpan<FrontFacing>(rp, y, x, xlimit, static_cast<s16>(tl));
        x = xlimit;
    }
    else if (cachedModulateInterior)
    {
        RenderCachedModulateInteriorSpan(
            rp, y, x, xlimit, interpX, spanDepth,
            spanAttributes);
        x = xlimit;
    }
    else if (!FrontFacing && yedge == 0 &&
        TryRenderBackfaceRectangleInterior(rp, y, x, xlimit, spanAttributes))
    {
        x = xlimit;
    }
    else
    for (; x < xlimit; x++)
    {
        u32 pixeladdr = FirstPixelOffset + (y*ScanlineWidth) + x;
        u32 dstattr = AttrBuffer[pixeladdr];

        // check stencil buffer for shadows
        if (false)
        {
            u8 stencil = stencilBuffer[256*(y&0x1) + x];
#if NDS4MISTER_NATIVE_SHADOW_SINGLE_LAYER
            // Backing-only stencil coverage cannot affect the visible layer.
            if (!LowerLayerBufferSize) stencil &= 1u;
#endif
            if (!stencil)
                continue;
            if (!(stencil & 0x1))
                pixeladdr += BufferSize;
            if (!(stencil & 0x2))
                dstattr &= ~0xF; // quick way to prevent drawing the shadow under antialiased edges
        }

        s32 z = interpolateSpanDepth(x);

        // if depth test against the topmost pixel fails, test
        // against the pixel underneath
        if (!RunDepthTest(fnDepthTest, DepthBuffer[pixeladdr], z, dstattr))
        {
            if (!(dstattr & 0xF) || pixeladdr >= LowerLayerBufferSize) continue;

            pixeladdr += BufferSize;
            dstattr = AttrBuffer[pixeladdr];
            if (!RunDepthTest(fnDepthTest, DepthBuffer[pixeladdr], z, dstattr))
                continue;
        }

        interpolateSpanValues();
        const u32 vr = spanValues[0];
        const u32 vg = spanValues[1];
        const u32 vb = spanValues[2];
        const s16 s = spanValues[3];
        const s16 t = spanValues[4];

        u32 color = renderSpanPixel(vr, vg, vb, s, t);
        u8 alpha = color >> 24;

        // alpha test
        if (alpha <= GPU3D.RenderAlphaRef) continue;

        if (alpha == 31)
        {
            u32 attr = polyattr | edge;

            if ((EffectiveDispCnt & (1<<4)) && (attr & 0xF))
            {
                // anti-aliasing: all edges are rendered

                // set coverage to avoid black lines from anti-aliasing
                attr |= (0x1F << 8);

                // push old pixel down if needed
                if (pixeladdr < LowerLayerBufferSize)
                {
                    ColorBuffer[pixeladdr+BufferSize] = ColorBuffer[pixeladdr];
                    DepthBuffer[pixeladdr+BufferSize] = DepthBuffer[pixeladdr];
                    AttrBuffer[pixeladdr+BufferSize] = AttrBuffer[pixeladdr];
                }
            }

            DepthBuffer[pixeladdr] = z;
            ColorBuffer[pixeladdr] = color;
            AttrBuffer[pixeladdr] = attr;
        }
        else
        {
            if (!(polygon->Attr & (1<<11))) z = -1;
            PlotTranslucentPixel(pixeladdr, color, z, polyattr, false);

            // blend with bottom pixel too, if needed
            if ((dstattr & 0xF) && (pixeladdr < LowerLayerBufferSize))
                PlotTranslucentPixel(pixeladdr+BufferSize, color, z, polyattr, false);
        }
    }

    // part 3: right edge
    edge = yedge | 0x2;
    xlimit = xend+1;
    if (xlimit < clipStartX) xlimit = clipStartX;
    if (xlimit > clipEndX) xlimit = clipEndX;
    if (r_edgecov & (1<<31))
    {
        xcov = (r_edgecov >> 12) & 0x3FF;
        if (xcov == 0x3FF) xcov = 0;
    }

    if (r_filledge)
    for (; x < xlimit; x++)
    {
        u32 pixeladdr = FirstPixelOffset + (y*ScanlineWidth) + x;
        u32 dstattr = AttrBuffer[pixeladdr];

        // check stencil buffer for shadows
        if (false)
        {
            u8 stencil = stencilBuffer[256*(y&0x1) + x];
#if NDS4MISTER_NATIVE_SHADOW_SINGLE_LAYER
            // Backing-only stencil coverage cannot affect the visible layer.
            if (!LowerLayerBufferSize) stencil &= 1u;
#endif
            if (!stencil)
                continue;
            if (!(stencil & 0x1))
                pixeladdr += BufferSize;
            if (!(stencil & 0x2))
                dstattr &= ~0xF; // quick way to prevent drawing the shadow under antialiased edges
        }

        s32 z = interpolateSpanDepth(x);

        // if depth test against the topmost pixel fails, test
        // against the pixel underneath
        if (!RunDepthTest(fnDepthTest, DepthBuffer[pixeladdr], z, dstattr))
        {
            if (!(dstattr & 0xF) || pixeladdr >= LowerLayerBufferSize) continue;

            pixeladdr += BufferSize;
            dstattr = AttrBuffer[pixeladdr];
            if (!RunDepthTest(fnDepthTest, DepthBuffer[pixeladdr], z, dstattr))
                continue;
        }

        interpolateSpanValues();
        const u32 vr = spanValues[0];
        const u32 vg = spanValues[1];
        const u32 vb = spanValues[2];
        const s16 s = spanValues[3];
        const s16 t = spanValues[4];

        u32 color = renderSpanPixel(vr, vg, vb, s, t);
        u8 alpha = color >> 24;

        // alpha test
        if (alpha <= GPU3D.RenderAlphaRef) continue;

        if (alpha == 31)
        {
            u32 attr = polyattr | edge;

            if (EffectiveDispCnt & (1<<4))
            {
                // anti-aliasing: all edges are rendered

                // calculate coverage
                s32 cov = r_edgecov;
                if (cov & (1<<31))
                {
                    cov = 0x1F - (xcov >> 5);
                    if (cov < 0) cov = 0;
                    xcov += (r_edgecov & 0x3FF);
                }
                attr |= (cov << 8);

                // push old pixel down if needed
                if (pixeladdr < LowerLayerBufferSize)
                {
                    ColorBuffer[pixeladdr+BufferSize] = ColorBuffer[pixeladdr];
                    DepthBuffer[pixeladdr+BufferSize] = DepthBuffer[pixeladdr];
                    AttrBuffer[pixeladdr+BufferSize] = AttrBuffer[pixeladdr];
                }
            }

            DepthBuffer[pixeladdr] = z;
            ColorBuffer[pixeladdr] = color;
            AttrBuffer[pixeladdr] = attr;
        }
        else
        {
            if (!(polygon->Attr & (1<<11))) z = -1;
            PlotTranslucentPixel(pixeladdr, color, z, polyattr, false);

            // blend with bottom pixel too, if needed
            if ((dstattr & 0xF) && (pixeladdr < LowerLayerBufferSize))
                PlotTranslucentPixel(pixeladdr+BufferSize, color, z, polyattr, false);
        }
    }

    rp->XL = rp->SlopeL.Step();
    rp->XR = rp->SlopeR.Step();
}

u32 SoftRenderer3D::BuildScanlinePolygonLists(int npolys, bool omitCoveredTiles)
{
    u16 startCounts[VisibleScanlines] = {};
    u16 endCounts[VisibleScanlines] = {};
    u32 polygonScanlines = 0;
    SoftwareScheduleCulled = false;
    struct OpaqueRect { s32 left, right, top, end, depth; };
    std::array<OpaqueRect, 8> earlier;
    unsigned used = 0, replace = 0;
    // A fully opaque prepared rectangle establishes an upper bound on depth at
    // every covered pixel, including pixels that already held a nearer surface.
    const auto occluded = [&](const RendererPolygon& rp) {
        const auto& ps = rp.PixelState;
        const auto& poly = *rp.PolyData;
        if (ps.PolyAlpha != 31 || ps.Wireframe || poly.IsShadow || poly.IsShadowMask ||
            (poly.Attr & (1u << 14)) || (ps.TextureFormat != 3 && ps.TextureFormat != 4))
        {
            used = replace = 0;
            return false;
        }
        if ((!rp.TintedTileRow && !rp.TileFirstRow) || !ps.FlatRectangle ||
            rp.XL < 0 || rp.XR > 256 || rp.XL >= rp.XR ||
            poly.YTop < 0 || poly.YBottom > VisibleScanlines || poly.YBottom <= poly.YTop)
            return false;

        // These two raster paths have already proven rectangular 1:1 sampling
        // and constant depth. A front-facing target can still win at equal Z.
        const s32 depth = poly.FinalZ[0];
        if (rp.TintedTileRow)
            for (unsigned j = 0; j < used; ++j)
            {
                const auto& r = earlier[j];
                if (r.left <= rp.XL && rp.XR <= r.right && r.top <= poly.YTop && poly.YBottom <= r.end &&
                    (r.depth < depth || (r.depth == depth && rp.DepthTest == DepthTest_LessThan)))
                    return true;
            }
        if (!ps.TexturePixels[ps.TextureWidth * ps.TextureHeight + ps.TextureHeight])
            return false;
        for (unsigned j = 0; j < used; ++j)
        {
            auto& r = earlier[j];
            if (r.depth == depth && r.top == poly.YTop && r.end == poly.YBottom &&
                r.left <= rp.XR && rp.XL <= r.right)
            {
                r.left = std::min(r.left, s32(rp.XL));
                r.right = std::max(r.right, s32(rp.XR));
                return false;
            }
        }
        unsigned slot = used;
        if (used < earlier.size()) ++used;
        else { slot = replace; replace = (replace + 1) % earlier.size(); }
        earlier[slot] = {rp.XL, rp.XR, poly.YTop, poly.YBottom, depth};
        return false;
    };

    for (int i = 0; i < npolys; i++)
    {
        const Polygon* polygon = PolygonList[i].PolyData;
        int first = 0;
        int end = 0;

        if (omitCoveredTiles && occluded(PolygonList[i]))
            SoftwareScheduleCulled = true;
        else if (polygon->YBottom >= polygon->YTop)
        {
            first = std::clamp(polygon->YTop, 0, VisibleScanlines);
            end = std::clamp(polygon->YBottom, 0, VisibleScanlines);
            if (polygon->YBottom == polygon->YTop &&
                polygon->YTop >= 0 && polygon->YTop < VisibleScanlines)
                end = first + 1;
        }

        PolygonFirstScanline[i] = static_cast<u8>(first);
        PolygonEndScanline[i] = static_cast<u8>(end);
        if (first < end)
        {
            polygonScanlines += static_cast<u32>(end - first);
            startCounts[first]++;
            if (end < VisibleScanlines)
                endCounts[end]++;
        }
    }

    ScanlineStartOffsets[0] = 0;
    ScanlineEndOffsets[0] = 0;
    for (int y = 0; y < VisibleScanlines; y++)
    {
        ScanlineStartOffsets[y + 1] =
            ScanlineStartOffsets[y] + startCounts[y];
        ScanlineEndOffsets[y + 1] =
            ScanlineEndOffsets[y] + endCounts[y];
    }

    u16 startCursors[VisibleScanlines];
    u16 endCursors[VisibleScanlines];
    std::copy_n(ScanlineStartOffsets, VisibleScanlines, startCursors);
    std::copy_n(ScanlineEndOffsets, VisibleScanlines, endCursors);
    for (int i = 0; i < npolys; i++)
    {
        const int first = PolygonFirstScanline[i];
        const int end = PolygonEndScanline[i];
        if (first >= end) continue;

        ScanlineStartPolygonIndices[startCursors[first]++] =
            static_cast<u16>(i);
        if (end < VisibleScanlines)
            ScanlineEndPolygonIndices[endCursors[end]++] =
                static_cast<u16>(i);
    }

    ActivePolygonMaskWords = (npolys + 31) / 32;
    std::fill_n(ActivePolygonMask, ActivePolygonMaskWords, 0);
    return polygonScanlines;
}

void SoftRenderer3D::UpdateAlternateRows() noexcept
{
    // Publish once per frame, before waking either raster worker. Legacy
    // scanline consumers and AA retain native resolution.
    const bool nextTiny = TinyRequested && FullFrameCompletion && !(EffectiveDispCnt & (1u << 4));
    const bool nextQuarter = (QuarterRequested || nextTiny) && FullFrameCompletion &&
        !(EffectiveDispCnt & (1u << 4));
    const bool next = (AlternateRowsRequested || nextQuarter) && FullFrameCompletion &&
        !(EffectiveDispCnt & (1u << 4));
    if (next != AlternateRows || nextQuarter != Quarter || nextTiny != Tiny)
    {
        FrameIdentical = false;
        RasterTileHistoryValid = false;
    }
    if (nextTiny != Tiny) SparseClearStateValid = false;
    AlternateRows = next;
    Quarter = nextQuarter;
    Tiny = nextTiny;
}

void SoftRenderer3D::ExpandQuarterColumns()
{
    // The guest's geometry remains native. RasterX selects half-width
    // coordinates only while preparing raster edges and work estimates.
    // Expand after joining both workers, before
    // neighbor-dependent edge marking and the existing row expansion.
    const s32 scale = Tiny ? 4 : 2;
    const s32 width = 256 / scale;
    for (s32 y = 0; y < VisibleScanlines; y += RowStep())
    {
        const bool clearImage = EffectiveDispCnt & (1u << 14);
        if (!clearImage && FinalPassMinX[y] >= FinalPassMaxX[y]) continue;
        // Expansion must overwrite the original compact pixels too, or a
        // ghost of the half-width picture would remain. Starting at half
        // the dirty minimum makes the expanded destination cover both the
        // compact damage and its doubled position. Untouched source words
        // contain the same constant clear value. Bitmap clears need all X.
        const s32 first = clearImage ? 0 : (FinalPassMinX[y] / scale) & ~3;
        const s32 end = clearImage ? width : (std::min<s32>(width, FinalPassMaxX[y]) + 3) & ~3;
        const u32 row = FirstPixelOffset + y * ScanlineWidth;
        // With AA disabled only the top layer contributes to visible output.
        // Lower-layer raster scratch need not be expanded: the next frame
        // clears top attributes, and an AA edge initializes its lower pixel
        // before that pixel can contribute to visible output.
        assert(!(EffectiveDispCnt & (1u << 4)));
        for (u32* buffer : {ColorBuffer, DepthBuffer, AttrBuffer})
        {
#if defined(__arm__) && defined(__ARM_NEON)
            // Descending blocks keep overlapping source words intact.
            for (s32 x = end - 4; x >= first; x -= 4)
            {
                const uint32x4_t source = vld1q_u32(buffer + row + x);
                if (Tiny)
                {
                    vst1q_u32(buffer + row + 4*x, vdupq_n_u32(vgetq_lane_u32(source, 0)));
                    vst1q_u32(buffer + row + 4*x + 4, vdupq_n_u32(vgetq_lane_u32(source, 1)));
                    vst1q_u32(buffer + row + 4*x + 8, vdupq_n_u32(vgetq_lane_u32(source, 2)));
                    vst1q_u32(buffer + row + 4*x + 12, vdupq_n_u32(vgetq_lane_u32(source, 3)));
                }
                else
                {
                    const uint32x4x2_t doubled = vzipq_u32(source, source);
                    vst1q_u32(buffer + row + 2*x, doubled.val[0]);
                    vst1q_u32(buffer + row + 2*x + 4, doubled.val[1]);
                }
            }
#else
            for (s32 x = end - 1; x >= first; --x)
            {
                const u32 value = buffer[row + x];
                for (s32 dx = 0; dx < scale; ++dx) buffer[row + scale*x + dx] = value;
            }
#endif
        }
        // Keep every overwritten word visible to later sparse clears.
        FinalPassMinX[y] = first * scale;
        FinalPassMaxX[y] = end * scale;
    }
}

void SoftRenderer3D::SkipPolygonRow(
    RendererPolygon* rp, s32 y, bool& prevIsShadowMask)
{
    // Odd stencil storage is never consumed by a sampled even row. The
    // polygon-order carry flag does cross rows, and must still advance.
    const auto* polygon = rp->PolyData;
    prevIsShadowMask = polygon->IsShadowMask;
    if (!rp->PixelState.FlatRectangle && y >= rp->NextEdgeY)
        AdvancePolygonEdges(rp, y);
    rp->XL = rp->SlopeL.Step();
    rp->XR = rp->SlopeR.Step();
}

void SoftRenderer3D::DuplicateAlternateRows(bool attributes)
{
    // Workers have joined. Union previous damage in every skipped row so
    // sparse clears and cancellation recovery cannot leave old pixels behind.
    const s32 step = RowStep();
    const bool clearImage = EffectiveDispCnt & (1u << 14);
    for (s32 y = 0; y < VisibleScanlines; y += step)
    {
        for (s32 offset = 1; offset < step; ++offset)
        {
            const s32 first = clearImage ? 0 : std::min(FinalPassMinX[y], FinalPassMinX[y+offset]);
            const s32 end = clearImage ? 256 : std::max(FinalPassMaxX[y], FinalPassMaxX[y+offset]);
            if (first >= end) continue;
            const u32 src = FirstPixelOffset + y * ScanlineWidth + first;
            const u32 dst = src + offset * ScanlineWidth;
            if (attributes)
            {
                std::copy_n(DepthBuffer + src, end - first, DepthBuffer + dst);
                std::copy_n(AttrBuffer + src, end - first, AttrBuffer + dst);
            }
            else std::copy_n(ColorBuffer + src, end - first, ColorBuffer + dst);
            FinalPassMinX[y+offset] = attributes ? first : clearImage ? 0 : FinalPassMinX[y];
            FinalPassMaxX[y+offset] = attributes ? end : clearImage ? 256 : FinalPassMaxX[y];
        }
    }
}

// Only the owner of this horizontal segment may touch its three planes.
void SoftRenderer3D::ClearRasterRow(s32 y, s32 clipStartX, s32 clipEndX)
{
    const auto span = PendingClearRows[y];
    const s32 first = std::max<s32>(span.first, clipStartX);
    const s32 end = std::min<s32>(span.end, clipEndX);
    if (first >= end) return;

    const u32 offset = FirstPixelOffset + y * ScanlineWidth + first;
    std::fill_n(ColorBuffer + offset, end - first, RasterClearColor);
    std::fill_n(DepthBuffer + offset, end - first, RasterClearDepth);
    std::fill_n(AttrBuffer + offset, end - first, RasterClearAttr);
}

// Each bit covers four adjacent columns on two neighboring texture rows.
// The mask wraps horizontally, so a negative start or a seam crossing
// needs no special case. Spans wider than one period test every column.
static inline bool EmptyTextureBox(const u32* cells, unsigned rowMask,
                                   int s0, int t0, int s1, int t1)
{
    const int l = std::min(s0, s1) >> 6, r = std::max(s0, s1) >> 6;
    const int top = std::min(t0, t1) >> 5, bottom = std::max(t0, t1) >> 5;
    const unsigned shift = unsigned(l) & 31;
    const u32 mask = ~0u >> (31 - std::min(r - l, 31));
    const u32 bits = (mask << shift) | (mask >> ((0u - shift) & 31));
    for (int i = top; i <= bottom; ++i)
        if (cells[unsigned(i) & rowMask] & bits) return false;
    return true;
}

// A perspective span uses a common interpolation factor for S and T.
// Bound the path at equal intervals of that factor, independent of screen X.
// Rounding a subdivision endpoint down to 12.4 preserves the texel cell
// containing it. Include both ends in each box.
static inline bool EmptyTexturePath(const u32* cells, unsigned rowMask,
                                    int s0, int t0, int s1, int t1)
{
    if (EmptyTextureBox(cells, rowMask, s0, t0, s1, t1)) return true;
    const int ds = s1 - s0, dt = t1 - t0;
    if (std::abs(ds) < 64 || std::abs(dt) < 32) return false;
    int s = s0, t = t0;
    for (int k = 1; k <= (8); ++k)
    {
        const int nextS = s0 + ((ds * k) >> 3);
        const int nextT = t0 + ((dt * k) >> 3);
        if (!EmptyTextureBox(cells, rowMask, s, t, nextS, nextT)) return false;
        s = nextS;
        t = nextT;
    }
    return true;
}

// Keep endpoints and prepared fields for consecutive rows of one edge
// pair. The caller stops the run at the next vertex or strip boundary.
// Return the first row requiring normal clipping or span construction.
template<bool Cull, bool Dense, bool Outdoor>
[[gnu::noinline]] int SoftRenderer3D::EmitInteriorRows(
    RendererPolygon* rp, int y, int limit, int first, u8* depthBounds)
{
    auto& l = rp->SlopeL;
    auto& r = rp->SlopeR;
    const auto& words = FieldCommands[rp - PolygonList];
    const auto& p = *rp->PolyData;
    const int a = rp->CurVL, b = rp->NextVL, c = rp->CurVR, d = rp->NextVR;
    // W-buffered polygons normalize all W coordinates with one power of
    // two. Only combine interpolation when that relation is exact at all
    // four endpoints. Clamped depths and unmatched values use normal rows.
    const s32 wa=p.FinalW[a], wb=p.FinalW[b], wc=p.FinalW[c], wd=p.FinalW[d];
    if ((u32(wa)|u32(wb)|u32(wc)|u32(wd)) >> 16) return y;
    const auto scaled = [&](unsigned bits) {
        return p.FinalZ[a]==(wa<<bits) && p.FinalZ[b]==(wb<<bits) &&
               p.FinalZ[c]==(wc<<bits) && p.FinalZ[d]==(wd<<bits);
    };
    const int shift=scaled(8)?1:scaled(4)?5:scaled(0)?9:-1;
    if (shift<0) return y;
    // With a factor in [0,512], this convex sum fits in 25 bits.
    // Shifting the same sum separately preserves each descending floor.
    const auto weighted=[](s32 from, s32 to, s32 factor) {
        return (from<<9)+(to-from)*factor;
    };
    const auto& v0 = *p.Vertices[a];
    const auto& v1 = *p.Vertices[b];
    const auto& v2 = *p.Vertices[c];
    const auto& v3 = *p.Vertices[d];
    // With AA and edge marking off, keep the opaque fill rules from
    // RenderPolygonScanlineImpl. Translucent edges still fill on both sides.
    static_assert(!Outdoor || (Cull && !Dense));
    const bool clipped = !Outdoor &&
        (EffectiveDispCnt == 9 || EffectiveDispCnt == 0x0d || OverworldFrame) &&
        rp->PixelState.PolyAlpha == 31;
    const auto& ps=rp->PixelState;
    const bool opaque=Cull && ps.PolyAlpha == 31 && ps.CachedModulate &&
        ps.TexturePixels[ps.TextureWidth*ps.TextureHeight+ps.TextureHeight]!=0;
    // Maximum alpha is refreshed for each row when its layer is decoded.
    // Only ordinary modulated textures with unmirrored T repeat qualify.
    const u32* alphaRows = Cull && !opaque && ps.CachedModulate &&
        (ps.TextureWrapFlags & 10u) == 2u && ps.TextureHeight <= 256 ?
        ps.TexturePixels + ps.TextureWidth * ps.TextureHeight : nullptr;
    const u32* cells = alphaRows && ps.TextureWrapFlags == 3 &&
        TextureCache.Loader().CellWords(ps.TextureWidth, ps.TextureHeight)
        ? alphaRows + ps.TextureHeight + 1 : nullptr;
    // The sequels use many narrow, opaque W-buffered triangles. With
    // independent rows their last and overlapping edges can reuse the
    // prepared edge pair. Swapped edges still use the ordinary path.
    constexpr bool narrow = Dense;
    static_assert(!Dense || !Cull);
    const bool leftFill = !clipped || l.Negative || !l.XMajor;
    const bool rightFill = !clipped || (!r.Negative && r.XMajor) || r.Increment==0;
    const bool solid = rp->PixelState.ConstantVertexColor;
    // As in Interpolate for a qualified perspective edge, arithmetic shift
    // gives the correct floor for negative deltas. W and UV are 16-bit.
    const auto mix = [](s32 from, s32 to, s32 f) {
        return from + (((to - from) * f) >> 9);
    };
    for (; y < limit; ++y)
    {
        auto& row = StripRows[y - first];
        if (row.size() >= FpgaFrame.commandCapacity) break;
        const int start = rp->XL;
        int last = rp->XR;
        if (r.Increment == 0 && (l.Increment != 0 || start != last) && last != 0)
            --last;
        s32 fl, fr;
        if (start < 0 || last >= 256 || start > last || (!narrow && start==last) ||
            !l.Interp.MapFraction(fl) || !r.Interp.MapFraction(fr)) break;

        s32 ll, lc, rl, rc;
        // In 0x2b the edge positions are significant, but AA weights
        // never reach the pixel attributes. Preserve both exact lengths.
        if constexpr (Dense || Outdoor)
        {
            ll=l.OpaqueEdgeLength(); rl=r.OpaqueEdgeLength(); lc=rc=0;
        }
        else
        {
            l.EdgeParams<false>(&ll, &lc);
            r.EdgeParams<false>(&rl, &rc);
        }
        const int end = last + 1;
        if (ll<0 || rl<0) break;
        int leftEnd=start+ll, rightBegin=end-rl;
        int begin=leftFill ? start : leftEnd;
        int finish=rightFill ? end : rightBegin;
        if (ll+rl>=end-start || (clipped && y==p.YBottom-1))
        {
            if (!narrow)
            {
                if (clipped || ll+rl>end-start) break;
            }
            else
            {
                const bool bottom = y==p.YBottom-1;
                const bool flat = bottom && (RasterX(&v1)!=RasterX(&v3));
                const bool fillL = leftFill || (flat && l.XMajor) ||
                    (l.Increment==r.Increment && start+ll==end);
                const bool fillR = rightFill || (flat && r.XMajor);
                leftEnd=std::min(leftEnd,end);
                rightBegin=std::max(0,rightBegin);
                // Repeated right-edge pixels use the ordinary two-span path.
                if (fillR && rightBegin<leftEnd && !bottom && y!=p.YTop &&
                    ps.CachedModulate && rp->DepthTest==DepthTest_LessThan_FrontFacing) break;
                begin=fillL ? start : leftEnd;
                rightBegin=std::max(leftEnd,rightBegin);
                finish=fillR ? end : rightBegin;
                if (begin>=finish)
                {
                    PrevIsShadowMask=false;
                    FinalPassMinX[y]=std::min<u16>(FinalPassMinX[y],start);
                    FinalPassMaxX[y]=std::max<u16>(FinalPassMaxX[y],end);
                    rp->XL=l.Step();
                    rp->XR=r.Step();
                    continue;
                }
            }
        }
        const s32 left=weighted(wa,wb,fl), right=weighted(wc,wd,fr);
        const s32 wl=left>>9, wr=right>>9;
        const s32 zl=left>>shift, zr=right>>shift;
        // The perspective factor lies in [0,256]. Depth is between the
        // endpoints. Compare strict, monotone bounds, retaining every
        // equal-depth tie. Saturate the closer Unova range instead of
        // wrapping when distant scenery exceeds the byte range.
        const auto bound = [](s32 z) -> u8 {
            return Outdoor ? std::min<u32>(255, u32(z)>>10) : u32(z)>>16;
        };
        u8* line = Cull ? depthBounds+(y-first)*256 : nullptr;
        if (Cull && !(wl==wr && !(wl&127)) && begin<finish)
        {
            const u8 nearZ=bound(std::min(zl,zr));
            // Move only the drawing limits. Keep the original edge
            // positions, width and W values so that encode() starts the
            // remaining span with the same interpolation offset.
            while (begin < finish && line[begin] < nearZ) ++begin;
            while (finish > begin && line[finish-1] < nearZ) --finish;
            if (begin == finish)
            {
                PrevIsShadowMask=false;
                FinalPassMinX[y]=std::min<u16>(FinalPassMinX[y], start);
                FinalPassMaxX[y]=std::max<u16>(FinalPassMaxX[y], end);
                if (y+1<p.YBottom) AdvanceMapRow<Outdoor>(rp,y+1);
                continue;
            }
        }
        const unsigned edge = y == p.YTop ? 4u : y == p.YBottom - 1 ? 8u : 0u;
        s32 red, green, blue, s, t, red2, green2, blue2, s2, t2;
        if (solid)
        {
            red = red2 = v0.FinalColor[0];
            green = green2 = v0.FinalColor[1];
            blue = blue2 = v0.FinalColor[2];
            s = mix(v0.TexCoords[0], v1.TexCoords[0], fl);
            t = mix(v0.TexCoords[1], v1.TexCoords[1], fl);
            s2 = mix(v2.TexCoords[0], v3.TexCoords[0], fr);
            t2 = mix(v2.TexCoords[1], v3.TexCoords[1], fr);
        }
        else
        {
            Interpolator<1>::MapAttributes(fl, v0, v1, red, green, blue, s, t);
            Interpolator<1>::MapAttributes(fr, v2, v3, red2, green2, blue2, s2, t2);
        }
        auto& dst = row.emplace_back(fpga3d::PackedCommand::ForOverwrite{});
        // Both MapFraction calls proved a weight in [0,512]. Floor
        // interpolation of two signed 16-bit UV values stays in range.
        if (!words.encode<Dense || Outdoor, true>(dst, begin, finish, start, end - start,
            wl, wr, zl, zr, edge, lc, rc, leftEnd, rightBegin,
            red, green, blue, s, t, red2, green2, blue2, s2, t2))
        {
            row.pop_back();
            break;
        }
        // A successful perspective encoding has signed 12.4 texture
        // endpoints. Positive W keeps the interpolated T within them.
        // Only discard when every possibly addressed row is transparent.
        // Advance edges and update the damage range even on a discard.
        if (alphaRows && wl > 0 && wr > 0)
        {
            const int lo = std::min(t, t2) >> 4, hi = std::max(t, t2) >> 4;
            if (hi - lo < 128)
            {
                int i = lo;
                while (i <= hi && !alphaRows[unsigned(i) & (ps.TextureHeight - 1)]) ++i;
                if (i > hi || (cells && EmptyTexturePath(cells,
                        (ps.TextureHeight >> 1) - 1, s, t, s2, t2)))
                    row.pop_back();
            }
        }
        // Only a successfully emitted, fully opaque command establishes
        // coverage. A farther upper bound remains conservative on overlap.
        if (opaque)
            std::memset(line+begin, bound(std::max(zl,zr)), finish-begin);
        PrevIsShadowMask = false;
        FinalPassMinX[y] = std::min<u16>(FinalPassMinX[y], start);
        FinalPassMaxX[y] = std::max<u16>(FinalPassMaxX[y], end);
        if (Outdoor || MapEdgesActive)
        {
            if (y + 1 < p.YBottom) AdvanceMapRow<Dense || Outdoor>(rp, y + 1);
        }
        else if (fpga3d::spiritShadowStrips ||
                 (fpga3d::kartTextureBanks && EffectiveDispCnt == 0x0d))
        {
            if (fpga3d::kartTextureBanks && EffectiveDispCnt == 0x0d && y+1 >= rp->NextEdgeY)
            {
                // Prepare a successor only if another raster row can consume it.
                if (y+1 < p.YBottom) AdvanceMapRow<true>(rp,y+1);
            }
            else
            {
                rp->XL = l.StepMap<true>();
                rp->XR = r.StepMap<true>();
            }
        }
        else
        {
            rp->XL = l.Step();
            rp->XR = r.Step();
        }
    }
    return y;
}

static fpga3d::Command FogCommand(const GPU3D& gpu)
{
    const u32 raw = gpu.RenderFogColor;
    auto expand=[](u32 v){v&=31;return (v<<1)|(v!=0);};
    const u32 color=expand(raw)|(expand(raw>>5)<<8)|(expand(raw>>10)<<16)|(((raw>>16)&31)<<24);
    return fpga3d::fog(color, gpu.RenderFogOffset, gpu.RenderFogShift, gpu.RenderFogDensityTable);
}

// Process each polygon's clipped vertical interval in one pass. The masks
// select the union of all rows in the strip. Each polygon has a contiguous
// [first,end) interval (including horizontal lines) from the ordinary schedule.
void SoftRenderer3D::EmitPolygonStrip(int first, int height, bool split, bool edgeBands, bool zCover, bool shadowRows)
{
    const int end = first + height;
    auto& work = FpgaFrame.packedCommands;
    // Build into bounded private row buffers. An uncommitted row can
    // still be assigned to the next job once its exact size is known.
    const auto appendRow = [&](const fpga3d::Command& cmd) {
        if (split && work.size() < FpgaFrame.commandCapacity)
            work.push_back(fpga3d::pack(cmd));
        else FpgaFrame.append(cmd);
    };
    for (int y = first; y < end; ++y)
    {
        auto& dst = StripRows[y - first];
        dst.clear();
        work.swap(dst);
        const auto offset = FirstPixelOffset + y * ScanlineWidth;
        appendRow(fpga3d::clear(y, ColorBuffer[offset], DepthBuffer[offset],
            (AttrBuffer[offset] & 16) != 0, AttrBuffer[offset], EffectiveDispCnt));
        work.swap(dst);
        if (ClearAtRaster) ClearRasterRow(y, 0, 256);
    }
    auto expire = [&](int a, int b) {
        for (u16 j = ScanlineEndOffsets[a]; j < ScanlineEndOffsets[b]; ++j)
        {
            const unsigned i = ScanlineEndPolygonIndices[j];
            ActivePolygonMask[i / 32] &= ~(1u << (i % 32));
        }
    };
    expire(first, first + 1);
    for (u16 j = ScanlineStartOffsets[first]; j < ScanlineStartOffsets[end]; ++j)
    {
        const unsigned i = ScanlineStartPolygonIndices[j];
        ActivePolygonMask[i / 32] |= 1u << (i % 32);
    }
    // Keep bounds private to the strip. A conventional W-buffer test can
    // only bring the closest depth nearer. Equal-depth, AA, shadow and
    // stencil-dependent draws are excluded when qualifying the frame.
    alignas(16) u8 bounds[ModelStripHeight * 256];
    const bool outdoor = fpga3d::unovaIndexedTextures && EffectiveDispCnt == 0x2b;
    const bool cull = MapEdgesActive && (outdoor ||
        (fpga3d::reuseJohtoModels && EffectiveDispCnt == 9)) &&
        UseTextureCache && TextureCache.Loader().TrackOpacity &&
        GPU3D.RenderAlphaRef < 31;
    if (cull || zCover) std::memset(bounds,0xff,height * 256);
    // A translucent depth write can prevent a nearer, opaque polygon
    // from overwriting an earlier blend. Exclude the entire strip in that
    // case. The model path already excludes AA, shadows and depth equality.
    // Edge-marked frames keep the ordinary publication path and both
    // border rows. Only prior opaque pixels can reject work in this mode.
    bool finalBounds = cull && !outdoor;
    const bool incomingMask = PrevIsShadowMask;
    unsigned prefixRows = 0;
    int suffix = CurrentPolygonCount;
    // Mario Kart races have the same opaque fill rules as mode 9.
    // Reuse the W-buffer edge pair only in the regular part of the strip.
    // Shadow masks and every polygon after them stay in scanline order.
    const bool kartInterior = fpga3d::kartTextureBanks && EffectiveDispCnt == 0x0d &&
        !MapEdgesActive && !zCover;
    // NSMB map strips are already qualified by the complete map preflight.
    // They use neither the sequel band split nor Johto's depth rejection.
    // Fog is applied after coverage. It does not change opaque edge
    // ownership, row order or the attributes carried by a field command.
    const bool nsmbMap = MapEdgesActive && (EffectiveDispCnt == 9 || OverworldFrame) &&
        GPU3D.NarrowOverlaySpansEnabled() && GPU3D.FixedWProjectionEnabled();
    const bool modelInterior = nsmbMap || (EffectiveDispCnt == 9 &&
        (fpga3d::sequelBands || (fpga3d::reuseJohtoModels && MapEdgesActive)));
    auto emit = [&](int i) {
        const int last = std::min(end, int(PolygonEndScanline[i]));
        auto* rp = PolygonList + i;
        if (rp->PolyData->Attr & (1u<<11)) finalBounds = false;
        const bool prepared = FieldCommandsActive &&
            ((EffectiveDispCnt & 0x30u) || ((kartInterior || modelInterior) &&
                !rp->PixelState.Wireframe && !rp->PolyData->IsShadow && !rp->PolyData->IsShadowMask)) &&
            !FpgaFrame.emptyFieldTexture && rp->PolyData->WBuffer &&
            (FieldCommands[i].flags & (fpga3d::WBuffer << 3));
        int y = std::max(first, int(PolygonFirstScanline[i]));
        if (shadowRows && y < last)
            prefixRows |= ((1u << (last - y)) - 1u) << (y - first);
        while (y < last)
        {
            if (prepared && y < rp->NextEdgeY && FpgaFrame.valid)
            {
                const int next = std::min(last, int(rp->NextEdgeY));
                const bool dense = !cull && rp->PixelState.PolyAlpha == 31 &&
                    (nsmbMap || (fpga3d::sequelBands && MapEdgesActive && EffectiveDispCnt == 9));
                y = dense ? EmitInteriorRows<false,true>(rp, y, next, first, nullptr) :
                    cull && outdoor ? EmitInteriorRows<true,false,true>(rp, y, next, first, bounds) :
                    cull ? EmitInteriorRows<true>(rp, y, next, first, bounds) :
                           EmitInteriorRows<false>(rp, y, next, first, nullptr);
                if (y == next) continue;
            }
            auto& row = StripRows[y - first];
            RenderPolygonScanlineImpl<true, true>(rp, y, PrevIsShadowMask,
                StencilBuffer, 0, 256, FinalPassMinX, FinalPassMaxX, &row,
                zCover ? bounds + (y - first) * 256 : nullptr);
            ++y;
        }
    };
    int pending = -1;
    for (int w = 0; w < ActivePolygonMaskWords; ++w)
    {
        u32 active = ActivePolygonMask[w];
        while (active)
        {
            const int i = 32*w + __builtin_ctz(active);
            active &= active-1;
            if (shadowRows && (PolygonList[i].PolyData->IsShadowMask ||
                               PolygonList[i].PolyData->IsShadow))
            {
                suffix = i;
                break;
            }
            auto* next = PolygonList + i;
            __builtin_prefetch(next);
            __builtin_prefetch(&next->SlopeL);
            __builtin_prefetch(&next->SlopeR);
            __builtin_prefetch(&next->XL);
            if (FieldCommandsActive) __builtin_prefetch(&FieldCommands[i]);
            if (kartInterior)
            {
                // Pull in both the pointer array and the normalized depths.
                __builtin_prefetch(next->PolyData);
                __builtin_prefetch(next->PolyData->FinalW);
            }
            if (pending >= 0) emit(pending);
            pending = i;
        }
        if (suffix != CurrentPolygonCount) break;
    }
    if (pending >= 0) emit(pending);
    // If every row has a regular prefix, no shadow run can carry into
    // the next row. Track the last mask independently per row. This
    // preserves stencil clears and lets each polygon advance in Y order
    // without rescanning every polygon for each row in the strip.
    if (KartCameraPair && shadowRows && kartInterior && suffix < CurrentPolygonCount &&
        prefixRows == (1u << height) - 1u && !FpgaSpanCacheEnabled)
    {
        unsigned masks = 0;
        for (int w = suffix / 32; w < ActivePolygonMaskWords; ++w)
        {
            u32 active = ActivePolygonMask[w];
            if (w == suffix / 32) active &= ~0u << (suffix & 31);
            while (active)
            {
                const int i = 32*w + __builtin_ctz(active);
                active &= active - 1;
                const int lo = std::max(first, int(PolygonFirstScanline[i]));
                const int hi = std::min(end, int(PolygonEndScanline[i]));
                if (lo >= hi) continue;
                const unsigned rows = ((1u << (hi-lo))-1u) << (lo-first);
                auto* rp = PolygonList + i;
                if (!rp->PolyData->IsShadowMask)
                {
                    masks &= ~rows;
                    emit(i);
                    continue;
                }
                for (int y=lo; y<hi; ++y)
                {
                    auto& row = StripRows[y-first];
                    bool previous = (masks >> (y-first)) & 1u;
                    work.swap(row);
                    RenderShadowMaskScanline(rp, y, previous, StencilBuffer, 0, 256);
                    work.swap(row);
                }
                masks |= rows;
            }
        }
        PrevIsShadowMask = (masks >> (height-1)) & 1u;
    }
    else if (shadowRows)
    {
        // A nonempty regular prefix always clears the previous-mask flag.
        // Empty rows inherit the preceding row's final state, including
        // across strip boundaries. The mask renderer emits stencil clears
        // into the selected private row, exactly as in RenderScanline.
        // Compile the strip suffix into (row mask, polygon) pairs once.
        // Walk in scanline order so even empty rows carry the prior stencil.
        // Fall back to the original walk for unusually long suffixes.
        u32 suffixRows[128];
        unsigned used = 0;
        bool compact = kartInterior && suffix < CurrentPolygonCount && height <= 16;
        if (compact)
        {
            for (int w = suffix / 32; compact && w < ActivePolygonMaskWords; ++w)
            {
                u32 active = ActivePolygonMask[w];
                if (w == suffix / 32) active &= ~0u << (suffix & 31);
                while (active)
                {
                    const int i = w*32 + __builtin_ctz(active);
                    active &= active - 1;
                    const int lo = std::max(first, int(PolygonFirstScanline[i]));
                    const int hi = std::min(end, int(PolygonEndScanline[i]));
                    if (hi <= lo) continue;
                    if (used == 128) { compact = false; break; }
                    const u32 rows = ((1u << (hi-lo))-1u) << (lo-first);
                    suffixRows[used++] = (rows << 16) | u32(i);
                }
            }
        }
        PrevIsShadowMask = incomingMask;
        for (int y = first; y < end; ++y)
        {
            if (prefixRows & (1u << (y - first))) PrevIsShadowMask = false;
            if (suffix == CurrentPolygonCount) continue;
            auto& row = StripRows[y - first];
            work.swap(row);
            if (compact)
            {
                const u32 bit = 1u << (16 + y-first);
                for (unsigned n = 0; n < used; ++n)
                {
                    const u32 entry = suffixRows[n];
                    if (!(entry & bit)) continue;
                    const int i = entry & 0xffffu;
                    auto* rp = PolygonList + i;
                    if (rp->PolyData->IsShadowMask)
                        RenderShadowMaskScanline(rp, y, PrevIsShadowMask, StencilBuffer, 0, 256);
                    else
                        RenderFpgaPolygonScanline(rp, y, PrevIsShadowMask, StencilBuffer,
                            0, 256, FinalPassMinX, FinalPassMaxX);
                }
            }
            else
            for (int word = suffix / 32; word < ActivePolygonMaskWords; ++word)
            {
                u32 active = ActivePolygonMask[word];
                if (word == suffix / 32) active &= ~0u << (suffix & 31);
                while (active)
                {
                    const int i = word * 32 + __builtin_ctz(active);
                    active &= active - 1;
                    if (y < PolygonFirstScanline[i] || y >= PolygonEndScanline[i]) continue;
                    auto* rp = PolygonList + i;
                    if (rp->PolyData->IsShadowMask)
                        RenderShadowMaskScanline(rp, y, PrevIsShadowMask, StencilBuffer, 0, 256);
                    else
                        RenderFpgaPolygonScanline(rp, y, PrevIsShadowMask, StencilBuffer,
                            0, 256, FinalPassMinX, FinalPassMaxX);
                }
            }
            work.swap(row);
        }
    }
    expire(first + 1, end);

    // Preserve the stream's original row order and validate capacity across
    // the whole strip before exposing any of its commands to the consumer.
    size_t total = FpgaFrame.commandCount();
    const bool fog = (EffectiveDispCnt & (1u << 7)) && (GPU3D.RenderClearAttr1 & (1u << 15));
    for (int y = first; y < end; ++y)
    {
        auto& row = StripRows[y - first];
        work.swap(row);
        const unsigned lo = fog ? 0 : std::min(FinalPassMinX[y], FinalPassMaxX[y]);
        appendRow(fpga3d::flush(y, lo, fog ? 256 : FinalPassMaxX[y]));
        total += work.size();
        work.swap(row);
    }
    // A job needs two descriptors for every empty row. Retain room to
    // close all remaining lines and split before the first row that would
    // cross that boundary. Preflight both sides before publishing the strip.
    int cut = end;
    if (split && FpgaFrame.valid && total+2*(192-end)>FpgaFrame.commandCapacity)
    {
        size_t used=FpgaFrame.published;
        cut=first;
        while (cut<end)
        {
            const size_t next=used+StripRows[cut-first].size();
            if (next+2*(191-cut)>FpgaFrame.commandCapacity) break;
            used=next;
            ++cut;
        }
        if (!cut || cut==end || used+2*(192-cut)>FpgaFrame.commandCapacity)
        {
            FpgaFrame.failure=fpga3d::Outcome::CommandCapacity;
            FpgaFrame.valid=false;
            return;
        }
        total=total-used+2*cut;
    }
    if (!FpgaFrame.valid || total > FpgaFrame.commandCapacity)
    {
        if (FpgaFrame.valid) FpgaFrame.failure = fpga3d::Outcome::CommandCapacity;
        FpgaFrame.valid = false;
        return;
    }
    // Kart has already encoded and capacity-checked this complete strip.
    // Send its first row immediately, then publish the remaining immutable
    // commands together. Keep segmented address jumps and stencil order.
    const bool kartStrip = fpga3d::kartTextureBanks && FpgaFrame.segmented &&
        !FpgaFrame.prefixRows && !zCover && !MapEdgesActive && !nsmbMap;
    if ((nsmbMap || kartStrip) && !split && !edgeBands && !finalBounds && !FpgaFrame.compact &&
        FpgaFrame.active && fpga3d::writeCombined && FpgaFrame.recyclePublished &&
        FpgaFrame.packedCommands.empty() && !FpgaFrame.transportError &&
        (FpgaFrame.segmented ?
            FpgaFrame.commandCapacity<=fpga3d::segmentedCapacity(FpgaFrame.commandBase) :
            FpgaFrame.commandBase>=fpga3d::Textures && FpgaFrame.commandBase<0x3fe00000u &&
            FpgaFrame.commandCapacity<=(0x3fe00000u-FpgaFrame.commandBase)/64))
    {
        // Supply early rows while copying the rest of the private
        // strip. Later rows keep the same committed descriptor order.
        const int early = kartStrip ? 1 : std::min(2,height);
        FpgaFrame.publishMapRows(StripRows.data(),early);
        if (height > early && FpgaFrame.active && !FpgaFrame.transportError)
            FpgaFrame.publishMapRows(StripRows.data()+early,height-early);
        return;
    }
    // In an edge-marked Unova panorama the previous and next row both
    // contribute to the final pixel. Preserve the two rows around the
    // seam before the streaming encoder recycles the private buffers.
    // In Spirit Tracks every stencil command addresses the parity of
    // its own scanline. The overlapping pair covers each parity once.
    // Replaying is exact when each row either leaves its incoming mask
    // alone or clears it before the first shadow read or write.
    const bool scenery = edgeBands && fpga3d::spiritShadowStrips;
    const auto replayable = [](const auto& row) {
        for (const auto& cmd : row)
        {
            if (cmd[0] == 5) return true;
            if ((cmd[0] & 7u) == 2 && fpga3d::get<496,1>(cmd)) return false;
        }
        return true;
    };
    const bool overlap = edgeBands && height >= 2 && end < 192 && !finalBounds &&
        total >= FpgaFrame.commandCapacity * (scenery ? 6 : 7) / 8 &&
        (!scenery || (replayable(StripRows[height-2]) && replayable(StripRows[height-1]))) &&
        total + 2 * (193 - end) <= FpgaFrame.commandCapacity;
    std::vector<fpga3d::PackedCommand> seam;
    if (overlap)
    {
        const auto& upper = StripRows[height-2];
        const auto& lower = StripRows[height-1];
        seam.reserve(upper.size()+lower.size());
        seam.insert(seam.end(),upper.begin(),upper.end());
        seam.insert(seam.end(),lower.begin(),lower.end());
    }
    for (int j = 0; j < height; ++j)
    {
        auto& row = StripRows[j];
        if (cut<end && &row==&StripRows[cut-first])
        {
            if (!FpgaFrame.nextBand(unsigned(cut))) return;
            if (total>FpgaFrame.commandCapacity)
            {
                FpgaFrame.failure=fpga3d::Outcome::CommandCapacity;
                FpgaFrame.valid=false;
                return;
            }
        }
        work.swap(row);
        FpgaFrame.publish(finalBounds ? bounds + j * 256 : nullptr);
        work.swap(row);
        if (FpgaFrame.transportError || !FpgaFrame.active) break;
    }
    if (!overlap) return;
    const auto edge = fpga3d::edge(DepthBuffer[0],AttrBuffer[0],GPU3D.RenderEdgeTable);
    std::array<fpga3d::Command,3> tables;
    if (scenery)
    {
        tables[0] = FogCommand(GPU3D);
        tables[1] = fpga3d::toon(0, GPU3D.RenderToonTable);
        tables[2] = fpga3d::toon(1, GPU3D.RenderToonTable);
    }
    if (FpgaFrame.nextBand(unsigned(end - 1), &edge, scenery ? &tables : nullptr))
    {
        if (FpgaFrame.published + seam.size() > FpgaFrame.commandCapacity)
        {
            FpgaFrame.valid = false;
            FpgaFrame.failure = fpga3d::Outcome::CommandCapacity;
            return;
        }
        work.swap(seam);
        FpgaFrame.publish();
    }
}

void SoftRenderer3D::RenderScanline(
    s32 y, RendererPolygon* polygonList, u32* activePolygonMask,
    bool& prevIsShadowMask, u8* stencilBuffer,
    s32 clipStartX, s32 clipEndX,
    u16* finalPassMinX, u16* finalPassMaxX)
{
    if (ClearAtRaster)
        ClearRasterRow(y, clipStartX, clipEndX);
    if (BackgroundSpansActive)
    {
        clipStartX = std::max<s32>(clipStartX, BackgroundDirtyStart[y]);
        clipEndX = std::min<s32>(clipEndX, BackgroundDirtyEnd[y]);
    }
    const bool noDirtyPixels = clipStartX >= clipEndX;
    if (!UseScanlinePolygonLists)
    {
        for (int i = 0; i < CurrentPolygonCount; i++)
        {
            RendererPolygon* rp = &polygonList[i];
            Polygon* polygon = rp->PolyData;

            if (y >= polygon->YTop &&
                (y < polygon->YBottom ||
                 (y == polygon->YTop && polygon->YBottom == polygon->YTop)))
            {
                if (BackgroundReuse[y] || noDirtyPixels || (AlternateRows && (y & (RowStep() - 1))))
                    SkipPolygonRow(rp, y, prevIsShadowMask);
                else if (polygon->IsShadowMask)
                    RenderShadowMaskScanline(
                        rp, y, prevIsShadowMask, stencilBuffer,
                        clipStartX, clipEndX);
                else
                    RenderPolygonScanline(
                        rp, y, prevIsShadowMask, stencilBuffer,
                        clipStartX, clipEndX,
                        finalPassMinX, finalPassMaxX);
            }
        }
        return;
    }

    for (u16 i = ScanlineEndOffsets[y]; i < ScanlineEndOffsets[y + 1]; i++)
    {
        const int polygonIndex = ScanlineEndPolygonIndices[i];
        activePolygonMask[polygonIndex / 32] &=
            ~(1u << (polygonIndex % 32));
    }
    for (u16 i = ScanlineStartOffsets[y]; i < ScanlineStartOffsets[y + 1]; i++)
    {
        const int polygonIndex = ScanlineStartPolygonIndices[i];
        activePolygonMask[polygonIndex / 32] |=
            1u << (polygonIndex % 32);
    }

    // Full Kart fog rows have no software tiles, row reuse, cached
    // commands or parallel partitions. Dispatch directly to the FPGA
    // routines, keeping stencil transitions in the original bit order.
    if (FpgaEmitting && fpga3d::kartTextureBanks && EffectiveDispCnt == 0x28d &&
        polygonList == PolygonList && !MapEdgesActive && !BackgroundReuse[y] &&
        !AlternateRows && !FpgaSpanCacheEnabled && clipStartX == 0 && clipEndX == 256)
    {
        for (int word = 0; word < ActivePolygonMaskWords; ++word)
        {
            for (u32 active = activePolygonMask[word]; active; active &= active - 1)
            {
                auto* rp = PolygonList + word*32 + __builtin_ctz(active);
                if (rp->PolyData->IsShadowMask)
                    RenderShadowMaskScanline(rp, y, prevIsShadowMask, stencilBuffer, 0, 256);
                else
                    RenderPolygonScanlineImpl<true>(rp, y, prevIsShadowMask,
                        stencilBuffer, 0, 256, finalPassMinX, finalPassMaxX);
            }
        }
        return;
    }

    // A qualified map contains only W-buffered, non-shadow polygons.
    // Its FPGA stream always uses the main list in polygon order.
    if (MapEdgesActive && FpgaEmitting && polygonList == PolygonList &&
        !BackgroundReuse[y] && !noDirtyPixels && !AlternateRows &&
        clipStartX == 0 && clipEndX == 256)
    {
#if defined(__arm__) && defined(__GNUC__)
        // White 2 walks a sparse list of large polygon records on each row.
        // Issue hints for the next active record across mask word boundaries.
        // Draw the pending record in order, including the last one on the row.
        // On crowded NSMB world maps, fetch the next polygon while
        // emitting this one. Preserve ascending order across mask words.
        if (((fpga3d::white2Rows && CurrentPolygonCount >= 900) ||
             (GPU3D.NarrowOverlaySpansEnabled() && GPU3D.FixedWProjectionEnabled() &&
              CurrentPolygonCount >= 600 && CurrentPolygonCount <= 1024)) &&
            FieldCommandsActive && !FpgaSpanCacheEnabled)
        {
            RendererPolygon* pending = nullptr;
            for (int word = 0; word < ActivePolygonMaskWords; ++word)
            {
                u32 active = activePolygonMask[word];
                while (active)
                {
                    const int i = word * 32 + __builtin_ctz(active);
                    active &= active - 1;
                    auto* next = PolygonList + i;
                    __builtin_prefetch(next, 0, 3);
                    __builtin_prefetch(&next->SlopeL, 0, 3);
                    __builtin_prefetch(&next->SlopeR, 0, 3);
                    __builtin_prefetch(&next->XL, 0, 3);
                    __builtin_prefetch(&FieldCommands[i], 0, 3);
                    if (pending)
                        RenderPolygonScanlineImpl<true>(pending, y, prevIsShadowMask,
                            stencilBuffer, 0, 256, finalPassMinX, finalPassMaxX);
                    pending = next;
                }
            }
            if (pending)
                RenderPolygonScanlineImpl<true>(pending, y, prevIsShadowMask,
                    stencilBuffer, 0, 256, finalPassMinX, finalPassMaxX);
            return;
        }
#endif
        for (int word = 0; word < ActivePolygonMaskWords; ++word)
        {
            u32 active = activePolygonMask[word];
            while (active)
            {
                const int i = word * 32 + __builtin_ctz(active);
                RenderFpgaPolygonScanline(PolygonList + i, y, prevIsShadowMask,
                    stencilBuffer, 0, 256, finalPassMinX, finalPassMaxX);
                active &= active - 1;
            }
        }
        return;
    }

    const bool splitOnly = polygonList == ParallelPolygonList.get() &&
        GPU3D.ColumnRunsEnabled() && !UseSpriteTiles &&
        ParallelRasterBandQueueFrame_.load(std::memory_order_relaxed);
    int start = 0, end = 0;
    if (splitOnly)
    {
        int band = 0;
        while (band+1 < RasterBandCount && y >= RasterBandBoundaries[band+1]) ++band;
        start = RasterBandBoundaries[band];
        end = RasterBandBoundaries[band+1];
    }
    const s32 lowerStart = ParallelRasterSplitLine_.load(std::memory_order_relaxed);
    const bool useOriginalBelow = polygonList == ParallelPolygonList.get() &&
        lowerStart > 0 &&
        (UseSpriteRasterSpans || (GPU3D.VectorWDepthEnabled() && !UseSpriteTiles && !LowerLayerBufferSize)) &&
        !ParallelRasterBandQueueFrame_.load(std::memory_order_relaxed) &&
        !ParallelRasterXPartitionFrame_.load(std::memory_order_relaxed);
    for (int word = 0; word < ActivePolygonMaskWords; word++)
    {
        u32 active = activePolygonMask[word];
        while (active)
        {
            const int polygonIndex = word * 32 + __builtin_ctz(active);
            const bool contained = splitOnly && PolygonFirstScanline[polygonIndex] >= start &&
                PolygonEndScanline[polygonIndex] <= end;
            RendererPolygon* rp = (contained || (useOriginalBelow && PolygonFirstScanline[polygonIndex] >= lowerStart)) ?
                &PolygonList[polygonIndex] : &polygonList[polygonIndex];
            Polygon* polygon = rp->PolyData;

            if (BackgroundReuse[y] || noDirtyPixels || (AlternateRows && (y & (RowStep() - 1))))
                SkipPolygonRow(rp, y, prevIsShadowMask);
#if defined(__ARM_NEON)
            else if (rp->PixelState.TileRunLength && !FpgaEmitting &&
                     rp->XL >= clipStartX && rp->XL + 16 * rp->PixelState.TileRunLength <= clipEndX)
            {
                const unsigned length = rp->PixelState.TileRunLength;
                // One mask word owns a run. Equal vertical bounds cause every
                // member to become active and leave the mask on the same rows.
                const u32 members = ((1u << length) - 1) << (polygonIndex & 31);
                if ((active & members) == members)
                {
                    prevIsShadowMask = false;
                    finalPassMinX[y] = std::min<u16>(finalPassMinX[y], rp->XL);
                    finalPassMaxX[y] = std::max<u16>(finalPassMaxX[y], rp->XL + 16 * length);
                    if (rp->DepthTest == DepthTest_LessThan_FrontFacing)
                    {
                        if (rp->RectangleStepS < 0) DrawTileRun<true, true>(rp, polygonIndex, y, clipStartX == 0 && clipEndX == 256);
                        else DrawTileRun<true, false>(rp, polygonIndex, y, clipStartX == 0 && clipEndX == 256);
                    }
                    else
                    {
                        if (rp->RectangleStepS < 0) DrawTileRun<false, true>(rp, polygonIndex, y, clipStartX == 0 && clipEndX == 256);
                        else DrawTileRun<false, false>(rp, polygonIndex, y, clipStartX == 0 && clipEndX == 256);
                    }
                    active &= ~members;
                    continue;
                }
                RenderPolygonScanline(rp, y, prevIsShadowMask, stencilBuffer,
                    clipStartX, clipEndX, finalPassMinX, finalPassMaxX);
            }
#endif
            else if (polygon->IsShadowMask)
                RenderShadowMaskScanline(
                    rp, y, prevIsShadowMask, stencilBuffer,
                    clipStartX, clipEndX);
            else
                RenderPolygonScanline(
                    rp, y, prevIsShadowMask, stencilBuffer,
                    clipStartX, clipEndX,
                    finalPassMinX, finalPassMaxX);

            active &= active - 1;
        }
    }
}

u32 SoftRenderer3D::CalculateFogDensity(u32 pixeladdr) const
{
    u32 z = DepthBuffer[pixeladdr];
    u32 densityid, densityfrac;

    if (z < GPU3D.RenderFogOffset)
    {
        densityid = 0;
        densityfrac = 0;
    }
    else
    {
        // technically: Z difference is shifted right by two, then shifted left by fog shift
        // then bit 0-16 are the fractional part and bit 17-31 are the density index
        // on hardware, the final value can overflow the 32-bit range with a shift big enough,
        // causing fog to 'wrap around' and accidentally apply to larger Z ranges

        z -= GPU3D.RenderFogOffset;
        z = (z >> 2) << GPU3D.RenderFogShift;

        densityid = z >> 17;
        if (densityid >= 32)
        {
            densityid = 32;
            densityfrac = 0;
        }
        else
            densityfrac = z & 0x1FFFF;
    }

    // checkme (may be too precise?)
    u32 density =
        ((GPU3D.RenderFogDensityTable[densityid] * (0x20000-densityfrac)) +
         (GPU3D.RenderFogDensityTable[densityid+1] * densityfrac)) >> 17;
    if (density >= 127) density = 128;

    return density;
}

[[gnu::always_inline, gnu::hot]] inline void
SoftRenderer3D::ScanlineFinalPassAntiAlias(s32 y)
{
    const int xStart = FinalPassMinX[y];
    const int xEnd = FinalPassMaxX[y];
    if (xStart >= xEnd) return;

    const u32 rowAddress = FirstPixelOffset + y * ScanlineWidth;
    u32* top = &ColorBuffer[rowAddress + xStart];
    const u32* bottom = top + BufferSize;
    const u32* attributes = &AttrBuffer[rowAddress + xStart];
    NDS4MiSTerApplyAntiAliasScanline(
        top, bottom, attributes, xEnd - xStart);
}

static bool ScanlineHasFog(const u32* attrs, unsigned count) noexcept
{
    constexpr u32 Fog = 1u << 15;
    unsigned x = 0;
#if defined(__ARM_NEON)
    uint32x4_t flags = vdupq_n_u32(0);
    for (; x + 8 <= count; x += 8)
        flags = vorrq_u32(flags, vorrq_u32(vld1q_u32(attrs + x), vld1q_u32(attrs + x + 4)));
    const uint32x2_t pair = vorr_u32(vget_low_u32(flags), vget_high_u32(flags));
    if ((vget_lane_u32(pair, 0) | vget_lane_u32(pair, 1)) & Fog) return true;
#endif
    for (; x < count; ++x)
        if (attrs[x] & Fog) return true;
    return false;
}

static inline u32 BlendFogPixel(u32 source, u32 fogRB, u32 fogGA, u32 density, bool fogColor) noexcept
{
    const u32 weight = 128 - density;
    if (!fogColor)
    {
        const u32 alpha = ((source >> 24 & 31) * weight + (fogGA >> 16) * density) >> 7;
        return (source & 0x003f3f3fu) | (alpha << 24);
    }

    // Each weighted sum fits in 13 bits. The two 16-bit lanes in each word
    // can share a multiply without carrying into the neighboring channel.
    const u32 rb = (source & 0x003f003fu) * weight + fogRB * density;
    const u32 ga = ((source >> 8) & 0x001f003fu) * weight + fogGA * density;
    return ((rb >> 7) & 0x003f003fu) | ((ga << 1) & 0x1f003f00u);
}

// Inclusive boundary of the leading zero-density segments. A zero return
// disables the shortcut. Deeper pixels retain the hardware's wrap behavior.
static u32 LastClearFogDepth(const u8* table, u32 offset, u32 shift) noexcept
{
    if (table[0] || shift > 15) return 0;
    unsigned segments = 0;
    while (segments < 32 && table[segments + 1] == 0)
        ++segments;
    const u64 end = u64(offset) + (u64(segments) << (19 - shift));
    return end ? static_cast<u32>(std::min<u64>(end - 1, 0xffffffffu)) : 0;
}

void SoftRenderer3D::ScanlineFinalPass(s32 y)
{
    if (AlternateRows && (y & (RowStep() - 1))) return;
    // to consider:
    // clearing all polygon fog flags if the master flag isn't set?
    // merging all final pass loops into one?

    int xStart = FinalPassMinX[y];
    int xEnd = FinalPassMaxX[y];
    if ((EffectiveDispCnt & (1<<7)) &&
        ((EffectiveDispCnt & (1<<14)) ||
         (GPU3D.RenderClearAttr1 & (1<<15))))
    {
        xStart = 0;
        xEnd = 256;
        // Fog can modify clear pixels outside every polygon.  Keep the
        // damage bounds complete so a later sparse clear restores them.
        FinalPassMinX[y] = 0;
        FinalPassMaxX[y] = 256;
    }

    if (xStart >= xEnd) return;

    if (EffectiveDispCnt & (1<<5))
    {
        // edge marking
        // only applied to topmost pixels

        for (int x = xStart; x < xEnd; x++)
        {
            u32 pixeladdr = FirstPixelOffset + (y*ScanlineWidth) + x;

            u32 attr = AttrBuffer[pixeladdr];
            if (!(attr & 0xF)) continue;

            u32 polyid = attr >> 24; // opaque polygon IDs are used for edgemarking
            u32 z = DepthBuffer[pixeladdr];

            if (((polyid != (AttrBuffer[pixeladdr-1] >> 24)) && (z < DepthBuffer[pixeladdr-1])) ||
                ((polyid != (AttrBuffer[pixeladdr+1] >> 24)) && (z < DepthBuffer[pixeladdr+1])) ||
                ((polyid != (AttrBuffer[pixeladdr-ScanlineWidth] >> 24)) && (z < DepthBuffer[pixeladdr-ScanlineWidth])) ||
                ((polyid != (AttrBuffer[pixeladdr+ScanlineWidth] >> 24)) && (z < DepthBuffer[pixeladdr+ScanlineWidth])))
            {
                u16 edgecolor = GPU3D.RenderEdgeTable[polyid >> 3];
                u32 edgeR = (edgecolor << 1) & 0x3E; if (edgeR) edgeR++;
                u32 edgeG = (edgecolor >> 4) & 0x3E; if (edgeG) edgeG++;
                u32 edgeB = (edgecolor >> 9) & 0x3E; if (edgeB) edgeB++;

                ColorBuffer[pixeladdr] = edgeR | (edgeG << 8) | (edgeB << 16) | (ColorBuffer[pixeladdr] & 0xFF000000);

                // break antialiasing coverage (checkme)
                AttrBuffer[pixeladdr] = (AttrBuffer[pixeladdr] & 0xFFFFE0FF) | 0x00001000;
            }
        }
    }

    // Occlusion can hide every fogged polygon on a row. With a single
    // color layer, only the surviving top attributes can enable fog.
    if ((EffectiveDispCnt & (1<<7)) &&
        (LowerLayerBufferSize || ScanlineHasFog(
            AttrBuffer + FirstPixelOffset + y * ScanlineWidth + xStart, xEnd - xStart)))
    {
        if (NDS4MiSTerFogDensityTableIsZero(GPU3D.RenderFogDensityTable))
        {
            const u32 first = FirstPixelOffset + y * ScanlineWidth + xStart;
            NDS4MiSTerApplyZeroFogScanline(ColorBuffer + first, AttrBuffer + first,
                BufferSize, LowerLayerBufferSize != 0, xEnd - xStart);
        }
        else
        {
            // fog

            // hardware testing shows that the fog step is 0x80000>>SHIFT
            // basically, the depth values used in GBAtek need to be
            // multiplied by 0x200 to match Z-buffer values

            // fog is applied to the topmost two pixels, which is required for
            // proper antialiasing

            // TODO: check the 'fog alpha glitch with small Z' GBAtek talks about

            bool fogcolor = !(EffectiveDispCnt & (1<<6));

            u32 fogR = (GPU3D.RenderFogColor << 1) & 0x3E; if (fogR) fogR++;
            u32 fogG = (GPU3D.RenderFogColor >> 4) & 0x3E; if (fogG) fogG++;
            u32 fogB = (GPU3D.RenderFogColor >> 9) & 0x3E; if (fogB) fogB++;
            u32 fogA = (GPU3D.RenderFogColor >> 16) & 0x1F;

            const u32 fogRB = fogR | (fogB << 16);
            const u32 fogGA = fogG | (fogA << 16);
            const u32 lastClear = LastClearFogDepth(GPU3D.RenderFogDensityTable,
                GPU3D.RenderFogOffset, GPU3D.RenderFogShift);
            const auto applyFog = [&](u32 address) {
                if (lastClear && DepthBuffer[address] <= lastClear)
                    ColorBuffer[address] &= 0x1f3f3f3fu;
                else
                    ColorBuffer[address] = BlendFogPixel(ColorBuffer[address], fogRB, fogGA,
                        CalculateFogDensity(address), fogcolor);
            };

            for (int x = xStart; x < xEnd; x++)
            {
                u32 pixeladdr = FirstPixelOffset + (y*ScanlineWidth) + x;

                u32 attr = AttrBuffer[pixeladdr];
                if (attr & (1<<15))
                {
                    applyFog(pixeladdr);
                }

                // fog for lower pixel
                // TODO: make this code nicer, but avoid using a loop

                if (!LowerLayerBufferSize || !(attr & 0xF)) continue;
                pixeladdr += BufferSize;

                attr = AttrBuffer[pixeladdr];
                if (!(attr & (1<<15))) continue;

                applyFog(pixeladdr);
            }
        }
    }

    if (EffectiveDispCnt & (1<<4))
    {
        // anti-aliasing

        // edges were flagged and their coverages calculated during rendering
        // this is where such edge pixels are blended with the pixels underneath

        const u32 rowAddress = FirstPixelOffset + y * ScanlineWidth;
        u32* top = &ColorBuffer[rowAddress + xStart];
        const u32* bottom = top + BufferSize;
        const u32* attributes = &AttrBuffer[rowAddress + xStart];
        int remaining = xEnd - xStart;

        NDS4MiSTerApplyAntiAliasScanline(
            top, bottom, attributes, remaining);
    }
}

void SoftRenderer3D::RecordPaletteDiagnostic(PaletteDiagnostic& d)
{
    d.Valid = true;
    std::copy_n(GPU.VRAMCNT, 9, d.Banks);
    std::copy_n(GPU.VRAMMap_TexPal, 8, d.Mapping);
    d.PhysicalGNonzero = d.FlatNonzero = 0;
    for (unsigned i = 0; i < sizeof(GPU.VRAM_G); i += 2)
        d.PhysicalGNonzero += (*reinterpret_cast<const u16*>(&GPU.VRAM_G[i]) & 0x7fff) != 0;
    for (unsigned i = 0; i < sizeof(GPU.VRAMFlat_TexPal); i += 2)
        d.FlatNonzero += (*reinterpret_cast<const u16*>(&GPU.VRAMFlat_TexPal[i]) & 0x7fff) != 0;
}

void SoftRenderer3D::RecordPalettePhase215()
{
    if (Parent.StageProfileEnabled) RecordPaletteDiagnostic(PaletteAt215);
}

bool SoftRenderer3D::DumpCompletedInputs(const char* path) const
{
    // Diagnostic caller is the replay owner, after 2D consumed row 96.
    // Do not wait on or reset a semaphore, refresh a cache, or read worker
    // state until this exact frame's completion was already consumed.
    if (!FullFrameCompletion || !RenderFrameFinished) return false;
    std::ostringstream out;
    out << "H3D_COMPLETED_INPUTS_V1\n"
        << "prepared=" << CurrentPolygonCount
        << " latched=" << GPU3D.RenderNumPolygons
        << " identical=" << FrameIdentical
        << " canceled=" << RenderFrameCanceled.load(std::memory_order_relaxed)
        << " dual=" << DualCoreRaster
        << " cache=" << UseTextureCache
        << " sparse=" << SparseClearEnabled
        << " guest_disp=" << GPU3D.RenderDispCnt
        << " effective_disp=" << EffectiveDispCnt
        << " disabled_effect_bits=" << DisabledEffectBits
        << " drop_shadows=" << DropShadows
        << " xpos=" << GPU3D.RenderXPos << '\n';
    out << "viewport=";
    for (auto value : GPU3D.Viewport) out << value << ',';
    out << "\nprojection=";
    for (auto value : GPU3D.ProjMatrix) out << value << ',';
    out << "\nposition=";
    for (auto value : GPU3D.PosMatrix) out << value << ',';
    out << '\n';
    // Include rejected geometry: otherwise an all-degenerate frame contains
    // no polygon evidence in this explicitly armed diagnostic.
    for (unsigned i = 0; i < std::min(32u, GPU3D.RenderNumPolygons); ++i)
    {
        const auto* p = GPU3D.RenderPolygonRAM[i];
        if (!p) continue;
        out << "latched_polygon=" << i << " degenerate=" << p->Degenerate
            << " vertices=" << p->NumVertices << " bounds="
            << p->XTop << ',' << p->XBottom << ',' << p->YTop << ',' << p->YBottom
            << " texparam=" << std::hex << p->TexParam << " palette="
            << p->TexPalette << " attr=" << p->Attr << std::dec << '\n';
        for (unsigned v = 0; v < std::min(10u, p->NumVertices); ++v)
        {
            const auto& a = *p->Vertices[v];
            out << " latched_vertex=" << v << " xy=" << a.FinalPosition[0]
                << ',' << a.FinalPosition[1] << " position=";
            for (auto value : a.Position) out << value << ',';
            out << " uv=" << a.TexCoords[0] << ',' << a.TexCoords[1] << '\n';
        }
    }
    out << "upload_snapshot=" << PreserveUploadSnapshot
        << " trace=" << UploadTraceEnabled
        << " held=" << std::hex << UploadAtStart.Held
        << " expired=" << UploadAtStart.Expired
        << " reassigned=" << UploadAtStart.Reassigned << " banks=";
    for (auto v : UploadBanksAtStart) out << unsigned(v) << ',';
    out << " textures=";
    for (auto v : UploadTextureMapping) out << v << ',';
    out << " palettes=";
    for (auto v : UploadPaletteMapping) out << v << ',';
    out << std::dec << " texture_age=";
    for (auto v : UploadAtStart.TextureAge) out << unsigned(v) << ',';
    out << " palette_age=";
    for (auto v : UploadAtStart.PaletteAge) out << unsigned(v) << ',';
    out << '\n';
    for (const auto& entry : {std::make_pair("215", &PaletteAt215),
                              std::make_pair("start", &PaletteAtStart)})
    {
        const auto& d = *entry.second;
        out << "palette_phase=" << entry.first << " valid=" << d.Valid << " banks=" << std::hex;
        for (auto v : d.Banks) out << unsigned(v) << ',';
        out << " mapping=";
        for (auto v : d.Mapping) out << v << ',';
        out << std::dec << " physical_g_rgb=" << d.PhysicalGNonzero
            << " flat_rgb=" << d.FlatNonzero << '\n';
    }
    std::vector<const u32*> textures;
    for (int i = 0; i < CurrentPolygonCount; ++i)
    {
        const auto& rp = PolygonList[i];
        const auto& ps = rp.PixelState;
        const auto& p = *rp.PolyData;
        const auto found = std::find(textures.begin(), textures.end(), ps.TexturePixels);
        const auto textureId = found - textures.begin();
        if (found == textures.end())
        {
            textures.push_back(ps.TexturePixels);
            const unsigned size = ps.TexturePixels ?
                unsigned(ps.TextureWidth) * unsigned(ps.TextureHeight) : 0;
            // Inspect small textures completely. A regular sparse stride
            // repeatedly selects tile borders and can miss opaque interiors.
            const unsigned samples = std::min(size, 65536u);
            unsigned count = 0, rgb = 0, alpha = 0;
            u64 hash = 1469598103934665603ULL;
            for (unsigned t = 0; t < samples; ++t)
            {
                const unsigned index = size <= 65536 ? t :
                    ((t * 65537u) & (size - 1));
                const u32 v = ps.TexturePixels[index];
                ++count; rgb += (v & 0x00ffffffu) != 0; alpha += (v >> 24) != 0;
                hash = (hash ^ v) * 1099511628211ULL;
            }
            out << "texture=" << textureId << " size=" << size
                << " count=" << count << " rgb=" << rgb << " alpha=" << alpha
                << " hash=" << std::hex << hash << std::dec << '\n';
        }
        out << "polygon=" << i << " texture=" << textureId
            << " texparam=" << std::hex << p.TexParam << " palette=" << p.TexPalette
            << " attr=" << p.Attr << " prepared_attr=" << rp.PolyAttr << std::dec
            << " mode=" << unsigned(ps.BlendMode) << " alpha=" << unsigned(ps.PolyAlpha)
            << " enabled=" << ps.TextureEnabled << " format=" << unsigned(ps.TextureFormat)
            << " bounds=" << p.XTop << ',' << p.XBottom << ',' << p.YTop << ',' << p.YBottom
            << " shadow=" << p.IsShadowMask << ',' << p.IsShadow << '\n';
        unsigned coloredVertices = 0;
        for (unsigned v = 0; v < p.NumVertices; ++v)
            coloredVertices += (p.Vertices[v]->FinalColor[0] |
                p.Vertices[v]->FinalColor[1] | p.Vertices[v]->FinalColor[2]) != 0;
        out << " vertices=" << p.NumVertices << " rgb=" << coloredVertices << '\n';
        for (unsigned v = 0; i < 4 && v < p.NumVertices; ++v)
        {
            const auto& a = *p.Vertices[v];
            out << " vertex=" << v << " xy=" << a.FinalPosition[0] << ',' << a.FinalPosition[1]
                << " color=" << a.FinalColor[0] << ',' << a.FinalColor[1] << ',' << a.FinalColor[2]
                << " uv=" << a.TexCoords[0] << ',' << a.TexCoords[1]
                << " zw=" << p.FinalZ[v] << ',' << p.FinalW[v] << '\n';
        }
    }
    return WriteBounded3DDiagnostic(path, out.str());
}

void SoftRenderer3D::FinishDeferredColorClear()
{
    if (!FpgaColorClearPending) return;
    for (int y = 0; y < VisibleScanlines; ++y)
        std::fill_n(ColorBuffer + FirstPixelOffset + y * ScanlineWidth, 256, FpgaClearColor);
    FpgaColorClearPending = false;
}

void SoftRenderer3D::ClearBuffers(bool allowDeferredColor)
{
    TransparentBorderReady = false;
    FinishDeferredColorClear();
    // A successful ordinary FPGA job only writes the CPU's color plane and
    // stencil bytes. Its constant clear depth and polygon attributes survive.
    // Consume this fact before any possible software raster or cancellation.
    const bool metadataAlreadyClear = FpgaKeptClearMetadata;
    FpgaKeptClearMetadata = false;
    ClearAtRaster = false;
    u32 clearz = ((GPU3D.RenderClearAttr2 & 0x7FFF) * 0x200) + 0x1FF;
    u32 polyid = GPU3D.RenderClearAttr1 & 0x3F000000; // this sets the opaque polygonID

    const bool clearImage = EffectiveDispCnt & (1<<14);
    const bool reuseConstantClear = SparseClearEnabled &&
        SparseClearStateValid && !clearImage &&
        SparseClearAttr1 == GPU3D.RenderClearAttr1 &&
        SparseClearAttr2 == GPU3D.RenderClearAttr2;

    if (reuseConstantClear)
    {
        // RenderPolygonScanline expands these bounds before any possible
        // color/depth/attribute write. ScanlineFinalPass also expands them
        // for the only full-row write case (fogging the clear background).
        // Dual-core workers own disjoint rows, and cancellation joins them
        // before another frame starts, so the completed bounds are stable.
        u32 r = (GPU3D.RenderClearAttr1 << 1) & 0x3E; if (r) r++;
        u32 g = (GPU3D.RenderClearAttr1 >> 4) & 0x3E; if (g) g++;
        u32 b = (GPU3D.RenderClearAttr1 >> 9) & 0x3E; if (b) b++;
        u32 a = (GPU3D.RenderClearAttr1 >> 16) & 0x1F;
        const u32 color = r | (g << 8) | (b << 16) | (a << 24);
        polyid |= (GPU3D.RenderClearAttr1 & 0x8000);

        // The preceding ordinary FPGA frame dirtied the whole color plane.
        // Standard command encoding reads only the first color of each row.
        // On any return to software, restore the rest before raster or display.
        if (allowDeferredColor && metadataAlreadyClear && FullFrameCompletion &&
            !BackgroundSoftwareFrame && !BackgroundSpansActive && !AlternateRows && !Quarter && !Tiny)
        {
            FpgaClearColor = color;
            FpgaColorClearPending = true;
            for (int y = 0; y < VisibleScanlines; ++y)
                ColorBuffer[FirstPixelOffset + y * ScanlineWidth] = color;
            std::fill_n(FinalPassMinX, VisibleScanlines, 256);
            std::fill_n(FinalPassMaxX, VisibleScanlines, 0);
            return;
        }

        // BackgroundSoftwareFrame commits this pass to software before FPGA
        // admission. Keep the saved dirty interval even if setup resets the
        // damage bounds. Each worker clears only the segment it will draw.
        // NSMB's full-resolution software path draws each pixel in exactly
        // one worker. Clear last frame's dirty span as the worker enters
        // that row so the three planes stay in cache for depth and blending.
        // An FPGA job needs its clear before command generation. Only use
        // this path when the current admission policy excludes such a job.
        const bool clearOwnedRows = GPU3D.NarrowOverlaySpansEnabled() &&
            GPU3D.FixedWProjectionEnabled() && FullFrameCompletion &&
            !AlternateRows && !Quarter && !Tiny && !BackgroundRowsPrepared &&
            !(EffectiveDispCnt & ((1u << 4) | (1u << 5))) &&
            !metadataAlreadyClear && (!fpga3d::available() ||
                (fpga3d::adaptiveAdmission && FpgaAdmission.cooldown));
        ClearAtRaster = clearOwnedRows ||
            (BackgroundSoftwareFrame && BackgroundSpanFrame &&
             GPU3D.IntegralTextureSpansEnabled() && GPU3D.DrawPositionReuseEnabled());
        if (ClearAtRaster)
        {
            RasterClearColor = color;
            RasterClearDepth = clearz;
            RasterClearAttr = polyid;
            std::fill_n(PendingClearRows, VisibleScanlines, PendingClearSpan{});
        }

        for (int y = 0; y < VisibleScanlines; y++)
        {
            // DuplicateAlternateRows will restore these words from the
            // cleared sampled row. Preserve old bounds until both copies
            // complete, including a cancellation before either pass.
            if (BackgroundReuse[y] || (AlternateRows && (y & (RowStep() - 1)))) continue;
            const int start = BackgroundSpansActive ?
                std::max<int>(FinalPassMinX[y], BackgroundDirtyStart[y]) : FinalPassMinX[y];
            const int end = BackgroundSpansActive ?
                std::min<int>(FinalPassMaxX[y], BackgroundDirtyEnd[y]) : FinalPassMaxX[y];
            if (ClearAtRaster)
                PendingClearRows[y] = {static_cast<u16>(start), static_cast<u16>(end)};
            else if (start < end)
            {
                const u32 pixeladdr = FirstPixelOffset +
                    y * ScanlineWidth + start;
                const int count = end - start;
                std::fill_n(&ColorBuffer[pixeladdr], count, color);
                if (!metadataAlreadyClear)
                {
                    std::fill_n(&DepthBuffer[pixeladdr], count, clearz);
                    std::fill_n(&AttrBuffer[pixeladdr], count, polyid);
                }
            }
            // Cached pixels still carry old damage. Keep that coverage for a
            // later miss, including when sparse clearing is enabled.
            if (!BackgroundSpansActive)
            {
                FinalPassMinX[y] = 256;
                FinalPassMaxX[y] = 0;
            }
        }
        return;
    }

    for (int y = 0; y < VisibleScanlines; y++)
    {
        if (BackgroundReuse[y] || BackgroundSpansActive) continue;
        FinalPassMinX[y] = 256;
        FinalPassMaxX[y] = 0;
    }

    // fill screen borders for edge marking

    for (int x = 0; x < ScanlineWidth; x++)
    {
        ColorBuffer[x] = 0;
        DepthBuffer[x] = clearz;
        AttrBuffer[x] = polyid;
    }

    for (int x = ScanlineWidth; x < ScanlineWidth*193; x+=ScanlineWidth)
    {
        ColorBuffer[x] = 0;
        DepthBuffer[x] = clearz;
        AttrBuffer[x] = polyid;
        ColorBuffer[x+257] = 0;
        DepthBuffer[x+257] = clearz;
        AttrBuffer[x+257] = polyid;
    }

    for (int x = ScanlineWidth*193; x < ScanlineWidth*194; x++)
    {
        ColorBuffer[x] = 0;
        DepthBuffer[x] = clearz;
        AttrBuffer[x] = polyid;
    }

    // clear the screen

    if (clearImage)
    {
        u8 xoff = (GPU3D.RenderClearAttr2 >> 16) & 0xFF;
        u8 yoff = (GPU3D.RenderClearAttr2 >> 24) & 0xFF;

        for (int y = 0; y < ScanlineWidth*192; y+=ScanlineWidth)
        {
            for (int x = 0; x < 256; x++)
            {
                const u8 sampledX = Quarter ? u8(((GPU3D.RenderClearAttr2 >> 16) & 0xff) + (Tiny ? 4 : 2) * x) : xoff;
                u16 val2 = GPU.ReadVRAMFlat_Texture<u16>(0x40000 + (yoff << 9) + (sampledX << 1));
                u16 val3 = GPU.ReadVRAMFlat_Texture<u16>(0x60000 + (yoff << 9) + (sampledX << 1));

                // TODO: confirm color conversion
                u32 r = (val2 << 1) & 0x3E; if (r) r++;
                u32 g = (val2 >> 4) & 0x3E; if (g) g++;
                u32 b = (val2 >> 9) & 0x3E; if (b) b++;
                u32 a = (val2 & 0x8000) ? 0x1F000000 : 0;
                u32 color = r | (g << 8) | (b << 16) | a;

                u32 z = ((val3 & 0x7FFF) * 0x200) + 0x1FF;

                u32 pixeladdr = FirstPixelOffset + y + x;
                ColorBuffer[pixeladdr] = color;
                DepthBuffer[pixeladdr] = z;
                AttrBuffer[pixeladdr] = polyid | (val3 & 0x8000);

                xoff++;
            }

            yoff++;
        }
        SparseClearStateValid = false;
    }
    else
    {
        // TODO: confirm color conversion
        u32 r = (GPU3D.RenderClearAttr1 << 1) & 0x3E; if (r) r++;
        u32 g = (GPU3D.RenderClearAttr1 >> 4) & 0x3E; if (g) g++;
        u32 b = (GPU3D.RenderClearAttr1 >> 9) & 0x3E; if (b) b++;
        u32 a = (GPU3D.RenderClearAttr1 >> 16) & 0x1F;
        u32 color = r | (g << 8) | (b << 16) | (a << 24);

        polyid |= (GPU3D.RenderClearAttr1 & 0x8000);

        for (int y = 0; y < ScanlineWidth*192; y+=ScanlineWidth)
        {
            const int line = y / ScanlineWidth;
            if (BackgroundReuse[line]) continue;
            const int first = BackgroundSpansActive ? BackgroundDirtyStart[line] : 0;
            const int end = BackgroundSpansActive ? BackgroundDirtyEnd[line] : 256;
            for (int x = first; x < end; x++)
            {
                u32 pixeladdr = FirstPixelOffset + y + x;
                ColorBuffer[pixeladdr] = color;
                DepthBuffer[pixeladdr] = clearz;
                AttrBuffer[pixeladdr] = polyid;
            }
        }
        SparseClearStateValid = SparseClearEnabled;
        SparseClearAttr1 = GPU3D.RenderClearAttr1;
        SparseClearAttr2 = GPU3D.RenderClearAttr2;
    }
}

int SoftRenderer3D::SetupRenderPolygons(Polygon** polygons, int npolys, bool clearedFrame,
    bool* fogSource)
{
    const auto setupStarted =
        renderer3DProfileStarted(Parent.StageProfileEnabled);
    TextureBindingCache textureBinding;
    // Keep reduced-resolution modes on their established layer behavior.
    // The isolated hardware gain was in Native mode.
    LowerLayerBufferSize = SingleLayerAAOff && !AlternateRowsRequested &&
        !QuarterRequested && !TinyRequested && !(EffectiveDispCnt & (1u << 4))
        ? 0 : BufferSize;
#if NDS4MISTER_NATIVE_SHADOW_SINGLE_LAYER
    const bool singleLayerShadows = GPU3D.NativeShadowSingleLayerEligible();
#endif
    OmitEmptyOverlayDamage = false;
    RectangleTextureXCount = 0;
    const bool prepareTextureX = UseRectangleTextureX && !FpgaEmitting &&
        !AlternateRows && !Quarter && !Tiny;
    if (prepareTextureX && !RectangleTextureXRows)
        RectangleTextureXRows = std::make_unique<std::array<u16, 256>[]>(
            MaxRectangleTextureXRows);
    int j = 0;
    for (int i = 0; i < npolys; i++)
    {
        if (polygons[i]->Degenerate) continue;
        if (DropShadows &&
            (polygons[i]->IsShadowMask || polygons[i]->IsShadow)) continue;
        // Default retains the established two-layer stencil semantics.
        // The experimental native AA-off path retains top-layer stencil and
        // shadows, but has no displayed consumer of backing-layer pixels.
        if (polygons[i]->IsShadowMask || polygons[i]->IsShadow)
#if NDS4MISTER_NATIVE_SHADOW_SINGLE_LAYER
            if (!singleLayerShadows)
#endif
            LowerLayerBufferSize = BufferSize;
        SetupPolygon(&PolygonList[j], polygons[i], textureBinding);
        if (fogSource && (PolygonList[j].PolyAttr & (1u << 15)))
        {
            // A texture modulated with a partial polygon alpha cannot
            // produce an opaque fragment. PlotTranslucentPixel preserves
            // fog only if it was already present at the destination.
            const auto& rp = PolygonList[j];
            const auto& ps = rp.PixelState;
            if (!rp.TileFirstAlphaRow || ps.FlatRectangle || !ps.CachedModulate ||
                ps.Wireframe || ps.PolyAlpha >= 31 || !ps.PolyAlpha)
                *fogSource = true;
        }
        if (prepareTextureX) PrepareRectangleTextureX(&PolygonList[j]);
        ++j;
    }
    CurrentPolygonCount = j;
    UseScanlinePolygonLists = j > ScheduledPolygonThreshold;
#if defined(__ARM_NEON)
    FrontOverlay = nullptr;
    if (UseScanlinePolygonLists && !LowerLayerBufferSize && UseSpriteTiles)
        PrepareTileRuns(j, GPU3D.IntegralTextureSpansEnabled() && clearedFrame &&
                        FullFrameCompletion && !(EffectiveDispCnt & (1u << 14)));
    if (GPU3D.CoveredSpriteTilesEnabled() && UseScanlinePolygonLists && !LowerLayerBufferSize && UseSpriteTiles &&
        !GPU3D.IntegralTextureSpansEnabled() && TextureCache.Loader().TrackOpacity &&
        FullFrameCompletion && clearedFrame && !FpgaEmitting && !AlternateRows && !BackgroundRowsPrepared &&
        !(EffectiveDispCnt & (1u << 4)))
        PrepareCoveredTileRows(j);
#endif
    SoftwareScheduleCulled = false;
    const bool omitCoveredTiles = GPU3D.VisibleTileSchedulingEnabled() && UseScanlinePolygonLists &&
        clearedFrame && FullFrameCompletion && !LowerLayerBufferSize && !BackgroundRowsPrepared &&
        !FpgaEmitting && !AlternateRows && !(EffectiveDispCnt & 16) && GPU3D.RenderAlphaRef < 31 &&
        TextureCache.Loader().TrackOpacity &&
        std::none_of(polygons, polygons + npolys, [](const Polygon* p) { return p->IsShadow || p->IsShadowMask; });
    DirectRasterOrder = false;
#if defined(__ARM_NEON) && !NDS4MISTER_NATIVE_SHADOW_SINGLE_LAYER
    // Only the native full-frame NSMB two-worker path supplies fogSource.
    // Above the compact producer limit, dense software pictures need only
    // vertical extents. A hardware attempt may still request the full lists.
    if (fogSource && j > 768 && DualCoreRaster && UseScanlinePolygonLists &&
        !LowerLayerBufferSize && !FrontOverlay && !omitCoveredTiles &&
        !Parent.StageProfileEnabled && !FpgaEmitting)
    {
        // Merge direct-order eligibility and vertical bounds. The ordinary
        // list builder rebuilds all bounds if even one tile needs it.
        bool direct=true;
        for (int i=0; i<j; ++i)
        {
            const auto& p=*PolygonList[i].PolyData;
            if (PolygonList[i].PixelState.TileRunLength || p.IsShadowMask || p.IsShadow)
            {
                direct=false;
                break;
            }
            int first=std::clamp(p.YTop,0,VisibleScanlines);
            int end=std::clamp(p.YBottom,0,VisibleScanlines);
            if (p.YBottom<p.YTop) first=end=0;
            else if (p.YBottom==p.YTop && p.YTop>=0 && p.YTop<VisibleScanlines)
                end=first+1;
            PolygonFirstScanline[i]=u8(first);
            PolygonEndScanline[i]=u8(end);
        }
        if (direct) {
        ActivePolygonMaskWords=(j+31)/32;
        DirectRasterOrder=true;
        return j;
        }
    }
#endif
    const u32 polygonScanlines =
        (UseScanlinePolygonLists || Parent.StageProfileEnabled) ?
            BuildScanlinePolygonLists(j, omitCoveredTiles) : 0;
    if (Parent.StageProfileEnabled)
    {
        Parent.StageProfile.ThreeDSetupNs +=
            renderer3DProfileElapsedNs(setupStarted);
        ++Parent.StageProfile.ThreeDPolygonFrames;
        Parent.StageProfile.ThreeDPolygons += static_cast<u64>(j);
        Parent.StageProfile.ThreeDPolygonScanlines += polygonScanlines;
        Parent.StageProfile.ThreeDMaxPolygons = std::max(
            Parent.StageProfile.ThreeDMaxPolygons, static_cast<u64>(j));
        Parent.StageProfile.ThreeDScheduledPolygonFrames +=
            UseScanlinePolygonLists;
    }
    return j;
}

u64 SoftRenderer3D::RenderScanlineBand(
    s32 firstLine, s32 endLine, RendererPolygon* polygonList,
    u32* activePolygonMask, bool& prevIsShadowMask, u8* stencilBuffer,
    s32 clipStartX, s32 clipEndX,
    u16* finalPassMinX, u16* finalPassMaxX)
{
    const auto started = renderer3DProfileStarted(Parent.StageProfileEnabled);
#if !NDS4MISTER_NATIVE_SHADOW_SINGLE_LAYER
    // In a single-layer, non-stencil band, rows are independent. Walk the
    // union of a few rows' active masks once in submission order. Every
    // polygon still advances from top to bottom, and every pixel sees the
    // original draw order. Edge marking and fog remain in the final pass.
    const bool queued=ParallelRasterBandQueueFrame_.load(std::memory_order_relaxed);
    // Plain Y splits have one owner per row. A polygon with one owner
    // uses its original cursor. Only crossings need independent copies.
    // NSMB can share the eight-row walk when there are no sprite runs
    // or overlay dependencies. Keep split ownership and each row's exact
    // submission order. The setup pass finalized the run lengths before
    // starting either band, and only edge cursors advance during drawing.
    const bool yBands=DualCoreRaster && !queued &&
        !ParallelRasterXPartitionFrame_.load(std::memory_order_relaxed) &&
        clipStartX==0 && clipEndX==256 && (firstLine!=0 || endLine!=VisibleScanlines);
#if defined(__ARM_NEON)
    // A Y split assigns each scanline to just one worker. With no
    // stencil, overlay dependencies or linked tile runs, process each
    // polygon once per worker, maintaining draw order at every pixel.
    // Once both sides of a two-pixel strip are vertical, the coordinates
    // depend only on the absolute row. Move the wrap and edge checks out
    // of the per-row renderer without changing either pixel's draw order.
    const auto drawPairBand = [&](RendererPolygon* rp, int first, int stop) {
        const auto& state = rp->PixelState;
        if (stop - first < 2 || state.TextureWrapFlags != 1 ||
            !state.TexturePixels || LowerLayerBufferSize)
            return false;
        const auto& p = *rp->PolyData;
        const auto& v = p.Vertices;
        const s32 a = v[0]->FinalPosition[1], b = v[3]->FinalPosition[1];
        if (first < std::max(a,b) || stop > p.YBottom ||
            12 * (stop - 1 - p.YTop) >= state.TextureHeight * 16)
            return false;
        if (first >= rp->NextEdgeY) AdvancePolygonEdges(rp, first);
        if (rp->CurVL != 0 || rp->NextVL != 1 || rp->CurVR != 3 || rp->NextVR != 2 ||
            rp->XR != rp->XL + 2 || rp->SlopeL.Increment || rp->SlopeR.Increment ||
            rp->XL < 0 || rp->XR > 256 || stop > rp->NextEdgeY)
            return false;
        prevIsShadowMask = false;
        const u32 x = rp->XL;
        const s32 z = p.FinalZ[0];
        const s32 writeZ = p.Attr & (1u << 11) ? z : -1;
        const u32 attr = rp->PolyAttr;
        const u32 col = (v[0]->TexCoords[0] >> 4) & state.TextureWidthMask;
        const u32* tex0 = state.TexturePixels + col;
        const u32* tex1 = state.TexturePixels + ((col + 1) & state.TextureWidthMask);
        const unsigned shift = state.TextureWidthShift;
        u32 t0 = 12 * (first - a);
        u32 t1 = 6 * (first + first - a - b);
        u32 addr = FirstPixelOffset + first * ScanlineWidth + x;
        for (int y = first; y < stop; ++y, t0+=12, t1+=12, addr+=ScanlineWidth)
        {
            const u32 flags = attr | (y == p.YTop ? 4u : y == p.YBottom-1 ? 8u : 0u);
            const auto plot = [&](u32 dst, u32 texel, u32 side) {
                const u32 alpha = texel >> 24;
                if (alpha <= GPU3D.RenderAlphaRef ||
                    !DepthTest_LessThan_FrontFacing(DepthBuffer[dst], z, AttrBuffer[dst])) return;
                const u32 color = texel & 0xff3f3f3fu;
                if (alpha == 31)
                {
                    ColorBuffer[dst] = color;
                    DepthBuffer[dst] = z;
                    AttrBuffer[dst] = flags | side;
                }
                else PlotTranslucentPixel(dst, color, writeZ, attr, false);
            };
            plot(addr, tex0[(t0 >> 4) << shift], 1);
            plot(addr+1, tex1[(t1 >> 4) << shift], 2);
            finalPassMinX[y] = std::min<u16>(finalPassMinX[y],x);
            finalPassMaxX[y] = std::max<u16>(finalPassMaxX[y],x+2);
        }
        while (first+8 <= stop)
        {
            first += 8;
            rp->SlopeL.AdvanceVerticalTo(first);
            rp->SlopeR.AdvanceVerticalTo(first);
        }
        while (first++ < stop)
        {
            rp->SlopeL.Step();
            rp->SlopeR.Step();
        }
        return true;
    };
    if (DirectRasterOrder)
    {
        assert(yBands && !LowerLayerBufferSize && !FpgaEmitting);
        const bool second=polygonList==ParallelPolygonList.get();
        if (ClearAtRaster)
            for (int y=firstLine; y<endLine; ++y)
                ClearRasterRow(y,0,256);
        for (int i=0; i<CurrentPolygonCount; ++i)
        {
            if (!(i&15) && CancelRasterIfRequested())
                break;
            const int top=PolygonFirstScanline[i];
            const int begin=std::max(firstLine,top);
            const int stop=std::min(endLine,int(PolygonEndScanline[i]));
            if (begin>=stop) continue;
            // The lower worker owns the original cursor if the shape
            // starts in its band. A crossing has a separate cursor.
            RendererPolygon* rp=second && top>=firstLine ?
                &PolygonList[i] : &polygonList[i];
            if (rp->PixelState.VerticalPair)
            {
                // The upper edge may slope for a few rows. Use the
                // ordinary coverage rules there, then process the two
                // vertical edges for the remainder of this worker's band.
                const auto& v = rp->PolyData->Vertices;
                const int edge = std::max(v[0]->FinalPosition[1], v[3]->FinalPosition[1]);
                int y = begin;
                while (y < stop && y < edge)
                    RenderPolygonScanline(rp,y++,prevIsShadowMask,stencilBuffer,
                        0,256,finalPassMinX,finalPassMaxX);
                if (!drawPairBand(rp,y,stop))
                    while (y < stop)
                        RenderPolygonScanline(rp,y++,prevIsShadowMask,stencilBuffer,
                            0,256,finalPassMinX,finalPassMaxX);
                continue;
            }
            const u32 base=rp->PixelState.OverlayRowBase;
            if (!base || !OmitEmptyOverlayDamage)
            {
                for (int y=begin; y<stop; ++y)
                    RenderPolygonScanline(rp,y,prevIsShadowMask,stencilBuffer,
                        0,256,finalPassMinX,finalPassMaxX);
                continue;
            }
            for (int y=begin;y<stop;)
            {
                if (y+8<=stop && y+8<=rp->NextEdgeY)
                {
                    const u32 mask=rp->PixelState.TextureHeightMask;
                    const u32 line=(base-1u+y)&mask;
                    if (line+7<=mask)
                    {
                        const u32* alpha=rp->TileFirstAlphaRow+line;
                        const auto any=vorrq_u32(vld1q_u32(alpha),vld1q_u32(alpha+4));
                        const auto both=vorr_u32(vget_low_u32(any),vget_high_u32(any));
                        if (!(vget_lane_u32(both,0)|vget_lane_u32(both,1)))
                        {
                            prevIsShadowMask=false;
                            y+=8;
                            rp->SlopeL.AdvanceVerticalTo(y);
                            rp->SlopeR.AdvanceVerticalTo(y);
                            continue;
                        }
                    }
                }
                RenderPolygonScanline(rp,y++,prevIsShadowMask,stencilBuffer,
                    0,256,finalPassMinX,finalPassMaxX);
            }
        }
        return Parent.StageProfileEnabled ? renderer3DProfileElapsedNs(started) : 0;
    }
    // Independent full rows retain polygon order, including linked
    // tile draws. Retained pixels and stencil/AA dependencies use
    // the existing scanline path.
    const bool dawnRows = yBands && GPU3D.IsPositionalDamageProbeEligible() &&
        GPU3D.OccludedSpanCullingEnabled() && FullFrameCompletion && UseSpriteRasterSpans &&
        EffectiveDispCnt == 9 && !LowerLayerBufferSize && !Quarter && !Tiny &&
        !BackgroundSpansActive && !SoftwareScheduleCulled && UseScanlinePolygonLists &&
        std::none_of(PolygonList, PolygonList+CurrentPolygonCount, [](const RendererPolygon& p) {
            return p.PolyData->IsShadow || p.PolyData->IsShadowMask;
        });
    const bool nsmbRows=yBands && UseSpriteRasterSpans && FullFrameCompletion &&
        GPU3D.NarrowOverlaySpansEnabled() && GPU3D.FixedWProjectionEnabled() &&
        !LowerLayerBufferSize && UseScanlinePolygonLists && !Quarter && !Tiny &&
        !FrontOverlay && !SoftwareScheduleCulled && !(EffectiveDispCnt & 16u) &&
        std::none_of(PolygonList, PolygonList+CurrentPolygonCount,
            [](const RendererPolygon& p){ return p.PixelState.TileRunLength!=0; });
#else
    constexpr bool nsmbRows=false, dawnRows=false;
#endif
    const bool splitRows=yBands && (GPU3D.VectorWDepthEnabled() || nsmbRows || dawnRows);
    if ((splitRows || (GPU3D.ColumnRunsEnabled() && queued)) &&
        !LowerLayerBufferSize && UseScanlinePolygonLists &&
        (nsmbRows || dawnRows || (!UseSpriteTiles && !UseSpriteRasterSpans)) &&
        !AlternateRows && !FpgaEmitting &&
        (!BackgroundRowsPrepared || dawnRows) && !BackgroundSpansActive && (nsmbRows || dawnRows || !ClearAtRaster))
    {
        int start=firstLine, end=endLine;
        if (queued)
        {
            int band=0;
            while (band+1 < RasterBandCount && firstLine>=RasterBandBoundaries[band+1]) ++band;
            start=RasterBandBoundaries[band];
            end=RasterBandBoundaries[band+1];
            assert(firstLine>=start && endLine<=end);
        }
        const bool second=polygonList==ParallelPolygonList.get();
        const int rows=splitRows ? 8 : 12;
        const bool directDawn = dawnRows && !GPU3D.ColumnRunsEnabled() &&
            !GPU3D.VectorWDepthEnabled() && !GPU3D.NarrowOverlaySpansEnabled();
        for (int first=firstLine;first<endLine;first+=rows)
        {
            const int last=std::min(first+rows,endLine);
            // A Y split gives each group to exactly one worker. Clear the
            // previous image's dirty spans once, including rows that become
            // empty. Preserve the saved bounds until the whole job finishes.
            if (ClearAtRaster)
                for (int y=first; y<last; ++y)
                    ClearRasterRow(y,clipStartX,clipEndX);
            const auto remove=[&](int a,int b) {
                for (int i=ScanlineEndOffsets[a];i<ScanlineEndOffsets[b];++i)
                {
                    const int index=ScanlineEndPolygonIndices[i];
                    activePolygonMask[index>>5]&=~(1u<<(index&31));
                }
            };
            remove(first,first+1);
            for (int i=ScanlineStartOffsets[first];i<ScanlineStartOffsets[last];++i)
            {
                const int index=ScanlineStartPolygonIndices[i];
                activePolygonMask[index>>5]|=1u<<(index&31);
            }
            for (int word=0;word<ActivePolygonMaskWords;++word)
            {
                u32 bits=activePolygonMask[word];
                if (bits && CancelRasterIfRequested())
                    return Parent.StageProfileEnabled ? renderer3DProfileElapsedNs(started) : 0;
                while (bits)
                {
                    const int index=32*word+__builtin_ctz(bits);
                    bits&=bits-1;
                    const int top=PolygonFirstScanline[index],bottom=PolygonEndScanline[index];
                    RendererPolygon* rp=second && top>=start && bottom<=end ?
                        &PolygonList[index] : &polygonList[index];
                    const int stop=std::min(bottom,last);
                    int begin=std::max(top,first);
#if defined(__ARM_NEON)
                    if (dawnRows && rp->PixelState.TileRunLength && rp->XL >= 0 &&
                        rp->XL + 16 * rp->PixelState.TileRunLength <= 256)
                    {
                        const unsigned length = rp->PixelState.TileRunLength;
                        // The first bit was consumed above. All members
                        // of a prepared run have identical vertical bounds.
                        const u32 remaining = ((1u << length) - 2u) << (index & 31);
                        if ((bits & remaining) == remaining)
                        {
                            // Each member covers a disjoint 16-pixel interval. Keep
                            // the source and stride hot across this worker's Y band.
                            prevIsShadowMask = false;
                            for (int y = begin; y < stop; ++y)
                            {
                                finalPassMinX[y] = std::min<u16>(finalPassMinX[y], rp->XL);
                                finalPassMaxX[y] = std::max<u16>(finalPassMaxX[y], rp->XL + 16 * length);
                            }
                            const auto stamp = [&](auto front) {
                                const auto* poly = rp->PolyData;
                                const int top = poly->YTop, bottom = poly->YBottom;
                                const s32 z = poly->FinalZ[0];
                                const bool reverse = rp->RectangleStepS < 0;
                                for (unsigned i = 0; i < length; ++i)
                                {
                                    const auto tile = TileSources[index+i];
                                    u32 addr = FirstPixelOffset + begin * ScanlineWidth + rp->XL + 16*i;
                                    for (int y = begin; y < stop; ++y, addr += ScanlineWidth)
                                    {
                                        const int dy = y-top;
                                        if (tile.HiddenRows & (1u << (dy & 31))) continue;
                                        const u32 rowAttr = rp->PolyAttr | (dy == 0 ? 4u : y == bottom-1 ? 8u : 0u);
                                        DrawSixteenTilePixels<decltype(front)::value>(
                                            tile.FirstRow + dy * tile.RowStride, reverse, z, rowAttr,
                                            ColorBuffer + addr, DepthBuffer + addr, AttrBuffer + addr);
                                    }
                                }
                            };
                            if (rp->DepthTest == DepthTest_LessThan_FrontFacing) stamp(std::true_type{});
                            else stamp(std::false_type{});
                            bits &= ~remaining;
                            continue;
                        }
                    }
                    if (nsmbRows && rp->PixelState.VerticalPair && stop-begin>=2)
                    {
                        // A wave strip can begin with a sloped cap. Walk it
                        // normally before attempting the vertical remainder.
                        // Keep the cap consumed even when the proof fails.
                        const auto& v=rp->PolyData->Vertices;
                        const int vertical=std::max(v[0]->FinalPosition[1],v[3]->FinalPosition[1]);
                        if (vertical<=stop-2) {
                            for (;begin<vertical;++begin)
                                RenderPolygonScanline(rp,begin,prevIsShadowMask,stencilBuffer,
                                    clipStartX,clipEndX,finalPassMinX,finalPassMaxX);
                            if (drawPairBand(rp,begin,stop)) continue;
                        }
                    }
                    // Only skip complete, non-wrapping bands. The setup proof
                    // establishes two vertical edges and a unit texture step.
                    const u32 base=rp->PixelState.OverlayRowBase;
                    if (nsmbRows && base && stop-begin==8 && stop<=rp->NextEdgeY)
                    {
                        const u32 mask=rp->PixelState.TextureHeightMask;
                        const u32 line=(base-1u+begin)&mask;
                        if (line+7<=mask)
                        {
                            const u32* alpha=rp->TileFirstAlphaRow+line;
                            const auto any=vorrq_u32(vld1q_u32(alpha),vld1q_u32(alpha+4));
                            const auto both=vorr_u32(vget_low_u32(any),vget_high_u32(any));
                            if (!(vget_lane_u32(both,0)|vget_lane_u32(both,1)))
                            {
                                // Match the scalar path even for a one-pixel seam.
                                const s32 left=std::max(0,rp->XL);
                                const s32 right=std::min(256,rp->XR+(rp->XL==rp->XR));
                                if (!OmitEmptyOverlayDamage && left<right)
                                {
                                    auto* lo=finalPassMinX+begin;
                                    auto* hi=finalPassMaxX+begin;
                                    vst1q_u16(lo,vminq_u16(vld1q_u16(lo),vdupq_n_u16(left)));
                                    vst1q_u16(hi,vmaxq_u16(vld1q_u16(hi),vdupq_n_u16(right)));
                                }
                                prevIsShadowMask=false;
                                rp->SlopeL.AdvanceVerticalTo(stop);
                                rp->SlopeR.AdvanceVerticalTo(stop);
                                continue;
                            }
                        }
                    }
#endif
                    if (directDawn && !rp->PixelState.LinearTriangle && !rp->PixelState.VerticalPair)
                    {
                        for (int y=begin;y<stop;++y)
                            RenderPolygonScanlineImpl<false,false,true>(rp,y,prevIsShadowMask,
                                stencilBuffer,0,256,finalPassMinX,finalPassMaxX);
                        continue;
                    }
                    for (int y=begin;y<stop;++y)
                        RenderPolygonScanline(rp,y,prevIsShadowMask,stencilBuffer,
                            clipStartX,clipEndX,finalPassMinX,finalPassMaxX);
                }
            }
            // Leave precisely the mask of the final row for the next tile.
            remove(first+1,last);
        }
        return Parent.StageProfileEnabled ? renderer3DProfileElapsedNs(started) : 0;
    }
#endif
    for (s32 y = firstLine; y < endLine; y++)
    {
        if (CancelRasterIfRequested()) break;
        RenderScanline(
            y, polygonList, activePolygonMask,
            prevIsShadowMask, stencilBuffer,
            clipStartX, clipEndX,
            finalPassMinX, finalPassMaxX);
    }
    return Parent.StageProfileEnabled ? renderer3DProfileElapsedNs(started) : 0;
}

SoftRenderer3D::RasterBandResult SoftRenderer3D::RenderRasterBandJobs(
    int initialBand, RendererPolygon* polygonList,
    u32* activePolygonMask, bool& prevIsShadowMask, u8* stencilBuffer)
{
    RasterBandResult result;
    int band = initialBand;
    s32 contextLine = RasterBandBoundaries[band];
    while (band < RasterBandCount)
    {
        if (CancelRasterIfRequested()) break;
        const s32 firstLine = RasterBandBoundaries[band];
        const s32 endLine = RasterBandBoundaries[band + 1];
        if (contextLine < firstLine)
        {
            RebaseRasterContext(
                firstLine, polygonList, activePolygonMask,
                prevIsShadowMask);
            result.AdvancedScanlines += firstLine - contextLine;
        }
        if (CollectRasterTileCosts)
        {
            // Time 12-row groups, not individual pixels or scanlines. Thread
            // CPU time excludes replay-worker preemption from the work model.
            // Each tile belongs to one worker, and history is read only after
            // the complete-frame fence on the following frame.
            const auto cpuNow = []() -> u64 {
#ifdef CLOCK_THREAD_CPUTIME_ID
                timespec value {};
                if (clock_gettime(CLOCK_THREAD_CPUTIME_ID, &value) == 0)
                    return u64(value.tv_sec) * 1000000000u + value.tv_nsec;
#endif
                return renderer3DClockNowNs();
            };
            for (s32 line = firstLine; line < endLine; line += RasterWorkTileLines)
            {
                const u64 started = cpuNow();
                result.RenderNs += RenderScanlineBand(
                    line, line + RasterWorkTileLines, polygonList, activePolygonMask,
                    prevIsShadowMask, stencilBuffer, 0, 256,
                    FinalPassMinX, FinalPassMaxX);
                RasterTileCosts[line / RasterWorkTileLines] =
                    static_cast<u32>(std::min<u64>(cpuNow() - started, UINT32_MAX));
            }
        }
        else
        {
            result.RenderNs += RenderScanlineBand(
                firstLine, endLine, polygonList, activePolygonMask,
                prevIsShadowMask, stencilBuffer, 0, 256,
                FinalPassMinX, FinalPassMaxX);
        }
        ++result.Jobs;
        contextLine = endLine;
        band = ParallelRasterNextBand_.fetch_add(
            1, std::memory_order_relaxed);
    }
    return result;
}

void SoftRenderer3D::RebaseRasterContext(
    s32 firstLine, RendererPolygon* polygonList,
    u32* activePolygonMask, bool& prevIsShadowMask)
{
    // A stolen band is disjoint from the preceding band rendered by this
    // worker. Replaying every skipped scanline advances the same private edge
    // state but wastes work proportional to the gap. Reconstruct the active
    // set and every crossing edge directly at the new boundary instead.
    // RasterBandQueueSafe() remains the gate for shadow/stencil state, so this
    // changes only private cursor preparation, never pixel ownership/order.
    if (UseScanlinePolygonLists)
        std::fill_n(activePolygonMask, ActivePolygonMaskWords, 0);

    const bool splitOnly = UseScanlinePolygonLists && GPU3D.ColumnRunsEnabled() &&
        !UseSpriteTiles && ParallelRasterBandQueueFrame_.load(std::memory_order_relaxed);
    for (int index = 0; index < CurrentPolygonCount; ++index)
    {
        // RenderScanline inserts all new starts on this row. At a
        // stolen job boundary rebuild only cursors crossing the cut.
        if (splitOnly && (PolygonFirstScanline[index] >= firstLine ||
                          PolygonEndScanline[index] <= firstLine)) continue;
        if (SoftwareScheduleCulled && PolygonFirstScanline[index] == PolygonEndScanline[index]) continue;
        RendererPolygon* rp = &polygonList[index];
        Polygon* polygon = rp->PolyData;
        const bool active = firstLine >= polygon->YTop &&
            (firstLine < polygon->YBottom ||
             (firstLine == polygon->YTop &&
              polygon->YBottom == polygon->YTop));
        if (!active) continue;

        if (UseScanlinePolygonLists)
            activePolygonMask[index / 32] |= 1u << (index % 32);
        if (polygon->YTop != polygon->YBottom)
        {
            SetupPolygonLeftEdge(rp, firstLine);
            SetupPolygonRightEdge(rp, firstLine);
            SetNextEdgeY(rp);
        }
    }
    prevIsShadowMask = false;
}

bool SoftRenderer3D::RasterBandQueueSafe(int npolys) const
{
    bool hasShadow = false;
    for (int index = 0; index < npolys; ++index)
    {
        const Polygon* polygon = PolygonList[index].PolyData;
        hasShadow |= polygon->IsShadowMask || polygon->IsShadow;
    }
    if (!hasShadow) return true;

    // Shadow stencil storage is scanline-local but physically reused by
    // parity. A worker that jumps over a band cannot inherit the other
    // worker's two stencil rows, so only admit a band boundary when the
    // canonical PrevIsShadowMask state is false and each reused parity row is
    // cleared by a shadow mask before a shadow polygon consumes it. This is a
    // sufficient, ordering-preserving condition; uncertain frames retain the
    // exact adaptive two-way renderer.
    bool boundaryPrevIsShadowMask[RasterBandCount] {};
    u32 activePolygonMask[PolygonMaskWords] {};
    bool canonicalPrevIsShadowMask = PrevIsShadowMask;
#if NDS4MISTER_SHADOW_WEIGHTED_BANDS
    int nextBoundary = 0;
#endif
    for (int y = 0; y < VisibleScanlines; ++y)
    {
#if NDS4MISTER_SHADOW_WEIGHTED_BANDS
        if (y == RasterBandBoundaries[nextBoundary])
            boundaryPrevIsShadowMask[nextBoundary++] =
                canonicalPrevIsShadowMask;
#else
        if ((y % RasterBandLines) == 0)
            boundaryPrevIsShadowMask[y / RasterBandLines] =
                canonicalPrevIsShadowMask;
#endif

        for (u16 i = ScanlineEndOffsets[y];
             i < ScanlineEndOffsets[y + 1]; ++i)
        {
            const int polygonIndex = ScanlineEndPolygonIndices[i];
            activePolygonMask[polygonIndex / 32] &=
                ~(1u << (polygonIndex % 32));
        }
        for (u16 i = ScanlineStartOffsets[y];
             i < ScanlineStartOffsets[y + 1]; ++i)
        {
            const int polygonIndex = ScanlineStartPolygonIndices[i];
            activePolygonMask[polygonIndex / 32] |=
                1u << (polygonIndex % 32);
        }
        for (int word = 0; word < ActivePolygonMaskWords; ++word)
        {
            u32 active = activePolygonMask[word];
            while (active)
            {
                const int polygonIndex = word * 32 + __builtin_ctz(active);
                canonicalPrevIsShadowMask =
                    PolygonList[polygonIndex].PolyData->IsShadowMask;
                active &= active - 1;
            }
        }
    }

    std::fill_n(activePolygonMask, ActivePolygonMaskWords, 0);
    bool workerPrevIsShadowMask = PrevIsShadowMask;
    bool stencilParityInitialized[2] {true, true};
#if NDS4MISTER_SHADOW_WEIGHTED_BANDS
    int band = 0;
#endif
    for (int y = 0; y < VisibleScanlines; ++y)
    {
#if NDS4MISTER_SHADOW_WEIGHTED_BANDS
        if (y != 0 && y == RasterBandBoundaries[band + 1])
        {
            ++band;
#else
        const int band = y / RasterBandLines;
        if (y != 0 && (y % RasterBandLines) == 0)
        {
#endif
            if (boundaryPrevIsShadowMask[band]) return false;
            workerPrevIsShadowMask = false;
            stencilParityInitialized[0] = false;
            stencilParityInitialized[1] = false;
        }

        for (u16 i = ScanlineEndOffsets[y];
             i < ScanlineEndOffsets[y + 1]; ++i)
        {
            const int polygonIndex = ScanlineEndPolygonIndices[i];
            activePolygonMask[polygonIndex / 32] &=
                ~(1u << (polygonIndex % 32));
        }
        for (u16 i = ScanlineStartOffsets[y];
             i < ScanlineStartOffsets[y + 1]; ++i)
        {
            const int polygonIndex = ScanlineStartPolygonIndices[i];
            activePolygonMask[polygonIndex / 32] |=
                1u << (polygonIndex % 32);
        }
        for (int word = 0; word < ActivePolygonMaskWords; ++word)
        {
            u32 active = activePolygonMask[word];
            while (active)
            {
                const int polygonIndex = word * 32 + __builtin_ctz(active);
                const Polygon* polygon =
                    PolygonList[polygonIndex].PolyData;
                if (polygon->IsShadowMask)
                {
                    if (!workerPrevIsShadowMask)
                        stencilParityInitialized[y & 1] = true;
                    workerPrevIsShadowMask = true;
                }
                else
                {
                    if (polygon->IsShadow &&
                        !stencilParityInitialized[y & 1])
                        return false;
                    workerPrevIsShadowMask = false;
                }
                active &= active - 1;
            }
        }
    }
    return true;
}

void SoftRenderer3D::PrepareParallelRasterBand(
    int npolys, s32 firstLine, bool preserveShadowState)
{
    // A polygon wholly contained in one queued band has only one
    // owner, even when that job is stolen. Only crossings need two
    // independent cursor sets. The start/end arrays are half-open.
    const bool splitOnly = UseScanlinePolygonLists && GPU3D.ColumnRunsEnabled() &&
        !UseSpriteTiles && ParallelRasterBandQueueFrame_.load(std::memory_order_relaxed);
    const bool copyVisibleRanges = UseScanlinePolygonLists && firstLine > 0 &&
        !preserveShadowState &&
        (UseSpriteRasterSpans || (GPU3D.VectorWDepthEnabled() && !UseSpriteTiles && !LowerLayerBufferSize)) &&
        !ParallelRasterBandQueueFrame_.load(std::memory_order_relaxed);
    if (splitOnly)
    {
        assert(firstLine == RasterBandBoundaries[1] && !preserveShadowState);
        static_assert(RasterBandCount == 4);
        const auto crosses = [&](int i) {
            const int first = PolygonFirstScanline[i], end = PolygonEndScanline[i];
            for (int j = 1; j < RasterBandCount; ++j)
                if (first < RasterBandBoundaries[j] && end > RasterBandBoundaries[j])
                    return true;
            return false;
        };
        for (int i = 0; i < npolys; )
        {
            while (i < npolys && !crosses(i)) ++i;
            const int begin = i;
            while (i < npolys && crosses(i)) ++i;
            if (i > begin)
                std::copy_n(PolygonList + begin, i - begin, ParallelPolygonList.get() + begin);
        }
    }
    else if (copyVisibleRanges)
    {
        // Both workers touch only polygons crossing the split. A polygon
        // starting in the lower band can keep its original prepared cursors.
        const auto crossesSplit = [&](int index) {
            return PolygonFirstScanline[index] < firstLine &&
                   PolygonEndScanline[index] > firstLine;
        };
        int i = 0;
        while (i < npolys)
        {
            while (i < npolys && !crossesSplit(i)) ++i;
            const int begin = i;
            while (i < npolys && crossesSplit(i)) ++i;
            if (i != begin)
                std::copy_n(PolygonList + begin, i - begin, ParallelPolygonList.get() + begin);
        }
    }
    else
        std::copy_n(PolygonList, npolys, ParallelPolygonList.get());
    if (UseScanlinePolygonLists)
        std::fill_n(ParallelActivePolygonMask, ActivePolygonMaskWords, 0);
    if (preserveShadowState)
    {
        std::copy_n(
            StencilBuffer, sizeof(StencilBuffer), ParallelStencilBuffer);
        ParallelPrevIsShadowMask = PrevIsShadowMask;
    }
    else
    {
        memset(ParallelStencilBuffer, 0, sizeof(ParallelStencilBuffer));
        ParallelPrevIsShadowMask = false;
    }
    if (preserveShadowState)
    {
        std::fill_n(ParallelFinalPassMinX, VisibleScanlines, 256);
        std::fill_n(ParallelFinalPassMaxX, VisibleScanlines, 0);
    }

    for (int i = 0; i < npolys; i++)
    {
        if (SoftwareScheduleCulled && PolygonFirstScanline[i] == PolygonEndScanline[i]) continue;
        if (copyVisibleRanges || splitOnly)
        {
            if (PolygonEndScanline[i] <= firstLine || PolygonFirstScanline[i] > firstLine)
                continue;
            if (PolygonFirstScanline[i] == firstLine)
            {
                ParallelActivePolygonMask[i / 32] |= 1u << (i % 32);
                continue;
            }
        }
        RendererPolygon* rp = &ParallelPolygonList[i];
        Polygon* polygon = rp->PolyData;
        const bool active = firstLine >= polygon->YTop &&
            (firstLine < polygon->YBottom ||
             (firstLine == polygon->YTop &&
              polygon->YBottom == polygon->YTop));
        if (!active) continue;

        if (UseScanlinePolygonLists)
            ParallelActivePolygonMask[i / 32] |= 1u << (i % 32);

        // Each worker owns mutable edge/interpolator state. Rebuild only the
        // polygons crossing the band boundary directly at that scanline;
        // polygons beginning later retain their normal top-edge setup.
        if (polygon->YTop != polygon->YBottom)
        {
            SetupPolygonLeftEdge(rp, firstLine);
            SetupPolygonRightEdge(rp, firstLine);
            SetNextEdgeY(rp);
        }
    }
}

u32 SoftRenderer3D::BuildRasterScanlineWork(int npolys, u32* lineWork) const
{
    // Shared bounded O(vertices+P+H) estimate for adaptive two-way splitting
    // and the optional four-job layout. Use already-prepared geometry and
    // add no work to the pixel loops.
    // NSMB's large rectangles have a short span path. General scanlines
    // also have to walk both edges and set up depth, shading and texturing.
    // Account for that work when choosing the split between the two CPUs.
    const bool setupCost = npolys >= 400 && UseSpriteRasterSpans && FullFrameCompletion &&
        GPU3D.NarrowOverlaySpansEnabled() && GPU3D.FixedWProjectionEnabled() &&
        !LowerLayerBufferSize && !Quarter && !Tiny && !AlternateRows &&
        !(EffectiveDispCnt & 16u) && !SoftwareScheduleCulled;
    s32 scanlineDelta[VisibleScanlines + 1] = {};
    for (int i = 0; i < npolys; i++)
    {
        // Dense direct raster already has exact vertical extents. For
        // tiny primitives the edge setup dominates. Estimate just the
        // worker balance here, leaving coverage and pixel math untouched.
        if (setupCost && DirectRasterOrder) {
            const int top=PolygonFirstScanline[i], end=PolygonEndScanline[i];
            if (end<=top) continue;
            if (end-top<=5 && !PolygonList[i].PixelState.FlatRectangle &&
                !PolygonList[i].PixelState.VerticalPair) {
                scanlineDelta[top]+=48;
                scanlineDelta[end]-=48;
                continue;
            }
        }
        if (SoftwareScheduleCulled && PolygonFirstScanline[i] == PolygonEndScanline[i]) continue;
        const Polygon* polygon = PolygonList[i].PolyData;
        int first = std::clamp(polygon->YTop, 0, VisibleScanlines);
        int end = std::clamp(polygon->YBottom, 0, VisibleScanlines);
        if (polygon->YBottom == polygon->YTop &&
            polygon->YTop >= 0 && polygon->YTop < VisibleScanlines)
            end = first + 1;
        if (first >= end) continue;

        s32 left = 256;
        s32 right = -1;
        for (u32 vertex = 0; vertex < polygon->NumVertices; vertex++)
        {
            const s32 x = RasterX(polygon->Vertices[vertex]);
            left = std::min(left, x);
            right = std::max(right, x);
        }
        left = std::clamp(left, 0, 255);
        right = std::clamp(right, 0, 255);
        const s32 projectedWidth = std::max(1, right - left + 1);
        const auto& state = PolygonList[i].PixelState;
        const s32 work = projectedWidth +
            (setupCost && !state.FlatRectangle && !state.VerticalPair ? 40 : 0);
        scanlineDelta[first] += work;
        scanlineDelta[end] -= work;
    }

    u32 totalWork = 0;
    s32 activeProjectedWidth = 0;
    for (int y = 0; y < VisibleScanlines; y++)
    {
        activeProjectedWidth += scanlineDelta[y];
        lineWork[y] = static_cast<u32>(activeProjectedWidth);
        totalWork += lineWork[y];
    }
    return totalWork;
}

bool SoftRenderer3D::IsFpgaLightScene(int npolys) const
{
    if (npolys < 32) return false;
    // The sum of the scanline estimate is the sum of clipped rectangle areas.
    // Admission only needs the threshold, so stop as soon as it is reached.
    u32 totalWork = 0;
    for (int i = 0; i < npolys; i++)
    {
        const Polygon* polygon = PolygonList[i].PolyData;
        int first = std::clamp(polygon->YTop, 0, VisibleScanlines);
        int end = std::clamp(polygon->YBottom, 0, VisibleScanlines);
        if (polygon->YBottom == polygon->YTop &&
            polygon->YTop >= 0 && polygon->YTop < VisibleScanlines)
            end = first + 1;
        if (first >= end) continue;

        s32 left = 256;
        s32 right = -1;
        for (u32 vertex = 0; vertex < polygon->NumVertices; vertex++)
        {
            const s32 x = RasterX(polygon->Vertices[vertex]);
            left = std::min(left, x);
            right = std::max(right, x);
        }
        left = std::clamp(left, 0, 255);
        right = std::clamp(right, 0, 255);
        const s32 projectedWidth = std::max(1, right - left + 1);
        totalWork += u32(projectedWidth) * u32(end - first);
        if (totalWork >= 32768) return false;
    }
    return true;
}

s32 SoftRenderer3D::ChooseParallelRasterSplitLine(int npolys) const
{
    u32 lineWork[VisibleScanlines] {};
    const u32 totalWork = BuildRasterScanlineWork(npolys, lineWork);
    if (totalWork == 0) return 112;

    const u32 primaryPermille = AdaptiveRasterSplit ?
        RasterBalance.PrimaryPermille() :
        NDS4MiSTerRasterBalanceController::DefaultPrimaryPermille;
    const u32 primaryTarget =
        NDS4MiSTerScalePermilleCeil(totalWork, primaryPermille);
    u32 primaryWork = 0;
    for (int y = 0; y < VisibleScanlines - 1; y++)
    {
        primaryWork += lineWork[y];
        if (primaryWork >= primaryTarget) return y + 1;
    }
    return VisibleScanlines - 1;
}

s32 SoftRenderer3D::ChooseParallelRasterSplitX(int npolys) const
{
    // Shadow/stencil ordering prevents an arbitrary worker from starting at
    // a later scanline. Both workers can instead walk every scanline and
    // polygon in canonical order while owning disjoint X intervals. Estimate
    // the pixel work in each column from the prepared polygon bounds and give
    // CPU0 the same feedback-guided share used by the established Y split.
    s32 columnDelta[257] {};
    for (int index = 0; index < npolys; ++index)
    {
        const Polygon* polygon = PolygonList[index].PolyData;
        s32 left = 256;
        s32 right = -1;
        for (u32 vertex = 0; vertex < polygon->NumVertices; ++vertex)
        {
            const s32 x = RasterX(polygon->Vertices[vertex]);
            left = std::min(left, x);
            right = std::max(right, x);
        }
        left = std::clamp(left, 0, 255);
        right = std::clamp(right, 0, 255);
        if (left > right) continue;

        const s32 firstLine = std::clamp(
            polygon->YTop, 0, VisibleScanlines);
        s32 endLine = std::clamp(
            polygon->YBottom, 0, VisibleScanlines);
        if (polygon->YBottom == polygon->YTop &&
            polygon->YTop >= 0 && polygon->YTop < VisibleScanlines)
            endLine = firstLine + 1;
        const s32 height = std::max(0, endLine - firstLine);
        if (height == 0) continue;
        columnDelta[left] += height;
        columnDelta[right + 1] -= height;
    }

    u32 columnWork[256] {};
    u64 totalWork = 0;
    s32 activeHeight = 0;
    for (s32 x = 0; x < 256; ++x)
    {
        activeHeight += columnDelta[x];
        columnWork[x] = static_cast<u32>(activeHeight);
        totalWork += columnWork[x];
    }
    if (totalWork == 0) return 128;

    const u32 primaryPermille = AdaptiveRasterSplit ?
        RasterBalance.PrimaryPermille() :
        NDS4MiSTerRasterBalanceController::DefaultPrimaryPermille;
    const u64 primaryTarget =
        (totalWork * primaryPermille + 999) / 1000;
    u64 primaryWork = 0;
    for (s32 x = 0; x < 255; ++x)
    {
        primaryWork += columnWork[x];
        if (primaryWork >= primaryTarget)
            return std::clamp<s32>(x + 1, 32, 224);
    }
    return 224;
}

void SoftRenderer3D::PrepareFpgaSpanCache(bool mapFrame, const MapTextureIndex* bindings)
{
    FpgaSpanCacheHits=FpgaSpanCacheCommands=0;
    if (GPU3D.DirectFieldCacheEnabled())
        FpgaSpanCacheEnabled = CurrentPolygonCount <= 128;
    // Count projected points while their polygon is already in the cache
    // for command preparation. Matches only gate full-key comparisons.
    const bool trackProjection = mapFrame && FpgaSpanCacheEnabled;
    std::array<u32,128> current;
    if (trackProjection) current.fill(0);
    unsigned matches = 0;
    const auto noteProjection = [&](const Polygon& poly)
    {
        const auto* v = poly.Vertices[0];
        const u32 key = u32(v->FinalPosition[0]) + (u32(v->FinalPosition[1]) << 9)
            + (u32(poly.FinalW[0]) << 17);
        // Camera movement can change depth before screen coordinates
        // round to a new pixel. Reject those matches before building keys.
        const unsigned hash = ((key ^ u32(poly.FinalZ[0])) * 2654435761u) >> 20;
        const u32 bit = 1u << (hash & 31);
        matches += (MapGeometryBuckets[hash >> 5] & bit) != 0;
        current[hash >> 5] |= bit;
    };
    // The texture bindings are final for this picture. Build the
    // invariant descriptor words once for each qualified map polygon.
    FieldCommandsActive=(fpga3d::prepareFieldWords || mapFrame ||
                         (fpga3d::prepareDepthWords && CurrentPolygonCount > 128)) &&
                         FpgaFrame.recyclePublished;
    if (FieldCommandsActive)
    {
        for (int i=0;i<CurrentPolygonCount;++i)
        {
            FieldCommands[i]={};
            const auto* rp=PolygonList+i;
            const auto* polygon=rp->PolyData;
            if (!polygon) continue;
            if (trackProjection) noteProjection(*polygon);
            if (!polygon->WBuffer && !(fpga3d::prepareDepthWords &&
                rp->PixelState.TextureEnabled && !polygon->IsShadowMask)) continue;
            const u32 polyattr=rp->PolyAttr, polyalpha=rp->PixelState.PolyAlpha;
            fpga3d::Span sp;
            sp.flags=0u |
                (polygon->WBuffer?fpga3d::WBuffer:0) |
                (rp->DepthTest==DepthTest_LessThan_FrontFacing?fpga3d::Front:0) |
                ((rp->PolyAttr&16)?fpga3d::Back:0) |
                ((rp->DepthTest==DepthTest_Equal_Z || rp->DepthTest==DepthTest_Equal_W)?fpga3d::Equal:0);
            sp.alphaRef=GPU3D.RenderAlphaRef;
            sp.mode=polygon->IsShadow?3:rp->PixelState.BlendMode==2?4:(rp->PixelState.BlendMode&1)?1:0;
            sp.polyAttr=polyattr;sp.polyAlpha=polyalpha;sp.depthWrite=(polygon->Attr&(1u<<11))!=0;
            if(rp->PixelState.TextureEnabled)
            {
                sp.flags|=fpga3d::Textured;
                if (bindings) sp.texture=bindings->bound(i);
                else
                {
                    auto binding=FpgaFrame.textureOffsets.find(rp->PixelState.TexturePixels);
                    if (binding==FpgaFrame.textureOffsets.end()) continue;
                    sp.texture=binding->second;
                }
                sp.shiftS=rp->PixelState.TextureWidthShift;
                sp.shiftT=__builtin_ctz(static_cast<unsigned>(rp->PixelState.TextureHeight));
                sp.wrap=rp->PixelState.TextureWrapFlags;
            }
            FieldCommands[i]=fpga3d::FieldWords::prepare(sp,fpga3d::prepareDepthWords);
        }
    }
    if (!FpgaSpanCacheEnabled) return;
    if (mapFrame)
    {
        if (!FieldCommandsActive)
        {
            for (int i=0; i<CurrentPolygonCount; ++i)
                noteProjection(*PolygonList[i].PolyData);
        }
        MapGeometryBuckets = current;
        // A single projected point predicts only potential reuse. On
        // moving map views, avoid maintaining whole polygon rows unless
        // most projections survived. Any reuse still checks the full key.
        // Dense maps can keep the first vertex of many polygons stationary
        // during camera motion. Prefer grouped drawing until nearly all
        // sampled projections agree. Exact keys still govern reuse.
        const unsigned count = unsigned(CurrentPolygonCount);
        if (matches * 16 < 15 * count)
        {
            FpgaSpanCacheEnabled = false;
            return;
        }
    }
    // Bound retained capacities as well as this frame's logical contents.
    // A changing workload cannot accumulate a large history per polygon slot.
    size_t capacity=0;
    for (const auto& c:FpgaSpanCache) capacity+=c.Commands.capacity()+c.PackedCommands.capacity();
    for (const auto& c:FpgaSpanCacheScratch) capacity+=c.Commands.capacity()+c.PackedCommands.capacity();
    if (capacity>4*fpga3d::MaxCommands) { FpgaSpanCache.clear();FpgaSpanCacheScratch.clear(); }
    // Match values across polygon sorting/insertion. Hashes only select a
    // bucket: full exact key equality is required before moving any entry.
    FpgaSpanCache.swap(FpgaSpanCacheScratch);
    auto& previous=FpgaSpanCacheScratch;
    std::array<s16,1024> heads;heads.fill(-1);
    std::array<s16,MaxRendererPolygons> next;
    std::array<u8,MaxRendererPolygons> used {};
    for (size_t i=0;i<previous.size();i++)
    {
        const auto& c=previous[i];
        if (!c.Ready) continue;
        const auto bucket=c.Hash&1023;
        next[i]=heads[bucket];heads[bucket]=i;
    }
    FpgaSpanCache.resize(CurrentPolygonCount);
    for (int i=0;i<CurrentPolygonCount;i++)
    {
        auto& c=FpgaSpanCache[i];
        const auto& rp=PolygonList[i];
        const auto& p=*rp.PolyData;
        const auto& ps=rp.PixelState;
        c.Hit=c.Record=false;
        // Shadow-mask grouping has cross-polygon state; keep both shadow
        // forms on the established producer path.
        if (p.IsShadowMask || p.IsShadow) { c.Ready=false; continue; }
        std::array<u32,128> key;
        size_t k=0;
        const auto add=[&](u32 v){key[k++]=v;};
        add(FpgaFrame.recyclePublished);
        add(EffectiveDispCnt);add(GPU3D.RenderAlphaRef);
        add(p.NumVertices);add(p.Attr);
        add(p.WBuffer);add(p.FacingView);add(p.Type);
        add(p.VTop);add(p.VBottom);add(p.YTop);add(p.YBottom);
        add(p.XTop);add(p.XBottom);add(rp.PolyAttr);
        add(ps.TextureEnabled);add(ps.TextureWidth);add(ps.TextureHeight);
        add(ps.TextureWidthShift);add(ps.TextureWrapFlags);add(ps.BlendMode);
        add(ps.PolyAlpha);add(ps.CachedModulate);add(ps.ConstantVertexColor);
        // Explicit values avoid pointer identity, padding and hash collisions.
        // These are every vertex input consumed by edge setup/interpolation.
        for (u32 v=0;v<p.NumVertices;v++)
        {
            const auto& vertex=*p.Vertices[v];
            add(vertex.FinalPosition[0]);add(vertex.FinalPosition[1]);
            add(vertex.FinalColor[0]);add(vertex.FinalColor[1]);add(vertex.FinalColor[2]);
            add(vertex.TexCoords[0]);add(vertex.TexCoords[1]);
            add(p.FinalW[v]);add(p.FinalZ[v]);
        }
        const s32 first=std::clamp(p.YTop,0,VisibleScanlines);
        const s32 end=p.YTop==p.YBottom && p.YTop>=0 && p.YTop<VisibleScanlines?
            first+1:std::clamp(p.YBottom,0,VisibleScanlines);
        u32 hash=2166136261u;
        for (size_t word=0;word<k;word++) hash=(hash^key[word])*16777619u;
        int match=-1;
        for (int j=heads[hash&1023];j>=0;j=next[j])
        {
            const auto& old=previous[j];
            if (!used[j] && old.Hash==hash && old.KeyWords==k &&
                !std::memcmp(old.Key.data(),key.data(),k*sizeof(u32)))
            { match=j;break; }
        }
        if (match>=0)
        {
            used[match]=1;std::swap(c,previous[match]);
            c.Hit=true;c.Record=false;++FpgaSpanCacheHits;
        }
        else
        {
            std::copy_n(key.begin(),k,c.Key.begin());c.Hash=hash;c.KeyWords=k;
            c.Commands.clear();c.PackedCommands.clear();c.RowEnds.clear();c.RowBounds.clear();
            c.FirstLine=first;c.EndLine=end;c.Ready=false;
            c.Record=first<end;
        }
        c.TextureAddress=ps.TextureEnabled?
            (bindings?bindings->bound(i):FpgaFrame.textureOffsets.at(ps.TexturePixels)):0;
        // Cached descriptors retain their ORIGINAL address and format,
        // even when the transient frame uses a different texture layout.
        if (!c.Hit) c.RecordedTexture=c.TextureAddress;
        c.PackedRebind=(mapFrame && c.RecordedTexture==c.TextureAddress)
            ? 0 : c.TextureAddress;
    }
}

void SoftRenderer3D::RenderFpgaPolygonScanline(
    RendererPolygon* rp,s32 y,bool& prevIsShadowMask,u8* stencilBuffer,
    s32 clipStartX,s32 clipEndX,u16* finalPassMinX,u16* finalPassMaxX)
{
    if (!FpgaSpanCacheEnabled)
    {
        RenderPolygonScanlineImpl<true>(rp,y,prevIsShadowMask,stencilBuffer,
            clipStartX,clipEndX,finalPassMinX,finalPassMaxX);
        return;
    }
    FpgaPolygonSpans* c=FpgaSpanCacheEnabled?
        &FpgaSpanCache[rp-PolygonList]:nullptr;
    if (c && c->Hit)
    {
        const auto row=y-c->FirstLine;
        const unsigned begin=row?c->RowEnds[row-1]:0;
        const unsigned end=c->RowEnds[row];
        const u16 firstX=c->RowBounds[row]&65535,endX=c->RowBounds[row]>>16;
        if(firstX<endX){
            finalPassMinX[y]=std::min(finalPassMinX[y],firstX);
            finalPassMaxX[y]=std::max(finalPassMaxX[y],endX);
        }
        prevIsShadowMask=false;
        if (FpgaFrame.recyclePublished)
            for (unsigned i=begin;i<end;i++) FpgaFrame.appendPacked(c->PackedCommands[i],c->PackedRebind);
        else
            for (unsigned i=begin;i<end;i++)
            {
                auto command=c->Commands[i];
                if (c->TextureAddress) {
                    command[13]=c->TextureAddress&~3u;
                    command[14]=(command[14]&~0x3000u)|((c->TextureAddress&3u)<<12);
                }
                FpgaFrame.append(command);
            }
        FpgaSpanCacheCommands+=end-begin;
        return;
    }
    const size_t begin=FpgaFrame.recyclePublished?
        FpgaFrame.packedCommands.size():FpgaFrame.commands.size();
    const u16 previousFirst=finalPassMinX[y],previousEnd=finalPassMaxX[y];
    finalPassMinX[y]=256;finalPassMaxX[y]=0;
    RenderPolygonScanlineImpl<true>(rp,y,prevIsShadowMask,stencilBuffer,
        clipStartX,clipEndX,finalPassMinX,finalPassMaxX);
    const u32 rowBounds=finalPassMinX[y]|(u32(finalPassMaxX[y])<<16);
    finalPassMinX[y]=std::min(finalPassMinX[y],previousFirst);
    finalPassMaxX[y]=std::max(finalPassMaxX[y],previousEnd);
    if (c && c->Record)
    {
        if (!FpgaFrame.valid || y!=c->FirstLine+s32(c->RowEnds.size()))
        {
            c->Record=c->Ready=false;
            return;
        }
        c->RowBounds.push_back(rowBounds);
        if (FpgaFrame.recyclePublished)
        {
            c->PackedCommands.insert(c->PackedCommands.end(),FpgaFrame.packedCommands.begin()+begin,
                FpgaFrame.packedCommands.end());
            c->RowEnds.push_back(c->PackedCommands.size());
        }
        else
        {
            c->Commands.insert(c->Commands.end(),FpgaFrame.commands.begin()+begin,
                FpgaFrame.commands.end());
            c->RowEnds.push_back(c->Commands.size());
        }
        // A sealed entry is independent of transport completion. An early
        // producer stop can never turn a partial polygon into a future hit.
        c->Ready=y+1==c->EndLine;
    }
}

bool SoftRenderer3D::TryFpgaFrame()
{
    fpga3d::Attempt trace(FpgaProfile,CurrentPolygonCount,EffectiveDispCnt);
    using Outcome=fpga3d::Outcome;
    // Feature admission precedes hardware work. A later span/capacity failure
    // closes and drains the producer, then retries the entire frame in software.
    if (!FullFrameCompletion || AlternateRows || Quarter || Tiny)
        return trace.finish(Outcome::NotFullFrame);
    if (!CurrentPolygonCount) return trace.finish(Outcome::Empty);
    // A single-polygon camera can publish movement from the previous
    // display capture. Let software finish the whole picture, including
    // the normal clear, edge rules, capture, and publication.
    if (fpga3d::prepareFieldWords && CurrentPolygonCount==1 &&
        GPU3D.RenderNumPolygons==1 && !(EffectiveDispCnt&16u))
        return trace.finish(Outcome::LightScene);
    const bool compactFrame=fpga3d::compactAvailable() &&
        CurrentPolygonCount>=128 && CurrentPolygonCount<=768;
    if (GPU3D.RowDepthRectanglesEnabled() && CurrentPolygonCount >= 128)
    {
        // These rectangles cost less to draw on the ARM than to encode as
        // one FPGA command per row. Keep mixed 3D scenes on normal admission.
        int remainingOtherPolygons = CurrentPolygonCount / 8;
        int i = 0;
        for (; i < CurrentPolygonCount; ++i)
        {
            if (!PolygonList[i].PixelState.PreparedRectangle && --remainingOtherPolygons < 0)
                break;
        }
        if (i == CurrentPolygonCount)
            return trace.finish(Outcome::LightScene);
    }
    if (!fpga3d::available()) return trace.finish(Outcome::Unavailable);
    if (EffectiveDispCnt & (1u<<14)) return trace.finish(Outcome::BitmapClear);
    // Row reuse was admitted only when this same frame was already destined
    // for software. Keep cached rows away from FPGA clear/command encoding.
    if (BackgroundSoftwareFrame || LayeredSoftwareFrame)
    {
        if (fpga3d::adaptiveAdmission && FpgaAdmission.defer())
            return trace.finish(Outcome::Cooldown);
        return trace.finish(Outcome::LightScene);
    }
    if (fpga3d::adaptiveAdmission)
    {
        if (FpgaAdmission.defer()) return trace.finish(Outcome::Cooldown);
        // Large 2D overlays can make this otherwise small foreground
        // exceed the hardware area threshold. Identify the overlay by its
        // decoded layout, independent of its location in texture memory.
        if (EffectiveDispCnt == 0x689 && DualCoreRaster && FullFrameCompletion &&
            GPU3D.NarrowOverlaySpansEnabled() && GPU3D.FixedWProjectionEnabled() &&
            CurrentPolygonCount >= 128 && CurrentPolygonCount <= 512 &&
            !compactFrame && !LowerLayerBufferSize)
        {
            for (int i=CurrentPolygonCount-1; i>=CurrentPolygonCount-8; --i)
            {
                const auto& rp = PolygonList[i];
                const auto& ps = rp.PixelState;
                if (rp.PolyData->YBottom - rp.PolyData->YTop >= 80 &&
                    ps.CachedModulate && ps.TextureFormat == 1 &&
                    ps.TextureWidth == 128 && ps.TextureHeight == 128 &&
                    ps.TextureWrapFlags == 15 && !rp.PolyData->WBuffer)
                    return trace.finish(Outcome::LightScene);
            }
        }
        if (IsFpgaLightScene(CurrentPolygonCount))
            return trace.finish(Outcome::LightScene);
    }
    FpgaFrame.reset();
    FpgaFrame.stencil=StencilBuffer;
    const bool initialShadowMask=PrevIsShadowMask;
    // The NSMB overworld can exceed the shared-area limit before
    // packing. Allow a bounded conversion and test the actual bytes
    // before submitting any commands. Keep all descriptor space.
    const bool nsmb = GPU3D.NarrowOverlaySpansEnabled() && GPU3D.FixedWProjectionEnabled();
    // The intro pan briefly reaches 1,104 polygons. Only expand the
    // candidate set for the BG0-only map. The full W-buffer, material,
    // row, packed byte and actual command capacity checks still apply.
    constexpr int overworldLimit = 1152;
    static_assert(MaxRendererPolygons >= overworldLimit);
    const bool mapCandidate = nsmb && !compactFrame && (EffectiveDispCnt == 9 || OverworldFrame) &&
        fpga3d::writeCombined && fpga3d::packedTexturesEnabled &&
        CurrentPolygonCount >= 400 && CurrentPolygonCount <= (OverworldFrame ? overworldLimit : 1088);
    bool mapFrame = mapCandidate && fpga3d::adaptiveAdmission;
    // In White 2's large indoor scenes, qualify the W-buffer edge walk
    // separately from NSMB's texture layout and command budget. Check
    // the complete polygon list before enabling it for a single row.
    // Polygon order matters within a row. Only group independent,
    // fully rendered rows with no shadow/stencil operations.
    bool independentRows = !compactFrame && FullFrameCompletion && !AlternateRows &&
        !BackgroundSpansActive && UseScanlinePolygonLists;
    // Spirit Tracks uses shadows over an ordinary W-buffered environment.
    // Keep the original row traversal from the first shadow in each strip.
    // The Kart racing view has a W-buffered regular prefix and a shadow
    // suffix. Keep the mask and every dependent polygon in scanline order.
    const bool kartRows = fpga3d::kartTextureBanks && EffectiveDispCnt == 0x0d;
    const bool canSplitShadows = independentRows &&
        ((fpga3d::spiritShadowStrips && (EffectiveDispCnt & 0x30u)) || kartRows) &&
        fpga3d::prepareDepthWords && fpga3d::adaptiveAdmission && !Quarter && !Tiny &&
        !BackgroundRowsPrepared && CurrentPolygonCount > 128;
    // StepMap needs a W-buffer pair, independent rows, and the normal
    // polygon traversal. It interpolates attributes before the material
    // lookup, including solid colors with no bound texture.
    bool denseEdges = fpga3d::sequelBands && fpga3d::prepareDepthWords &&
        fpga3d::adaptiveAdmission && EffectiveDispCnt == 9 && CurrentPolygonCount >= 900;
    // W-buffered Johto and Unova geometry can reuse the exact edge walk.
    // Keep the existing shadow, AA and dependent-row paths untouched.
    bool zCover = independentRows && fpga3d::unovaIndexedTextures &&
        fpga3d::prepareDepthWords && EffectiveDispCnt == 0x29 &&
        UseTextureCache && TextureCache.Loader().TrackOpacity &&
        GPU3D.RenderAlphaRef < 31 && CurrentPolygonCount > 128;
    bool modelRows = ((fpga3d::reuseJohtoModels && EffectiveDispCnt == 9) ||
        (fpga3d::unovaIndexedTextures && EffectiveDispCnt == 0x2b)) &&
        fpga3d::prepareDepthWords && fpga3d::adaptiveAdmission && independentRows &&
        !Quarter && !Tiny && !BackgroundRowsPrepared && CurrentPolygonCount > 128;
    bool centerRows = fpga3d::white2Rows && fpga3d::prepareDepthWords &&
        !compactFrame && fpga3d::adaptiveAdmission && !AlternateRows &&
        FullFrameCompletion && CurrentPolygonCount >= 900;
    std::vector<fpga3d::Frame::TextureUse> textureUses;
    bool tileShapesValid=true;
    MapTextureIndex index;
    // Keep map-specific layout rules separate. If a mask needs a
    // binding outside the ordinary texture list, or the table fills,
    // discard the partial list and rebuild with the original path.
    bool textureRuns = !mapCandidate && !compactFrame && fpga3d::adaptiveAdmission &&
        size_t(CurrentPolygonCount) <= index.use.size();
    // A dense map can use the same split command layout as Kart.
    // Reserve all row clears and flushes. The packed texture ceiling below
    // leaves room for a second bank, checked again by the transport.
    constexpr auto denseLimit = fpga3d::segmentedCapacity(fpga3d::Textures +
        fpga3d::TextureBytes - fpga3d::MaxCommands * 64);
    const auto mapLimit = mapFrame && fpga3d::streaming && fpga3d::segmentedAvailable(true)
        ? denseLimit : fpga3d::MaxCommands;
    unsigned mapRows=0;
    bool indexed=true;
    bool needsToon=false;
    for(int i=0;i<CurrentPolygonCount;i++)
    {
        const auto& rp=PolygonList[i];const auto& ps=rp.PixelState;
        // The initial compact hardware trial retains the original software
        // renderer for shadow frames while the shared consumer's lower-layer
        // stencil discrepancy is unresolved. Shadows are never omitted.
        if(compactFrame && (rp.PolyData->IsShadow || rp.PolyData->IsShadowMask))
            return trace.finish(Outcome::ShadowMode);
        needsToon|=ps.BlendMode==2 && !rp.PolyData->IsShadowMask;
        if (rp.PolyData->IsShadowMask || rp.PolyData->IsShadow)
            independentRows = false;
        if (zCover && (rp.PolyData->WBuffer ||
            (rp.DepthTest!=DepthTest_LessThan_FrontFacing && rp.DepthTest!=DepthTest_LessThan)))
            zCover = false;
        if (denseEdges && !rp.PolyData->WBuffer) denseEdges=false;
        if (modelRows && (!rp.PolyData->WBuffer ||
            (rp.DepthTest!=DepthTest_LessThan_FrontFacing && rp.DepthTest!=DepthTest_LessThan)))
            modelRows=false;
        if (centerRows && (!rp.PolyData->WBuffer || rp.PolyData->IsShadow ||
                           rp.PolyData->IsShadowMask || !ps.CachedModulate))
            centerRows=false;
        if(ps.Wireframe) return trace.finish(Outcome::Wireframe);
        if(rp.PolyData->IsShadow && !(ps.BlendMode&1)) return trace.finish(Outcome::ShadowMode);
        if(!rp.PolyData->IsShadowMask && ps.TextureEnabled && !ps.TexturePixels) return trace.finish(Outcome::TextureMissing);
        // Combine map qualification, descriptor bounds and texture order
        // with the ordinary feature check. Any rejection discards the
        // temporary list before the general preflight can observe it.
        if (mapFrame)
        {
            const auto& p=*rp.PolyData;
            mapRows+=unsigned(std::max(1,p.YBottom-p.YTop));
            mapFrame=p.WBuffer && !p.IsShadow && !p.IsShadowMask &&
                ps.CachedModulate && mapRows+384<=mapLimit;
            if (mapFrame && indexed && ps.TextureEnabled)
                indexed=index.add(textureUses,ps.TexturePixels,
                    size_t(ps.TextureWidth)*ps.TextureHeight,
                    unsigned(std::max(0,std::min(192,p.YBottom)-std::max(0,p.YTop))), &index.use[i]);
        }
        else if (textureRuns)
        {
            const auto& p = *rp.PolyData;
            if (p.IsShadowMask || p.IsShadow)
                textureRuns = false;
            else if (ps.TextureEnabled)
            {
                textureRuns = index.addRun(textureUses, i, ps.TexturePixels,
                    size_t(ps.TextureWidth) * ps.TextureHeight,
                    unsigned(std::max(0, std::min(192,p.YBottom) - std::max(0,p.YTop))));
                if (textureRuns && fpga3d::kartTextureBanks)
                {
                    auto& use=textureUses[index.use[i]];
                    if ((use.width && use.width!=ps.TextureWidth) ||
                        use.count!=size_t(ps.TextureWidth)*ps.TextureHeight) tileShapesValid=false;
                    use.width=ps.TextureWidth;
                }
            }
        }
    }
    const bool haveTextureList = textureRuns || (mapFrame && indexed);
    const size_t rawBudget=compactFrame?fpga3d::TextureBytes:
        fpga3d::TextureBytes-fpga3d::MaxCommands*64;
    // On Unova's segmented path the first 8,128 commands have their own
    // arena. Leave at least 6,656 extra commands in the shared tail. The
    // transport also checks the actual aligned tail for every submission.
    constexpr size_t unovaBudget = 352u * 1024u;
    static_assert(fpga3d::segmentedCapacity(fpga3d::Textures + unovaBudget) >= 14784);
    const bool extendedUnova = fpga3d::unovaIndexedTextures && fpga3d::antliaIndexedTextures &&
        !compactFrame && !mapFrame && fpga3d::segmentedAvailable();
    // Only plain, independent scanlines can be rendered in two jobs.
    // No shadows, fog tables, edge neighbors, toon state or previous rows.
    const bool edgeBands = extendedUnova && independentRows && !needsToon &&
        EffectiveDispCnt == 0x2bu && !Quarter && !Tiny && !BackgroundRowsPrepared;
    const bool bands = fpga3d::sequelBands && fpga3d::antliaIndexedTextures &&
        independentRows && !needsToon && EffectiveDispCnt == 9 && !mapFrame &&
        !Quarter && !Tiny && !BackgroundRowsPrepared && fpga3d::segmentedAvailable();
    constexpr size_t bandBudget = 512u * 1024u;
    static_assert(fpga3d::segmentedCapacity(fpga3d::Textures + bandBudget) >= 12224);
    // The Spirit Tracks train and Kart both have large scenery textures.
    // Only expand the budget when the command area can be split. The
    // transport still checks the final texture and descriptor extents.
    const bool extraSpace = bands || ((fpga3d::kartTextureBanks || fpga3d::spiritShadowStrips) &&
        !compactFrame && !mapFrame && fpga3d::segmentedAvailable());
    const size_t stagedLimit = extraSpace ? bandBudget : extendedUnova ? unovaBudget : rawBudget;
    if(fpga3d::adaptiveAdmission)
    {
        // Raw texels avoid per-span palette reloads. Prefer them when every
        // unique texture and the full WC command budget already fit. Larger
        // scenes retain lossless indexed admission; no feature is disabled.
        // FFIII battles reuse a small set of textures that fit after lossless
        // packing. Cap the decoded size before spending time preparing it.
        // The binary-alpha packer retains raw data for textures with
        // intermediate alpha or nonrepresentable channel values.
        constexpr size_t mapBudget = 320u * 1024u;
        static_assert(mapBudget <= fpga3d::TextureBytes);
        // Map scenery varies in texture dimensions. Allow bounded packing
        // for all layouts, including those without two desert-sized images.
        // The actual packed output must still fit the original raw budget.
        const bool largeMap = mapFrame && indexed && index.bytes > mapBudget &&
            index.bytes <= 704u * 1024u;
        const size_t preflightBudget=mapFrame?(largeMap ? 704u*1024u : mapBudget):compactFrame?4*rawBudget:
            extraSpace ? 4*bandBudget : extendedUnova ? 4*unovaBudget :
            fpga3d::antliaIndexedTextures ? 3*rawBudget :
            fpga3d::ffiiiIndexedTextures ? 2*rawBudget : rawBudget;
        size_t bytes=0;
        if (haveTextureList)
        {
            bytes=index.bytes;
            if (fpga3d::textureTrafficGuard && bytes>preflightBudget)
            {
                FpgaAdmission.textureLimit(mapCandidate);
                return trace.finish(Outcome::TextureTraffic);
            }
        }
        else
        {
            std::map<const u32*,size_t> unique;
            textureUses.clear();
            for(int i=0;i<CurrentPolygonCount;i++)
            {
                const auto& rp=PolygonList[i];const auto& ps=rp.PixelState;
                if(rp.PolyData->IsShadowMask || !ps.TextureEnabled)continue;
                const size_t count=size_t(ps.TextureWidth)*ps.TextureHeight;
                auto entry=unique.emplace(ps.TexturePixels,textureUses.size());
                const auto rows=unsigned(std::max(0,std::min(192,rp.PolyData->YBottom)-std::max(0,rp.PolyData->YTop)));
                if(!entry.second){
                    auto& u=textureUses[entry.first->second];
                    if(u.width!=ps.TextureWidth || u.count!=count)tileShapesValid=false;
                    u.rows+=rows;continue;
                }
                textureUses.push_back({ps.TexturePixels,count,rows,unsigned(ps.TextureWidth)});
                bytes+=count*4;
                if(fpga3d::textureTrafficGuard && bytes>preflightBudget)
                {
                    // Rechecking an unchanged large texture set every frame costs
                    // native rendering time. Retry after the existing bounded delay.
                    FpgaAdmission.textureLimit(mapCandidate);
                    return trace.finish(Outcome::TextureTraffic);
                }
            }
        }
        FpgaFrame.allowIndexed=bytes>(mapFrame?mapBudget:rawBudget);
    }
    // A native admission decision must not migrate its renderer to CPU1.
    // Restoring an unrestricted affinity mask would still leave the caller
    // there until the scheduler moves it, competing with the native worker.
    const FpgaPreparationAffinity preparationAffinity;
    trace.next(fpga3d::Stage::Textures);
    const bool mapTextures = mapFrame && UseTextureCache;
    // NSMB gameplay uses linear textures. Keep the complete command reservation
    // and the existing map layout policy, including its incremental additions.
    const bool nsmbLinear = nsmb && !mapFrame && !compactFrame && UseTextureCache &&
        fpga3d::writeCombined && !textureUses.empty() && !FpgaFrame.allowIndexed &&
        TextureCache.Loader().DecodedRevision() != 0;
    const bool residentLayout = mapTextures || nsmbLinear || fpga3d::antliaIndexedTextures;
    const bool preparedEligible=(mapTextures || nsmbLinear || fpga3d::preparedTexturesEnabled) && fpga3d::adaptiveAdmission;
    // The prepared set and loader share this renderer's lifetime. All cached
    // polygon pixel pointers come from this loader after polygon setup completes.
    const u64 sourceRevision = residentLayout && UseTextureCache
        ? TextureCache.Loader().DecodedRevision() : 0;
    // The renderer can keep up to eight active palettes on the FPGA.
    // Dense W-buffer models sample large textures from many directions.
    // Preserve their exact palette encoding to fit more texels per fetch.
    const bool modelPalettes = modelRows && textureRuns && sourceRevision &&
        fpga3d::antliaIndexedTextures && fpga3d::retainPreparedBuffers &&
        fpga3d::segmentedAvailable();
    if (modelPalettes) FpgaFrame.allowIndexed = true;
    const bool nsmbSubset = preparedEligible && (nsmbLinear || mapTextures) &&
        FpgaFrame.preparedSubset(textureUses,sourceRevision,rawBudget,false);
    const bool preparedHit=preparedEligible &&
        (nsmbSubset || FpgaFrame.preparedTextures.matches(textureUses,sourceRevision) ||
         (kartRows && !KartCameraPair && !mapFrame && !compactFrame && tileShapesValid &&
          fpga3d::antliaIndexedTextures && fpga3d::retainPreparedBuffers &&
          fpga3d::segmentedAvailable() && FpgaFrame.preparedSubset(textureUses,sourceRevision,stagedLimit,true)) ||
         (mapTextures && indexed &&
          FpgaFrame.reuseMapLayout(textureUses,sourceRevision,rawBudget)) ||
         ((fpga3d::spiritShadowStrips || (KartCameraPair && kartRows && !compactFrame)) &&
          !mapFrame && fpga3d::retainPreparedBuffers &&
          fpga3d::antliaIndexedTextures && FpgaFrame.rotateTextures(textureUses,sourceRevision)) ||
         (fpga3d::reuseJohtoModels && textureRuns && fpga3d::antliaIndexedTextures &&
          fpga3d::retainPreparedBuffers && fpga3d::segmentedAvailable() &&
          FpgaFrame.reuseModelTextures(textureUses,sourceRevision,rawBudget,modelPalettes)));
    const bool borrowPrepared = preparedHit && residentLayout;
    fpga3d::PreparedTextureBorrow preparedBuffers(borrowPrepared ? &FpgaFrame : nullptr);
    if(preparedHit) {
        if(!borrowPrepared) {
            FpgaFrame.textures=FpgaFrame.preparedTextures.staged;
            FpgaFrame.textureOffsets=FpgaFrame.preparedTextures.bindings;
        }
        ++FpgaFrame.preparedHits;
    }
    if(preparedEligible && ++FpgaFrame.preparedAttempts%120==0 && fpga3d::profileEnabled)
        std::fprintf(stderr,"FPGA3D_PREPARED attempts=%llu hits=%llu\n",
            (unsigned long long)FpgaFrame.preparedAttempts,(unsigned long long)FpgaFrame.preparedHits);
    if (fpga3d::profileEnabled && fpga3d::spiritShadowStrips && preparedEligible &&
        FpgaFrame.preparedAttempts%120==0)
        std::fprintf(stderr,"FPGA3D_ALTERNATE hits=%llu\n",(unsigned long long)FpgaFrame.alternateHits);
    // Reject unsupported frames before copying any decoded textures. Shadow
    // polygons commonly sort after opaque geometry, so a single combined pass
    // would copy most of a frame's textures before selecting software fallback.
    // On a camera pan most of the lossless palette layout can be chosen
    // from the texture size and the number of rows that reference it.
    // Try one pass before the general exact pack and rebalance path.
    bool shortLayout=false;
    if (!preparedHit && mapTextures && indexed && FpgaFrame.allowIndexed &&
        FpgaFrame.textures.empty() && FpgaFrame.textureOffsets.empty())
    {
        const auto stage = [&]() {
            for (bool large : {true, false})
                for (const auto& use : textureUses)
                {
                    if ((use.count >= 8192) != large) continue;
                    FpgaFrame.allowIndexed = large || (use.count >= 2048 && use.rows < 80);
                    if (FpgaFrame.importMapTexture(use,sourceRevision)) continue;
                    if (!FpgaFrame.allowIndexed &&
                        FpgaFrame.importPackedTexture(use,sourceRevision)) continue;
                    if (!FpgaFrame.addTexture(use.pixels,use.count)) return false;
                }
            return FpgaFrame.textures.size() <= rawBudget / sizeof(u32);
        };
        shortLayout=stage();
        FpgaFrame.allowIndexed=true;
        if (!shortLayout)
        {
            // No commands have been published. Retry the normal layout
            // with all its original checks, including raw fallback.
            FpgaFrame.textureOffsets.clear();
            FpgaFrame.textures.clear();
            FpgaFrame.failure=fpga3d::Outcome::SubmitFailed;
        }
    }
    // A camera pan may replace only a few materials. On a layout miss,
    // renew every binding in draw order, but copy an existing indexed
    // encoding if this loader still owns exactly the same decoded pixels.
    // The loader changes revision on writes and destruction. Zero (wrap)
    // always takes the original comparison and encoding path.
    const bool cameraTextures = fpga3d::spiritShadowStrips && preparedEligible &&
        !mapFrame && !compactFrame && FpgaFrame.allowIndexed && sourceRevision &&
        fpga3d::antliaIndexedTextures && fpga3d::retainPreparedBuffers &&
        fpga3d::segmentedAvailable();
    // Fog changes the final pixel blend, not the decoded texture payload.
    // Keep the regular scanline walk and validate each imported texture.
    const bool kartMaterials = (kartRows || (fpga3d::kartTextureBanks && EffectiveDispCnt == 0x28d)) &&
        preparedEligible && !mapFrame && !compactFrame &&
        fpga3d::antliaIndexedTextures && fpga3d::retainPreparedBuffers &&
        fpga3d::segmentedAvailable();
    if (kartMaterials && fpga3d::profileEnabled && FpgaFrame.preparedAttempts%120==0)
        std::fprintf(stderr,"FPGA3D_KART_MATERIALS imports=%llu\n",(unsigned long long)FpgaFrame.kartImports);
    if ((cameraTextures || kartMaterials) && !preparedHit && !shortLayout)
    {
        for(const auto& use : textureUses)
        {
            if (FpgaFrame.importMapTexture(use,sourceRevision,kartMaterials))
            {
                if (kartMaterials) ++FpgaFrame.kartImports;
                continue;
            }
            if (!FpgaFrame.addTexture(use.pixels,use.count,KartCameraPair && kartMaterials))
            {
                FpgaAdmission.unsupported();
                return trace.finish(FpgaFrame.failure);
            }
        }
    }
    else if(!preparedHit && mapTextures && indexed && !FpgaFrame.allowIndexed &&
       FpgaFrame.preparedTextures.ready)
    {
        for(const auto& use:textureUses)
        {
            if(FpgaFrame.importPackedTexture(use,sourceRevision)) continue;
            if(!FpgaFrame.addTexture(use.pixels,use.count))
            {
                FpgaAdmission.unsupported();
                return trace.finish(FpgaFrame.failure);
            }
        }
    }
    else if(!preparedHit && !shortLayout)for(int i=0;i<CurrentPolygonCount;i++)
    {
        const auto& ps=PolygonList[i].PixelState;
        if(!PolygonList[i].PolyData->IsShadowMask && ps.TextureEnabled &&
           !FpgaFrame.addTexture(ps.TexturePixels,size_t(ps.TextureWidth)*ps.TextureHeight))
        {
            // Texture admission can fail after scanning/copying earlier
            // bindings. Bound retries just like late span/capacity failures.
            if (fpga3d::adaptiveAdmission) FpgaAdmission.unsupported();
            if(fpga3d::profileEnabled)std::fprintf(stderr,"FPGA3D_TEXTURE_REJECT reason=%s width=%u height=%u staged_bytes=%zu bindings=%zu\n",fpga3d::outcomeNames[unsigned(FpgaFrame.failure)],ps.TextureWidth,ps.TextureHeight,FpgaFrame.textures.size()*4,FpgaFrame.textureOffsets.size());
            return trace.finish(FpgaFrame.failure);
        }
    }
    if(!preparedHit && !shortLayout && fpga3d::adaptiveAdmission && FpgaFrame.allowIndexed)
        FpgaFrame.preferRawTextures(textureUses,
            (mapFrame || fpga3d::antliaIndexedTextures) ? rawBudget : fpga3d::TextureBytes,
            modelPalettes);
    if (mapFrame && FpgaFrame.textures.size() > rawBudget / sizeof(u32))
    {
        FpgaAdmission.unsupported();
        return trace.finish(Outcome::TextureTraffic);
    }
    if((fpga3d::ffiiiIndexedTextures || fpga3d::antliaIndexedTextures) && fpga3d::textureTrafficGuard &&
       FpgaFrame.allowIndexed && FpgaFrame.textures.size()*sizeof(u32)>stagedLimit)
    {
        FpgaAdmission.unsupported();
        return trace.finish(Outcome::TextureTraffic);
    }
    if(preparedEligible && !preparedHit)
    {
        const bool retain = mapTextures || nsmbLinear || (fpga3d::retainPreparedBuffers && fpga3d::antliaIndexedTextures);
        // Large sets already exceed the normal promotion budget. Retain
        // their encodings plus the loader revision instead of duplicating
        // every decoded texel for a later byte comparison.
        const bool cameraLayout = cameraTextures && FpgaFrame.textures.size() > rawBudget / sizeof(u32);
        if (kartMaterials && retain && !shortLayout && !cameraLayout)
            FpgaFrame.preparedTextures.rememberKart(textureUses,FpgaFrame.textureOffsets,sourceRevision);
        else
            FpgaFrame.preparedTextures.remember(textureUses,FpgaFrame.textures,FpgaFrame.textureOffsets,
                sourceRevision,retain,nsmbLinear || shortLayout || cameraLayout);
        if (retain && FpgaFrame.preparedTextures.ready)
            preparedBuffers.retainOnExit(FpgaFrame);
    }
    FpgaFrame.uploadPreparedSet = residentLayout && preparedEligible && FpgaFrame.preparedTextures.ready;
    trace.next(fpga3d::Stage::Emit);
    if(EffectiveDispCnt & (1u<<7))
        FpgaFrame.append(FogCommand(GPU3D));
    if(EffectiveDispCnt & (1u<<5))
        FpgaFrame.append(fpga3d::edge(DepthBuffer[0],AttrBuffer[0],GPU3D.RenderEdgeTable));
    if(needsToon)for(unsigned half=0;half<2;half++)
        FpgaFrame.append(fpga3d::toon(half,GPU3D.RenderToonTable));
    FpgaEmitting=true;
    if ((SoftwareScheduleCulled || DirectRasterOrder) && !compactFrame)
        BuildScanlinePolygonLists(CurrentPolygonCount);
    DirectRasterOrder=false;
    if(compactFrame)
    {
        FinishDeferredColorClear();
        BuildScanlinePolygonLists(CurrentPolygonCount);
        if(!fpga3d::CompactRenderer::build(*this,FpgaCompact,true))
        {
            FpgaFrame.valid=false;FpgaFrame.failure=Outcome::CommandCapacity;
        }
    }
    else
    {
        // The small field camera uses four decoded textures. The main
        // camera can use F3DB only after checking its decoded tile and budget.
        // Leave room for edge revisits. The normal capacity check and
        // full software retry still protect all unexpected geometries.
        bool fieldHash=false;
        if (GPU3D.FieldHashEnabled() && !(EffectiveDispCnt & 16) &&
            CurrentPolygonCount<=128 && FpgaFrame.textureOffsets.size()==4 &&
            FpgaFrame.textures.size()==(76*1024/sizeof(u32)))
        {
            unsigned rows=0;
            for(int i=0;i<CurrentPolygonCount && rows<=4000;++i)
            {
                const auto& p=*PolygonList[i].PolyData;
                rows+=std::max(1,int(p.YBottom)-int(p.YTop));
            }
            fieldHash=rows<=4000;
        }
        else if (GPU3D.FieldHashEnabled() && GPU3D.DirectFieldCacheEnabled() &&
                 !(EffectiveDispCnt&16) && CurrentPolygonCount>128 &&
                 CurrentPolygonCount<=280 && fpga3d::segmentedAvailable() &&
                 ((FpgaFrame.textureOffsets.size()==12 && FpgaFrame.textures.size()==104576/4) ||
                  (FpgaFrame.textureOffsets.size()==13 && FpgaFrame.textures.size()==106624/4)))
        {
            // Test the complete live 8x8 tile once. Never infer opacity from
            // an address, an earlier frame or a matching set of texture sizes.
            const u32* clearTile=nullptr;
            unsigned rows=0,removed=0;
            for(int i=0;i<CurrentPolygonCount;++i)
            {
                const auto& rp=PolygonList[i];
                const auto& p=*rp.PolyData;
                const auto& ps=rp.PixelState;
                const unsigned count=std::max(1,int(p.YBottom)-int(p.YTop));
                rows+=count;
                if (!ps.TextureEnabled || !ps.CachedModulate || ps.BlendMode!=0 ||
                    ps.TextureWidth!=8 || ps.TextureHeight!=8 || !ps.TexturePixels ||
                    p.IsShadow || p.IsShadowMask) continue;
                if (!clearTile)
                {
                    u32 alpha=0;
                    for(unsigned j=0;j<64;++j) alpha|=ps.TexturePixels[j];
                    if (alpha>>24) break;
                    clearTile=ps.TexturePixels;
                }
                if (ps.TexturePixels==clearTile) removed+=count;
            }
            // Nominal height is an admission estimate only. The producer
            // enforces the actual bound on every append, including revisits.
            if (clearTile && removed>=96 && rows-removed+384+FpgaFrame.commands.size()<=fpga3d::MaxCommands)
            {
                FpgaFrame.emptyFieldTexture=clearTile;
                fieldHash=true;
            }
        }
        // The general path can also submit dense views with a mixed
        // material. Only opt in to negotiated split descriptor storage.
        const bool splitList = GPU3D.NarrowOverlaySpansEnabled() && GPU3D.FixedWProjectionEnabled() &&
            EffectiveDispCnt == 9 && CurrentPolygonCount >= 600 && !compactFrame &&
            FpgaFrame.textures.size() <= rawBudget / sizeof(u32);
        FpgaFrame.startStream(fieldHash, splitList || (mapFrame && mapRows+384>fpga3d::MaxCommands),
            kartMaterials && tileShapesValid && !shortLayout ? &textureUses : nullptr);
        if (nsmbSubset && FpgaFrame.active && !FpgaFrame.textureUploadedBytes)
            ++FpgaFrame.subsetHits;
        const bool cacheBeforeMap = FpgaSpanCacheEnabled;
        MapEdgesActive=mapFrame || ((centerRows || (denseEdges && bands) ||
            (modelRows && independentRows && !needsToon)) &&
            FpgaFrame.recyclePublished);
        const bool resolved = haveTextureList && index.resolve(textureUses, FpgaFrame.textureOffsets);
        PrepareFpgaSpanCache(mapFrame, resolved ? &index : nullptr);
        const bool shadowRows = !independentRows && canSplitShadows && FieldCommandsActive &&
            !MapEdgesActive && !bands && !edgeBands;
        // Only split a complete, segmented view with ordinary scanline
        // ordering and all environmental tables available on both jobs.
        const bool sceneryBands = fpga3d::spiritShadowStrips && EffectiveDispCnt == 0x5a9 &&
            canSplitShadows && !MapEdgesActive && !mapFrame && FpgaFrame.segmented;
        // Keep both edges hot for a run of consecutive rows. A map with
        // replayable polygons keeps its usual cached scanline traversal.
        const bool movingMap = mapFrame && independentRows && FieldCommandsActive &&
            !needsToon && !BackgroundRowsPrepared && !Quarter && !Tiny &&
            !FpgaSpanCacheEnabled && !FpgaFrame.emptyFieldTexture;
        const bool grouped = (independentRows || shadowRows) && (!mapFrame || movingMap) &&
            FpgaFrame.recyclePublished && !FpgaSpanCacheEnabled && UseScanlinePolygonLists;
        // In NSMB's scrolling overworld the same polygon commonly
        // crosses two adjacent 8-line strips. Walk that edge pair once
        // using the existing 16-line buffers. Retain the 8-line path
        // for cached views, gameplay, display capture and other titles.
        const bool nsmbScroll = movingMap && MapEdgesActive && OverworldFrame;
        const bool largeModel = nsmbScroll || (bands && denseEdges) ||
            (fpga3d::reuseJohtoModels &&
            modelRows && independentRows && !needsToon && !mapFrame);
        // Kart groups neighboring rows to reuse the current polygon's
        // edge pair. Keep the shadow suffix in its original row order.
        const int height = KartCameraPair && kartRows && grouped && !MapEdgesActive ? 12 :
            largeModel && MapEdgesActive ? ModelStripHeight : StripHeight;
        for(int y=0;y<192 && FpgaFrame.valid && !FpgaFrame.transportError;y++)
        {
            if (grouped && FpgaFrame.active && FpgaFrame.packedCommands.empty() &&
                y + height <= VisibleScanlines &&
                std::none_of(&BackgroundReuse[y], &BackgroundReuse[y] + height,
                    [](auto reuse) { return bool(reuse); }))
            {
                const bool firstBand = !FpgaFrame.prefixRows && FpgaFrame.segmented;
                EmitPolygonStrip(y,height,bands && firstBand,(edgeBands || sceneryBands) && firstBand,
                    !shadowRows && zCover && !MapEdgesActive && FieldCommandsActive, shadowRows);
                y += height - 1;
                continue;
            }
            // A non-grouped row still requires the conservative reserve.
            if (bands && y && !FpgaFrame.prefixRows && FpgaFrame.segmented &&
                FpgaFrame.published >= FpgaFrame.commandCapacity*3/4 &&
                !FpgaFrame.nextBand(unsigned(y))) break;
            const auto offset=FirstPixelOffset+y*ScanlineWidth;
            FpgaFrame.append(fpga3d::clear(y,ColorBuffer[offset],DepthBuffer[offset],(AttrBuffer[offset]&16)!=0,
                AttrBuffer[offset],EffectiveDispCnt));
            RenderScanline(y,PolygonList,ActivePolygonMask,PrevIsShadowMask,StencilBuffer,
                0,256,FinalPassMinX,FinalPassMaxX);
            const bool fogClear=(EffectiveDispCnt&(1u<<7)) && (GPU3D.RenderClearAttr1&(1u<<15));
            const unsigned first=fogClear?0:std::min(FinalPassMinX[y],FinalPassMaxX[y]);
            const unsigned end=fogClear?256:FinalPassMaxX[y];
            FpgaFrame.append(fpga3d::flush(y,first,end));
            FpgaFrame.publish();
        }
        if (mapFrame) FpgaSpanCacheEnabled = cacheBeforeMap;
    }
    MapEdgesActive=false;
    FieldCommandsActive=false;
    FpgaEmitting=false;
    trace.next(fpga3d::Stage::Submit);
    if(compactFrame?FpgaFrame.submitCompact(FpgaCompact.words,ColorBuffer+FirstPixelOffset,ScanlineWidth):
       FpgaFrame.submit(ColorBuffer+FirstPixelOffset,ScanlineWidth,192,mapFrame))
    {
        if (fpga3d::completedFrames==1 || fpga3d::completedFrames%600==0)
            std::fprintf(stderr,"FPGA3D span_cache_hits=%u polygons=%d reused_commands=%u\n",
                FpgaSpanCacheHits,CurrentPolygonCount,FpgaSpanCacheCommands);
        // submit copied all 256 colors on every row, preserving both borders.
        FpgaColorClearPending = false;
        // Both ordinary Antlia and full NSMB map submissions replace color
        // only. Never reuse metadata after a partial or deferred row clear.
        const bool fullMapClear = mapFrame && FullFrameCompletion && !ClearAtRaster &&
            !BackgroundSpansActive && !BackgroundRowsPrepared && !AlternateRows && !Quarter && !Tiny;
        FpgaKeptClearMetadata = (fpga3d::antliaIndexedTextures || fullMapClear) && !compactFrame &&
            SparseClearStateValid && !BackgroundSoftwareFrame;
        std::fill_n(FinalPassMinX,VisibleScanlines,0);
        std::fill_n(FinalPassMaxX,VisibleScanlines,256);
        CancelRasterIfRequested();
        return trace.finish(Outcome::Accepted,FpgaFrame.commandCount()+FpgaFrame.prefixCount,FpgaFrame.textures.size()*4,FpgaFrame.uploadUs,FpgaFrame.waitUs,FpgaFrame.copyUs);
    }
    // Command preparation advanced edge state. Reconstruct it before taking
    // the original renderer path. No framebuffer was modified on failure.
    if (fpga3d::adaptiveAdmission && !FpgaFrame.valid && !FpgaFrame.transportError)
    {
        // A moving Unova camera can fall under the descriptor limit in
        // just a few rendered pictures. Retry only capacity misses early.
        if (fpga3d::unovaIndexedTextures && EffectiveDispCnt == 0x2b &&
            FpgaFrame.failure == Outcome::CommandCapacity && FpgaFrame.segmented)
            FpgaAdmission.cooldown = 2;
        else FpgaAdmission.unsupported();
    }
    if (fpga3d::profileEnabled && FpgaFrame.failure == Outcome::CommandCapacity)
        std::fprintf(stderr, "MAP_LIMIT polys=%d map=%d rows=%u indexed=%d textures=%zu seg=%d cmd=%zu capacity=%zu disp=%x\n",
            int(CurrentPolygonCount), int(mapFrame), mapRows, int(indexed), FpgaFrame.textures.size()*4,
            int(FpgaFrame.segmented), size_t(FpgaFrame.commandCount()), size_t(FpgaFrame.commandCapacity), unsigned(EffectiveDispCnt));
    PrevIsShadowMask=initialShadowMask;
    SetupRenderPolygons(&GPU3D.RenderPolygonRAM[0],GPU3D.RenderNumPolygons);
    return trace.finish(FpgaFrame.transportError?Outcome::Transport:FpgaFrame.failure);
}

void SoftRenderer3D::RenderPolygonsDualCore(
    bool threaded, Polygon** polygons, int npolys, bool overlapClear)
{
    if (overlapClear)
    {
        if (CancelRasterIfRequested()) return;
        // Clear owns framebuffer/damage state; setup owns polygon state and
        // texture bindings. Neither raster worker may start until both finish.
        ParallelJob_.store(ParallelJob::Clear, std::memory_order_relaxed);
        Platform::Semaphore_Post(Sema_ParallelRasterStart);
    }
    // A fresh single-layer frame starts with no fogged pixels when the
    // clear attribute is unflagged. Exclude retained backgrounds, the
    // clear bitmap, edge marking, AA and all reduced output modes.
    const bool checkFog = FullFrameCompletion && threaded && UseSpriteRasterSpans &&
        GPU3D.NarrowOverlaySpansEnabled() && GPU3D.FixedWProjectionEnabled() &&
        (EffectiveDispCnt & 0x40b8u) == 0x88u && !(GPU3D.RenderClearAttr1 & 0x8000u) &&
        !BackgroundRowsPrepared && !BackgroundSpansActive && !BackgroundSoftwareFrame &&
        !AlternateRows && !Quarter && !Tiny;
    // Reuse the full-frame vertical-bounds walk without relaxing any
    // fog, alpha, shadow, stencil, tile, clear or clipping decisions.
    const bool densePlatform = FullFrameCompletion && threaded && UseSpriteRasterSpans &&
        GPU3D.NarrowOverlaySpansEnabled() && GPU3D.FixedWProjectionEnabled() &&
        EffectiveDispCnt==9 && npolys>=769 && !BackgroundRowsPrepared &&
        !BackgroundSpansActive && !BackgroundSoftwareFrame &&
        !AlternateRows && !Quarter && !Tiny;
    bool fogSource = false;
    const int polygonsPrepared = SetupRenderPolygons(polygons, npolys, true,
        (checkFog || densePlatform) ? &fogSource : nullptr);
    if (fpga3d::profileEnabled && densePlatform) {
        static thread_local unsigned seen=0,direct=0;
        direct+=DirectRasterOrder;
        if ((++seen & 127u)==0)
            std::fprintf(stderr,"NSMB_DIRECT seen=%u direct=%u\n",seen,direct);
    }
    if (overlapClear)
        // A cancellation still consumes the posted job's completion. This
        // fence also protects the next frame, reset and publication.
        Platform::Semaphore_Wait(Sema_ParallelRasterDone);
    if (TryFpgaFrame()) return;
    FinishDeferredColorClear();

    // Both workers see one immutable decision. When no final pass can
    // write a pixel, an alpha-zero row writes none of the three planes.
    // Keep previous damage from other polygons, without adding this span.
    OmitEmptyOverlayDamage = checkFog && !fogSource && !LowerLayerBufferSize;

    const bool antiAliasOnlyFinalPass =
        NDS4MiSTerUseAntiAliasOnlyFinalPass(EffectiveDispCnt);
    if (CancelRasterIfRequested()) return;

    // Keep beta.3's adaptive two-way split for light and transitional work.
    // Enter the four-band scheduler only after two consecutive heavy frames,
    // then retain it across short dips so scenes near the threshold do not
    // alternate scheduling latency every frame. Shadow/stencil safety still
    // selects the adaptive path for the affected frame without resetting this
    // hysteresis. The delayed-worker oracle bypasses the production warm-up.
    // The verified Castlevania profile uses completion-based adaptive splitting.
    // Other games retain the established four-band policy and hysteresis.
    const bool castlevaniaProfile = UseSpriteRasterSpans;
    RasterBalance.SetCastlevaniaProfile(castlevaniaProfile);
    // The Infinite Space W-depth profile favors two contiguous bands.
    // Keep per-frame completion feedback and the regular shadow fallbacks.
    const bool queuedRaster = RasterBandQueue && !castlevaniaProfile &&
        !GPU3D.VectorWDepthEnabled();
    const bool bandQueueHeavy = queuedRaster &&
        (RasterBandQueueTestDelayWorker ||
         polygonsPrepared > RasterBandPolygonThreshold);
    if (!queuedRaster)
    {
        RasterBandQueueActive = false;
        RasterBandHeavyFrames = 0;
        RasterBandLightFrames = 0;
    }
    else if (RasterBandQueueTestDelayWorker)
    {
        RasterBandQueueActive = true;
        RasterBandHeavyFrames = 0;
        RasterBandLightFrames = 0;
    }
    else if (bandQueueHeavy)
    {
        RasterBandLightFrames = 0;
        if (!RasterBandQueueActive &&
            ++RasterBandHeavyFrames >= RasterBandEnterFrames)
        {
            RasterBandQueueActive = true;
            RasterBandHeavyFrames = 0;
        }
    }
    else
    {
        RasterBandHeavyFrames = 0;
        if (RasterBandQueueActive)
        {
            if (++RasterBandLightFrames >= RasterBandExitFrames)
            {
                RasterBandQueueActive = false;
                RasterBandLightFrames = 0;
            }
        }
        else
        {
            RasterBandLightFrames = 0;
        }
    }
    const bool bandQueueRequested =
        RasterBandQueueActive &&
        polygonsPrepared > ScheduledPolygonThreshold;
    bool frameHasShadow = false;
    if (RasterXPartition || (WeightedRasterBands && bandQueueRequested))
    {
        for (int index = 0; index < polygonsPrepared; ++index)
        {
            const Polygon* polygon = PolygonList[index].PolyData;
            if (polygon->IsShadowMask || polygon->IsShadow)
            {
                frameHasShadow = true;
                break;
            }
        }
    }
    // Publish a complete, stencil-checked plan before waking either worker.
    // P019 admits weighted shadow bands only for the existing CRC-qualified
    // USA MKDS policy intersection, at native resolution with AA off. The
    // ordinary four-band path remains the fallback for rejected proposals.
    bool allowShadowWeights = false;
#if NDS4MISTER_SHADOW_WEIGHTED_BANDS
    allowShadowWeights = GPU3D.PairedTextureCoordinatesEnabled() &&
        GPU3D.ApproximateFactorsEnabled() && !AlternateRows && !Quarter &&
        !Tiny && !(EffectiveDispCnt & (1u << 4));
#endif
    for (int band = 0; band <= RasterBandCount; ++band)
        RasterBandBoundaries[band] = band * RasterBandLines;
    if (WeightedRasterBands && bandQueueRequested &&
        (!frameHasShadow || allowShadowWeights))
    {
        u32 tileWork[RasterWorkTileCount] {};
        if (RasterTileHistoryValid)
            std::copy_n(RasterTileHistory, RasterWorkTileCount, tileWork);
        else
        {
            u32 lineWork[VisibleScanlines] {};
            BuildRasterScanlineWork(polygonsPrepared, lineWork);
            for (int line = 0; line < VisibleScanlines; ++line)
                tileWork[line / RasterWorkTileLines] += lineWork[line];
        }
        NDS4MiSTerBalancedRasterBands(tileWork, RasterBandBoundaries);
        for (s32& boundary : RasterBandBoundaries) boundary *= RasterWorkTileLines;
    }
    bool bandQueueSafe =
        bandQueueRequested && RasterBandQueueSafe(polygonsPrepared);
#if NDS4MISTER_SHADOW_WEIGHTED_BANDS
    if (!bandQueueSafe && bandQueueRequested && frameHasShadow &&
        WeightedRasterBands && allowShadowWeights)
    {
        // A proposed cut may cross a stencil dependency even though the old
        // fixed cuts were safe. Check that old plan before falling back to
        // adaptive two-way rendering; never weaken the ordering proof.
        for (int band = 0; band <= RasterBandCount; ++band)
            RasterBandBoundaries[band] = band * RasterBandLines;
        bandQueueSafe = RasterBandQueueSafe(polygonsPrepared);
    }
#endif
    const bool bandQueueFrame = bandQueueSafe;
    CollectRasterTileCosts =
        WeightedRasterBands && bandQueueFrame &&
        (!frameHasShadow || allowShadowWeights);
    if (!CollectRasterTileCosts) RasterTileHistoryValid = false;
    else std::fill_n(RasterTileCosts, RasterWorkTileCount, 0);
    // AA edge coverage advances only for depth/alpha-accepted pixels.
    // An X-clipped worker cannot reconstruct the skipped edge prefix from
    // its width, and reading its peer's pixels would violate ownership.
    // Retain the established Y split for these frames; non-AA shadows can
    // still use disjoint X intervals, and safe band-queue frames are intact.
    const bool xPartitionFrame =
        RasterXPartition && frameHasShadow && !bandQueueFrame &&
        !(EffectiveDispCnt & (1u << 4));
    const u32 appliedPrimaryPermille = RasterBalance.PrimaryPermille();
    const s32 SplitLine = bandQueueFrame ? RasterBandBoundaries[1] :
        (xPartitionFrame ? 0 :
         ChooseParallelRasterSplitLine(polygonsPrepared));
    const s32 SplitX = xPartitionFrame ?
        ChooseParallelRasterSplitX(polygonsPrepared) : 128;
    ParallelRasterSplitLine_.store(SplitLine, std::memory_order_relaxed);
    ParallelRasterSplitX_.store(SplitX, std::memory_order_relaxed);
    ParallelRasterBandQueueFrame_.store(
        bandQueueFrame, std::memory_order_relaxed);
    ParallelRasterXPartitionFrame_.store(
        xPartitionFrame, std::memory_order_relaxed);
    PrepareParallelRasterBand(
        polygonsPrepared, SplitLine, xPartitionFrame);
    ParallelRasterNs.store(0, std::memory_order_relaxed);
    ParallelRasterJobs.store(0, std::memory_order_relaxed);
    ParallelRasterAdvancedScanlines.store(0, std::memory_order_relaxed);
    ParallelRasterCompletionNs.store(0, std::memory_order_relaxed);
    ParallelRasterNextBand_.store(
        bandQueueFrame ? 2 : RasterBandCount,
        std::memory_order_relaxed);
    Platform::Semaphore_Reset(Sema_ParallelRasterDone);

    const auto rasterStarted =
        renderer3DProfileStarted(Parent.StageProfileEnabled);
    const u64 balanceStartedNs = AdaptiveRasterSplit && !bandQueueFrame ?
        renderer3DClockNowNs() : 0;
    ParallelJob_.store(ParallelJob::Raster, std::memory_order_relaxed);
    Platform::Semaphore_Post(Sema_ParallelRasterStart);
    RasterBandResult primaryResult;
    if (bandQueueFrame)
    {
        primaryResult = RenderRasterBandJobs(
            0, PolygonList, ActivePolygonMask,
            PrevIsShadowMask, StencilBuffer);
    }
    else if (xPartitionFrame)
    {
        primaryResult.RenderNs = RenderScanlineBand(
            0, VisibleScanlines, PolygonList, ActivePolygonMask,
            PrevIsShadowMask, StencilBuffer, 0, SplitX,
            FinalPassMinX, FinalPassMaxX);
        primaryResult.Jobs = 1;
    }
    else
    {
        primaryResult.RenderNs = RenderScanlineBand(
            0, SplitLine, PolygonList, ActivePolygonMask,
            PrevIsShadowMask, StencilBuffer, 0, 256,
            FinalPassMinX, FinalPassMaxX);
        primaryResult.Jobs = 1;
    }
    const u64 primaryCompletedNs = AdaptiveRasterSplit && !bandQueueFrame ?
        renderer3DClockNowNs() : 0;
    const auto joinStarted =
        renderer3DProfileStarted(Parent.StageProfileEnabled);
    Platform::Semaphore_Wait(Sema_ParallelRasterDone);

    if (RenderFrameCanceled.load(std::memory_order_relaxed))
    {
        RasterTileHistoryValid = false;
        return;
    }
    if (CollectRasterTileCosts)
    {
        for (int tile = 0; tile < RasterWorkTileCount; ++tile)
            RasterTileHistory[tile] = RasterTileHistoryValid ?
                static_cast<u32>((u64(RasterTileHistory[tile]) * 3 + RasterTileCosts[tile]) / 4) :
                RasterTileCosts[tile];
        RasterTileHistoryValid = true;
    }

    if (xPartitionFrame)
    {
        // Both workers execute the same polygon sequence for every row, so
        // the carry flag must be identical. Their parity-stencil buffers hold
        // authoritative disjoint columns; merge CPU1's half only after the
        // raster completion fence.
        assert(PrevIsShadowMask == ParallelPrevIsShadowMask);
        for (s32 parity = 0; parity < 2; ++parity)
            std::copy_n(
                &ParallelStencilBuffer[parity * 256 + SplitX],
                256 - SplitX,
                &StencilBuffer[parity * 256 + SplitX]);
    }

    if (AdaptiveRasterSplit && !bandQueueFrame)
    {
        const u64 secondaryCompletedNs =
            ParallelRasterCompletionNs.load(std::memory_order_acquire);
        if (primaryCompletedNs >= balanceStartedNs &&
            secondaryCompletedNs >= balanceStartedNs)
        {
            RasterBalance.Observe(
                primaryCompletedNs - balanceStartedNs,
                secondaryCompletedNs - balanceStartedNs,
                GPU3D.IsPositionalDamageProbeEligible() && EffectiveDispCnt == 9 &&
                FullFrameCompletion && !xPartitionFrame && !LowerLayerBufferSize &&
                !AlternateRows && !Quarter && !Tiny);
        }
    }

    if (Parent.StageProfileEnabled)
    {
        ++Parent.StageProfile.ThreeDParallelFrames;
        Parent.StageProfile.ThreeDPrimaryRasterNs += primaryResult.RenderNs;
        Parent.StageProfile.ThreeDSecondaryRasterNs +=
            ParallelRasterNs.load(std::memory_order_relaxed);
        Parent.StageProfile.ThreeDParallelJoinNs +=
            renderer3DProfileElapsedNs(joinStarted);
        Parent.StageProfile.ThreeDRasterNs +=
            renderer3DProfileElapsedNs(rasterStarted);
        if (bandQueueFrame)
        {
            auto& profile = Parent.StageProfile;
            ++profile.ThreeDBandQueueFrames;
            profile.ThreeDBandQueueJobs += primaryResult.Jobs +
                ParallelRasterJobs.load(std::memory_order_relaxed);
            profile.ThreeDBandQueueAdvancedScanlines +=
                primaryResult.AdvancedScanlines +
                ParallelRasterAdvancedScanlines.load(
                    std::memory_order_relaxed);
        }
        else if (xPartitionFrame)
        {
            auto& profile = Parent.StageProfile;
            if (profile.ThreeDXPartitionFrames == 0)
            {
                profile.ThreeDXPartitionSplitMin = SplitX;
                profile.ThreeDXPartitionSplitMax = SplitX;
            }
            ++profile.ThreeDXPartitionFrames;
            profile.ThreeDXPartitionSplitTotal += SplitX;
            profile.ThreeDXPartitionSplitMin = std::min<u64>(
                profile.ThreeDXPartitionSplitMin, SplitX);
            profile.ThreeDXPartitionSplitMax = std::max<u64>(
                profile.ThreeDXPartitionSplitMax, SplitX);
        }
        else if (bandQueueRequested)
        {
            ++Parent.StageProfile.ThreeDBandQueueShadowFallbackFrames;
        }
        if (AdaptiveRasterSplit && !bandQueueFrame && !xPartitionFrame)
        {
            auto& profile = Parent.StageProfile;
            if (profile.ThreeDAdaptiveFrames == 0)
            {
                profile.ThreeDAdaptivePrimaryPermilleMin =
                    appliedPrimaryPermille;
                profile.ThreeDAdaptivePrimaryPermilleMax =
                    appliedPrimaryPermille;
                profile.ThreeDAdaptiveSplitLineMin = SplitLine;
                profile.ThreeDAdaptiveSplitLineMax = SplitLine;
            }
            ++profile.ThreeDAdaptiveFrames;
            profile.ThreeDAdaptivePrimaryPermilleTotal +=
                appliedPrimaryPermille;
            profile.ThreeDAdaptivePrimaryPermilleMin = std::min<u64>(
                profile.ThreeDAdaptivePrimaryPermilleMin,
                appliedPrimaryPermille);
            profile.ThreeDAdaptivePrimaryPermilleMax = std::max<u64>(
                profile.ThreeDAdaptivePrimaryPermilleMax,
                appliedPrimaryPermille);
            profile.ThreeDAdaptiveSplitLineTotal += SplitLine;
            profile.ThreeDAdaptiveSplitLineMin = std::min<u64>(
                profile.ThreeDAdaptiveSplitLineMin, SplitLine);
            profile.ThreeDAdaptiveSplitLineMax = std::max<u64>(
                profile.ThreeDAdaptiveSplitLineMax, SplitLine);
        }
    }

    if (Quarter) ExpandQuarterColumns();
    if (AlternateRows) DuplicateAlternateRows(true);

    // Both workers have joined. A fully completed frame requires no
    // per-line notification and fog is the only possible remaining effect.
    if (checkFog && !fogSource && !LowerLayerBufferSize)
    {
        // The previous clear invalidated this flag. Publish a transparent
        // border only after both workers joined and merged their spans.
        // A genuinely reused raster retains the same colors and bounds.
        TransparentBorderReady = (GPU3D.RenderClearAttr1 & 0x001f0000u) == 0;
        return;
    }

    // Raster is joined before any final processing. Legacy scanline consumers
    // retain canonical row order and their existing completion tokens.
    const auto finalPassStarted =
        renderer3DProfileStarted(Parent.StageProfileEnabled);
    if (ParallelFinalPass && threaded && FullFrameCompletion)
    {
        constexpr s32 split = VisibleScanlines / 2;
        const bool edgeMarking = EffectiveDispCnt & (1 << 5);
        // Edge marking reads neighbor attribute words while writing coverage
        // bits in its own word. Two untouched boundary rows prevent a C++
        // read/write race, even though the polygon-ID bits never change.
        const s32 primaryEnd = edgeMarking ? split - 1 : split;
        ParallelFinalFirstLine = edgeMarking ? split + 1 : split;
        ParallelFinalAntiAliasOnly = antiAliasOnlyFinalPass;
        ParallelJob_.store(ParallelJob::FinalPass, std::memory_order_relaxed);
        Platform::Semaphore_Post(Sema_ParallelRasterStart);
        FinalPassRows(0, primaryEnd, antiAliasOnlyFinalPass);
        Platform::Semaphore_Wait(Sema_ParallelRasterDone);
        if (CancelRasterIfRequested()) return;
        if (edgeMarking)
            FinalPassRows(split - 1, split + 1, antiAliasOnlyFinalPass);
    }
    else if (antiAliasOnlyFinalPass)
    {
        for (s32 y = 0; y < VisibleScanlines; y++)
        {
            if (CancelRasterIfRequested()) return;
            ScanlineFinalPassAntiAlias(y);
            if (threaded && !FullFrameCompletion)
                Platform::Semaphore_Post(Sema_ScanlineCount);
        }
    }
    else
    {
        for (s32 y = 0; y < VisibleScanlines; y++)
        {
            if (CancelRasterIfRequested()) return;
            ScanlineFinalPass(y);
            if (threaded && !FullFrameCompletion)
                Platform::Semaphore_Post(Sema_ScanlineCount);
        }
    }
    if (AlternateRows && !CancelRasterIfRequested()) DuplicateAlternateRows(false);
    if (Parent.StageProfileEnabled)
        Parent.StageProfile.ThreeDFinalPassNs +=
            renderer3DProfileElapsedNs(finalPassStarted);
}

void SoftRenderer3D::FinalPassRows(
    s32 firstLine, s32 endLine, bool antiAliasOnly)
{
    if (antiAliasOnly)
    {
        for (s32 y = firstLine; y < endLine; ++y)
        {
            if (CancelRasterIfRequested()) return;
            ScanlineFinalPassAntiAlias(y);
        }
    }
    else
    {
        for (s32 y = firstLine; y < endLine; ++y)
        {
            if (CancelRasterIfRequested()) return;
            ScanlineFinalPass(y);
        }
    }
}

void SoftRenderer3D::RenderPolygons(bool threaded, Polygon** polygons, int npolys)
{
    SetupRenderPolygons(polygons, npolys, true);
    if (TryFpgaFrame()) return;
    FinishDeferredColorClear();

    if (CancelRasterIfRequested()) return;

    if (AlternateRows)
    {
        RenderScanlineBand(0, VisibleScanlines, PolygonList, ActivePolygonMask,
            PrevIsShadowMask, StencilBuffer, 0, 256, FinalPassMinX, FinalPassMaxX);
        if (CancelRasterIfRequested()) return;
        if (Quarter) ExpandQuarterColumns();
        DuplicateAlternateRows(true);
        FinalPassRows(0, VisibleScanlines, false);
        if (!CancelRasterIfRequested()) DuplicateAlternateRows(false);
        return;
    }

    auto stageStarted =
        renderer3DProfileStarted(Parent.StageProfileEnabled);
    RenderScanline(
        0, PolygonList, ActivePolygonMask,
        PrevIsShadowMask, StencilBuffer, 0, 256,
        FinalPassMinX, FinalPassMaxX);
    if (Parent.StageProfileEnabled)
        Parent.StageProfile.ThreeDRasterNs +=
            renderer3DProfileElapsedNs(stageStarted);

    for (s32 y = 1; y < 192; y++)
    {
        if (CancelRasterIfRequested()) return;
        stageStarted = renderer3DProfileStarted(Parent.StageProfileEnabled);
        RenderScanline(
            y, PolygonList, ActivePolygonMask,
            PrevIsShadowMask, StencilBuffer, 0, 256,
            FinalPassMinX, FinalPassMaxX);
        if (Parent.StageProfileEnabled)
            Parent.StageProfile.ThreeDRasterNs +=
                renderer3DProfileElapsedNs(stageStarted);
        stageStarted = renderer3DProfileStarted(Parent.StageProfileEnabled);
        ScanlineFinalPass(y-1);
        if (Parent.StageProfileEnabled)
            Parent.StageProfile.ThreeDFinalPassNs +=
                renderer3DProfileElapsedNs(stageStarted);

        if (threaded && !FullFrameCompletion)
            // Notify the main thread that we're done with a scanline.
            Platform::Semaphore_Post(Sema_ScanlineCount);
    }

    if (CancelRasterIfRequested()) return;
    stageStarted = renderer3DProfileStarted(Parent.StageProfileEnabled);
    ScanlineFinalPass(191);
    if (Parent.StageProfileEnabled)
        Parent.StageProfile.ThreeDFinalPassNs +=
            renderer3DProfileElapsedNs(stageStarted);

    if (threaded && !FullFrameCompletion)
        // If this renderer is threaded, notify the main thread that we're done with the frame.
        Platform::Semaphore_Post(Sema_ScanlineCount);
}

void SoftRenderer3D::FinishRendering()
{
    if (RenderThreadRunning.load(std::memory_order_relaxed) && !GPU3D.AbortFrame &&
        (!FullFrameCompletion || !RenderFrameFinished))
    {
        Platform::Semaphore_Wait(Sema_RenderDone);
        Platform::Semaphore_Reset(Sema_ScanlineCount);
        RenderFrameFinished = true;
    }
}

u32 SoftRenderer3D::CurrentEffectMask() noexcept
{
    DropShadows = DropShadowsRequested || GPU3D.ShadowOmissionEnabled();
    if (!GraphicsControl.attached()) return DisabledEffectBits;
    // One atomic snapshot chooses both options for this frame. The host's
    // saved/menu setting takes precedence over the legacy experiment variable.
    const auto settings = GraphicsControl.settings();
    AlternateRowsRequested = settings.halfRows;
    QuarterRequested = settings.quarter;
    TinyRequested = settings.tiny;
    RenderOff = settings.renderOff;
    return (DisabledEffectBits & ~(1u << 4)) |
        (settings.antiAlias ? 0u : (1u << 4));
}

void SoftRenderer3D::Blank3DFrame()
{
    TransparentBorderReady = false;
    InvalidateBackgroundRows();
    // Ignore even an opaque guest clear color. The diagnostic exposes only 2D.
    // Keep the usual completion fences and leave architectural GX state intact.
    memset(ColorBuffer, 0, sizeof(ColorBuffer));
    SparseClearStateValid = false;
    RasterTileHistoryValid = false;
}

void SoftRenderer3D::InvalidateBackgroundRows() noexcept
{
    std::fill_n(BackgroundReuse, 192, false);
    BackgroundRowsPrepared = false;
    BackgroundSoftwareFrame = false;
    BackgroundSpanFrame = BackgroundSpansActive = false;
    if (BackgroundRows) BackgroundRows->invalidate();
    if (BackgroundSpans) BackgroundSpans->invalidate();
}

bool SoftRenderer3D::IsFpgaLightFrameGeometry() const
{
    // Same admission estimate as IsFpgaLightScene, before polygon setup.
    // This lets software row reuse preserve the existing FPGA decision.
    unsigned count = 0;
    u32 work = 0;
    for (unsigned i = 0; i < GPU3D.RenderNumPolygons; ++i)
    {
        const Polygon* polygon = GPU3D.RenderPolygonRAM[i];
        if (polygon->Degenerate) continue;
        ++count;
        int first = std::clamp(polygon->YTop, 0, VisibleScanlines);
        int end = std::clamp(polygon->YBottom, 0, VisibleScanlines);
        if (polygon->YTop == polygon->YBottom &&
            polygon->YTop >= 0 && polygon->YTop < VisibleScanlines)
            end = first + 1;
        if (first >= end) continue;
        s32 left = 256, right = -1;
        for (u32 vertex = 0; vertex < polygon->NumVertices; ++vertex)
        {
            const s32 x = RasterX(polygon->Vertices[vertex]);
            left = std::min(left, x);
            right = std::max(right, x);
        }
        left = std::clamp(left, 0, 255);
        right = std::clamp(right, 0, 255);
        work += u32(std::max(1, right - left + 1)) * u32(end - first);
        if (work >= 32768) return false;
    }
    return count >= 32;
}

void SoftRenderer3D::PrepareBackgroundRows(bool textureChanged, bool forceRecovery)
{
    std::fill_n(BackgroundReuse, 192, false);
    BackgroundRowsPrepared = false;
    BackgroundSoftwareFrame = false;
    BackgroundSpanFrame = BackgroundSpansActive = false;
    const bool positional = GPU3D.DrawPositionReuseEnabled();
    // Dense NSMB pictures spend more time scheduling tiny triangles than
    // they save by retaining unchanged rows. Invalidate on both transitions.
    const bool densePlatform = DualCoreRaster && FullFrameCompletion &&
        GPU3D.NarrowOverlaySpansEnabled() && GPU3D.FixedWProjectionEnabled() &&
        EffectiveDispCnt==9 && GPU3D.RenderNumPolygons>=769 &&
        !AlternateRows && !Quarter && !Tiny && UseSpriteRasterSpans;
    const bool eligible = !densePlatform && (positional || GPU3D.BackgroundRowReuseEnabled()) &&
        FullFrameCompletion && UseTextureCache && !RenderOff &&
        !AlternateRows && !Quarter && !Tiny && !DropShadows &&
        !ApproximateFactors && !NeutralWhite &&
        !(EffectiveDispCnt & ((1u << 4) | (1u << 5) | (1u << 7) | (1u << 14))) &&
        GPU3D.RenderNumPolygons <= 2048;
    if (!eligible)
    {
        if (BackgroundRows) BackgroundRows->invalidate();
        if (BackgroundSpans) BackgroundSpans->invalidate();
        return;
    }
    const bool software = !fpga3d::available() ||
        (fpga3d::adaptiveAdmission &&
         (FpgaAdmission.cooldown || LayeredSoftwareFrame || IsFpgaLightFrameGeometry()));
    if (!software)
    {
        if (BackgroundRows) BackgroundRows->invalidate();
        if (BackgroundSpans) BackgroundSpans->invalidate();
        return;
    }
    if (UseBackgroundSpans)
    {
        if (BackgroundRows) BackgroundRows->invalidate();
        if (!BackgroundSpans) BackgroundSpans = std::make_unique<NDS4MiSTerBackgroundSpanCache>();
        if (forceRecovery) BackgroundSpans->invalidate();
        if (positional)
            BackgroundSpans->preparePositions(GPU3D, EffectiveDispCnt, [&](const Polygon& p) {
                return !textureChanged || TextureCache.HasDecodedTexture(p.TexParam, p.TexPalette);
            }, PositionalDamageProbe && GPU3D.IsPositionalDamageProbeEligible() &&
                GPU3D.IntegralTextureSpansEnabled());
        else
            BackgroundSpans->prepare(GPU3D, EffectiveDispCnt, !textureChanged);
        std::copy(BackgroundSpans->reusable.begin(), BackgroundSpans->reusable.end(), BackgroundReuse);
        std::copy(BackgroundSpans->dirtyStart.begin(), BackgroundSpans->dirtyStart.end(), BackgroundDirtyStart);
        std::copy(BackgroundSpans->dirtyEnd.begin(), BackgroundSpans->dirtyEnd.end(), BackgroundDirtyEnd);
        BackgroundSpansActive = BackgroundSpans->reusedPixels != 0;
        BackgroundSpanFrame = BackgroundRowsPrepared = BackgroundSoftwareFrame = true;
        return;
    }
    if (BackgroundSpans) BackgroundSpans->invalidate();
    if (!BackgroundRows)
        BackgroundRows = std::make_unique<NDS4MiSTerBackgroundRowCache>();
    if (forceRecovery) BackgroundRows->invalidate();
    BackgroundRows->prepare(GPU3D, EffectiveDispCnt, !textureChanged);
    std::copy(BackgroundRows->reusable.begin(), BackgroundRows->reusable.end(),
        BackgroundReuse);
    BackgroundRowsPrepared = true;
    BackgroundSoftwareFrame = true;
}

void SoftRenderer3D::FinishBackgroundRows() noexcept
{
    // Cancellation can arrive after ClearBuffers and before polygon setup.
    FinishDeferredColorClear();
    if (ClearAtRaster)
    {
        // A canceled frame can leave scheduled stores unexecuted after
        // damage bounds were reset. Recovery must clear the complete image.
        if (RenderFrameCanceled.load(std::memory_order_relaxed) || GPU3D.AbortFrame)
            SparseClearStateValid = false;
        ClearAtRaster = false;
    }
    if (!BackgroundRowsPrepared) return;
    BackgroundRowsPrepared = false;
    if (RenderFrameCanceled.load(std::memory_order_relaxed) || GPU3D.AbortFrame)
    {
        InvalidateBackgroundRows();
        return;
    }
    if (BackgroundSpanFrame) BackgroundSpans->commit();
    else BackgroundRows->commit();
    ++BackgroundRowFrames;
    BackgroundCachedRows += BackgroundSpanFrame ? BackgroundSpans->hitRows : BackgroundRows->hitRows;
}

// In the kennel only engine A consumes 3D. Full master brightness
// saturates all its RGB channels even if B is already showing the roster.
// Without capture or line lookahead the consumer checks this again at
// composition, against the actual registers of the row being displayed.
bool SoftRenderer3D::DisplayHides3D() const noexcept
{
    return GPU3D.ColumnRunsEnabled() && FullFrameCompletion &&
        Parent.PackedOutput && !Parent.LineCache && GPU.ScreensEnabled &&
        !GPU.ScreenSwap && GPU.MasterBrightnessA == 0x4010u &&
        GPU.GPU2D_A.DispCnt == 0x211118u && GPU.GPU2D_B.DispCnt == 0x211410u &&
        !GPU.CaptureEnable && GPU.CaptureCnt == 0x370010u;
}

void SoftRenderer3D::RenderFrame()
{
    DeferredWhiteRaster = false;
    // A policy transition changes each cached layer's metadata stride.
    // Discard the previous layout before any new lookup or worker starts.
    const bool trackOpacity = fpga3d::unovaIndexedTextures || fpga3d::reuseJohtoModels ||
        GPU3D.TextureOpacityEnabled() || GPU3D.VisibleTileSchedulingEnabled() ||
        (GPU3D.CoveredSpriteTilesEnabled() && !GPU3D.IntegralTextureSpansEnabled() && GPU3D.SpriteTilesForFrame(0));
    const bool cacheTints = GPU3D.TileTintCacheEnabled();
    const bool trackCells = fpga3d::reuseJohtoModels;
    if (TextureCache.Loader().TrackOpacity != trackOpacity ||
        TextureCache.Loader().TrackCells != trackCells ||
        TextureCache.Loader().CacheTileTints != cacheTints)
    {
        TextureCache.Reset();
        TextureCache.Loader().TrackOpacity = trackOpacity;
        TextureCache.Loader().TrackCells = trackCells;
        TextureCache.Loader().CacheTileTints = cacheTints;
        TextureCache.Extra16x16HistoryBytes = cacheTints ? SoftTexcacheLoader::TileTintWords * sizeof(u32) : 0;
        GPU3D.RenderFrameIdentical = false;
    }
    UseRectangleTextureX = RectangleTextureXOverride < 0 ?
        GPU3D.RectangleTextureXEnabled() : RectangleTextureXOverride != 0;
    TextureCache.NColor8PaletteExpansionEnabled = NColor8PaletteOverride < 0 ?
        GPU3D.NColor8PaletteExpansionEnabled() : NColor8PaletteOverride != 0;
    TextureCache.ValidateBytes = GPU3D.NiNoKuniRendererEnabled();
    TextureCache.RangeHashReuseEnabled = TextureRangeHashOverride < 0 ?
        GPU3D.TextureRangeHashReuseEnabled() : TextureRangeHashOverride != 0;
    TextureCache.CompressedPaletteRangeEnabled = GPU3D.CompressedPaletteRangeEnabled();
    ApproximateFactors = ApproximateFactorsOverride < 0 ? GPU3D.ApproximateFactorsEnabled() :
        ApproximateFactorsOverride != 0;
    SolidSpans = SolidSpansOverride < 0 ? GPU3D.SolidSpansEnabled() :
        SolidSpansOverride != 0;
    // Snapshot display state on the submitting thread. Each camera can
    // use a disjoint set of textures even on adjacent rendered frames.
    KartCameraPair = fpga3d::kartTextureBanks && GPU.ScreensEnabled &&
        ((GPU.GPU2D_A.DispCnt == 0x11308u && GPU.GPU2D_B.DispCnt == 0x11025u &&
          GPU.CaptureCnt == 0x80320010u) ||
         (GPU.GPU2D_A.DispCnt == 0x10308u && GPU.GPU2D_B.DispCnt == 0x10425u &&
          GPU.CaptureCnt == 0x80330010u));
    // Snapshot the register on the submitting thread. On dense NSMB
    // scenes with all BGs enabled, encoding scanline descriptors can
    // take longer than both ARM workers rendering the complete image.
    // The map's BG0-only layout still uses its normal admission policy.
    LayeredSoftwareFrame = fpga3d::adaptiveAdmission && DualCoreRaster &&
        FullFrameCompletion && GPU3D.NarrowOverlaySpansEnabled() &&
        GPU3D.FixedWProjectionEnabled() && GPU3D.RenderNumPolygons >= 512 &&
        (GPU.GPU2D_A.DispCnt & ~0x2000u) == 0xc8211f3du && !GPU.CaptureEnable;
    const bool previousRenderOff = RenderOff;
    const bool previousDropShadows = DropShadows;
    const u32 nextDispCnt = GPU3D.RenderDispCnt & ~CurrentEffectMask();
    // Capture the NSMB map layout before handing work to the renderer.
    // Some maps retain the fog setting from the preceding level.
    OverworldFrame = fpga3d::adaptiveAdmission && FullFrameCompletion &&
        GPU3D.NarrowOverlaySpansEnabled() && GPU3D.FixedWProjectionEnabled() &&
        (nextDispCnt == 9 || nextDispCnt == 0x689) &&
        GPU.GPU2D_A.DispCnt == 0xc821113du && GPU.GPU2D_B.DispCnt == 0x11f10u &&
        !GPU.CaptureEnable && !(GPU.CaptureCnt & (1u << 31));
    // Neutral-white shading has a separate cartridge policy and requires AA Off.
    NeutralWhite = NeutralWhiteOverride < 0 ?
        GPU3D.NeutralWhiteEnabled() && !(nextDispCnt & 16) :
        NeutralWhiteOverride != 0;
    const bool previousAlternateRows = AlternateRows;
    const bool previousQuarter = Quarter;
    const bool previousTiny = Tiny;
    UseSpriteRasterSpans = GPU3D.SpriteRasterSpansForFrame(nextDispCnt);
    // Crowded fogged stages have many small sprites. Stay on the
    // existing dual-core raster path without recomputing their bounding
    // boxes for hardware admission. Exclude the BG0-only overworld.
    LayeredSoftwareFrame = LayeredSoftwareFrame && UseSpriteRasterSpans &&
        (nextDispCnt == 9 || (nextDispCnt == 0x689 && GPU3D.RenderNumPolygons >= 800));
    UseSpriteTiles = GPU3D.SpriteTilesForFrame(nextDispCnt);
    const bool effectsChanged = nextDispCnt != EffectiveDispCnt;
    EffectiveDispCnt = nextDispCnt;
    UpdateAlternateRows();
    const bool qualityChanged = effectsChanged || previousDropShadows != DropShadows ||
        previousAlternateRows != AlternateRows ||
        previousRenderOff != RenderOff || previousQuarter != Quarter || previousTiny != Tiny;
    if (previousRenderOff != RenderOff) {
        SparseClearStateValid = false;
        RasterTileHistoryValid = false;
    }
    RenderFrameFinished = false;
    RenderCancelRequested.store(false, std::memory_order_relaxed);
    RenderFrameCanceled.store(false, std::memory_order_relaxed);
    if (RenderOff)
    {
        // Do not consume VRAM dirty state: normal rendering must catch up when
        // re-enabled. Geometry commands/queries and the 2D engines still run.
        const bool recovery = RenderForceNextFrame.exchange(false, std::memory_order_relaxed);
        FrameIdentical = previousRenderOff && !qualityChanged && !recovery;
        if (Parent.StageProfileEnabled) {
            ++Parent.StageProfile.ThreeDFrames;
            Parent.StageProfile.ThreeDIdenticalFrames += FrameIdentical;
        }
        if (RenderThreadRunning.load(std::memory_order_relaxed))
            Platform::Semaphore_Post(Sema_RenderStart);
        else if (!FrameIdentical) Blank3DFrame();
        return;
    }
    const auto coherenceStarted =
        renderer3DProfileStarted(Parent.StageProfileEnabled);
    TextureCache.ContentIdentityEnabled = TextureHistoryEnabled &&
        GPU3D.IntegralTextureSpansEnabled();
    if(TextureCache.ContentIdentityEnabled)++TextureHistoryFrames;
    bool textureChanged;
    if (UseTextureCache)
    {
        u8 clearBitmapDirty = 0;
        textureChanged = TextureCache.Update(clearBitmapDirty, PreserveUploadSnapshot,
            UploadTraceEnabled ? &UploadAtStart : nullptr,
            GPU3D.RowDepthRectanglesEnabled() || GPU3D.FilterUnchangedTextureBlocksEnabled());
        if (UploadTraceEnabled)
        {
            std::copy_n(GPU.VRAMCNT, 9, UploadBanksAtStart);
            std::copy_n(GPU.VRAMMap_Texture, 4, UploadTextureMapping);
            std::copy_n(GPU.VRAMMap_TexPal, 8, UploadPaletteMapping);
        }
    }
    else
    {
        auto textureDirty =
            GPU.VRAMDirty_Texture.DeriveState(GPU.VRAMMap_Texture, GPU);
        auto texPalDirty =
            GPU.VRAMDirty_TexPal.DeriveState(GPU.VRAMMap_TexPal, GPU);
        textureChanged = GPU.MakeVRAMFlat_TextureCoherent(textureDirty);
        textureChanged |= GPU.MakeVRAMFlat_TexPalCoherent(texPalDirty);
    }

    if (Parent.StageProfileEnabled) RecordPaletteDiagnostic(PaletteAtStart);

    const bool forceRecovery =
        RenderForceNextFrame.exchange(false, std::memory_order_relaxed);
    FrameIdentical =
        !qualityChanged && !forceRecovery && !textureChanged && GPU3D.RenderFrameIdentical;
    // VRAM writes outside the submitted texture set do not change this image.
    // Check after cache invalidation, before polygon setup can repopulate a miss.
    // Clear-image mode samples VRAM directly, independent of the texture cache.
    if (fpga3d::unovaTextureReuse && textureChanged && GPU3D.RenderFrameIdentical &&
        !qualityChanged && !forceRecovery && UseTextureCache && FullFrameCompletion &&
        !AlternateRows && !Quarter && !Tiny && !(EffectiveDispCnt & (1u << 14)) &&
        (EffectiveDispCnt & 1u) && GPU3D.RenderNumPolygons > 0 &&
        GPU3D.RenderNumPolygons <= GPU3D.RenderPolygonRAM.size())
    {
        FrameIdentical = true;
        for (u32 i=0; i<GPU3D.RenderNumPolygons; ++i)
        {
            const Polygon* p = GPU3D.RenderPolygonRAM[i];
            if (!p || (((p->TexParam >> 26) & 7) &&
                       !TextureCache.HasDecodedTexture(p->TexParam, p->TexPalette)))
            {
                FrameIdentical = false;
                break;
            }
        }
    }
    if (!FrameIdentical)
        PrepareBackgroundRows(textureChanged, qualityChanged || forceRecovery);

    if (Parent.StageProfileEnabled)
    {
        ++Parent.StageProfile.ThreeDFrames;
        Parent.StageProfile.ThreeDIdenticalFrames += FrameIdentical;
        Parent.StageProfile.ThreeDRasterRecoveryFrames += forceRecovery;
        Parent.StageProfile.ThreeDCoherenceNs +=
            renderer3DProfileElapsedNs(coherenceStarted);
    }

    if (RenderThreadRunning.load(std::memory_order_relaxed))
    {
        // Geometry and texture latches above run normally. No worker
        // or completion token exists for a fully hidden job. A subsequent
        // submission must not reuse an image that was never rendered.
        if (!FrameIdentical && DisplayHides3D())
        {
            DeferredWhiteRaster = true;
            RenderForceNextFrame.store(true, std::memory_order_relaxed);
            RenderFrameFinished = true;
            return;
        }
        // "Render thread, you're up! Get moving."
        Platform::Semaphore_Post(Sema_RenderStart);
    }
    else if (!FrameIdentical)
    {
        ClearBuffers(true);
        RenderPolygons(false, &GPU3D.RenderPolygonRAM[0], GPU3D.RenderNumPolygons);
        FinishBackgroundRows();
    }
}

void SoftRenderer3D::RestartFrame()
{
    SetupRenderThread();
    const bool previousRenderOff = RenderOff;
    const bool previousDropShadows = DropShadows;
    const u32 next = GPU3D.RenderDispCnt & ~CurrentEffectMask();
    if (next != EffectiveDispCnt || previousRenderOff != RenderOff ||
        previousDropShadows != DropShadows) FrameIdentical = false;
    if (previousRenderOff != RenderOff) {
        SparseClearStateValid = false;
        RasterTileHistoryValid = false;
    }
    EffectiveDispCnt = next;
    UpdateAlternateRows();
    EnableRenderThread();
}

void SoftRenderer3D::RenderThreadFunc()
{
    CastlePlacement placement;
    for (;;)
    {
        // Wait for a notice from the main thread to start rendering (or to stop entirely).
        Platform::Semaphore_Wait(Sema_RenderStart);
        if (!RenderThreadRunning) return;
        placement.apply(GPU3D.NarrowOverlaySpansEnabled() &&
                        GPU3D.FixedWProjectionEnabled() && DualCoreRaster &&
                        FullFrameCompletion, 1);

        // Protect the GPU state from the main thread.
        // Some melonDS frontends (though not ours)
        // will repeatedly save or load states;
        // if they do so while the render thread is busy here,
        // the ensuing race conditions may cause a crash
        // (since some of the GPU state includes pointers).
        RenderThreadRendering = true;
        if (FrameIdentical)
        { // If no rendering is needed, just say we're done.
            if (!FullFrameCompletion)
                Platform::Semaphore_Post(Sema_ScanlineCount, 192);
        }
        else if (RenderOff)
        {
            Blank3DFrame();
            if (!FullFrameCompletion)
                Platform::Semaphore_Post(Sema_ScanlineCount, 192);
        }
        else if (ParallelClear && DualCoreRaster && FullFrameCompletion)
        {
            RenderPolygonsDualCore(
                true, &GPU3D.RenderPolygonRAM[0], GPU3D.RenderNumPolygons, true);
        }
        else
        {
            const auto clearStarted =
                renderer3DProfileStarted(Parent.StageProfileEnabled);
            const bool canceledBeforeClear = CancelRasterIfRequested();
            if (!canceledBeforeClear) ClearBuffers(true);
            if (Parent.StageProfileEnabled)
                Parent.StageProfile.ThreeDClearNs +=
                    renderer3DProfileElapsedNs(clearStarted);
            if (!canceledBeforeClear && !CancelRasterIfRequested())
            {
                if (DualCoreRaster)
                    RenderPolygonsDualCore(
                        true, &GPU3D.RenderPolygonRAM[0],
                        GPU3D.RenderNumPolygons);
                else
                    RenderPolygons(
                        true, &GPU3D.RenderPolygonRAM[0],
                        GPU3D.RenderNumPolygons);
            }
        }

        if (Parent.StageProfileEnabled &&
            RenderFrameCanceled.load(std::memory_order_relaxed))
            ++Parent.StageProfile.ThreeDRasterCanceledFrames;

        FinishBackgroundRows();

        // Clear the in-flight state before publishing completion. The main
        // thread may consume Sema_RenderDone and immediately prepare the next
        // frame; publishing first lets SetupRenderThread observe a stale true
        // value and wait a second time on the already-consumed semaphore.
        RenderThreadRendering = false;
        Platform::Semaphore_Post(Sema_RenderDone);
    }
}

void SoftRenderer3D::ParallelRasterThreadFunc()
{
    CastlePlacement placement;
    bindParallelRasterToSecondCpu();
    for (;;)
    {
        Platform::Semaphore_Wait(Sema_ParallelRasterStart);
        if (!ParallelRasterThreadRunning.load(std::memory_order_relaxed))
            return;
        placement.apply(GPU3D.NarrowOverlaySpansEnabled() &&
                        GPU3D.FixedWProjectionEnabled() && DualCoreRaster &&
                        FullFrameCompletion, 0);

        const auto job = ParallelJob_.load(std::memory_order_relaxed);
        if (job == ParallelJob::Clear)
        {
            const auto clearStarted =
                renderer3DProfileStarted(Parent.StageProfileEnabled);
            if (!CancelRasterIfRequested()) ClearBuffers(true);
            if (Parent.StageProfileEnabled)
                Parent.StageProfile.ThreeDClearNs +=
                    renderer3DProfileElapsedNs(clearStarted);
            Platform::Semaphore_Post(Sema_ParallelRasterDone);
            continue;
        }
        if (job == ParallelJob::FinalPass)
        {
            FinalPassRows(ParallelFinalFirstLine, VisibleScanlines,
                ParallelFinalAntiAliasOnly);
            Platform::Semaphore_Post(Sema_ParallelRasterDone);
            continue;
        }

        const s32 SplitLine =
            ParallelRasterSplitLine_.load(std::memory_order_relaxed);
        const s32 SplitX =
            ParallelRasterSplitX_.load(std::memory_order_relaxed);
        RasterBandResult result;
        const bool bandQueueFrame = ParallelRasterBandQueueFrame_.load(
            std::memory_order_relaxed);
        const bool xPartitionFrame =
            ParallelRasterXPartitionFrame_.load(std::memory_order_relaxed);
        if (RasterBandQueueTestDelayWorker &&
            (bandQueueFrame || xPartitionFrame))
            std::this_thread::sleep_for(std::chrono::milliseconds(10));
        if (bandQueueFrame)
        {
            // Self-test-only scheduling perturbation. It proves that a worker
            // can advance its private edge state over a row range rendered by
            // its peer; production never sets this environment switch.
            result = RenderRasterBandJobs(
                1, ParallelPolygonList.get(), ParallelActivePolygonMask,
                ParallelPrevIsShadowMask, ParallelStencilBuffer);
        }
        else if (xPartitionFrame)
        {
            result.RenderNs = RenderScanlineBand(
                0, VisibleScanlines, ParallelPolygonList.get(),
                ParallelActivePolygonMask, ParallelPrevIsShadowMask,
                ParallelStencilBuffer, SplitX, 256,
                ParallelFinalPassMinX, ParallelFinalPassMaxX);
            result.Jobs = 1;
        }
        else
        {
            result.RenderNs = RenderScanlineBand(
                SplitLine, VisibleScanlines, ParallelPolygonList.get(),
                ParallelActivePolygonMask, ParallelPrevIsShadowMask,
                ParallelStencilBuffer, 0, 256,
                FinalPassMinX, FinalPassMaxX);
            result.Jobs = 1;
        }
        if (AdaptiveRasterSplit && !bandQueueFrame)
        {
            ParallelRasterCompletionNs.store(
                renderer3DClockNowNs(), std::memory_order_release);
        }
        ParallelRasterNs.store(result.RenderNs, std::memory_order_relaxed);
        ParallelRasterJobs.store(result.Jobs, std::memory_order_relaxed);
        ParallelRasterAdvancedScanlines.store(
            result.AdvancedScanlines, std::memory_order_relaxed);
        Platform::Semaphore_Post(Sema_ParallelRasterDone);
    }
}

u32* SoftRenderer3D::GetLine(int line)
{
    if (DeferredWhiteRaster && !GPU3D.AbortFrame)
    {
        if (DisplayHides3D())
        {
            // Do not let any previous frame's color enter a composition cache.
            memset(ScrolledLine, 0, sizeof(ScrolledLine));
            return ScrolledLine;
        }
        // A reveal or capture needs this very frame. Dispatch it once and
        // consume the ordinary completion token in the usual path below.
        DeferredWhiteRaster = false;
        RenderFrameFinished = false;
        Platform::Semaphore_Post(Sema_RenderStart);
    }
    if (GPU3D.AbortFrame)
    {
        // TODO this isn't accurate
        memset(ScrolledLine, 0, sizeof(ScrolledLine));
        return ScrolledLine;
    }

    if (RenderThreadRunning.load(std::memory_order_relaxed) &&
        !RenderFrameFinished)
    {
        if (FullFrameCompletion)
        {
            // Engine-B display capture can consume 3D before the service's
            // usual frame-publication fence. This mode never posts scanline
            // tokens: join its complete-frame fence once, then let subsequent
            // capture rows and FinishRendering reuse that completed frame.
            FinishRendering();
        }
        else if (line < 192)
            // We need a scanline, so let's wait for the render thread to finish it.
            // (both threads process scanlines from top-to-bottom,
            // so we don't need to wait for a specific row)
            Platform::Semaphore_Wait(Sema_ScanlineCount);
    }

    u32* rawline = &ColorBuffer[(line * ScanlineWidth) + FirstPixelOffset];
    u16 xpos = GPU3D.RenderXPos;
    if (xpos == 0)
        return rawline;

    // apply X scroll

    if (xpos & 0x100)
    {
        int i = 0, j = xpos;
        for (; j < 512; i++, j++)
            ScrolledLine[i] = 0;
        for (j = 0; i < 256; i++, j++)
            ScrolledLine[i] = rawline[j];
    }
    else
    {
        int i = 0, j = xpos;
        for (; j < 256; i++, j++)
            ScrolledLine[i] = rawline[j];
        for (; i < 256; i++)
            ScrolledLine[i] = 0;
    }

    return ScrolledLine;
}

}
