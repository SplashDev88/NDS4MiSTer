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

#ifndef GPU3D_H
#define GPU3D_H

#include <array>
#include "NDS4MiSTerBoxHistory.h"
#include <deque>
#include <memory>
#include <vector>

#include "Savestate.h"
#include "FIFO.h"
#include "NDS4MiSTerGeometryProfile.h"

namespace nds4mister::replay { class GxMatrixPrefix; }

namespace melonDS
{

// Diagnostic only, no behaviour change. ClipSegment is a free template
// function with no GPU3D access, so these live at namespace scope.
extern u64 NDS4MiSTerClipZeroDen;
extern u64 NDS4MiSTerClipInterp;
extern u64 NDS4MiSTerGXInvalidCmd;
extern u64 NDS4MiSTerGXExecuted;
extern u64 NDS4MiSTerGXInvalidHist[256];
extern u32 NDS4MiSTerGXTrace[64][5];
extern u32 NDS4MiSTerGXTraceIdx;
extern bool NDS4MiSTerGXTraceDone;
class GPU;

struct Vertex
{
    s32 Position[4];
    s32 Color[3];
    s16 TexCoords[2];

    bool Clipped;

    // final vertex attributes.
    // allows them to be reused in polygon strips.

    s32 FinalPosition[2];
    s32 FinalColor[3];

    // hi-res position (4-bit fractional part)
    // TODO maybe: hi-res color? (that survives clipping)
    s32 HiresPosition[2];

    void DoSavestate(Savestate* file) noexcept;
};

struct Polygon
{
    Vertex* Vertices[10];
    u32 NumVertices;

    s32 FinalZ[10];
    s32 FinalW[10];
    bool WBuffer;

    u32 Attr;
    u32 TexParam;
    u32 TexPalette;

    bool Degenerate;

    bool FacingView;
    bool Translucent;

    bool IsShadowMask;
    bool IsShadow;

    int Type; // 0=regular 1=line

    u32 VTop, VBottom; // vertex indices
    s32 YTop, YBottom; // Y coords
    s32 XTop, XBottom; // associated X coords

    u32 SortKey;

    void DoSavestate(Savestate* file) noexcept;
};

class Renderer3D;
class NDS;

class GPU3D
{
    friend class ::nds4mister::replay::GxMatrixPrefix;
public:
    GPU3D(melonDS::GPU& gpu) noexcept;
    ~GPU3D() noexcept = default;
    void Reset() noexcept;

    void DoSavestate(Savestate* file) noexcept;

    void SetEnabled(bool geometry, bool rendering) noexcept;
    // Host policy, selected once for the identified cartridge/session.
    void SetLightingResultReuseEnabled(bool enabled) noexcept
    {
        TextureMatrixKnownIdentity = false;
        UseLightingResultReuse = enabled;
        LightingCacheValid = 0;
    }
    // Session-scoped host quality policy; never changes emulated GX state.
    void SetShadowOmissionEnabled(bool enabled) noexcept
    {
        if (UseShadowOmission != enabled) RenderFrameIdentical = false;
        UseShadowOmission = enabled;
    }
    bool ShadowOmissionEnabled() const noexcept { return UseShadowOmission; }
    // Exact paired arithmetic is a host policy, not emulated DS state.
    // It defaults off and is reselected when the service identifies a cartridge.
    void SetPairedTextureCoordinatesEnabled(bool enabled) noexcept
    {
        UsePairedTextureCoordinates = enabled;
    }
    bool PairedTextureCoordinatesEnabled() const noexcept
    {
        return UsePairedTextureCoordinates;
    }
    // An external replay owner supplies the authoritative GX command stream;
    // no emulated CPU or DMA channel consumes FIFO IRQ/DMA side effects.
    void SetExternalCommandReplay(bool enabled) noexcept
    {
        if (ExternalCommandReplay != enabled)
        {
            ExternalBatchRead = 0;
            ExternalBatchCount = 0;
        }
        ExternalCommandReplay = enabled;
        if (!enabled)
        {
            ExternalGeometryDiscardRequested = false;
            ExternalGeometryDiscardActive = false;
            ExternalGeometryDiscardTainted = false;
        }
    }
    // An external owner may know before replaying a frame that its derived
    // polygon list can never be displayed. Preserve the authoritative GX
    // state stream while avoiding vertex transforms and clipping for that
    // obsolete list. Ordinary melonDS callers can never enable this path.
    void SetExternalGeometryDiscard(bool enabled) noexcept
    {
        ExternalGeometryDiscardRequested = ExternalCommandReplay && enabled;
        // Do not clear an already-active discard at an external packet/frame
        // boundary. A legal primitive list can span that boundary; only its
        // END/FLUSH command may make it safe to resume constructing vertices.
    }
    bool ExternalGeometryDiscardInProgress() const noexcept
    {
        return ExternalGeometryDiscardActive ||
            ExternalGeometryDiscardTainted;
    }
    // Host raster policy, selected before starting this instance's workers.
    // It is not guest state and is never restored from a GPU savestate.
    void SetIntegralTextureSpansEnabled(bool enabled) noexcept
    {
        UseIntegralTextureSpans = enabled;
    }
    void SetFixedWClipRejectEnabled(bool enabled) noexcept { UseFixedWClipReject = enabled; }
    void SetFixedWProjectionEnabled(bool enabled) noexcept { FixedWProjection = enabled; }
    bool FixedWProjectionEnabled() const noexcept { return FixedWProjection; }
    void SetSpanTexelReuseEnabled(bool enabled) noexcept { ReuseSpanTexels = enabled; }
    void SetTintedRectanglesEnabled(bool enabled) noexcept { TintedRectangles = enabled; }
    void SetBlendedTilesEnabled(bool enabled) noexcept { BlendedTiles = enabled; }
    void SetTileTintCacheEnabled(bool enabled) noexcept { CacheTileTints = enabled; }
    void SetSkipEmptyTintedRows(bool enabled) noexcept { SkipEmptyTintedRows = enabled; }
    void SetVisibleTileScheduling(bool enabled) noexcept { ScheduleVisibleTiles = enabled; }
    bool VisibleTileSchedulingEnabled() const noexcept { return ScheduleVisibleTiles; }
    bool SkipEmptyTintedRowsEnabled() const noexcept { return SkipEmptyTintedRows; }
    bool TileTintCacheEnabled() const noexcept { return CacheTileTints; }
    void SetNarrowTintedTilesEnabled(bool enabled) noexcept { NarrowTintedTiles = enabled; }
    bool NarrowTintedTilesEnabled() const noexcept { return NarrowTintedTiles; }
    bool BlendedTilesEnabled() const noexcept { return BlendedTiles; }
    bool TintedRectanglesEnabled() const noexcept { return TintedRectangles; }
    bool SpanTexelReuseEnabled() const noexcept { return ReuseSpanTexels; }
    void SetColoredQuadsEnabled(bool enabled) noexcept { UseColoredQuads = enabled; }
    void SetHorizontalFirstQuadsEnabled(bool enabled) noexcept { UseHorizontalFirstQuads = enabled; }
    bool HorizontalFirstQuadsEnabled() const noexcept { return UseHorizontalFirstQuads; }
    void SetCoveredSpriteTiles(bool enabled) noexcept { UseCoveredSpriteTiles = enabled; }
    bool CoveredSpriteTilesEnabled() const noexcept { return UseCoveredSpriteTiles; }
    void SetSpriteTilesWithoutAA(bool enabled) noexcept
    {
        UseSpriteTilesWithoutAA = enabled;
    }
    bool SpriteTilesForFrame(u32 displayControl) const noexcept
    {
        return UseIntegralTextureSpans || (UseSpriteTilesWithoutAA && !(displayControl & (1u << 4)));
    }
    bool IntegralTextureSpansEnabled() const noexcept
    {
        return UseIntegralTextureSpans;
    }
    void SetPositionalDamageProbeEligible(bool eligible) noexcept { PositionalDamageProbeEligible = eligible; }
    bool IsPositionalDamageProbeEligible() const noexcept { return PositionalDamageProbeEligible; }
    void SetLinearDepthSpansEnabled(bool enabled) noexcept { UseLinearDepthSpans = enabled; }
    bool LinearDepthSpansEnabled() const noexcept { return UseLinearDepthSpans; }
    void SetLinearColorSpansEnabled(bool enabled) noexcept { UseLinearColorSpans = enabled; }
    bool LinearColorSpansEnabled() const noexcept { return UseLinearColorSpans; }
    void SetRectangleTextureXEnabled(bool enabled) noexcept { UseRectangleTextureX = enabled; }
    bool RectangleTextureXEnabled() const noexcept { return UseRectangleTextureX; }
    enum class BackgroundReuseMode : u8 { Off, Rows, DrawPositions };
    void SetBackgroundRowReuseEnabled(bool enabled) noexcept
    {
        BackgroundMode = enabled ? BackgroundReuseMode::Rows : BackgroundReuseMode::Off;
    }
    void SetDrawPositionReuseEnabled() noexcept { BackgroundMode = BackgroundReuseMode::DrawPositions; }
    bool BackgroundRowReuseEnabled() const noexcept { return BackgroundMode == BackgroundReuseMode::Rows; }
    bool DrawPositionReuseEnabled() const noexcept { return BackgroundMode == BackgroundReuseMode::DrawPositions; }
    void SetNColor8PaletteExpansionEnabled(bool enabled) noexcept { UseNColor8PaletteExpansion = enabled; }
    bool NColor8PaletteExpansionEnabled() const noexcept { return UseNColor8PaletteExpansion; }
    void SetFilterUnchangedTextureBlocks(bool enabled) noexcept { FilterUnchangedTextureBlocks = enabled; }
    bool FilterUnchangedTextureBlocksEnabled() const noexcept { return FilterUnchangedTextureBlocks; }
    void SetNiNoKuniRenderer(bool enabled) noexcept { UseNiNoKuniRenderer = enabled; }
    bool NiNoKuniRendererEnabled() const noexcept { return UseNiNoKuniRenderer; }
    void SetTextureRangeHashReuseEnabled(bool enabled) noexcept { UseTextureRangeHashReuse = enabled; }
    bool TextureRangeHashReuseEnabled() const noexcept { return UseTextureRangeHashReuse; }
    void SetCompressedPaletteRangeEnabled(bool enabled) noexcept { UseCompressedPaletteRange = enabled; }
    bool CompressedPaletteRangeEnabled() const noexcept { return UseCompressedPaletteRange; }
    void SetTextureOpacityEnabled(bool enabled) noexcept { UseTextureOpacity = enabled; }
    bool TextureOpacityEnabled() const noexcept { return UseTextureOpacity; }
    // Intrusive diagnostics must not change production geometry code or layout.
#if NDS4MISTER_GEOMETRY_TIMERS
    static constexpr bool GeometryTimersCompiled = true;
    GeometryProfile GeometryTimers;
    void SetGeometryTimersEnabled(bool enabled) noexcept { GeometryTimers.enabled = enabled; }
    bool GeometryTimersEnabled() const noexcept { return GeometryTimers.enabled; }
    GeometryStageTotals GeometryTimerTotals() const noexcept { return GeometryTimers.totals; }
#else
    static constexpr bool GeometryTimersCompiled = false;
    void SetGeometryTimersEnabled(bool) noexcept {}
    bool GeometryTimersEnabled() const noexcept { return false; }
    GeometryStageTotals GeometryTimerTotals() const noexcept { return {}; }
#endif
    // Session profile set before rendering starts; defaults off for unknown games.
    void SetSolidSpansEnabled(bool enabled) noexcept { UseSolidSpans = enabled; }
    bool SolidSpansEnabled() const noexcept { return UseSolidSpans; }
    void SetCompareSubmittedPolygons(bool enabled) noexcept { CompareSubmittedPolygons = enabled; }
    void SetRowDepthRectanglesEnabled(bool enabled) noexcept { UseRowDepthRectangles = enabled; }
    bool RowDepthRectanglesEnabled() const noexcept { return UseRowDepthRectangles; }
    void SetColumnRunsEnabled(bool enabled) noexcept { ColumnRuns = enabled; }
    bool ColumnRunsEnabled() const noexcept { return ColumnRuns; }
    void SetDirectFieldCacheEnabled(bool enabled) noexcept { DirectFieldCache = enabled; }
    bool DirectFieldCacheEnabled() const noexcept { return DirectFieldCache; }
    void SetCampBlendEnabled(bool enabled) noexcept { CampBlend = enabled; }
    bool CampBlendEnabled() const noexcept { return CampBlend; }
    void SetInactiveBlendEnabled(bool enabled) noexcept { InactiveBlend = enabled; }
    bool InactiveBlendEnabled() const noexcept { return InactiveBlend; }
    void SetExpandedBGPaletteEnabled(bool enabled) noexcept { ExpandedBGPalette = enabled; }
    bool ExpandedBGPaletteEnabled() const noexcept { return ExpandedBGPalette; }
    void SetMaterialVectorEnabled(bool enabled) noexcept { MaterialVectorEnabled = enabled; }
    void SetNarrowOverlaySpansEnabled(bool enabled) noexcept { NarrowOverlaySpans = enabled; }
    bool NarrowOverlaySpansEnabled() const noexcept { return NarrowOverlaySpans; }
    void SetCabinObjectMaskEnabled(bool enabled) noexcept { CabinObjectMask = enabled; }
    bool CabinObjectMaskEnabled() const noexcept { return CabinObjectMask; }
    void SetWindowRowReuseEnabled(bool enabled) noexcept { WindowRowReuse = enabled; }
    void SetFieldHashEnabled(bool enabled) noexcept { FieldHash = enabled; }
    bool WindowRowReuseEnabled() const noexcept { return WindowRowReuse; }
    bool FieldHashEnabled() const noexcept { return FieldHash; }
    void SetVectorWDepthEnabled(bool enabled) noexcept { VectorWDepth = enabled; }
    bool VectorWDepthEnabled() const noexcept { return VectorWDepth; }
    void SetKartModelRendering(bool enabled) noexcept { KartModelRendering = enabled; }
    bool KartMapEnabled() const noexcept { return KartModelRendering; }
    bool KartWindowRangesEnabled() const noexcept { return KartModelRendering && !(RenderDispCnt & (1u << 7)); }
    void SetDenseModelGeometryEnabled(bool enabled) noexcept { DenseModelGeometry = enabled; }
    bool DenseModelGeometryEnabled() const noexcept { return DenseModelGeometry; }
    void SetOccludedSpanCullingEnabled(bool enabled) noexcept { CullOccludedSpans = enabled; }
    bool OccludedSpanCullingEnabled() const noexcept { return CullOccludedSpans; }
    void SetApproximateFactorsEnabled(bool enabled, bool useNeutralWhite = true) noexcept
    {
        UseApproximateFactors = enabled;
        UseNeutralWhite = enabled && useNeutralWhite;
    }
    bool NeutralWhiteEnabled() const noexcept { return UseNeutralWhite; }
    bool ApproximateFactorsEnabled() const noexcept { return UseApproximateFactors; }
    // P018 is qualified only where the existing cartridge policies intersect:
    // paired coordinates select retail MKDS, approximate factors narrow that
    // to the CRC-guarded USA rev0 profile. Neither policy alone is sufficient.
    // Reusing session policies keeps the geometry layout unchanged. Profile
    // expansion must requalify this intersection, including offline traces.
    bool NativeShadowSingleLayerEligible() const noexcept
    {
        return UsePairedTextureCoordinates && UseApproximateFactors;
    }

    // Keep Portrait's admitted raster and scheduling choices separate from
    // Dawn's texture history and other replay policies.
    void SetSpriteRasterSpansEnabled(bool enabled) noexcept
    {
        UseSpriteRasterSpans = enabled;
    }
    bool SpriteRasterSpansEnabled() const noexcept
    {
        return UseIntegralTextureSpans || UseSpriteRasterSpans;
    }

    void SetSpriteRasterSpansWithoutAA(bool enabled) noexcept
    {
        UseSpriteRasterSpansWithoutAA = enabled;
    }

    bool SpriteRasterSpansForFrame(u32 displayControl) const noexcept
    {
        return SpriteRasterSpansEnabled() || (UseSpriteRasterSpansWithoutAA && !(displayControl & (1u << 4)));
    }

    // Native-resolution software rendering consumes FinalPosition only.
    // OpenGL/compute renderers additionally consume HiresPosition.
    void SetHighResolutionCoordinatesEnabled(bool enabled) noexcept
    {
        HighResolutionCoordinatesEnabled = enabled;
    }

    void ExecuteCommand() noexcept;

    s32 CyclesToRunFor() const noexcept;
    void Run() noexcept;
    void CheckFIFOIRQ() noexcept;
    void CheckFIFODMA() noexcept;

    // Set once after selecting a matched external replay profile.
    void EnableDeferredModelOutput(bool mixedQuads = false) noexcept;
    void PrepareModelOutput() noexcept;
    void VBlank() noexcept;

    void SetRenderXPos(u16 xpos, u16 mask) noexcept;
    [[nodiscard]] u16 GetRenderXPos() const noexcept { return RenderXPos; }

    void WriteToGXFIFO(u32 val) noexcept;
    // A normalized external stream has already decoded the packed GXFIFO
    // command word. Enqueue it without repeating the MMIO address decoder.
    void WriteExternalNormalizedCommand(u8 command, u32 val) noexcept;
    // H3B stores three already-validated normalized commands per packed
    // record. Keep that compact group intact through the service/GPU boundary
    // so the dominant vertex/texcoord stream pays one call and one geometry
    // enable/trace decision instead of three. Execution and FIFO order remain
    // unchanged.
    void WriteExternalNormalizedCommandTriple(
        u32 packedCommands, u32 val0, u32 val1, u32 val2) noexcept;
    // Admit a contiguous run within the caller's existing clock slice.
    // The reader returns zero when it reaches a different packet encoding.
    // Only color, normal, texture coordinate and vertex tags qualify. A
    // full queue or any other command returns control to ordinary replay.
    bool CanQueueModelVertices() const noexcept;
    // For prevalidated external shapes without stack pushes, pops or tests.
    void QueueShapeWords(const std::array<u32,2>* words, u32 count) noexcept;
    template<typename Read>
    u32 WriteExternalVertexRun(u32 groups, Read read) noexcept
    {
        if (!CanQueueModelVertices()) return 0;
        auto* dst = ExternalBatch.data() + ExternalBatchCount;
        auto room = ExternalBatch.size() - ExternalBatchCount;
        u32 i = 0;
        while (i < groups && room >= 3)
        {
            u32 a, b, c;
            const u32 tags = read(i, a, b, c);
            if ((tags & 0x00f8f8f8u) != 0x00202020u) break;
            dst[0].Command = u8(tags);
            dst[1].Command = u8(tags >> 8);
            dst[2].Command = u8(tags >> 16);
            dst[0].Param = a;
            dst[1].Param = b;
            dst[2].Param = c;
            ++i;
            dst += 3;
            room -= 3;
        }
        if (i)
        {
            ExternalBatchCount += i * 3;
            GXStat |= (1u << 27);
        }
        return i;
    }

    u8 Read8(u32 addr) noexcept;
    u16 Read16(u32 addr) noexcept;
    u32 Read32(u32 addr) noexcept;
    void Write8(u32 addr, u8 val) noexcept;
    void Write16(u32 addr, u16 val) noexcept;
    void Write32(u32 addr, u32 val) noexcept;

private:

    typedef union
    {
        u64 _contents;
        struct
        {
            u32 Param;
            u8 Command;
        };

    } CmdFIFOEntry;

    void UpdateClipMatrix() noexcept;
    void ResetRenderingState() noexcept;
    void AddCycles(s32 num) noexcept;
    [[gnu::noinline]] void AdvancePipelines(s32 num) noexcept;
    void NextVertexSlot() noexcept;
    void StallPolygonPipeline(s32 delay, s32 nonstalldelay) noexcept;
    void SubmitPolygon() noexcept;
    template<bool fixed> void SubmitPolygonImpl() noexcept;
    template<s32 W, bool horizontalFirst = false, bool colored = false>
    bool TrySubmitOrthographicQuad() noexcept;
    void SubmitVertex() noexcept;
    void CalculateLighting() noexcept;
    void CalculateLighting(u32 normalKey) noexcept;
    void CalculateLightingUncached() noexcept;
    void BoxTest(const u32* params) noexcept;
    bool BoxTestVisible(const u32* params) noexcept;
    void PosTest() noexcept;
    void VecTest(u32 param) noexcept;
    void CmdFIFOWrite(const CmdFIFOEntry& entry) noexcept;
    CmdFIFOEntry CmdFIFORead() noexcept;
    bool ExecuteExternalVertex(u8 command, u32 param) noexcept;
    void ExternalBatchWrite(const CmdFIFOEntry& entry) noexcept;
    CmdFIFOEntry ExternalBatchPop() noexcept;
    bool ExternalCommandsEmpty() const noexcept;
    void FinishWork(s32 cycles) noexcept;
    void VertexPipelineSubmitCmd() noexcept
    {
        // vertex commands 0x24, 0x25, 0x26, 0x27, 0x28
        if (!(VertexSlotsFree & 0x1)) NextVertexSlot();
        else                          AddCycles(1);
        NormalPipeline = 0;
    }

    void VertexPipelineCmdDelayed6() noexcept
    {
        // commands 0x20, 0x30, 0x31, 0x72 that can run 6 cycles after a vertex
        if (VertexPipeline > 2) AddCycles((VertexPipeline - 2) + 1);
        else                    AddCycles(NormalPipeline + 1);
        NormalPipeline = 0;
    }

    void VertexPipelineCmdDelayed8() noexcept
    {
        // commands 0x29, 0x2A, 0x2B, 0x33, 0x34, 0x41, 0x60, 0x71 that can run 8 cycles after a vertex
        if (VertexPipeline > 0) AddCycles(VertexPipeline + 1);
        else                    AddCycles(NormalPipeline + 1);
        NormalPipeline = 0;
    }

    void VertexPipelineCmdDelayed4() noexcept
    {
        // all other commands can run 4 cycles after a vertex
        // no need to do much here since that is the minimum
        AddCycles(NormalPipeline + 1);
        NormalPipeline = 0;
    }

    // The H3B owner already supplies a validated, normalized command stream
    // and advances it in bounded 256-command runs.  Keep that run contiguous
    // instead of paying the emulated four-entry pipe plus 256-entry FIFO
    // write/refill/read machinery for commands no emulated CPU can observe.
    // SWAP_BUFFERS can suspend execution across several such runs. The FPGA
    // keeps producing while the replay waits for its recorded VBlank, so this
    // host-only queue must retain the entire burst instead of spilling into a
    // finite emulated CPU stall queue. Retain capacity across frames/resets.
    static constexpr u32 ExternalBatchCapacity = 512;
    std::vector<CmdFIFOEntry> ExternalBatch =
        std::vector<CmdFIFOEntry>(ExternalBatchCapacity);
    u32 ExternalBatchRead = 0;
    u32 ExternalBatchCount = 0;

public:
    melonDS::NDS& NDS;
    melonDS::GPU& GPU;

    FIFO<CmdFIFOEntry, 256> CmdFIFO {};
    FIFO<CmdFIFOEntry, 4> CmdPIPE {};

    // Hybrid mode: 64 entries is a hardware-accurate depth that assumes the
    // ARM9 stalls on a full GX FIFO. Our ARM9 runs on the FPGA and has no stall
    // signal, so it keeps writing and FIFO::Write silently discards past the
    // end -- measured at 3455 dropped commands in one NSMB intro, which is the
    // stray-polygon corruption. Size the queue so the overrun is buffered
    // instead of lost. CmdFIFOEntry is 8 bytes, so 16384 entries is 128 KiB.
    FIFO<CmdFIFOEntry, 16384> CmdStallQueue {};
    // Hybrid diagnostic: geometry commands discarded because the stall queue
    // was full. Real hardware stalls the ARM9 on a full GX FIFO; the FPGA CPU
    // has no such signal, so an overrun silently loses commands here.
    u64 GXCommandDrops = 0;

    u32 ZeroDotWLimit = 0xFFFFFF;

    u32 GXStat = 0;

    u32 ExecParams[32] {};
    u32 ExecParamCount = 0;

    s32 CycleCount = 0;
    s32 VertexPipeline = 0;
    s32 NormalPipeline = 0;
    s32 PolygonPipeline = 0;
    s32 VertexSlotCounter = 0;
    u32 VertexSlotsFree = 0;

    u32 NumPushPopCommands = 0;
    u32 NumTestCommands = 0;


    u32 MatrixMode = 0;

    s32 ProjMatrix[16] {};
    s32 PosMatrix[16] {};
    s32 VecMatrix[16] {};
    s32 TexMatrix[16] {};

    s32 ClipMatrix[16] {};
    bool ClipMatrixDirty = false;
    bool ClipMatrixSeparatesXY = false;
    bool ClipMatrixIntegralXY = false;
    u32 Viewport[6] {};

    s32 ProjMatrixStack[16] {};
    s32 PosMatrixStack[32][16] {};
    s32 VecMatrixStack[32][16] {};
    s32 TexMatrixStack[16] {};
    s32 ProjMatrixStackPointer = 0;
    s32 PosMatrixStackPointer = 0;
    s32 TexMatrixStackPointer = 0;

    u32 NumCommands = 0;
    u32 CurCommand = 0;
    u32 ParamCount = 0;
    u32 TotalParams = 0;

    bool GeometryEnabled = false;
    bool RenderingEnabled = false;
    bool ExternalCommandReplay = false;
    bool ExternalGeometryDiscardRequested = false;
    bool ExternalGeometryDiscardActive = false;
    bool ExternalGeometryDiscardTainted = false;
    bool HighResolutionCoordinatesEnabled = true;
    bool UseIntegralTextureSpans = false;
    bool UseSpriteTilesWithoutAA = false;
    bool UseHorizontalFirstQuads = false;
    bool UseColoredQuads = false;
    bool ReuseSpanTexels = false;
    bool TintedRectangles = false;
    bool BlendedTiles = false;
    bool NarrowTintedTiles = false;
    bool CacheTileTints = false;
    bool SkipEmptyTintedRows = false;
    bool ScheduleVisibleTiles = false;
    bool UseFixedWClipReject = false;
    bool FixedWProjection = false;
    bool OutsideFixedWViewport(int nverts) const noexcept;
    bool UseCoveredSpriteTiles = false;
    bool PositionalDamageProbeEligible = false;
    bool UseSpriteRasterSpans = false;
    bool UseSpriteRasterSpansWithoutAA = false;
    bool UseNiNoKuniRenderer = false;
    bool UseTextureRangeHashReuse = false;
    bool UseCompressedPaletteRange = false;
    bool UseTextureOpacity = false;
    bool UseNColor8PaletteExpansion = false;
    bool UseRectangleTextureX = false;
    bool UseLinearColorSpans = false;
    bool UseLinearDepthSpans = false;
    BackgroundReuseMode BackgroundMode = BackgroundReuseMode::Off;
    bool UseSolidSpans = false;
    bool UseApproximateFactors = false;
    bool UseNeutralWhite = false;
    bool UseRowDepthRectangles = false;
    bool ColumnRuns = false;
    bool DirectFieldCache = false;
    bool CampBlend = false;
    bool WindowRowReuse = false;
    bool CabinObjectMask = false;
    bool InactiveBlend = false;
    bool ExpandedBGPalette = false;
    bool MaterialVectorEnabled = false;
    bool NarrowOverlaySpans = false;
    bool FieldHash = false;
    bool VectorWDepth = false;
    bool DenseModelGeometry = false;
    bool KartModelRendering = false;
    bool DeferModelOutput = false;
    bool GroupModelAttributes = false;
    u32 ModelTail = 0;
    u32 LatchedModelTail = 0;
    u32 LatchedOpaque = 0;
    u32 LatchedOrder = 0;
    void OrderModelBank(Polygon* bank, u32 count, u32 opaque, u32 attributes) noexcept;
    void CompleteModelTail(Polygon* bank, u32 count, u32 tail) noexcept;
    bool CullOccludedSpans = false;
    bool FilterUnchangedTextureBlocks = false;
    NDS4MiSTerBoxHistory box_history_;
    bool CompareSubmittedPolygons = false;

    u32 DispCnt = 0;
    u8 AlphaRefVal = 0;
    u8 AlphaRef = 0;

    u16 ToonTable[32] {};
    u16 EdgeTable[8] {};

    u32 FogColor = 0;
    u32 FogOffset = 0;
    u8 FogDensityTable[32] {};

    u32 ClearAttr1 = 0;
    u32 ClearAttr2 = 0;

    u32 RenderDispCnt = 0;
    u8 RenderAlphaRef = 0;

    u16 RenderToonTable[32] {};
    u16 RenderEdgeTable[8] {};

    u32 RenderFogColor = 0;
    u32 RenderFogOffset = 0;
    u32 RenderFogShift = 0;
    u8 RenderFogDensityTable[34] {};

    u32 RenderClearAttr1 = 0;
    u32 RenderClearAttr2 = 0;

    bool RenderFrameIdentical = false; // not part of the hardware state, don't serialize
    // Monotonic identity of the latched raster inputs. Unlike the adjacent
    // VBlank hint, this retains invalidations across omitted render attempts.
    u64 RenderStateRevision = 0; // replay-thread owned, not serialized/reset

    u16 RenderXPos = 0;

    bool AbortFrame = false;
#if defined(NDS4MISTER_GEOMETRY_POLICY_PADDING) && NDS4MISTER_GEOMETRY_POLICY_PADDING
    // Session policy fits in the padding before Timestamp. Preserve the
    // established offsets/alignment of hot polygon and vertex data below.
    bool UseShadowOmission = false;
#endif

    u64 Timestamp = 0;


    u32 PolygonMode = 0;
    s16 CurVertex[3] {};
    u8 VertexColor[3] {};
    s16 TexCoords[2] {};
    s16 RawTexCoords[2] {};
    s16 Normal[3] {};

    s16 LightDirection[4][3] {};
    s32 SpecRecip[4] {};
    u8 LightColor[4][3] {};
    u8 MatDiffuse[3] {};
    u8 MatAmbient[3] {};
    u8 MatSpecular[3] {};
    u8 MatEmission[3] {};

    // Derived only: never serialized. A hash chooses a slot; exact keys and
    // state invalidation determine hits. COLOR cannot overwrite this RGB.
    struct LightingResult { u32 NormalKey; u32 ColorAndCycles; };
    LightingResult LightingCache[16] {};
    u32 LightingCacheValid = 0;
    u32 LightingCacheMask = 0;
    bool TextureMatrixKnownIdentity = false;
    bool UseLightingResultReuse = false;
#if !defined(NDS4MISTER_GEOMETRY_POLICY_PADDING) || !NDS4MISTER_GEOMETRY_POLICY_PADDING
    bool UseShadowOmission = false;
#endif
    bool UsePairedTextureCoordinates = false;

    bool UseShininessTable = false;
    u8 ShininessTable[128] {};

    u32 PolygonAttr = 0;
    u32 CurPolygonAttr = 0;

    u32 TexParam = 0;
    u32 TexPalette = 0;

    s32 PosTestResult[4] {};
    s16 VecTestResult[3] {};

    Vertex TempVertexBuffer[4] {};
    u32 VertexNum = 0;
    u32 VertexNumInPoly = 0;
    u32 NumConsecutivePolygons = 0;
    Polygon* LastStripPolygon = nullptr;
    u32 NumOpaquePolygons = 0;

    Vertex VertexRAM[6144 * 2] {};
    Polygon PolygonRAM[2048 * 2] {};

    Vertex* CurVertexRAM = nullptr;
    Polygon* CurPolygonRAM = nullptr;
    u32 NumVertices = 0;
    u32 NumPolygons = 0;
    u32 CurRAMBank = 0;

    std::array<Polygon*,2048> RenderPolygonRAM {};
    u32 RenderNumPolygons = 0;

    u32 FlushRequest = 0;
    u32 FlushAttributes = 0;
    u64 ExternalDiscardedVertices = 0;

    // Cold overflow storage belongs after the established geometry state.
    // Inserting it beside CmdStallQueue shifts matrices, vertex data and
    // polygon buffers even for games that never overflow.
    // External replay only: commands behind a full stall queue. Need for Speed
    // Carbon submits 25k-42k commands per frame, so a SWAP_BUFFERS waiting for
    // VBlank can hold back more than the FIFOs and stall queue together. The
    // stream is authoritative and must never be dropped: a lost MTX_POP or
    // G3X_ResetMtxStack header leaves the matrix stack permanently unbalanced.
    // Entries drain strictly behind the stall queue, preserving order.
    std::deque<CmdFIFOEntry> ExternalOverflow {};
    static constexpr std::size_t ExternalOverflowLimit = 1u << 22; // 32 MiB
    std::size_t ExternalOverflowPeak = 0;
};

class Renderer3D
{
public:
    explicit Renderer3D(melonDS::GPU3D& gpu3D) : GPU(gpu3D.GPU), GPU3D(gpu3D) {}
    virtual ~Renderer3D() = default;

    Renderer3D(const Renderer3D&) = delete;
    Renderer3D& operator=(const Renderer3D&) = delete;
    virtual bool Init() { return true; }
    virtual void Reset() = 0;

    virtual void RenderFrame() = 0;
    virtual void FinishRendering() {}
    virtual void RestartFrame() {};

    // return one scanline of the framebuffer, with X scroll applied
    // this is used in software renderers
    virtual u32* GetLine(int line) = 0;

    virtual bool NeedsShaderCompile() { return false; }
    virtual void ShaderCompileStep(int& current, int& count) {}

protected:
    melonDS::GPU& GPU;
    melonDS::GPU3D& GPU3D;
};

}

#endif
