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

#include <stdio.h>
#include <cstdlib>
#include <cstddef>
#include <type_traits>
#include <string.h>
#include <algorithm>
#include "NDS.h"
#include "GPU.h"
#include "FIFO.h"
#include "GPU3D_Soft.h"
#include "Platform.h"
#include "GPU3D.h"
#include "NDS4MiSTerMaterialVector.h"
#include "NDS4MiSTerResubmittedPolygons.h"
#include "NDS4MiSTer_GXClipFastPath.h"
#include "NDS4MiSTer_2DTrace.h"
#include "NDS4MiSTer_GXClipMath.h"
#include "NDS4MiSTer_GXVertexTransform.h"
#include "NDS4MiSTer_GXMatrixNeon.h"

namespace melonDS
{

u64 NDS4MiSTerClipZeroDen = 0;
// Command-stream desync detector. A GX command byte outside the valid set means
// the decoder is interpreting parameter data as a command, i.e. the stream has
// lost sync -- which would produce garbage geometry.
u64 NDS4MiSTerGXInvalidCmd = 0;
u64 NDS4MiSTerGXExecuted = 0;
u64 NDS4MiSTerGXInvalidHist[256] = {0};
// Ring of recent WriteToGXFIFO inputs plus decoder state, dumped once at the
// first invalid opcode so the desync's origin is visible rather than inferred.
u32 NDS4MiSTerGXTrace[64][5] = {{0}};
u32 NDS4MiSTerGXTraceIdx = 0;
bool NDS4MiSTerGXTraceDone = false;
// Raw GXFIFO input stream. melonDS's ARM9 bus trace covers memory writes but
// not I/O writes, so the geometry command stream is invisible there. Dump it
// at the source instead, in the same order the CPU issues it, so a hardware
// capture of the mailbox GX writes can be diffed against it directly.
std::FILE* NDS4MiSTerGXStream = nullptr;
u64 NDS4MiSTerGXStreamSeq = 0;
u64 NDS4MiSTerGXStreamLimit = 0;
u64 NDS4MiSTerClipInterp = 0;
using Platform::Log;
using Platform::LogLevel;

// 3D engine notes
//
// vertex/polygon RAM is filled when a complete polygon is defined, after it's been culled and clipped
// 04000604 reads from bank used by renderer
// bank used by renderer is emptied at scanline ~192
// banks are swapped at scanline ~194
// TODO: needs more investigation. it's weird.
//
// clipping rules:
// * if a shared vertex in a strip is clipped, affected polygons are converted into single polygons
//   strip is resumed at the first eligible polygon
//
// clipping exhibits oddities on the real thing. bad precision? fancy algorithm? TODO: investigate.
//
// vertex color precision:
// * vertex colors are kept at 5-bit during clipping. makes for shitty results.
// * vertex colors are converted to 9-bit before drawing, as such:
//   if (x > 0) x = (x << 4) + 0xF
//   the added bias affects interpolation.
//
// depth buffer:
// Z-buffering mode: val = ((Z * 0x800 * 0x1000) / W) + 0x7FFEFF (nope, wrong. TODO update)
// W-buffering mode: val = W
//
// formula for clear depth: (GBAtek is wrong there)
// clearZ = (val * 0x200) + 0x1FF;
//
// alpha is 5-bit
//
// matrix push/pop on the position matrix are always applied to the vector matrix too, even in position-only mode
// store/restore too, probably (TODO: confirm)
// (the idea is that each position matrix has an associated vector matrix)
//
// TODO: check if translate works on the vector matrix? seems pointless
//
// viewport Y coordinates are upside-down
//
// several registers are latched upon VBlank, the renderer uses the latched registers
// latched registers include:
// DISP3DCNT
// alpha test ref value
// fog color, offset, density table
// toon table
// edge table
// clear attributes
//
// TODO: check how DISP_1DOT_DEPTH works and whether it's latched
//
// TODO: emulate GPU hanging
// * when calling BEGIN with an incomplete polygon defined
// * probably same with BOXTEST
// * when sending vertices immediately after a BOXTEST
//
// TODO: test results should probably not be presented immediately, even if we set the busy flag


// command execution notes
//
// timings given by GBAtek are for individual commands
// actual display lists have different timing characteristics
// * vertex pipeline: individual vertex commands are able to execute in parallel
//   with certain other commands
// * similarly, the normal command can execute in parallel with a subsequent vertex
// * polygon pipeline: each vertex which completes a polygon takes longer to run
//   and imposes rules on when further vertex commands can run
//   (one every 9-cycle time slot during polygon setup)
//   polygon setup time is 27 cycles for a triangle and 36 for a quad
//   except: only one time slot is taken if the polygon is rejected by culling/clipping
// * additionally, some commands (BEGIN, LIGHT_VECTOR, BOXTEST) stall the polygon pipeline


const u8 CmdNumParams[256] =
{
    // 0x00
    0,
    0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
    // 0x10
    1, 0, 1, 1, 1, 0, 16, 12, 16, 12, 9, 3, 3,
    0, 0, 0,
    // 0x20
    1, 1, 1, 2, 1, 1, 1, 1, 1, 1, 1, 1,
    0, 0, 0, 0,
    // 0x30
    1, 1, 1, 1, 32,
    0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
    // 0x40
    1, 0,
    0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
    // 0x50
    1,
    0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
    // 0x60
    1,
    0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
    // 0x70
    3, 2, 1,
    0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
    // 0x80+
    0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
    0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
    0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
    0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
    0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
    0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
    0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
    0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0
};

void MatrixLoadIdentity(s32* m);

GPU3D::GPU3D(melonDS::GPU& gpu) noexcept :
    NDS(gpu.NDS),
    GPU(gpu)
{
}

void Vertex::DoSavestate(Savestate* file) noexcept
{
    file->VarArray(Position, sizeof(Position));
    file->VarArray(Color, sizeof(Color));
    file->VarArray(TexCoords, sizeof(TexCoords));

    file->Bool32(&Clipped);

    file->VarArray(FinalPosition, sizeof(FinalPosition));
    file->VarArray(FinalColor, sizeof(FinalColor));
    file->VarArray(HiresPosition, sizeof(HiresPosition));
}

void GPU3D::ResetRenderingState() noexcept
{
    LatchedModelTail = 0;
    // Power-off replaces the latched plane even without a SWAP. A renderer
    // retaining its previous pixels must not reuse a pre-reset identity hint.
    RenderFrameIdentical = false;
    RenderNumPolygons = 0;
    ++RenderStateRevision;

    RenderDispCnt = 0;
    RenderAlphaRef = 0;

    memset(RenderEdgeTable, 0, 8*2);
    memset(RenderToonTable, 0, 32*2);

    RenderFogColor = 0;
    RenderFogOffset = 0;
    RenderFogShift = 0;
    memset(RenderFogDensityTable, 0, 34);

    RenderClearAttr1 = 0x3F000000;
    RenderClearAttr2 = 0x00007FFF;
}

void GPU3D::Reset() noexcept
{
    ModelTail = 0;
    LightingCacheValid = 0;
    CmdFIFO.Clear();
    CmdPIPE.Clear();

    CmdStallQueue.Clear();
    ExternalOverflow.clear();
    ExternalOverflowPeak = 0;

    ZeroDotWLimit = 0xFFFFFF;

    GXStat = 0;

    memset(ExecParams, 0, 32*4);
    ExecParamCount = 0;

    CycleCount = 0;
    VertexPipeline = 0;
    NormalPipeline = 0;
    PolygonPipeline = 0;
    VertexSlotCounter = 0;
    VertexSlotsFree = 1;

    NumPushPopCommands = 0;
    NumTestCommands = 0;

    MatrixMode = 0;

    MatrixLoadIdentity(ProjMatrix);
    MatrixLoadIdentity(PosMatrix);
    MatrixLoadIdentity(VecMatrix);
    MatrixLoadIdentity(TexMatrix);
    TextureMatrixKnownIdentity = false;

    ClipMatrixDirty = true;
    UpdateClipMatrix();

    memset(Viewport, 0, sizeof(Viewport));

    memset(ProjMatrixStack, 0, 16*4);
    memset(PosMatrixStack, 0, 31 * 16*4);
    memset(VecMatrixStack, 0, 31 * 16*4);
    memset(TexMatrixStack, 0, 16*4);

    ProjMatrixStackPointer = 0;
    PosMatrixStackPointer = 0;
    TexMatrixStackPointer = 0;

    NumCommands = 0;
    CurCommand = 0;
    ParamCount = 0;
    TotalParams = 0;

    GeometryEnabled = false;
    RenderingEnabled = false;

    DispCnt = 0;
    AlphaRefVal = 0;
    AlphaRef = 0;

    memset(ToonTable, 0, sizeof(ToonTable));
    memset(EdgeTable, 0, sizeof(EdgeTable));

    // TODO: confirm initial polyid/color/fog values
    FogOffset = 0;
    FogColor = 0;
    memset(FogDensityTable, 0, sizeof(FogDensityTable));

    ClearAttr1 = 0x3F000000;
    ClearAttr2 = 0x00007FFF;

    ResetRenderingState();

    AbortFrame = false;

    Timestamp = 0;

    PolygonMode = 0;
    memset(CurVertex, 0, sizeof(CurVertex));
    memset(VertexColor, 0, sizeof(VertexColor));
    memset(TexCoords, 0, sizeof(TexCoords));
    memset(RawTexCoords, 0, sizeof(RawTexCoords));
    memset(Normal, 0, sizeof(Normal));

    memset(LightDirection, 0, sizeof(LightDirection));
    memset(LightColor, 0, sizeof(LightColor));
    memset(MatDiffuse, 0, sizeof(MatDiffuse));
    memset(MatAmbient, 0, sizeof(MatAmbient));
    memset(MatSpecular, 0, sizeof(MatSpecular));
    memset(MatEmission, 0, sizeof(MatSpecular));

    UseShininessTable = false;
    // Shininess table seems to be uninitialized garbage, at least on n3dsxl hw?
    // Also doesn't seem to be cleared properly unless the system is fully powered off?
    memset(ShininessTable, 0, sizeof(ShininessTable));

    PolygonAttr = 0;
    CurPolygonAttr = 0;

    TexParam = 0;
    TexPalette = 0;

    memset(PosTestResult, 0, 4*4);
    memset(VecTestResult, 0, 2*3);

    memset(TempVertexBuffer, 0, sizeof(TempVertexBuffer));
    VertexNum = 0;
    VertexNumInPoly = 0;
    NumConsecutivePolygons = 0;
    LastStripPolygon = nullptr;
    NumOpaquePolygons = 0;

    CurVertexRAM = &VertexRAM[0];
    CurPolygonRAM = &PolygonRAM[0];
    NumVertices = 0;
    NumPolygons = 0;
    CurRAMBank = 0;

    FlushRequest = 0;
    FlushAttributes = 0;

    ExternalGeometryDiscardRequested = false;
    ExternalGeometryDiscardActive = false;
    ExternalGeometryDiscardTainted = false;
    ExternalDiscardedVertices = 0;
    ExternalBatchRead = 0;
    ExternalBatchCount = 0;

    RenderXPos = 0;
}

void GPU3D::DoSavestate(Savestate* file) noexcept
{
    // Persist the same concrete representation as an eager render. A save
    // can arrive with a partially built next list and a pending display bank.
    if (file->Saving)
    {
        PrepareModelOutput();
        if (ModelTail) CompleteModelTail(CurPolygonRAM, NumPolygons, ModelTail);
    }
    LatchedModelTail = ModelTail = 0;
    if (!file->Saving)
    {
        LightingCacheValid = 0;
        TextureMatrixKnownIdentity = false;
    }
    file->Section("GP3D");

    CmdFIFO.DoSavestate(file);
    CmdPIPE.DoSavestate(file);

    file->Var32(&NumCommands);
    file->Var32(&CurCommand);
    file->Var32(&ParamCount);
    file->Var32(&TotalParams);

    file->Var32(&NumPushPopCommands);
    file->Var32(&NumTestCommands);

    file->Var32(&DispCnt);
    file->Var8(&AlphaRefVal);
    file->Var8(&AlphaRef);

    file->VarArray(ToonTable, 32*2);
    file->VarArray(EdgeTable, 8*2);

    file->Var32(&FogColor);
    file->Var32(&FogOffset);
    file->VarArray(FogDensityTable, 32);

    file->Var32(&ClearAttr1);
    file->Var32(&ClearAttr2);

    file->Var32(&RenderDispCnt);
    file->Var8(&RenderAlphaRef);

    file->VarArray(RenderToonTable, 32*2);
    file->VarArray(RenderEdgeTable, 8*2);

    file->Var32(&RenderFogColor);
    file->Var32(&RenderFogOffset);
    file->Var32(&RenderFogShift);
    file->VarArray(RenderFogDensityTable, 34);

    file->Var32(&RenderClearAttr1);
    file->Var32(&RenderClearAttr2);

    file->Var16(&RenderXPos);

    file->Var32(&ZeroDotWLimit);

    file->Var32(&GXStat);

    file->VarArray(ExecParams, 32*4);
    file->Var32(&ExecParamCount);
    file->Var32((u32*)&CycleCount);
    file->Var64(&Timestamp);

    file->Var32(&MatrixMode);

    file->VarArray(ProjMatrix, 16*4);
    file->VarArray(PosMatrix, 16*4);
    file->VarArray(VecMatrix, 16*4);
    file->VarArray(TexMatrix, 16*4);

    file->VarArray(ProjMatrixStack, 16*4);
    file->VarArray(PosMatrixStack, 32*16*4);
    file->VarArray(VecMatrixStack, 32*16*4);
    file->VarArray(TexMatrixStack, 16*4);

    file->Var32((u32*)&ProjMatrixStackPointer);
    file->Var32((u32*)&PosMatrixStackPointer);
    file->Var32((u32*)&TexMatrixStackPointer);

    file->VarArray(Viewport, sizeof(Viewport));

    file->VarArray(PosTestResult, 4*4);
    file->VarArray(VecTestResult, 2*3);

    file->Var32(&VertexNum);
    file->Var32(&VertexNumInPoly);
    file->Var32(&NumConsecutivePolygons);

    for (Vertex& vtx : TempVertexBuffer)
    {
        vtx.DoSavestate(file);
    }

    if (file->Saving)
    {
        u32 index = LastStripPolygon ? (u32)(LastStripPolygon - &PolygonRAM[0]) : UINT32_MAX;
        file->Var32(&index);
    }
    else
    {
        u32 index = UINT32_MAX;
        file->Var32(&index);
        LastStripPolygon = (index == UINT32_MAX) ? nullptr : &PolygonRAM[index];
    }

    file->Var32(&CurRAMBank);
    file->Var32(&NumVertices);
    file->Var32(&NumPolygons);
    file->Var32(&NumOpaquePolygons);

    file->Var32(&FlushRequest);
    file->Var32(&FlushAttributes);

    for (Vertex& vtx : VertexRAM)
    {
        vtx.DoSavestate(file);
    }

    for(int i = 0; i < 2048*2; i++)
    {
        Polygon* poly = &PolygonRAM[i];

        // this is a bit ugly, but eh
        // we can't save the pointers as-is, that's a bad idea
        if (file->Saving)
        {
            for (int j = 0; j < 10; j++)
            {
                Vertex* ptr = poly->Vertices[j];
                u32 index = ptr ? (u32)(ptr - &VertexRAM[0]) : UINT32_MAX;
                file->Var32(&index);
            }
        }
        else
        {
            for (int j = 0; j < 10; j++)
            {
                u32 index = UINT32_MAX;
                file->Var32(&index);
                poly->Vertices[j] = index == UINT32_MAX ? nullptr : &VertexRAM[index];
            }
        }

        file->Var32(&poly->NumVertices);

        file->VarArray(poly->FinalZ, sizeof(s32)*10);
        file->VarArray(poly->FinalW, sizeof(s32)*10);
        file->Bool32(&poly->WBuffer);

        file->Var32(&poly->Attr);
        file->Var32(&poly->TexParam);
        file->Var32(&poly->TexPalette);

        file->Bool32(&poly->FacingView);
        file->Bool32(&poly->Translucent);

        file->Bool32(&poly->IsShadowMask);
        file->Bool32(&poly->IsShadow);

        if (file->IsAtLeastVersion(4, 1))
            file->Var32((u32*)&poly->Type);
        else
            poly->Type = 0;

        file->Var32(&poly->VTop);
        file->Var32(&poly->VBottom);
        file->Var32((u32*)&poly->YTop);
        file->Var32((u32*)&poly->YBottom);
        file->Var32((u32*)&poly->XTop);
        file->Var32((u32*)&poly->XBottom);

        file->Var32(&poly->SortKey);

        if (!file->Saving)
        {
            poly->Degenerate = false;

            for (u32 j = 0; j < poly->NumVertices; j++)
            {
                if (poly->Vertices[j]->Position[3] == 0)
                    poly->Degenerate = true;
            }

            if (poly->YBottom > 192) poly->Degenerate = true;
        }
    }

    CmdStallQueue.DoSavestate(file);

    file->Var32((u32*)&VertexPipeline);
    file->Var32((u32*)&NormalPipeline);
    file->Var32((u32*)&PolygonPipeline);
    file->Var32((u32*)&VertexSlotCounter);
    file->Var32(&VertexSlotsFree);

    if (!file->Saving)
    {
        ClipMatrixDirty = true;
        UpdateClipMatrix();

        CurVertexRAM = &VertexRAM[CurRAMBank ? 6144 : 0];
        CurPolygonRAM = &PolygonRAM[CurRAMBank ? 2048 : 0];
    }

    file->Var32(&RenderNumPolygons);
    if (file->Saving)
    {
        for (const Polygon* p : RenderPolygonRAM)
        {
            u32 index = p ? (p - &PolygonRAM[0]) : UINT32_MAX;

            file->Var32(&index);
        }
    }
    else
    {
        for (int i = 0; i < RenderPolygonRAM.size(); ++i)
        {
            u32 index = UINT32_MAX;
            file->Var32(&index);

            RenderPolygonRAM[i] = index == UINT32_MAX ? nullptr : &PolygonRAM[index];
        }
    }

    file->VarArray(CurVertex, sizeof(s16)*3);
    file->VarArray(VertexColor, sizeof(u8)*3);
    file->VarArray(TexCoords, sizeof(s16)*2);
    file->VarArray(RawTexCoords, sizeof(s16)*2);
    file->VarArray(Normal, sizeof(s16)*3);

    file->VarArray(LightDirection, sizeof(s16)*4*3);
    file->VarArray(LightColor, sizeof(u8)*4*3);
    file->VarArray(MatDiffuse, sizeof(u8)*3);
    file->VarArray(MatAmbient, sizeof(u8)*3);
    file->VarArray(MatSpecular, sizeof(u8)*3);
    file->VarArray(MatEmission, sizeof(u8)*3);

    file->Bool32(&UseShininessTable);
    file->VarArray(ShininessTable, 128*sizeof(u8));

    file->Bool32(&AbortFrame);
    file->Bool32(&GeometryEnabled);
    file->Bool32(&RenderingEnabled);
    file->Var32(&PolygonMode);
    file->Var32(&PolygonAttr);
    file->Var32(&CurPolygonAttr);
    file->Var32(&TexParam);
    file->Var32(&TexPalette);

    RenderFrameIdentical = false;
    if (!file->Saving) ++RenderStateRevision;
}



void GPU3D::SetEnabled(bool geometry, bool rendering) noexcept
{
    GeometryEnabled = geometry;
    RenderingEnabled = rendering;

    if (!rendering) ResetRenderingState();
}



void MatrixLoadIdentity(s32* m)
{
    m[0] = 0x1000; m[1] = 0;      m[2] = 0;       m[3] = 0;
    m[4] = 0;      m[5] = 0x1000; m[6] = 0;       m[7] = 0;
    m[8] = 0;      m[9] = 0;      m[10] = 0x1000; m[11] = 0;
    m[12] = 0;     m[13] = 0;     m[14] = 0;      m[15] = 0x1000;
}

void MatrixLoad4x4(s32* m, s32* s)
{
    memcpy(m, s, 16*4);
}

void MatrixLoad4x3(s32* m, s32* s)
{
    m[0] = s[0];  m[1] = s[1];  m[2] = s[2];    m[3] = 0;
    m[4] = s[3];  m[5] = s[4];  m[6] = s[5];    m[7] = 0;
    m[8] = s[6];  m[9] = s[7];  m[10] = s[8];   m[11] = 0;
    m[12] = s[9]; m[13] = s[10]; m[14] = s[11]; m[15] = 0x1000;
}

void MatrixMult4x4(s32* m, s32* s)
{
#if defined(NDS4MISTER_EXACT_NEON_MATRICES) && NDS4MISTER_EXACT_NEON_MATRICES && (defined(__ARM_NEON) || defined(__ARM_NEON__))
    // Preserve the scalar function's sequential reads for overlapping inputs.
    if (!matrix_neon::overlaps(m, s, 16))
    {
        matrix_neon::mult4x4(m, s);
        return;
    }
#endif

    s32 tmp[16];
    memcpy(tmp, m, 16*4);

    // m = s*m
    m[0] = ((s64)s[0]*tmp[0] + (s64)s[1]*tmp[4] + (s64)s[2]*tmp[8] + (s64)s[3]*tmp[12]) >> 12;
    m[1] = ((s64)s[0]*tmp[1] + (s64)s[1]*tmp[5] + (s64)s[2]*tmp[9] + (s64)s[3]*tmp[13]) >> 12;
    m[2] = ((s64)s[0]*tmp[2] + (s64)s[1]*tmp[6] + (s64)s[2]*tmp[10] + (s64)s[3]*tmp[14]) >> 12;
    m[3] = ((s64)s[0]*tmp[3] + (s64)s[1]*tmp[7] + (s64)s[2]*tmp[11] + (s64)s[3]*tmp[15]) >> 12;

    m[4] = ((s64)s[4]*tmp[0] + (s64)s[5]*tmp[4] + (s64)s[6]*tmp[8] + (s64)s[7]*tmp[12]) >> 12;
    m[5] = ((s64)s[4]*tmp[1] + (s64)s[5]*tmp[5] + (s64)s[6]*tmp[9] + (s64)s[7]*tmp[13]) >> 12;
    m[6] = ((s64)s[4]*tmp[2] + (s64)s[5]*tmp[6] + (s64)s[6]*tmp[10] + (s64)s[7]*tmp[14]) >> 12;
    m[7] = ((s64)s[4]*tmp[3] + (s64)s[5]*tmp[7] + (s64)s[6]*tmp[11] + (s64)s[7]*tmp[15]) >> 12;

    m[8] = ((s64)s[8]*tmp[0] + (s64)s[9]*tmp[4] + (s64)s[10]*tmp[8] + (s64)s[11]*tmp[12]) >> 12;
    m[9] = ((s64)s[8]*tmp[1] + (s64)s[9]*tmp[5] + (s64)s[10]*tmp[9] + (s64)s[11]*tmp[13]) >> 12;
    m[10] = ((s64)s[8]*tmp[2] + (s64)s[9]*tmp[6] + (s64)s[10]*tmp[10] + (s64)s[11]*tmp[14]) >> 12;
    m[11] = ((s64)s[8]*tmp[3] + (s64)s[9]*tmp[7] + (s64)s[10]*tmp[11] + (s64)s[11]*tmp[15]) >> 12;

    m[12] = ((s64)s[12]*tmp[0] + (s64)s[13]*tmp[4] + (s64)s[14]*tmp[8] + (s64)s[15]*tmp[12]) >> 12;
    m[13] = ((s64)s[12]*tmp[1] + (s64)s[13]*tmp[5] + (s64)s[14]*tmp[9] + (s64)s[15]*tmp[13]) >> 12;
    m[14] = ((s64)s[12]*tmp[2] + (s64)s[13]*tmp[6] + (s64)s[14]*tmp[10] + (s64)s[15]*tmp[14]) >> 12;
    m[15] = ((s64)s[12]*tmp[3] + (s64)s[13]*tmp[7] + (s64)s[14]*tmp[11] + (s64)s[15]*tmp[15]) >> 12;
}

// Three distinct matrices: preserve the in-place multiply's operand order
// and modulo arithmetic, without its intermediate destination copy.
// Keep its register pressure out of the common clean-matrix vertex path.
[[gnu::noinline]] void MatrixMult4x4To(s32* output, s32* m, s32* s)
{
#if defined(NDS4MISTER_EXACT_NEON_MATRICES) && NDS4MISTER_EXACT_NEON_MATRICES && (defined(__ARM_NEON) || defined(__ARM_NEON__))
    matrix_neon::mult4x4_to(output, m, s);
#else
    memcpy(output, m, 16*4);
    MatrixMult4x4(output, s);
#endif
}

void MatrixMult4x3(s32* m, s32* s)
{
#if defined(NDS4MISTER_EXACT_NEON_MATRICES) && NDS4MISTER_EXACT_NEON_MATRICES && (defined(__ARM_NEON) || defined(__ARM_NEON__))
    // Preserve the scalar function's sequential reads for overlapping inputs.
    if (!matrix_neon::overlaps(m, s, 12))
    {
        matrix_neon::mult4x3(m, s);
        return;
    }
#endif

    s32 tmp[16];
    memcpy(tmp, m, 16*4);

    // m = s*m
    m[0] = ((s64)s[0]*tmp[0] + (s64)s[1]*tmp[4] + (s64)s[2]*tmp[8]) >> 12;
    m[1] = ((s64)s[0]*tmp[1] + (s64)s[1]*tmp[5] + (s64)s[2]*tmp[9]) >> 12;
    m[2] = ((s64)s[0]*tmp[2] + (s64)s[1]*tmp[6] + (s64)s[2]*tmp[10]) >> 12;
    m[3] = ((s64)s[0]*tmp[3] + (s64)s[1]*tmp[7] + (s64)s[2]*tmp[11]) >> 12;

    m[4] = ((s64)s[3]*tmp[0] + (s64)s[4]*tmp[4] + (s64)s[5]*tmp[8]) >> 12;
    m[5] = ((s64)s[3]*tmp[1] + (s64)s[4]*tmp[5] + (s64)s[5]*tmp[9]) >> 12;
    m[6] = ((s64)s[3]*tmp[2] + (s64)s[4]*tmp[6] + (s64)s[5]*tmp[10]) >> 12;
    m[7] = ((s64)s[3]*tmp[3] + (s64)s[4]*tmp[7] + (s64)s[5]*tmp[11]) >> 12;

    m[8] = ((s64)s[6]*tmp[0] + (s64)s[7]*tmp[4] + (s64)s[8]*tmp[8]) >> 12;
    m[9] = ((s64)s[6]*tmp[1] + (s64)s[7]*tmp[5] + (s64)s[8]*tmp[9]) >> 12;
    m[10] = ((s64)s[6]*tmp[2] + (s64)s[7]*tmp[6] + (s64)s[8]*tmp[10]) >> 12;
    m[11] = ((s64)s[6]*tmp[3] + (s64)s[7]*tmp[7] + (s64)s[8]*tmp[11]) >> 12;

    m[12] = ((s64)s[9]*tmp[0] + (s64)s[10]*tmp[4] + (s64)s[11]*tmp[8] + (s64)0x1000*tmp[12]) >> 12;
    m[13] = ((s64)s[9]*tmp[1] + (s64)s[10]*tmp[5] + (s64)s[11]*tmp[9] + (s64)0x1000*tmp[13]) >> 12;
    m[14] = ((s64)s[9]*tmp[2] + (s64)s[10]*tmp[6] + (s64)s[11]*tmp[10] + (s64)0x1000*tmp[14]) >> 12;
    m[15] = ((s64)s[9]*tmp[3] + (s64)s[10]*tmp[7] + (s64)s[11]*tmp[11] + (s64)0x1000*tmp[15]) >> 12;
}

void MatrixMult3x3(s32* m, s32* s)
{
#if defined(NDS4MISTER_EXACT_NEON_MATRICES) && NDS4MISTER_EXACT_NEON_MATRICES && (defined(__ARM_NEON) || defined(__ARM_NEON__))
    // Preserve the scalar function's sequential reads for overlapping inputs.
    if (!matrix_neon::overlaps(m, s, 9))
    {
        matrix_neon::mult3x3(m, s);
        return;
    }
#endif

    s32 tmp[12];
    memcpy(tmp, m, 12*4);

    // m = s*m
    m[0] = ((s64)s[0]*tmp[0] + (s64)s[1]*tmp[4] + (s64)s[2]*tmp[8]) >> 12;
    m[1] = ((s64)s[0]*tmp[1] + (s64)s[1]*tmp[5] + (s64)s[2]*tmp[9]) >> 12;
    m[2] = ((s64)s[0]*tmp[2] + (s64)s[1]*tmp[6] + (s64)s[2]*tmp[10]) >> 12;
    m[3] = ((s64)s[0]*tmp[3] + (s64)s[1]*tmp[7] + (s64)s[2]*tmp[11]) >> 12;

    m[4] = ((s64)s[3]*tmp[0] + (s64)s[4]*tmp[4] + (s64)s[5]*tmp[8]) >> 12;
    m[5] = ((s64)s[3]*tmp[1] + (s64)s[4]*tmp[5] + (s64)s[5]*tmp[9]) >> 12;
    m[6] = ((s64)s[3]*tmp[2] + (s64)s[4]*tmp[6] + (s64)s[5]*tmp[10]) >> 12;
    m[7] = ((s64)s[3]*tmp[3] + (s64)s[4]*tmp[7] + (s64)s[5]*tmp[11]) >> 12;

    m[8] = ((s64)s[6]*tmp[0] + (s64)s[7]*tmp[4] + (s64)s[8]*tmp[8]) >> 12;
    m[9] = ((s64)s[6]*tmp[1] + (s64)s[7]*tmp[5] + (s64)s[8]*tmp[9]) >> 12;
    m[10] = ((s64)s[6]*tmp[2] + (s64)s[7]*tmp[6] + (s64)s[8]*tmp[10]) >> 12;
    m[11] = ((s64)s[6]*tmp[3] + (s64)s[7]*tmp[7] + (s64)s[8]*tmp[11]) >> 12;
}

void MatrixScale(s32* m, s32* s)
{
#if defined(NDS4MISTER_EXACT_NEON_MATRICES) && NDS4MISTER_EXACT_NEON_MATRICES && (defined(__ARM_NEON) || defined(__ARM_NEON__))
    // Preserve the scalar function's sequential reads for overlapping inputs.
    if (!matrix_neon::overlaps(m, s, 3))
    {
        matrix_neon::scale(m, s);
        return;
    }
#endif

    m[0] = ((s64)s[0]*m[0]) >> 12;
    m[1] = ((s64)s[0]*m[1]) >> 12;
    m[2] = ((s64)s[0]*m[2]) >> 12;
    m[3] = ((s64)s[0]*m[3]) >> 12;

    m[4] = ((s64)s[1]*m[4]) >> 12;
    m[5] = ((s64)s[1]*m[5]) >> 12;
    m[6] = ((s64)s[1]*m[6]) >> 12;
    m[7] = ((s64)s[1]*m[7]) >> 12;

    m[8] = ((s64)s[2]*m[8]) >> 12;
    m[9] = ((s64)s[2]*m[9]) >> 12;
    m[10] = ((s64)s[2]*m[10]) >> 12;
    m[11] = ((s64)s[2]*m[11]) >> 12;
}

void MatrixTranslate(s32* m, s32* s)
{
#if defined(NDS4MISTER_EXACT_NEON_MATRICES) && NDS4MISTER_EXACT_NEON_MATRICES && (defined(__ARM_NEON) || defined(__ARM_NEON__))
    // Preserve the scalar function's sequential reads for overlapping inputs.
    if (!matrix_neon::overlaps(m, s, 3))
    {
        matrix_neon::translate(m, s);
        return;
    }
#endif

    m[12] += ((s64)s[0]*m[0] + (s64)s[1]*m[4] + (s64)s[2]*m[8]) >> 12;
    m[13] += ((s64)s[0]*m[1] + (s64)s[1]*m[5] + (s64)s[2]*m[9]) >> 12;
    m[14] += ((s64)s[0]*m[2] + (s64)s[1]*m[6] + (s64)s[2]*m[10]) >> 12;
    m[15] += ((s64)s[0]*m[3] + (s64)s[1]*m[7] + (s64)s[2]*m[11]) >> 12;
}

void GPU3D::UpdateClipMatrix() noexcept
{
    if (!ClipMatrixDirty) return;
#if NDS4MISTER_GEOMETRY_TIMERS
    GeometryProfile::Scope timer(GeometryTimers,GeometryStage::Matrix);
#endif
    ClipMatrixDirty = false;

    MatrixMult4x4To(ClipMatrix, ProjMatrix, PosMatrix);
    // For Z=0, only the X, Y and translation rows contribute to a point.
    ClipMatrixSeparatesXY = !(ClipMatrix[1] | ClipMatrix[2] | ClipMatrix[3] |
                              ClipMatrix[4] | ClipMatrix[6] | ClipMatrix[7]);
    ClipMatrixIntegralXY = ClipMatrixSeparatesXY && !((ClipMatrix[0] | ClipMatrix[5]) & 0xfff);
}



void GPU3D::AddCycles(s32 num) noexcept
{
    CycleCount += num;

    // The exact 600-frame NSMB replay reaches this fully idle state on
    // 151,960 / 166,884 calls (91.1%). Test both pipeline counters once so
    // the dominant path returns without entering the pipeline state machine.
    u32 pipelinesActive;
#if defined(__arm__)
    // Keep the two loads in caller-saved registers. GCC otherwise preserves
    // r4 around this tiny leaf, adding a stack store/load to its dominant path.
    asm volatile(
        "ldr %[active], %[vertex]\n\t"
        "ldr r12, %[polygon]\n\t"
        "orrs %[active], %[active], r12"
        : [active] "=&r" (pipelinesActive)
        : [vertex] "m" (VertexPipeline),
          [polygon] "m" (PolygonPipeline)
        : "r12", "cc");
#else
    pipelinesActive = VertexPipeline | PolygonPipeline;
#endif
    if (pipelinesActive != 0) AdvancePipelines(num);
}

void GPU3D::AdvancePipelines(s32 num) noexcept
{
    if (VertexPipeline > 0)
    {
        if (VertexPipeline > num) VertexPipeline -= num;
        else                      VertexPipeline = 0;
    }

    if (PolygonPipeline > 0)
    {
        if (PolygonPipeline > num)
        {
            PolygonPipeline -= num;
            VertexSlotCounter += num;
            while (VertexSlotCounter > 9)
            {
                VertexSlotCounter -= 9;
                VertexSlotsFree >>= 1;
            }
        }
        else
        {
            PolygonPipeline = 0;
            VertexSlotCounter = 0;
            VertexSlotsFree = 0x1;
        }
    }
}

void GPU3D::NextVertexSlot() noexcept
{
    s32 num = (9 - VertexSlotCounter) + 1;

    for (;;)
    {
        CycleCount += num;

        if (VertexPipeline > 0)
        {
            if (VertexPipeline > num) VertexPipeline -= num;
            else                      VertexPipeline = 0;
        }

        if (PolygonPipeline > 0)
        {
            if (PolygonPipeline > num)
            {
                PolygonPipeline -= num;
                VertexSlotCounter = 1;
                VertexSlotsFree >>= 1;
                if (VertexSlotsFree & 0x1)
                {
                    VertexSlotsFree &= ~0x1;
                    break;
                }
                else
                {
                    num = 9;
                    continue;
                }
            }
            else
            {
                PolygonPipeline = 0;
                VertexSlotCounter = 0;
                VertexSlotsFree = 1;
                break;
            }
        }
    }
}

void GPU3D::StallPolygonPipeline(s32 delay, s32 nonstalldelay) noexcept
{
    if (PolygonPipeline > 0)
    {
        CycleCount += PolygonPipeline + delay;

        // can be safely assumed those two will go to zero
        VertexPipeline = 0;
        NormalPipeline = 0;

        PolygonPipeline = 0;
        VertexSlotCounter = 0;
        VertexSlotsFree = 1;
    }
    else
    {
        if (VertexPipeline > nonstalldelay)
            AddCycles((VertexPipeline - nonstalldelay) + 1);
        else
            AddCycles(NormalPipeline + 1);
    }
}



template<int comp, s32 plane, bool attribs>
void ClipSegment(Vertex* outbuf, const Vertex* vin, const Vertex* vout)
{
    const auto factors = NDS4MiSTerResolveGXClipFactors<plane>(
        vin->Position[comp],
        vin->Position[3],
        vout->Position[comp],
        vout->Position[3]);

    if (factors.Widened)
    {
        if (factors.Denominator != -4294967296LL &&
            factors.Denominator != 4294967296LL)
        {
            Log(
                LogLevel::Error,
                "invalid widened GX clipping edge comp=%d plane=%d den=%lld\n",
                comp,
                plane,
                static_cast<long long>(factors.Denominator));
            abort();
        }

#define INTERPOLATE_WIDE(var) \
        { \
            outbuf->var = NDS4MiSTerGXClipInterpolateWide( \
                vin->var, vout->var, factors); \
        }

        if (comp != 0) INTERPOLATE_WIDE(Position[0]);
        if (comp != 1) INTERPOLATE_WIDE(Position[1]);
        if (comp != 2) INTERPOLATE_WIDE(Position[2]);
        INTERPOLATE_WIDE(Position[3]);
        outbuf->Position[comp] = static_cast<s32>(
            static_cast<s64>(plane) * outbuf->Position[3]);

        if (attribs)
        {
            INTERPOLATE_WIDE(Color[0]);
            INTERPOLATE_WIDE(Color[1]);
            INTERPOLATE_WIDE(Color[2]);

            INTERPOLATE_WIDE(TexCoords[0]);
            INTERPOLATE_WIDE(TexCoords[1]);
        }

        outbuf->Clipped = true;
        return;

#undef INTERPOLATE_WIDE
    }

    const s64 factor_num = factors.Numerator;
    const s32 factor_den = static_cast<s32>(factors.Denominator);
    const NDS4MiSTerGXClipDivider divider(factor_den);
#ifndef NDS4MISTER_DISABLE_GEOMETRY_WORK_COUNTERS
    NDS4MiSTerClipInterp++;
#endif
    if (factor_den == 0) NDS4MiSTerClipZeroDen++;

#define INTERPOLATE(var) \
    { \
        const s64 delta = static_cast<s64>(vout->var) - vin->var; \
        outbuf->var = vin->var + divider.divide(delta * factor_num); \
    }

    if (comp != 0) INTERPOLATE(Position[0]);
    if (comp != 1) INTERPOLATE(Position[1]);
    if (comp != 2) INTERPOLATE(Position[2]);
    INTERPOLATE(Position[3]);
    outbuf->Position[comp] = plane*outbuf->Position[3];

    if (attribs)
    {
        INTERPOLATE(Color[0]);
        INTERPOLATE(Color[1]);
        INTERPOLATE(Color[2]);

        INTERPOLATE(TexCoords[0]);
        INTERPOLATE(TexCoords[1]);
    }

    outbuf->Clipped = true;

#undef INTERPOLATE
}

// Exact linear interpolation for the ordinary outside-to-inside edge.
// All attributes share n/d. Truncate toward zero, including decreasing
// coordinates and negative texture values, as in ClipSegment.
struct ModelEdge
{
    u32 n, d, scale;

    ModelEdge(u32 numerator, u32 denominator) noexcept
        : n(numerator), d(denominator)
    {
        // 0 < n < d <= 2^31. Binary64 exactly represents n * 2^32.
        // Correct the possible last-bit rounding before using the ratio.
        scale = u32((4294967296.0 * double(n)) / double(d));
        const std::uint64_t target = std::uint64_t(n) << 32;
        const std::uint64_t product = std::uint64_t(scale) * d;
        if (product > target) --scale;
        else if (target - product >= d) ++scale;
    }

#if defined(__ARM_NEON) || defined(__ARM_NEON__)
    inline int32x4_t mix4(int32x4_t a, int32x4_t b) const noexcept
    {
        const uint32x4_t mag = vreinterpretq_u32_s32(vabdq_s32(a,b));
        const uint32x2_t ratio = vdup_n_u32(scale);
        const uint32x4_t base = vcombine_u32(
            vshrn_n_u64(vmull_u32(vget_low_u32(mag), ratio), 32),
            vshrn_n_u64(vmull_u32(vget_high_u32(mag), ratio), 32));
        const uint32x4_t remainder = vmlsq_n_u32(vmulq_n_u32(mag, n), base, d);
        const uint32x4_t q = vsubq_u32(base, vcgeq_u32(remainder, vdupq_n_u32(d)));
        const uint32x4_t first = vreinterpretq_u32_s32(a);
        return vreinterpretq_s32_u32(vbslq_u32(vcltq_s32(b, a),
            vsubq_u32(first, q), vaddq_u32(first, q)));
    }
#endif

    inline s32 mix(s32 a, s32 b) const noexcept
    {
        const u32 sign = 0u - u32(b < a);
        const u32 magnitude = ((u32(b) - u32(a)) ^ sign) - sign;
        u32 q = u32((std::uint64_t(magnitude) * scale) >> 32);
        // q underestimates floor(magnitude*n/d) by at most one since
        // magnitude < 2^32. The residual is in [0,2*d) so the low word
        // of the subtraction is the full unsigned residual even at d=2^31.
        q += magnitude*n - q*d >= d;
        return s32(u32(a) + ((q ^ sign) - sign));
    }
};

template<int comp, s32 plane, bool attribs>
static inline void ClipModelSegment(const GPU3D& gpu, Vertex* out,
                                    const Vertex* a, const Vertex* b) noexcept
{
    if constexpr (attribs)
    {
        if (gpu.DenseModelGeometryEnabled())
        {
            const auto f = NDS4MiSTerResolveGXClipFactors<plane>(
                a->Position[comp], a->Position[3], b->Position[comp], b->Position[3]);
            if (!f.Widened && f.Numerator < 0 && f.Denominator < f.Numerator)
            {
#ifndef NDS4MISTER_DISABLE_GEOMETRY_WORK_COUNTERS
                ++NDS4MiSTerClipInterp;
#endif
                const ModelEdge edge(0u - u32(f.Numerator), 0u - u32(f.Denominator));
#if defined(__ARM_NEON) || defined(__ARM_NEON__)
                // The clipped coordinate comes from W. Use its lane for S,
                // then process the three color channels together with T.
                auto pos = [](const Vertex* v) {
                    return vsetq_lane_s32(v->TexCoords[0], vld1q_s32(v->Position), comp);
                };
                auto tint = [](const Vertex* v) {
                    const auto tail = vset_lane_s32(v->TexCoords[1], vdup_n_s32(v->Color[2]), 1);
                    return vcombine_s32(vld1_s32(v->Color), tail);
                };
                const auto p = edge.mix4(pos(a), pos(b));
                const auto c = edge.mix4(tint(a), tint(b));
                const auto w = vgetq_lane_s32(p, 3);
                vst1q_s32(out->Position, vsetq_lane_s32(s32(u32(plane)*u32(w)), p, comp));
                vst1_s32(out->Color, vget_low_s32(c));
                out->Color[2] = vgetq_lane_s32(c, 2);
                out->TexCoords[0] = s16(vgetq_lane_s32(p, comp));
                out->TexCoords[1] = s16(vgetq_lane_s32(c, 3));
#else
                if constexpr (comp != 0) out->Position[0] = edge.mix(a->Position[0], b->Position[0]);
                if constexpr (comp != 1) out->Position[1] = edge.mix(a->Position[1], b->Position[1]);
                if constexpr (comp != 2) out->Position[2] = edge.mix(a->Position[2], b->Position[2]);
                out->Position[3] = edge.mix(a->Position[3], b->Position[3]);
                out->Position[comp] = s32(u32(plane) * u32(out->Position[3]));
                for (int j = 0; j < 3; ++j)
                    out->Color[j] = edge.mix(a->Color[j], b->Color[j]);
                for (int j = 0; j < 2; ++j)
                    out->TexCoords[j] = s16(edge.mix(a->TexCoords[j], b->TexCoords[j]));
#endif
                out->Clipped = true;
                return;
            }
        }
    }
    ClipSegment<comp, plane, attribs>(out, a, b);
}

// Every caller's vertex array holds 10 entries (SubmitPolygon's clippedvertices,
// the box-test faces, temp below). A convex quad clipped against the six planes
// never exceeds that, but a twisted or self-intersecting quad can: each outside
// vertex with two inside neighbours emits two. Unchecked, the extra vertices were
// written past the end of the stack arrays; on the MiSTer's ARM build the stack
// protector then aborts the H3D service (GTA: Chinatown Wars' first cutscene).
// Drop the excess instead.
constexpr int MaxClipVertices = 10;

template<int comp, bool attribs>
int ClipAgainstPlane(const GPU3D& gpu, Vertex* vertices, int nverts, int clipstart)
{
    Vertex temp[MaxClipVertices];
    int prev, next;
    int c = clipstart;

    if (clipstart == 2)
    {
        temp[0] = vertices[0];
        temp[1] = vertices[1];
    }

    for (int i = clipstart; i < nverts; i++)
    {
        prev = i-1; if (prev < 0) prev = nverts-1;
        next = i+1; if (next >= nverts) next = 0;

        Vertex vtx = vertices[i];
        if (vtx.Position[comp] > vtx.Position[3])
        {
            if ((comp == 2) && (!(gpu.CurPolygonAttr & (1<<12)))) return 0;

            Vertex* vprev = &vertices[prev];
            if (vprev->Position[comp] <= vprev->Position[3] && c < MaxClipVertices)
            {
                ClipModelSegment<comp, 1, attribs>(gpu, &temp[c], &vtx, vprev);
                c++;
            }

            Vertex* vnext = &vertices[next];
            if (vnext->Position[comp] <= vnext->Position[3] && c < MaxClipVertices)
            {
                ClipModelSegment<comp, 1, attribs>(gpu, &temp[c], &vtx, vnext);
                c++;
            }
        }
        else if (c < MaxClipVertices)
            temp[c++] = vtx;
    }

    nverts = c; c = clipstart;
    for (int i = clipstart; i < nverts; i++)
    {
        prev = i-1; if (prev < 0) prev = nverts-1;
        next = i+1; if (next >= nverts) next = 0;

        Vertex vtx = temp[i];
        if (vtx.Position[comp] < -vtx.Position[3])
        {
            Vertex* vprev = &temp[prev];
            if (vprev->Position[comp] >= -vprev->Position[3] && c < MaxClipVertices)
            {
                ClipModelSegment<comp, -1, attribs>(gpu, &vertices[c], &vtx, vprev);
                c++;
            }

            Vertex* vnext = &temp[next];
            if (vnext->Position[comp] >= -vnext->Position[3] && c < MaxClipVertices)
            {
                ClipModelSegment<comp, -1, attribs>(gpu, &vertices[c], &vtx, vnext);
                c++;
            }
        }
        else if (c < MaxClipVertices)
            vertices[c++] = vtx;
    }

    // checkme
    for (int i = 0; i < c; i++)
    {
        Vertex* vtx = &vertices[i];

        vtx->Color[0] &= ~0xFFF; vtx->Color[0] += 0xFFF;
        vtx->Color[1] &= ~0xFFF; vtx->Color[1] += 0xFFF;
        vtx->Color[2] &= ~0xFFF; vtx->Color[2] += 0xFFF;
    }

    return c;
}

// This is called only after the full-inside test failed. Skip the
// unchanged prefix of Z, Y, X. Later axes always see the actual
// intersections produced by earlier ones. Require normalized colors
// even on shared strip vertices, just like ClipAgainstPlane.
static inline int FirstMapClipAxis(const Vertex* vertices, int nverts, int clipstart)
{
    bool crossY = false;
    for (int i=0; i<nverts; ++i)
    {
        const auto& v = vertices[i];
        if ((v.Color[0] & v.Color[1] & v.Color[2] & 4095) != 4095) return 2;
        if (i < clipstart) continue;
        const auto* p = v.Position;
        const u32 w = u32(p[3]);
        if (p[3] < 0 || u32(p[2])+w > 2*w) return 2;
        crossY |= u32(p[1])+w > 2*w;
    }
    return crossY ? 1 : 0;
}

// Dense model axes may become fully contained after a preceding cut.
// Check the *current* intersections, including W. ClipAgainstPlane has
// already normalized the color of every vertex, even the shared prefix.
template<int axis>
static inline bool ModelAxisInside(const Vertex* v, int n, int start)
{
    if (n < start) return false;
    for (int i=start; i<n; ++i)
    {
        const s32* p=v[i].Position;
        const u32 w=u32(p[3]);
        if (p[3]<0 || u32(p[axis])+w>2*w) return false;
    }
    return true;
}

// Only the first active axis is eligible. Any earlier cut could have
// changed the vertices. Ignore strips with a shared prefix, since those
// vertices always survive the first plane. Negative W retains the full path.
static inline bool ModelAxisEmpty(const Vertex* v, int n, int axis)
{
    if (!n || v[0].Position[3] < 0) return false;
    const bool high = v[0].Position[axis] > v[0].Position[3];
    if (!high && v[0].Position[axis] >= -v[0].Position[3]) return false;
    for (int i=1; i<n; ++i)
    {
        const s32* p = v[i].Position;
        if (p[3] < 0 || (high ? p[axis] <= p[3] : p[axis] >= -p[3]))
            return false;
    }
    return true;
}

template<bool attribs>
int ClipPolygon(GPU3D& gpu, Vertex* vertices, int nverts, int clipstart)
{
#if NDS4MISTER_GEOMETRY_TIMERS
    GeometryProfile::Scope timer(gpu.GeometryTimers,GeometryStage::Clipping);
#endif
    // clip.
    // for each vertex:
    // if it's outside, check if the previous and next vertices are inside
    // if so, place a new vertex at the edge of the view volume

    // TODO: check for 1-dot polygons
    // TODO: the hardware seems to use a different algorithm. it reacts differently to vertices with W=0
    // some vertices that should get Y=-0x1000 get Y=0x1000 for some reason on hardware. it doesn't make sense.
    // clipping seems to process the Y plane before the X plane.

    if constexpr (attribs)
    {
        if (__builtin_expect(
                NDS4MiSTerGXClipPolygonIsUnchanged(
                    vertices, nverts, clipstart),
                true))
            return nverts;
    }

    // A side crossing on a perspective model can also leave the earlier
    // planes untouched. FirstMapClipAxis validates W and normalized color
    // for each polygon and all later planes see the actual intersections.
    const int first = attribs && (gpu.DenseModelGeometryEnabled() ||
                      (gpu.FixedWProjectionEnabled() && gpu.NarrowOverlaySpansEnabled()))
        ? FirstMapClipAxis(vertices,nverts,clipstart) : 2;
    if constexpr (attribs)
    {
        if (gpu.DenseModelGeometryEnabled() && !clipstart &&
            ModelAxisEmpty(vertices,nverts,first))
            return 0;
        if (gpu.DenseModelGeometryEnabled() && first > 0)
        {
            if (first == 2)
                nverts = ClipAgainstPlane<2, true>(gpu, vertices, nverts, clipstart);
            if (first == 1 || !ModelAxisInside<1>(vertices, nverts, clipstart))
                nverts = ClipAgainstPlane<1, true>(gpu, vertices, nverts, clipstart);
            if (!ModelAxisInside<0>(vertices, nverts, clipstart))
                nverts = ClipAgainstPlane<0, true>(gpu, vertices, nverts, clipstart);
            return nverts;
        }
    }
    if (first >= 2)
        nverts = ClipAgainstPlane<2, attribs>(gpu, vertices, nverts, clipstart);
    if (first >= 1)
        nverts = ClipAgainstPlane<1, attribs>(gpu, vertices, nverts, clipstart);

    // X clipping
    nverts = ClipAgainstPlane<0, attribs>(gpu, vertices, nverts, clipstart);

    return nverts;
}

bool ClipCoordsEqual(Vertex* a, Vertex* b)
{
    return a->Position[0] == b->Position[0] &&
           a->Position[1] == b->Position[1] &&
           a->Position[2] == b->Position[2] &&
           a->Position[3] == b->Position[3];
}

// At constant positive W, clipping an edge cannot extend either screen
// coordinate beyond its endpoints. A strict comparison keeps boundary pixels.
bool GPU3D::OutsideFixedWViewport(int nverts) const noexcept
{
    constexpr s32 w = 1 << 19;
    const auto& v = TempVertexBuffer;
    if (v[0].Position[3] != w || v[1].Position[3] != w || v[2].Position[3] != w ||
        (nverts == 4 && v[3].Position[3] != w))
        return false;

    for (int axis = 0; axis < 2; ++axis)
    {
        if (v[0].Position[axis] > w && v[1].Position[axis] > w && v[2].Position[axis] > w &&
            (nverts == 3 || v[3].Position[axis] > w))
            return true;
        if (v[0].Position[axis] < -w && v[1].Position[axis] < -w && v[2].Position[axis] < -w &&
            (nverts == 3 || v[3].Position[axis] < -w))
            return true;
    }
    return false;
}

// A corner of the map can be outside X and also cross a Y plane.
// With Z wholly inside, an intersection on each of the two Y planes
// can round X and W by less than one unit each. A strict X margin
// greater than four therefore survives both clips. Keep borderline
// or unbounded coordinates on the ordinary clipper.
static bool OutsideMapCorner(const Vertex* v, bool quad) noexcept
{
    const auto* a = v[0].Position;
    const bool right = a[0] > 0, top = a[1] > 0;
    bool beyondX = true, beyondY = true;
    for (int i=0; i<(quad ? 4 : 3); ++i)
    {
        const auto* p = v[i].Position;
        const s32 w = p[3];
        if (w < 1 || w > 0xffffff || u32(p[2]) + u32(w) > 2u*u32(w) ||
            u32(p[0]) + 0x1ffffffu > 0x3fffffeu ||
            u32(p[1]) + 0x1ffffffu > 0x3fffffeu)
            return false;
        beyondY &= top ? p[1] > w : p[1] < -w;
        beyondX &= right ? p[0] > w+4 : p[0] < -w-4;
        if (!beyondX && !beyondY) return false;
    }
    return true;
}

// Preserve the inexpensive strict X reject when Y and Z are inside.
static inline bool OutsideMapSide(const Vertex* v, bool quad) noexcept
{
    const s32 x = v[0].Position[0], w = v[0].Position[3];
    if (w < 0) return false;
    if (u32(x) + u32(w) <= 2u * u32(w))
        return u32(v[0].Position[1]) + u32(w) > 2u*u32(w) && OutsideMapCorner(v,quad);
    const auto insideZY = [](const Vertex& point) {
        const auto* p = point.Position;
        const u32 d = u32(p[3]);
        return p[3] >= 0 && u32(p[1]) + d <= d*2u && u32(p[2]) + d <= d*2u;
    };
    if (!insideZY(v[0]) || !insideZY(v[1]) || !insideZY(v[2]) ||
        (quad && !insideZY(v[3]))) return OutsideMapCorner(v,quad);
    if (x > w)
        return v[1].Position[0] > v[1].Position[3] &&
               v[2].Position[0] > v[2].Position[3] &&
               (!quad || v[3].Position[0] > v[3].Position[3]);
    return v[1].Position[0] < -v[1].Position[3] &&
           v[2].Position[0] < -v[2].Position[3] &&
           (!quad || v[3].Position[0] < -v[3].Position[3]);
}

void GPU3D::SubmitPolygon() noexcept
{
#if NDS4MISTER_GEOMETRY_TIMERS
    GeometryProfile::Scope timer(GeometryTimers,GeometryStage::Polygon);
#endif
    if (UseLightingResultReuse && PolygonMode == 1 && TrySubmitOrthographicQuad<4096>())
        return;

    if (UseHorizontalFirstQuads && PolygonMode == 1 && TrySubmitOrthographicQuad<1 << 22, true>())
        return;

    if (UseColoredQuads && PolygonMode == 1 && TrySubmitOrthographicQuad<1 << 22, true, true>())
        return;

    // At equal W the clipping interpolator has a zero W delta. Include
    // retained strip vertices because a viewport can change within a strip.
    if (FixedWProjection && !HighResolutionCoordinatesEnabled)
    {
        constexpr s32 w = 1 << 19;
        const auto& v = TempVertexBuffer;
        bool same = v[0].Position[3] == w && v[1].Position[3] == w &&
            v[2].Position[3] == w && (!(PolygonMode & 1) || v[3].Position[3] == w);
        if (same && PolygonMode >= 2 && LastStripPolygon)
        {
            const auto& prev = *LastStripPolygon;
            if (prev.NumVertices == ((PolygonMode & 1) ? 4u : 3u))
                for (unsigned j = 0; j < prev.NumVertices; ++j)
                    if (prev.Vertices[j]->Position[3] != w) same = false;
        }
        if (same) return SubmitPolygonImpl<true>();
        if ((PolygonMode < 2 || !LastStripPolygon) && OutsideMapSide(&v[0], PolygonMode & 1))
        {
            // Preserve initial pipeline occupancy and break the strip
            // link exactly as an empty clipped polygon does.
            PolygonPipeline = 8;
            VertexSlotCounter = 1;
            VertexSlotsFree = 0b11110;
            LastStripPolygon = nullptr;
            return;
        }
    }
    SubmitPolygonImpl<false>();
}

static inline void ExpandModelColor(Vertex& v) noexcept
{
    v.FinalColor[0] = v.Color[0] >> 12;
    if (v.FinalColor[0]) v.FinalColor[0] = ((v.FinalColor[0] << 4) + 0xF);
    v.FinalColor[1] = v.Color[1] >> 12;
    if (v.FinalColor[1]) v.FinalColor[1] = ((v.FinalColor[1] << 4) + 0xF);
    v.FinalColor[2] = v.Color[2] >> 12;
    if (v.FinalColor[2]) v.FinalColor[2] = ((v.FinalColor[2] << 4) + 0xF);
}

// For full-screen model views, both clipped numerators are at
// most 256*d. With a ten-bit normalized divisor, rounding that
// divisor down can increase a quotient by less than 256/512.
// Rounding the reciprocal up adds less than 1/8192. The estimate
// cannot fall below the exact integer result. Correct it once
// against the full divisor, with a 32-bit product (d <= 131070).
static inline NDS4MiSTerGXViewportQuotients ModelViewport16(u32 nx, u32 ny, u32 d)
{
    const u32 shift = d >= 512 ? 22 - __builtin_clz(d) : 0;
    const u32 inv = d >= 512
        ? NDS4MiSTerPerspectiveCeilMagic[(d >> shift) - 512]
        : NDS4MiSTerRasterMagic[d] + 1;
    auto divide = [=](u32 num) -> u32 {
        const u32 q = u32((std::uint64_t(num >> shift) * inv) >> 32);
        return q - (q*d > num);
    };
    return {divide(nx*256), divide(ny*192)};
}

// An ordinary final X is always 0..511. Only the fixed full-screen
// viewport may leave a negative X for the display bank to project.
static inline void ProjectModelVertex(Vertex& v) noexcept
{
    const u32 w = v.Position[3];
    u32 x = 0, y = 0;
    if (w)
    {
        u32 nx = u32(v.Position[0]) + w, ny = w - u32(v.Position[1]);
        if (w <= 0xffffu && nx <= w*2 && ny <= w*2)
        {
            const auto q = ModelViewport16(nx, ny, w*2);
            x = q.X;
            y = q.Y;
        }
        else
        {
            const bool high = w > 0xffffu;
            const u32 den = (w >> high) * 2u;
            const auto q = NDS4MiSTerGXDivideViewportPair(
                (nx >> high) * 256u, (ny >> high) * 192u, den);
            x = q.X & 0x1ff;
            y = q.Y & 0xff;
        }
    }
    v.FinalPosition[0] = x;
    v.FinalPosition[1] = y;
    v.HiresPosition[0] = x << 4;
    v.HiresPosition[1] = y << 4;
    ExpandModelColor(v);
}

template<bool fixed, bool display = false>
static inline void FinishModelPolygon(Polygon* poly, int nverts) noexcept
{
    // determine bounds of the polygon
    // also determine the W shift and normalize W
    // normalization works both ways
    // (ie two W's that span 12 bits or less will be brought to 16 bits)

    u32 vtop = 0, vbot = 0;
    s32 ytop = 192, ybot = 0;
    s32 xtop = 256, xbot = 0;
    u32 wsize = 0;

    for (int i = 0; i < nverts; i++)
    {
        Vertex* vtx = poly->Vertices[i];

        if constexpr (display)
        {
            if (vtx->FinalPosition[0] < 0) ProjectModelVertex(*vtx);
        }
        if (vtx->FinalPosition[1] < ytop)
        {
            xtop = vtx->FinalPosition[0];
            ytop = vtx->FinalPosition[1];
            vtop = i;
        }
        if (vtx->FinalPosition[1] > ybot || (vtx->FinalPosition[1] == ybot && vtx->FinalPosition[0] > xbot))
        {
            xbot = vtx->FinalPosition[0];
            ybot = vtx->FinalPosition[1];
            vbot = i;
        }

        if constexpr (!fixed)
        {
            u32 w = (u32)vtx->Position[3];
            if (w == 0) poly->Degenerate = true;
            // The highest occupied bit of the union is the maximum bit
            // width of this polygon, including shared strip vertices.
            if constexpr (display)
                wsize |= w;
            else
                wsize = std::max(wsize, NDS4MiSTerGXNormalizedWSize(w));
        }
    }

    poly->VTop = vtop; poly->VBottom = vbot;
    poly->YTop = ytop; poly->YBottom = ybot;
    poly->XTop = xtop; poly->XBottom = xbot;

    if (ybot > 192) poly->Degenerate = true;

    poly->SortKey = (ybot << 8) | ytop;
    if (poly->Translucent) poly->SortKey |= 0x10000;

    if constexpr (display)
    {
        wsize = NDS4MiSTerGXNormalizedWSize(wsize);
        // Each W is already truncated to 24 unsigned bits during submission.
        // In W-buffer mode this is the depth, rounded down to the same
        // multiple used by the polygon's 16-bit W representation.
        if (poly->WBuffer && wsize <= 24)
        {
            if (wsize <= 16)
            {
                for (int i = 0; i < nverts; ++i)
                {
                    const u32 w = poly->Vertices[i]->Position[3];
                    poly->FinalW[i] = w << (16 - wsize);
                    poly->FinalZ[i] = w;
                }
            }
            else
            {
                const u32 shift = wsize - 16;
                for (int i = 0; i < nverts; ++i)
                {
                    const u32 w = u32(poly->Vertices[i]->Position[3]) >> shift;
                    poly->FinalW[i] = w;
                    poly->FinalZ[i] = w << shift;
                }
            }
            return;
        }
    }


    for (int i = 0; i < nverts; i++)
    {
        Vertex* vtx = poly->Vertices[i];
        if constexpr (fixed)
        {
            // 20-bit W is normalized by four bits. Keep signed division
            // here so that negative depth rounds toward zero, too.
            poly->FinalW[i] = 1 << 15;
            const s32 depth = vtx->Position[2] / 32 + 0x3fff;
            poly->FinalZ[i] = poly->WBuffer ? (1 << 19) :
                (depth > 0x7fff ? 0xffffff : std::max(0, depth) << 9);
            continue;
        }
        s32 w, wshifted;

        // W is normalized, such that all the polygon's W values fit within 16 bits
        // the viewport transform for X/Y/Z uses the original W values, but
        // when W-buffering is used, the normalized W is used
        // W normalization is applied to separate polygons, even within strips

        if (wsize < 16)
        {
            w = vtx->Position[3] << (16 - wsize);
            wshifted = w >> (16 - wsize);
        }
        else
        {
            w = vtx->Position[3] >> (wsize - 16);
            wshifted = w << (wsize - 16);
        }

        s32 z;
        if (poly->WBuffer)
            z = wshifted;
        else if (vtx->Position[3])
            z = (NDS4MiSTerGXDivideZ(
                    vtx->Position[2],
                    static_cast<u32>(vtx->Position[3])) + 0x3FFF) * 0x200;
        else
            z = 0x7FFE00;

        // checkme (Z<0 shouldn't be possible, but Z>0xFFFFFF is possible)
        if (z < 0) z = 0;
        else if (z > 0xFFFFFF) z = 0xFFFFFF;

        poly->FinalZ[i] = z;
        poly->FinalW[i] = w;
    }
}

void GPU3D::EnableDeferredModelOutput(bool mixedQuads) noexcept
{
    // Other profiles may inspect derived fields during command execution.
    DeferModelOutput = ExternalCommandReplay && DenseModelGeometry &&
        !HighResolutionCoordinatesEnabled && !CompareSubmittedPolygons &&
        !FixedWProjection && (!UseLightingResultReuse || mixedQuads) && !UseHorizontalFirstQuads &&
        !UseColoredQuads && !UseRowDepthRectangles;
}

void GPU3D::CompleteModelTail(Polygon* bank, u32 count, u32 tail) noexcept
{
    for (u32 i = count - tail; i < count; ++i)
        FinishModelPolygon<false, true>(&bank[i], bank[i].NumVertices);
}

template<bool fixed>
void GPU3D::SubmitPolygonImpl() noexcept
{
    Vertex clippedvertices[10];
    Vertex* reusedvertices[2];
    int clipstart = 0;
    int lastpolyverts = 0;

    int nverts = PolygonMode & 0x1 ? 4:3;
    int prev, next;

    // submitting a polygon starts the polygon pipeline
    // noting that for now we are only reserving one vertex slot
    // further slots only get reserved if the polygon makes it through culling/clipping
    PolygonPipeline = 8;
    VertexSlotCounter = 1;
    VertexSlotsFree = 0b11110;

    // Strips may reuse transformed vertices from the preceding polygon.
    if (UseFixedWClipReject && PolygonMode < 2 && OutsideFixedWViewport(nverts))
    {
        LastStripPolygon = nullptr;
        return;
    }

    // culling
    // TODO: work out how it works on the real thing
    // the normalization part is a wild guess

    Vertex *v0, *v1, *v2, *v3;
    s64 normalX, normalY, normalZ;
    s64 dot;

    v0 = &TempVertexBuffer[0];
    v1 = &TempVertexBuffer[1];
    v2 = &TempVertexBuffer[2];
    v3 = &TempVertexBuffer[3];

    if constexpr (fixed)
    {
        // The other two components vanish. Right shifts for normalization
        // cannot change the sign of this sole component. W is positive.
        dot = ((s64)(v0->Position[0]-v1->Position[0]) * (v2->Position[1]-v1->Position[1]))
            - ((s64)(v0->Position[1]-v1->Position[1]) * (v2->Position[0]-v1->Position[0]));
    }
    else
    {
        normalX = ((s64)(v0->Position[1]-v1->Position[1]) * (v2->Position[3]-v1->Position[3]))
            - ((s64)(v0->Position[3]-v1->Position[3]) * (v2->Position[1]-v1->Position[1]));
        normalY = ((s64)(v0->Position[3]-v1->Position[3]) * (v2->Position[0]-v1->Position[0]))
            - ((s64)(v0->Position[0]-v1->Position[0]) * (v2->Position[3]-v1->Position[3]));
        normalZ = ((s64)(v0->Position[0]-v1->Position[0]) * (v2->Position[1]-v1->Position[1]))
            - ((s64)(v0->Position[1]-v1->Position[1]) * (v2->Position[0]-v1->Position[0]));

#if NDS4MISTER_CULL_NORMAL_CLZ
        const u32 normalShift = NDS4MiSTerGXNormalShift(normalX, normalY, normalZ);
        normalX >>= normalShift;
        normalY >>= normalShift;
        normalZ >>= normalShift;
#else
        while ((((normalX>>31) ^ (normalX>>63)) != 0) ||
               (((normalY>>31) ^ (normalY>>63)) != 0) ||
               (((normalZ>>31) ^ (normalZ>>63)) != 0))
        {
            normalX >>= 4;
            normalY >>= 4;
            normalZ >>= 4;
        }
#endif

        // The common shift above fits each component in a signed word.
        // Keep a 64-bit accumulator, allowing ARM to use SMULL and SMLAL.
        dot = ((s64)v1->Position[0] * s32(normalX)) +
              ((s64)v1->Position[1] * s32(normalY)) +
              ((s64)v1->Position[3] * s32(normalZ));
    }

    bool facingview = (dot <= 0);

    if (dot < 0)
    {
        if (!(CurPolygonAttr & (1<<7)))
        {
            LastStripPolygon = NULL;
            return;
        }
    }
    else if (dot > 0)
    {
        if (!(CurPolygonAttr & (1<<6)))
        {
            LastStripPolygon = NULL;
            return;
        }
    }

    // for strips, check whether we can attach to the previous polygon
    // this requires two original vertices shared with the previous polygon, and that
    // the two polygons be of the same type

    if (PolygonMode >= 2 && LastStripPolygon)
    {
        int id0, id1;
        if (PolygonMode == 2)
        {
            if (NumConsecutivePolygons & 1)
            {
                id0 = 2;
                id1 = 1;
            }
            else
            {
                id0 = 0;
                id1 = 2;
            }

            lastpolyverts = 3;
        }
        else
        {
            id0 = 3;
            id1 = 2;

            lastpolyverts = 4;
        }

        if (LastStripPolygon->NumVertices == lastpolyverts &&
            !LastStripPolygon->Vertices[id0]->Clipped &&
            !LastStripPolygon->Vertices[id1]->Clipped)
        {
            reusedvertices[0] = LastStripPolygon->Vertices[id0];
            reusedvertices[1] = LastStripPolygon->Vertices[id1];

            clippedvertices[0] = *reusedvertices[0];
            clippedvertices[1] = *reusedvertices[1];

            clipstart = 2;
        }
    }

    if (DenseModelGeometry && !HighResolutionCoordinatesEnabled)
    {
        // New model vertices only need position, color, texture coordinates
        // and the clip flag. Projection and polygon assembly supply all
        // output fields later. Keep full copies of the shared strip prefix.
        for (int i = clipstart; i < nverts; ++i)
        {
            auto& v = clippedvertices[i];
            constexpr auto inputBytes = offsetof(Vertex, FinalPosition);
            memcpy(&v, &TempVertexBuffer[i], inputBytes);
            memset(reinterpret_cast<u8*>(&v) + inputBytes, 0, sizeof(v) - inputBytes);
        }
    }
    else
    {
        for (int i = clipstart; i < nverts; ++i)
            clippedvertices[i] = TempVertexBuffer[i];
    }

    // detect lines, for the OpenGL renderer

    int polytype = 0;
    if (nverts == 3)
    {
        if (ClipCoordsEqual(&clippedvertices[0], &clippedvertices[1]) ||
            ClipCoordsEqual(&clippedvertices[0], &clippedvertices[2]) ||
            ClipCoordsEqual(&clippedvertices[1], &clippedvertices[2]))
        {
            polytype = 1;
        }
    }
    else if (nverts == 4)
    {
        // TODO
    }

    // clipping

    nverts = ClipPolygon<true>(*this, clippedvertices, nverts, clipstart);
    if (nverts == 0)
    {
        LastStripPolygon = NULL;
        return;
    }

    // reject the polygon if it's not going to fit in polygon/vertex RAM

    if (NumPolygons >= 2048 || NumVertices+nverts > 6144)
    {
        LastStripPolygon = NULL;
        DispCnt |= (1<<13);
        return;
    }

    // Zero-dot rejection reads projected coordinates, unless bit 13
    // disables the test or a 24-bit W cannot exceed the current limit.
    const bool projectAtDisplay = !fixed && DeferModelOutput &&
        Viewport[0] == 0 && Viewport[3] == 0 &&
        Viewport[4] == 256 && Viewport[5] == 192 &&
        ((CurPolygonAttr & (1u<<13)) || ZeroDotWLimit >= 0xffffff);
    if (!projectAtDisplay)
    {
        // A strip may cross viewport and zero-dot register writes. Recover
        // its original two positions on local copies before testing it.
        if (!fixed && DeferModelOutput)
            for (int i = 0; i < clipstart; ++i)
                if (clippedvertices[i].FinalPosition[0] < 0)
                    ProjectModelVertex(clippedvertices[i]);
        // compute screen coordinates

        for (int i = clipstart; i < nverts; i++)
        {
            Vertex* vtx = &clippedvertices[i];

            if constexpr (fixed)
            {
                // W exceeds 16 bits. Truncate the two numerators before the
                // viewport multiply, just as in the DS divider below.
                constexpr u32 w = 1u << 19;
                const u32 x = (w + u32(vtx->Position[0])) >> 1;
                const u32 y = (w - u32(vtx->Position[1])) >> 1;
                vtx->FinalPosition[0] = (((x * Viewport[4]) >> 19) + Viewport[0]) & 0x1ff;
                vtx->FinalPosition[1] = (((y * Viewport[5]) >> 19) + Viewport[3]) & 0xff;
                vtx->HiresPosition[0] = vtx->FinalPosition[0] << 4;
                vtx->HiresPosition[1] = vtx->FinalPosition[1] << 4;
                continue;
            }

            // W is truncated to 24 bits at this point
            // if this W is zero, the polygon isn't rendered
            vtx->Position[3] &= 0x00FFFFFF;

            // viewport transform
            // note: the DS performs these divisions using a 32-bit divider
            // thus, if W is greater than 0xFFFF, some precision is sacrificed
            // to make the numbers fit into the divider
            u32 posX, posY;
            u32 w = vtx->Position[3];
            if (w == 0)
            {
                posX = 0;
                posY = 0;
            }
            else
            {
                posX = vtx->Position[0] + w;
                posY = -vtx->Position[1] + w;
                u32 den = w;

                if (w > 0xFFFF)
                {
                    posX >>= 1;
                    posY >>= 1;
                    den  >>= 1;
                }

                den <<= 1;
    #if defined(__arm__)
                const auto viewportQuotients =
                    NDS4MiSTerGXDivideViewportPair(
                        posX * Viewport[4], posY * Viewport[5], den);
                posX = viewportQuotients.X + Viewport[0];
                posY = viewportQuotients.Y + Viewport[3];
    #else
                // Desktop targets have hardware integer division; keep upstream's
                // shorter native path there. The paired reciprocal is specifically
                // for Cortex-A9, where both operations call a software divider.
                posX = ((posX * Viewport[4]) / den) + Viewport[0];
                posY = ((posY * Viewport[5]) / den) + Viewport[3];
    #endif
            }

            vtx->FinalPosition[0] = posX & 0x1FF;
            vtx->FinalPosition[1] = posY & 0xFF;

            // High-resolution coordinates are consumed only by the OpenGL and
            // compute renderers. Native software rendering uses FinalPosition;
            // avoid two 64-bit divisions per vertex when its owner has selected
            // that fixed path. Keep a deterministic native-resolution fallback
            // rather than retaining stale vertex data.
            if (HighResolutionCoordinatesEnabled && w != 0)
            {
                posX = ((((s64)(vtx->Position[0] + w) * Viewport[4]) << 4) / (((s64)w) << 1)) + (Viewport[0] << 4);
                posY = ((((s64)(-vtx->Position[1] + w) * Viewport[5]) << 4) / (((s64)w) << 1)) + (Viewport[3] << 4);

                vtx->HiresPosition[0] = posX & 0x1FFF;
                vtx->HiresPosition[1] = posY & 0xFFF;
            }
            else if (!HighResolutionCoordinatesEnabled)
            {
                vtx->HiresPosition[0] = vtx->FinalPosition[0] << 4;
                vtx->HiresPosition[1] = vtx->FinalPosition[1] << 4;
            }
        }

        // zero-dot W check:
        // * if the polygon's vertices all have the same screen coordinates, it is considered to be zero-dot
        // * if all the vertices have a W greater than the threshold defined in register 0x04000610,
        //   the polygon is rejected, unless bit13 in the polygon attributes is set

        if (!(CurPolygonAttr & (1<<13)))
        {
            bool zerodot = true;
            bool allbehind = true;

            for (int i = 0; i < nverts; i++)
            {
                Vertex* vtx = &clippedvertices[i];

                if (vtx->FinalPosition[0] != clippedvertices[0].FinalPosition[0] ||
                    vtx->FinalPosition[1] != clippedvertices[0].FinalPosition[1])
                {
                    zerodot = false;
                    break;
                }

                if (vtx->Position[3] <= ZeroDotWLimit)
                {
                    allbehind = false;
                    break;
                }
            }

            if (zerodot && allbehind)
            {
                LastStripPolygon = NULL;
                return;
            }
        }
    }

    // build the actual polygon

    if (nverts == 4)
    {
        PolygonPipeline = 35;
        VertexSlotCounter = 1;
        if (PolygonMode & 0x2) VertexSlotsFree = 0b11100;
        else                   VertexSlotsFree = 0b11110;
    }
    else
    {
        PolygonPipeline = 26;
        VertexSlotCounter = 1;
        if (PolygonMode & 0x2) VertexSlotsFree = 0b1000;
        else                   VertexSlotsFree = 0b1110;
    }

    Polygon* poly = &CurPolygonRAM[NumPolygons++];
    poly->NumVertices = 0;

    poly->Attr = CurPolygonAttr;
    poly->TexParam = TexParam;
    poly->TexPalette = TexPalette;

    poly->Degenerate = false;
    poly->Type = 0;

    poly->FacingView = facingview;

    u32 texfmt = (TexParam >> 26) & 0x7;
    u32 polyalpha = (CurPolygonAttr >> 16) & 0x1F;
    poly->Translucent = (texfmt == 1 || texfmt == 6) || (polyalpha > 0 && polyalpha < 31);

    poly->IsShadowMask = ((CurPolygonAttr & 0x3F000030) == 0x00000030);
    poly->IsShadow = ((CurPolygonAttr & 0x30) == 0x30) && !poly->IsShadowMask;

    if (!poly->Translucent) NumOpaquePolygons++;

    poly->Type = polytype;

    if (LastStripPolygon && clipstart > 0)
    {
        if (nverts == lastpolyverts)
        {
            poly->Vertices[0] = reusedvertices[0];
            poly->Vertices[1] = reusedvertices[1];
        }
        else
        {
            Vertex v0 = *reusedvertices[0];
            Vertex v1 = *reusedvertices[1];

            CurVertexRAM[NumVertices] = v0;
            poly->Vertices[0] = &CurVertexRAM[NumVertices];
            CurVertexRAM[NumVertices+1] = v1;
            poly->Vertices[1] = &CurVertexRAM[NumVertices+1];
            NumVertices += 2;
        }

        poly->NumVertices += 2;
    }

    if (projectAtDisplay)
    {
        // A clipped vertex only supplies input fields. Initialize all
        // delayed attributes in the destination, including invisible slots
        // that a subsequent save may still serialize in the inactive bank.
        for (int i = clipstart; i < nverts; ++i)
        {
            auto& v = CurVertexRAM[NumVertices++];
            constexpr auto prefix = offsetof(Vertex, FinalPosition);
            memcpy(&v, &clippedvertices[i], prefix);
            v.Position[3] &= 0x00ffffff;
            v.FinalPosition[0] = -1;
            v.FinalPosition[1] = 0;
            v.HiresPosition[0] = v.HiresPosition[1] = 0;
            v.FinalColor[0] = v.FinalColor[1] = v.FinalColor[2] = 0;
            poly->Vertices[i] = &v;
        }
        poly->NumVertices = nverts;
    }
    else
    {
        for (int i = clipstart; i < nverts; i++)
        {
            Vertex* vtx = &CurVertexRAM[NumVertices];
            *vtx = clippedvertices[i];
            poly->Vertices[i] = vtx;

            NumVertices++;
            poly->NumVertices++;

            ExpandModelColor(*vtx);
        }
    }

    // W-buffering is a property of this submission. A later SWAP can
    // change the mode before the renderer reads the latched polygon list.
    poly->WBuffer = (FlushAttributes & 0x2);
    if (!fixed && DeferModelOutput)
        ++ModelTail;
    else
        FinishModelPolygon<fixed>(poly, nverts);

    if (PolygonMode >= 2)
        LastStripPolygon = poly;
    else
        LastStripPolygon = NULL;
}

// Equivalent to AddCycles for a short, fixed step. A newly
// submitted vertex always enters its final three cycles with seven
// outstanding. Preserve the polygon slot mask and all visible counters.
template<int clocks, bool submitted = false>
static inline void StepModelPipeline(GPU3D& g) noexcept
{
    g.CycleCount += clocks;
    if constexpr (submitted)
        g.VertexPipeline = 7 - clocks;
    else if (g.VertexPipeline > 0)
        g.VertexPipeline = g.VertexPipeline > clocks ? g.VertexPipeline - clocks : 0;
    if (g.PolygonPipeline <= 0) return;
    if (g.PolygonPipeline <= clocks)
    {
        g.PolygonPipeline = 0;
        g.VertexSlotCounter = 0;
        g.VertexSlotsFree = 1;
        return;
    }
    g.PolygonPipeline -= clocks;
    g.VertexSlotCounter += clocks;
    while (g.VertexSlotCounter > 9)
    {
        g.VertexSlotCounter -= 9;
        g.VertexSlotsFree >>= 1;
    }
}

void GPU3D::SubmitVertex() noexcept
{
#if NDS4MISTER_GEOMETRY_TIMERS
    GeometryProfile::Scope timer(GeometryTimers,GeometryStage::Vertex);
#endif
    if (ExternalGeometryDiscardActive)
    {
        // The frame is already obsolete, but the coordinate registers,
        // primitive assembly counters, and GX pipeline timing remain part of
        // the ordered command state. Track those inexpensive pieces without
        // constructing vertex/polygon RAM that no renderer will consume.
        const u32 previous = NumConsecutivePolygons;
        VertexNum++;
        VertexNumInPoly++;

        switch (PolygonMode)
        {
        case 0: // triangle
            if (VertexNumInPoly == 3)
            {
                VertexNumInPoly = 0;
                NumConsecutivePolygons++;
            }
            break;

        case 1: // quad
            if (VertexNumInPoly == 4)
            {
                VertexNumInPoly = 0;
                NumConsecutivePolygons++;
            }
            break;

        case 2: // triangle strip
            if (VertexNumInPoly == 3)
            {
                VertexNumInPoly = 2;
                NumConsecutivePolygons++;
            }
            break;

        case 3: // quad strip
            if (VertexNumInPoly == 4)
            {
                VertexNumInPoly = 2;
                NumConsecutivePolygons++;
            }
            break;
        }

        if (KartModelRendering && previous != NumConsecutivePolygons)
        {
            PolygonPipeline = 8;
            VertexSlotCounter = 1;
            VertexSlotsFree = 0b11110;
        }
        ExternalDiscardedVertices++;
        VertexPipeline = 7;
        AddCycles(3);
        return;
    }

    s32 vertex[4] = {CurVertex[0], CurVertex[1], CurVertex[2], 0x1000};
    Vertex* vertextrans = &TempVertexBuffer[VertexNumInPoly];

    UpdateClipMatrix();
    if (UseColoredQuads && vertex[2] == 0 && ClipMatrixIntegralXY)
        NDS4MiSTerGXTransformIntegralXY(vertex, ClipMatrix, vertextrans->Position);
    else if ((UseLightingResultReuse || UseHorizontalFirstQuads) && vertex[2] == 0 && ClipMatrixSeparatesXY)
    {
        // Match the general transform's arithmetic shift and low 32-bit result.
        const s64 x = static_cast<s64>(vertex[0]) * ClipMatrix[0];
        const s64 y = static_cast<s64>(vertex[1]) * ClipMatrix[5];
        vertextrans->Position[0] = static_cast<s32>((x >> 12) + ClipMatrix[12]);
        vertextrans->Position[1] = static_cast<s32>((y >> 12) + ClipMatrix[13]);
        vertextrans->Position[2] = ClipMatrix[14];
        vertextrans->Position[3] = ClipMatrix[15];
    }
    else
    {
        NDS4MiSTerGXTransformPoint3(vertex, ClipMatrix, vertextrans->Position);
    }

    // this probably shouldn't be.
    // the way color is handled during clipping needs investigation. TODO
    vertextrans->Color[0] = (VertexColor[0] << 12) + 0xFFF;
    vertextrans->Color[1] = (VertexColor[1] << 12) + 0xFFF;
    vertextrans->Color[2] = (VertexColor[2] << 12) + 0xFFF;

    if ((TexParam >> 30) == 3)
    {
        vertextrans->TexCoords[0] = (((s64)vertex[0]*TexMatrix[0] + (s64)vertex[1]*TexMatrix[4] + (s64)vertex[2]*TexMatrix[8]) >> 24) + RawTexCoords[0];
        vertextrans->TexCoords[1] = (((s64)vertex[0]*TexMatrix[1] + (s64)vertex[1]*TexMatrix[5] + (s64)vertex[2]*TexMatrix[9]) >> 24) + RawTexCoords[1];
    }
    else
    {
        vertextrans->TexCoords[0] = TexCoords[0];
        vertextrans->TexCoords[1] = TexCoords[1];
    }

    vertextrans->Clipped = false;

    VertexNum++;
    VertexNumInPoly++;

    switch (PolygonMode)
    {
    case 0: // triangle
        if (VertexNumInPoly == 3)
        {
            VertexNumInPoly = 0;
            SubmitPolygon();
            NumConsecutivePolygons++;
        }
        break;

    case 1: // quad
        if (VertexNumInPoly == 4)
        {
            VertexNumInPoly = 0;
            if (!RowDepthRectanglesEnabled() || !TrySubmitOrthographicQuad<1 << 22>())
                SubmitPolygon();
            NumConsecutivePolygons++;
        }
        break;

    case 2: // triangle strip
        if (NumConsecutivePolygons & 1)
        {
            Vertex tmp = TempVertexBuffer[1];
            TempVertexBuffer[1] = TempVertexBuffer[0];
            TempVertexBuffer[0] = tmp;

            VertexNumInPoly = 2;
            SubmitPolygon();
            NumConsecutivePolygons++;

            TempVertexBuffer[1] = TempVertexBuffer[2];
        }
        else if (VertexNumInPoly == 3)
        {
            VertexNumInPoly = 2;
            SubmitPolygon();
            NumConsecutivePolygons++;

            TempVertexBuffer[0] = TempVertexBuffer[1];
            TempVertexBuffer[1] = TempVertexBuffer[2];
        }
        break;

    case 3: // quad strip
        if (VertexNumInPoly == 4)
        {
            Vertex tmp = TempVertexBuffer[3];
            TempVertexBuffer[3] = TempVertexBuffer[2];
            TempVertexBuffer[2] = tmp;

            VertexNumInPoly = 2;
            SubmitPolygon();
            NumConsecutivePolygons++;

            TempVertexBuffer[0] = TempVertexBuffer[3];
            TempVertexBuffer[1] = TempVertexBuffer[2];
        }
        break;
    }

    if (DenseModelGeometry)
        StepModelPipeline<3, true>(*this);
    else
    {
        VertexPipeline = 7;
        AddCycles(3);
    }
}

// Preserve the qualified Beta12 arithmetic as the path for other games.
#if defined(__arm__) && defined(__GNUC__)
__attribute__((aligned(16)))
#endif
void GPU3D::CalculateLightingUncached() noexcept
{
#if NDS4MISTER_GEOMETRY_TIMERS
    GeometryProfile::Scope timer(GeometryTimers,GeometryStage::Lighting);
#endif
    if ((TexParam >> 30) == 2)
    {
        TexCoords[0] = RawTexCoords[0] + (((s64)Normal[0]*TexMatrix[0] + (s64)Normal[1]*TexMatrix[4] + (s64)Normal[2]*TexMatrix[8]) >> 21);
        TexCoords[1] = RawTexCoords[1] + (((s64)Normal[0]*TexMatrix[1] + (s64)Normal[1]*TexMatrix[5] + (s64)Normal[2]*TexMatrix[9]) >> 21);
    }

    s32 normaltrans[3]; // should be 1 bit sign 10 bits frac
    normaltrans[0] = ((Normal[0]*VecMatrix[0] + Normal[1]*VecMatrix[4] + Normal[2]*VecMatrix[8]) << 9) >> 21;
    normaltrans[1] = ((Normal[0]*VecMatrix[1] + Normal[1]*VecMatrix[5] + Normal[2]*VecMatrix[9]) << 9) >> 21;
    normaltrans[2] = ((Normal[0]*VecMatrix[2] + Normal[1]*VecMatrix[6] + Normal[2]*VecMatrix[10]) << 9) >> 21;

    s32 c = 0;
    u32 vtxbuff[3] =
    {
        (u32)MatEmission[0] << 14,
        (u32)MatEmission[1] << 14,
        (u32)MatEmission[2] << 14
    };
    // Only visit enabled lights, retaining the original ascending order and
    // every per-light truncation. c still supplies the same pipeline cost.
    const bool hasSpecular = (MatSpecular[0] | MatSpecular[1] | MatSpecular[2]) != 0;
    u32 enabledLights = CurPolygonAttr & 0xF;
    while (enabledLights)
    {
        const int i = __builtin_ctz(enabledLights);
        enabledLights &= enabledLights - 1;

        // (credit to azusa for working out most of the details of the diff. algorithm, and essentially the entire spec. algorithm)
        
        // calculate dot product
        // bottom 9 bits are discarded after multiplying and before adding
        s32 dot = ((LightDirection[i][0]*normaltrans[0]) >> 9) +
                  ((LightDirection[i][1]*normaltrans[1]) >> 9) +
                  ((LightDirection[i][2]*normaltrans[2]) >> 9);

        s32 shinelevel;
        if (dot > 0) 
        {
            // -- diffuse lighting --
            
            // convert dot to signed 11 bit int
            // then we truncate the result of the multiplications to an unsigned 20 bits before adding to the vtx color
            s32 diffdot = (dot << 21) >> 21;
            vtxbuff[0] += (MatDiffuse[0] * LightColor[i][0] * diffdot) & 0xFFFFF;
            vtxbuff[1] += (MatDiffuse[1] * LightColor[i][1] * diffdot) & 0xFFFFF;
            vtxbuff[2] += (MatDiffuse[2] * LightColor[i][2] * diffdot) & 0xFFFFF;

        }

        // With zero specular color the shininess table and reciprocal
        // cannot affect the result. Each enabled light still takes a cycle.
        if (!hasSpecular)
        {
            for (int channel = 0; channel < 3; ++channel)
                vtxbuff[channel] += (MatAmbient[channel] << 9) * LightColor[i][channel];
            ++c;
            continue;
        }

        if (dot > 0)
        {
            // -- specular lighting --
        
            // reuse the dot product from diffuse lighting
            dot += normaltrans[2];

            // convert to s11, then square it, and truncate to 10 bits
            dot = (dot << 21) >> 21;
            dot = ((dot * dot) >> 10) & 0x3FF;

            // multiply dot and reciprocal, the subtract '1'
            shinelevel = ((dot * SpecRecip[i]) >> 8) - (1<<9);

            if (shinelevel < 0) shinelevel = 0;
            else
            {
                // sign extend to convert to signed 14 bit integer
                shinelevel = (shinelevel << 18) >> 18;
                if (shinelevel < 0) shinelevel = 0; // for some reason there seems to be a redundant check for <0?
                else if (shinelevel > 0x1FF) shinelevel = 0x1FF;
            }
        }
        else shinelevel = 0;

        // convert shinelevel to use for lookup in the shininess table if enabled.
        if (UseShininessTable)
        {
            shinelevel >>= 2;
            shinelevel = ShininessTable[shinelevel];
            shinelevel <<= 1;
        }

        // Note: ambient seems to be a plain bitshift
        vtxbuff[0] += ((MatSpecular[0] * shinelevel) + (MatAmbient[0] << 9)) * LightColor[i][0];
        vtxbuff[1] += ((MatSpecular[1] * shinelevel) + (MatAmbient[1] << 9)) * LightColor[i][1];
        vtxbuff[2] += ((MatSpecular[2] * shinelevel) + (MatAmbient[2] << 9)) * LightColor[i][2];

        c++;
    }

    VertexColor[0] = (vtxbuff[0] >> 14 > 31) ? 31 : (vtxbuff[0] >> 14);
    VertexColor[1] = (vtxbuff[1] >> 14 > 31) ? 31 : (vtxbuff[1] >> 14);
    VertexColor[2] = (vtxbuff[2] >> 14 > 31) ? 31 : (vtxbuff[2] >> 14);

    if (c < 1) c = 1;
    NormalPipeline = 7;
    AddCycles(c);
}


void GPU3D::CalculateLighting() noexcept
{
    CalculateLighting((u32(Normal[0]) & 1023) |
        ((u32(Normal[1]) & 1023) << 10) | ((u32(Normal[2]) & 1023) << 20));
}

void GPU3D::CalculateLighting(u32 normalKey) noexcept
{
#if NDS4MISTER_GEOMETRY_TIMERS
    GeometryProfile::Scope timer(GeometryTimers,GeometryStage::Lighting);
#endif
    if ((TexParam >> 30) == 2)
    {
        TexCoords[0] = RawTexCoords[0] + (((s64)Normal[0]*TexMatrix[0] + (s64)Normal[1]*TexMatrix[4] + (s64)Normal[2]*TexMatrix[8]) >> 21);
        TexCoords[1] = RawTexCoords[1] + (((s64)Normal[0]*TexMatrix[1] + (s64)Normal[1]*TexMatrix[5] + (s64)Normal[2]*TexMatrix[9]) >> 21);
    }

    // Texture-mode2 above is per-command work even when the lighting RGB
    // repeats. The FIFO caller already supplies the packed normal operand.
    normalKey &= 0x3FFFFFFF;
    const u32 lightMask = CurPolygonAttr & 15;
    if (LightingCacheMask != lightMask)
    {
        LightingCacheValid = 0;
        LightingCacheMask = lightMask;
    }
    const u32 slot = (normalKey * 0x9E3779B1u) >> 28;
    const u32 slotBit = 1u << slot;
    auto& cached = LightingCache[slot];
    if ((LightingCacheValid & slotBit) && cached.NormalKey == normalKey)
    {
        const u32 result = cached.ColorAndCycles;
        VertexColor[0] = result & 31;
        VertexColor[1] = (result >> 5) & 31;
        VertexColor[2] = (result >> 10) & 31;
        NormalPipeline = 7;
        AddCycles(result >> 24);
        return;
    }

    s32 normaltrans[3]; // should be 1 bit sign 10 bits frac
    normaltrans[0] = ((Normal[0]*VecMatrix[0] + Normal[1]*VecMatrix[4] + Normal[2]*VecMatrix[8]) << 9) >> 21;
    normaltrans[1] = ((Normal[0]*VecMatrix[1] + Normal[1]*VecMatrix[5] + Normal[2]*VecMatrix[9]) << 9) >> 21;
    normaltrans[2] = ((Normal[0]*VecMatrix[2] + Normal[1]*VecMatrix[6] + Normal[2]*VecMatrix[10]) << 9) >> 21;

    s32 c = 0;
    u32 vtxbuff[3] =
    {
        (u32)MatEmission[0] << 14,
        (u32)MatEmission[1] << 14,
        (u32)MatEmission[2] << 14
    };
    // Only visit enabled lights, retaining the original ascending order and
    // every per-light truncation. c still supplies the same pipeline cost.
    u32 enabledLights = CurPolygonAttr & 0xF;
    while (enabledLights)
    {
        const int i = __builtin_ctz(enabledLights);
        enabledLights &= enabledLights - 1;

        // (credit to azusa for working out most of the details of the diff. algorithm, and essentially the entire spec. algorithm)
        
        // calculate dot product
        // bottom 9 bits are discarded after multiplying and before adding
        s32 dot = ((LightDirection[i][0]*normaltrans[0]) >> 9) +
                  ((LightDirection[i][1]*normaltrans[1]) >> 9) +
                  ((LightDirection[i][2]*normaltrans[2]) >> 9);

        s32 shinelevel;
        if (dot > 0) 
        {
            // -- diffuse lighting --
            
            // convert dot to signed 11 bit int
            // then we truncate the result of the multiplications to an unsigned 20 bits before adding to the vtx color
            s32 diffdot = (dot << 21) >> 21;
            vtxbuff[0] += (MatDiffuse[0] * LightColor[i][0] * diffdot) & 0xFFFFF;
            vtxbuff[1] += (MatDiffuse[1] * LightColor[i][1] * diffdot) & 0xFFFFF;
            vtxbuff[2] += (MatDiffuse[2] * LightColor[i][2] * diffdot) & 0xFFFFF;

            // -- specular lighting --
        
            // reuse the dot product from diffuse lighting
            dot += normaltrans[2];

            // convert to s11, then square it, and truncate to 10 bits
            dot = (dot << 21) >> 21;
            dot = ((dot * dot) >> 10) & 0x3FF;

            // multiply dot and reciprocal, the subtract '1'
            shinelevel = ((dot * SpecRecip[i]) >> 8) - (1<<9);

            if (shinelevel < 0) shinelevel = 0;
            else
            {
                // sign extend to convert to signed 14 bit integer
                shinelevel = (shinelevel << 18) >> 18;
                if (shinelevel < 0) shinelevel = 0; // for some reason there seems to be a redundant check for <0?
                else if (shinelevel > 0x1FF) shinelevel = 0x1FF;
            }
        }
        else shinelevel = 0;

        // convert shinelevel to use for lookup in the shininess table if enabled.
        if (UseShininessTable)
        {
            shinelevel >>= 2;
            shinelevel = ShininessTable[shinelevel];
            shinelevel <<= 1;
        }

        // Note: ambient seems to be a plain bitshift
        vtxbuff[0] += ((MatSpecular[0] * shinelevel) + (MatAmbient[0] << 9)) * LightColor[i][0];
        vtxbuff[1] += ((MatSpecular[1] * shinelevel) + (MatAmbient[1] << 9)) * LightColor[i][1];
        vtxbuff[2] += ((MatSpecular[2] * shinelevel) + (MatAmbient[2] << 9)) * LightColor[i][2];

        c++;
    }

    VertexColor[0] = (vtxbuff[0] >> 14 > 31) ? 31 : (vtxbuff[0] >> 14);
    VertexColor[1] = (vtxbuff[1] >> 14 > 31) ? 31 : (vtxbuff[1] >> 14);
    VertexColor[2] = (vtxbuff[2] >> 14 > 31) ? 31 : (vtxbuff[2] >> 14);

    if (c < 1) c = 1;
    cached.NormalKey = normalKey;
    cached.ColorAndCycles = u32(VertexColor[0]) | (u32(VertexColor[1]) << 5) |
        (u32(VertexColor[2]) << 10) | (u32(c) << 24);
    LightingCacheValid |= slotBit;
    NormalPipeline = 7;
    AddCycles(c);
}


void GPU3D::BoxTest(const u32* params) noexcept
{
    AddCycles(254);
    UpdateClipMatrix();
    const auto compute = [&] { return BoxTestVisible(params); };
    const bool visible = CompareSubmittedPolygons
        ? box_history_.result(ClipMatrix, params, (CurPolygonAttr & (1u << 12)) != 0, compute)
        : compute();
    GXStat = (GXStat & ~2u) | (visible ? 2u : 0u);
}

bool GPU3D::BoxTestVisible(const u32* params) noexcept
{
    Vertex cube[8];
    Vertex face[10];
    int res;


    s16 x0 = (s16)(params[0] & 0xFFFF);
    s16 y0 = ((s32)params[0]) >> 16;
    s16 z0 = (s16)(params[1] & 0xFFFF);
    s16 x1 = ((s32)params[1]) >> 16;
    s16 y1 = (s16)(params[2] & 0xFFFF);
    s16 z1 = ((s32)params[2]) >> 16;

    x1 += x0;
    y1 += y0;
    z1 += z0;

    cube[0].Position[0] = x0; cube[0].Position[1] = y0; cube[0].Position[2] = z0;
    cube[1].Position[0] = x1; cube[1].Position[1] = y0; cube[1].Position[2] = z0;
    cube[2].Position[0] = x1; cube[2].Position[1] = y1; cube[2].Position[2] = z0;
    cube[3].Position[0] = x0; cube[3].Position[1] = y1; cube[3].Position[2] = z0;
    cube[4].Position[0] = x0; cube[4].Position[1] = y1; cube[4].Position[2] = z1;
    cube[5].Position[0] = x0; cube[5].Position[1] = y0; cube[5].Position[2] = z1;
    cube[6].Position[0] = x1; cube[6].Position[1] = y0; cube[6].Position[2] = z1;
    cube[7].Position[0] = x1; cube[7].Position[1] = y1; cube[7].Position[2] = z1;

    for (int i = 0; i < 8; i++)
    {
        s32 x = cube[i].Position[0];
        s32 y = cube[i].Position[1];
        s32 z = cube[i].Position[2];

        cube[i].Position[0] = ((s64)x*ClipMatrix[0] + (s64)y*ClipMatrix[4] + (s64)z*ClipMatrix[8] + (s64)0x1000*ClipMatrix[12]) >> 12;
        cube[i].Position[1] = ((s64)x*ClipMatrix[1] + (s64)y*ClipMatrix[5] + (s64)z*ClipMatrix[9] + (s64)0x1000*ClipMatrix[13]) >> 12;
        cube[i].Position[2] = ((s64)x*ClipMatrix[2] + (s64)y*ClipMatrix[6] + (s64)z*ClipMatrix[10] + (s64)0x1000*ClipMatrix[14]) >> 12;
        cube[i].Position[3] = ((s64)x*ClipMatrix[3] + (s64)y*ClipMatrix[7] + (s64)z*ClipMatrix[11] + (s64)0x1000*ClipMatrix[15]) >> 12;
    }

    // front face (-Z)
    face[0] = cube[0]; face[1] = cube[1]; face[2] = cube[2]; face[3] = cube[3];
    res = ClipPolygon<false>(*this, face, 4, 0);
    if (res > 0)
    {
        return true;
    }

    // back face (+Z)
    face[0] = cube[4]; face[1] = cube[5]; face[2] = cube[6]; face[3] = cube[7];
    res = ClipPolygon<false>(*this, face, 4, 0);
    if (res > 0)
    {
        return true;
    }

    // left face (-X)
    face[0] = cube[0]; face[1] = cube[3]; face[2] = cube[4]; face[3] = cube[5];
    res = ClipPolygon<false>(*this, face, 4, 0);
    if (res > 0)
    {
        return true;
    }

    // right face (+X)
    face[0] = cube[1]; face[1] = cube[2]; face[2] = cube[7]; face[3] = cube[6];
    res = ClipPolygon<false>(*this, face, 4, 0);
    if (res > 0)
    {
        return true;
    }

    // bottom face (-Y)
    face[0] = cube[0]; face[1] = cube[1]; face[2] = cube[6]; face[3] = cube[5];
    res = ClipPolygon<false>(*this, face, 4, 0);
    if (res > 0)
    {
        return true;
    }

    // top face (+Y)
    face[0] = cube[2]; face[1] = cube[3]; face[2] = cube[4]; face[3] = cube[7];
    res = ClipPolygon<false>(*this, face, 4, 0);
    if (res > 0)
    {
        return true;
    }
    return false;
}

void GPU3D::PosTest() noexcept
{
    s64 vertex[4] = {(s64)CurVertex[0], (s64)CurVertex[1], (s64)CurVertex[2], 0x1000};

    UpdateClipMatrix();
    PosTestResult[0] = (vertex[0]*ClipMatrix[0] + vertex[1]*ClipMatrix[4] + vertex[2]*ClipMatrix[8] + vertex[3]*ClipMatrix[12]) >> 12;
    PosTestResult[1] = (vertex[0]*ClipMatrix[1] + vertex[1]*ClipMatrix[5] + vertex[2]*ClipMatrix[9] + vertex[3]*ClipMatrix[13]) >> 12;
    PosTestResult[2] = (vertex[0]*ClipMatrix[2] + vertex[1]*ClipMatrix[6] + vertex[2]*ClipMatrix[10] + vertex[3]*ClipMatrix[14]) >> 12;
    PosTestResult[3] = (vertex[0]*ClipMatrix[3] + vertex[1]*ClipMatrix[7] + vertex[2]*ClipMatrix[11] + vertex[3]*ClipMatrix[15]) >> 12;

    AddCycles(5);
}

void GPU3D::VecTest(u32 param) noexcept
{
    // TODO: maybe it overwrites the normal registers, too

    s16 normal[3];

    normal[0] = (s16)((param & 0x000003FF) << 6) >> 6;
    normal[1] = (s16)((param & 0x000FFC00) >> 4) >> 6;
    normal[2] = (s16)((param & 0x3FF00000) >> 14) >> 6;

    VecTestResult[0] = (normal[0]*VecMatrix[0] + normal[1]*VecMatrix[4] + normal[2]*VecMatrix[8]) >> 9;
    VecTestResult[1] = (normal[0]*VecMatrix[1] + normal[1]*VecMatrix[5] + normal[2]*VecMatrix[9]) >> 9;
    VecTestResult[2] = (normal[0]*VecMatrix[2] + normal[1]*VecMatrix[6] + normal[2]*VecMatrix[10]) >> 9;

    if (VecTestResult[0] & 0x1000) VecTestResult[0] |= 0xF000;
    if (VecTestResult[1] & 0x1000) VecTestResult[1] |= 0xF000;
    if (VecTestResult[2] & 0x1000) VecTestResult[2] |= 0xF000;

    AddCycles(4);
}



void GPU3D::CmdFIFOWrite(const CmdFIFOEntry& entry) noexcept
{
    if (CmdFIFO.IsEmpty() && !CmdPIPE.IsFull())
    {
        CmdPIPE.Write(entry);
    }
    else
    {
        if (CmdFIFO.IsFull())
        {
            // store it to the stall queue. stall the system.
            // worst case is if a STMxx opcode causes this, which is why our stall queue
            // has 64 entries. this is less complicated than trying to make STMxx stall-able.

            if (ExternalCommandReplay &&
                (CmdStallQueue.IsFull() || !ExternalOverflow.empty()))
            {
                if (ExternalOverflow.size() >= ExternalOverflowLimit)
                    GXCommandDrops++;
                else
                {
                    ExternalOverflow.push_back(entry);
                    if (ExternalOverflow.size() > ExternalOverflowPeak)
                        ExternalOverflowPeak = ExternalOverflow.size();
                }
                return;
            }
            if (CmdStallQueue.IsFull()) GXCommandDrops++;
            CmdStallQueue.Write(entry);
            NDS.GXFIFOStall();
            return;
        }

        CmdFIFO.Write(entry);
    }

    GXStat |= (1<<27);

    if (entry.Command == 0x11 || entry.Command == 0x12)
    {
        GXStat |= (1<<14); // push/pop matrix
        NumPushPopCommands++;
    }
    else if (entry.Command == 0x70 || entry.Command == 0x71 || entry.Command == 0x72)
    {
        GXStat |= (1<<0); // box/pos/vec test
        NumTestCommands++;
    }
}

GPU3D::CmdFIFOEntry GPU3D::CmdFIFORead() noexcept
{
    CmdFIFOEntry ret = CmdPIPE.Read();

    if (CmdPIPE.Level() <= 2)
    {
        if (!CmdFIFO.IsEmpty())
            CmdPIPE.Write(CmdFIFO.Read());
        if (!CmdFIFO.IsEmpty())
            CmdPIPE.Write(CmdFIFO.Read());

        // empty stall queue if needed
        // CmdFIFO should not be full at this point.
        if (!CmdStallQueue.IsEmpty())
        {
            // External overflow queues strictly behind the stall queue. Keep
            // the invariants "overflow non-empty => stall queue full" and
            // "stall queue non-empty => FIFO full", so a later direct write
            // can never overtake either older tail.
            for (;;)
            {
                while (!CmdStallQueue.IsEmpty() && !CmdFIFO.IsFull())
                {
                    CmdFIFOEntry entry = CmdStallQueue.Read();
                    CmdFIFOWrite(entry);
                }
                while (!ExternalOverflow.empty() && !CmdStallQueue.IsFull())
                {
                    CmdStallQueue.Write(ExternalOverflow.front());
                    ExternalOverflow.pop_front();
                }
                if (CmdFIFO.IsFull() || CmdStallQueue.IsEmpty()) break;
            }

            if (CmdStallQueue.IsEmpty())
                NDS.GXFIFOUnstall();
        }

        // Hybrid rendering replays an already-authoritative GX stream. Its
        // ARM9 and DMA controller remain on the FPGA, so walking four idle
        // melonDS DMA channels and rewriting an unobserved IRQ on every pipe
        // refill is pure duplicate work. Keep the normal emulator behavior
        // unchanged for every non-external caller.
        if (!ExternalCommandReplay)
        {
            CheckFIFODMA();
            CheckFIFOIRQ();
        }
    }

    return ret;
}

void GPU3D::ExternalBatchWrite(const CmdFIFOEntry& entry) noexcept
{
    if (CmdPIPE.IsEmpty())
    {
        if (ExternalBatchCount == ExternalBatch.size())
        {
            // A blocked SWAP can hold more than the old 512-entry bank plus
            // 16K stall queue. SM64 DS lost 1,177 commands entering Bob-omb
            // Battlefield, leaving a partial vertex parameter in the next
            // projection load and collapsing the whole scene to one line.
            // Reuse consumed space first; grow only when all entries are live.
            // No allocation or copy occurs on the ordinary append/pop path.
            if (ExternalBatchRead != 0)
            {
                const u32 pending = ExternalBatchCount - ExternalBatchRead;
                std::move(ExternalBatch.begin() + ExternalBatchRead,
                          ExternalBatch.begin() + ExternalBatchCount,
                          ExternalBatch.begin());
                ExternalBatchRead = 0;
                ExternalBatchCount = pending;
            }
            else
                ExternalBatch.resize(ExternalBatch.size() * 2);
        }
        ExternalBatch[ExternalBatchCount++] = entry;
    }
    else
    {
        // Preserve ordering if external mode was enabled with an existing
        // ordinary FIFO tail. Normal hybrid sessions start with empty FIFOs
        // and keep their entire normalized stream in the growable bank.
        CmdFIFOWrite(entry);
        return;
    }

    GXStat |= (1<<27);
    if (entry.Command == 0x11 || entry.Command == 0x12)
    {
        GXStat |= (1<<14);
        NumPushPopCommands++;
    }
    else if (entry.Command == 0x70 || entry.Command == 0x71 ||
             entry.Command == 0x72)
    {
        GXStat |= (1<<0);
        NumTestCommands++;
    }
}

GPU3D::CmdFIFOEntry GPU3D::ExternalBatchPop() noexcept
{
    CmdFIFOEntry entry = ExternalBatch[ExternalBatchRead++];
    if (ExternalBatchRead == ExternalBatchCount)
    {
        ExternalBatchRead = 0;
        ExternalBatchCount = 0;
    }
    return entry;
}

bool GPU3D::ExternalCommandsEmpty() const noexcept
{
    return ExternalBatchRead == ExternalBatchCount && CmdPIPE.IsEmpty();
}

static inline void TransformTextureCoordinatesMode1(const s16* raw, const s32* matrix, s16* out)
{
    // Only bits 12..27 survive the shift and s16 store. Unsigned operations
    // preserve the ARM scalar path's modulo-32 overflow without C++ signed UB.
    const u32 s = u32(raw[0]), t = u32(raw[1]);
    const u32 x = s*u32(matrix[0]) + t*u32(matrix[4]) + u32(matrix[8]) + u32(matrix[12]);
    const u32 y = s*u32(matrix[1]) + t*u32(matrix[5]) + u32(matrix[9]) + u32(matrix[13]);
#if defined(__BYTE_ORDER__) && __BYTE_ORDER__ == __ORDER_LITTLE_ENDIAN__
    // One alias-safe paired store; no cached matrix state to invalidate.
    const u32 xy = ((x >> 12) & 0xffffu) | ((y << 4) & 0xffff0000u);
    memcpy(out, &xy, sizeof(xy));
#else
    out[0] = s16(x >> 12);
    out[1] = s16(y >> 12);
#endif
}

inline bool GPU3D::ExecuteExternalVertex(u8 c, u32 param) noexcept
{
    switch (c)
    {
    case 0x20: // vertex color
        VertexPipelineCmdDelayed6();
        {
            const u32 color = param;
            VertexColor[0] = color & 0x1F;
            VertexColor[1] = (color >> 5) & 0x1F;
            VertexColor[2] = (color >> 10) & 0x1F;
        }
        return true;

    case 0x21: // normal
        VertexPipelineCmdDelayed4();
        Normal[0] = (s16)((param & 0x000003FF) << 6) >> 6;
        Normal[1] = (s16)((param & 0x000FFC00) >> 4) >> 6;
        Normal[2] = (s16)((param & 0x3FF00000) >> 14) >> 6;
        if (UseLightingResultReuse) CalculateLighting(param);
        else CalculateLightingUncached();
        return true;

    case 0x22: // texcoord
        if (DenseModelGeometry && NormalPipeline == 0)
            StepModelPipeline<1>(*this);
        else
            VertexPipelineCmdDelayed4();
        RawTexCoords[0] = param & 0xFFFF;
        RawTexCoords[1] = param >> 16;
        if ((TexParam >> 30) == 1 && !TextureMatrixKnownIdentity)
        {
            if (UsePairedTextureCoordinates)
                TransformTextureCoordinatesMode1(RawTexCoords, TexMatrix, TexCoords);
            else
            {
                TexCoords[0] = (RawTexCoords[0]*TexMatrix[0] + RawTexCoords[1]*TexMatrix[4] + TexMatrix[8] + TexMatrix[12]) >> 12;
                TexCoords[1] = (RawTexCoords[0]*TexMatrix[1] + RawTexCoords[1]*TexMatrix[5] + TexMatrix[9] + TexMatrix[13]) >> 12;
            }
        }
        else
        {
            TexCoords[0] = RawTexCoords[0];
            TexCoords[1] = RawTexCoords[1];
        }
        return true;

    case 0x23: // 16-bit vertex, two normalized FIFO entries
        ExecParams[ExecParamCount++] = param;
        if (ExecParamCount == 1)
        {
            VertexPipelineSubmitCmd();
        }
        else
        {
            if (DenseModelGeometry)
                StepModelPipeline<1>(*this);
            else
                AddCycles(1);
            ExecParamCount = 0;
            CurVertex[0] = ExecParams[0] & 0xFFFF;
            CurVertex[1] = ExecParams[0] >> 16;
            CurVertex[2] = ExecParams[1] & 0xFFFF;
            SubmitVertex();
        }
        return true;

    case 0x24: // 10-bit vertex
        VertexPipelineSubmitCmd();
        CurVertex[0] = (param & 0x000003FF) << 6;
        CurVertex[1] = (param & 0x000FFC00) >> 4;
        CurVertex[2] = (param & 0x3FF00000) >> 14;
        SubmitVertex();
        return true;

    case 0x25: // vertex XY
        VertexPipelineSubmitCmd();
        CurVertex[0] = param & 0xFFFF;
        CurVertex[1] = param >> 16;
        SubmitVertex();
        return true;

    case 0x26: // vertex XZ
        VertexPipelineSubmitCmd();
        CurVertex[0] = param & 0xFFFF;
        CurVertex[2] = param >> 16;
        SubmitVertex();
        return true;

    case 0x27: // vertex YZ
        VertexPipelineSubmitCmd();
        CurVertex[1] = param & 0xFFFF;
        CurVertex[2] = param >> 16;
        SubmitVertex();
        return true;

    case 0x28: // 10-bit delta vertex
        VertexPipelineSubmitCmd();
        CurVertex[0] += (s16)((param & 0x000003FF) << 6) >> 6;
        CurVertex[1] += (s16)((param & 0x000FFC00) >> 4) >> 6;
        CurVertex[2] += (s16)((param & 0x3FF00000) >> 14) >> 6;
        SubmitVertex();
        return true;

    default:
        return false;
    }
}

void GPU3D::ExecuteCommand() noexcept
{
    CmdFIFOEntry entry = ExternalCommandReplay &&
            ExternalBatchRead != ExternalBatchCount ?
        ExternalBatchPop() : CmdFIFORead();

    //printf("FIFO: processing %02X %08X. Levels: FIFO=%d, PIPE=%d\n", entry.Command, entry.Param, CmdFIFO->Level(), CmdPIPE->Level());

    // each FIFO entry takes 1 cycle to be processed
    // commands (presumably) run when all the needed parameters have been read
    // which is where we add the remaining cycles if any

    // Offline replay tools consume this total, but the production hybrid
    // helper does not. Keep diagnostic builds unchanged while testing the
    // cost of the unconditional 64-bit update on its external command path.
#ifndef NDS4MISTER_DISABLE_GEOMETRY_WORK_COUNTERS
    NDS4MiSTerGXExecuted++;
#endif
    const u8 c = entry.Command;
#if NDS4MISTER_GEOMETRY_TIMERS
    GeometryProfile::Scope matrix_timer(GeometryTimers,GeometryStage::Matrix,c>=0x10 && c<=0x1c);
#endif

    // The H3B owner has already validated and normalized every external GX
    // command before it reaches this FIFO. Mario Kart's measured stream spends
    // 72.8% of its commands on texcoords and vertex submission. Execute those
    // one-parameter forms (plus the exact two-word VTX_16 state machine)
    // directly, avoiding the generic parameter-count lookup, validity tree,
    // and large switch dispatch while preserving the same pipeline helpers and
    // SubmitVertex implementation byte-for-byte.
    if (ExternalCommandReplay && ExecuteExternalVertex(c, entry.Param)) return;

    const bool valid =
        c == 0x00 ||
        (c >= 0x10 && c <= 0x1C) ||
        (c >= 0x20 && c <= 0x2B) ||
        (c >= 0x30 && c <= 0x34) ||
        (c >= 0x40 && c <= 0x41) ||
        c == 0x50 || c == 0x60 ||
        (c >= 0x70 && c <= 0x72);
    if (!valid) { NDS4MiSTerGXInvalidCmd++; NDS4MiSTerGXInvalidHist[c]++; }
    u32 paramsRequiredCount = CmdNumParams[entry.Command];
    if (paramsRequiredCount <= 1)
    {
        // fast path for command which only have a single parameter

        /*printf("[GXS:%08X] 0x%02X,  0x%08X", GXStat, entry.Command, entry.Param);*/

        switch (entry.Command)
        {
        case 0x10: // matrix mode
            VertexPipelineCmdDelayed4();
            MatrixMode = entry.Param & 0x3;
            break;

        case 0x11: // push matrix
            VertexPipelineCmdDelayed4();
            NumPushPopCommands--;
            if (MatrixMode == 0)
            {
                if (ProjMatrixStackPointer > 0) GXStat |= (1<<15);

                memcpy(ProjMatrixStack, ProjMatrix, 16*4);
                ProjMatrixStackPointer++;
                ProjMatrixStackPointer &= 0x1;
            }
            else if (MatrixMode == 3)
            {
                if (TexMatrixStackPointer > 0) GXStat |= (1<<15);

                memcpy(TexMatrixStack, TexMatrix, 16*4);
                TexMatrixStackPointer++;
                TexMatrixStackPointer &= 0x1;
            }
            else
            {
                if (PosMatrixStackPointer > 30) GXStat |= (1<<15);

                memcpy(PosMatrixStack[PosMatrixStackPointer & 0x1F], PosMatrix, 16*4);
                memcpy(VecMatrixStack[PosMatrixStackPointer & 0x1F], VecMatrix, 16*4);
                PosMatrixStackPointer++;
                PosMatrixStackPointer &= 0x3F;
            }
            AddCycles(16);
            break;

        case 0x12: // pop matrix
            VertexPipelineCmdDelayed4();
            NumPushPopCommands--;
            if (MatrixMode == 0)
            {
                if (ProjMatrixStackPointer == 0) GXStat |= (1<<15);

                ProjMatrixStackPointer--;
                ProjMatrixStackPointer &= 0x1;
                memcpy(ProjMatrix, ProjMatrixStack, 16*4);
                ClipMatrixDirty = true;
                AddCycles(35);
            }
            else if (MatrixMode == 3)
            {
                if (TexMatrixStackPointer == 0) GXStat |= (1<<15);

                TexMatrixStackPointer--;
                TexMatrixStackPointer &= 0x1;
                TextureMatrixKnownIdentity = false;
                memcpy(TexMatrix, TexMatrixStack, 16*4);
                AddCycles(17);
            }
            else
            {
                s32 offset = (s32)(entry.Param << 26) >> 26;
                PosMatrixStackPointer -= offset;
                PosMatrixStackPointer &= 0x3F;

                if (PosMatrixStackPointer > 30) GXStat |= (1<<15);

                memcpy(PosMatrix, PosMatrixStack[PosMatrixStackPointer & 0x1F], 16*4);
                LightingCacheValid = 0;
                memcpy(VecMatrix, VecMatrixStack[PosMatrixStackPointer & 0x1F], 16*4);
                ClipMatrixDirty = true;
                AddCycles(35);
            }
            break;

        case 0x13: // store matrix
            VertexPipelineCmdDelayed4();
            if (MatrixMode == 0)
            {
                memcpy(ProjMatrixStack, ProjMatrix, 16*4);
            }
            else if (MatrixMode == 3)
            {
                memcpy(TexMatrixStack, TexMatrix, 16*4);
            }
            else
            {
                u32 addr = entry.Param & 0x1F;
                if (addr > 30) GXStat |= (1<<15);

                memcpy(PosMatrixStack[addr], PosMatrix, 16*4);
                memcpy(VecMatrixStack[addr], VecMatrix, 16*4);
            }
            AddCycles(16);
            break;

        case 0x14: // restore matrix
            VertexPipelineCmdDelayed4();
            if (MatrixMode == 0)
            {
                memcpy(ProjMatrix, ProjMatrixStack, 16*4);
                ClipMatrixDirty = true;
                AddCycles(35);
            }
            else if (MatrixMode == 3)
            {
                TextureMatrixKnownIdentity = false;
                memcpy(TexMatrix, TexMatrixStack, 16*4);
                AddCycles(17);
            }
            else
            {
                u32 addr = entry.Param & 0x1F;
                if (addr > 30) GXStat |= (1<<15);

                // Restoring the current position matrix preserves the clip
                // product, including an outstanding projection change.
                if (ClipMatrixDirty || memcmp(PosMatrix, PosMatrixStack[addr], sizeof(PosMatrix)) != 0)
                {
                    memcpy(PosMatrix, PosMatrixStack[addr], sizeof(PosMatrix));
                    ClipMatrixDirty = true;
                }
                LightingCacheValid = 0;
                memcpy(VecMatrix, VecMatrixStack[addr], sizeof(VecMatrix));
                AddCycles(35);
            }
            break;

        case 0x15: // identity
            VertexPipelineCmdDelayed4();
            if (MatrixMode == 0)
            {
                MatrixLoadIdentity(ProjMatrix);
                ClipMatrixDirty = true;
                AddCycles(18);
            }
            else if (MatrixMode == 3)
            {
                MatrixLoadIdentity(TexMatrix);
                TextureMatrixKnownIdentity = UseLightingResultReuse;
            }
            else
            {
                MatrixLoadIdentity(PosMatrix);
                if (MatrixMode == 2)
                {
                    LightingCacheValid = 0;
                    MatrixLoadIdentity(VecMatrix);
                }
                ClipMatrixDirty = true;
                AddCycles(18);
            }
            break;

        case 0x20: // vertex color
            VertexPipelineCmdDelayed6();
            {
                u32 c = entry.Param;
                u32 r = c & 0x1F;
                u32 g = (c >> 5) & 0x1F;
                u32 b = (c >> 10) & 0x1F;
                VertexColor[0] = r;
                VertexColor[1] = g;
                VertexColor[2] = b;
            }
            break;

        case 0x21: // normal
            VertexPipelineCmdDelayed4();
            Normal[0] = (s16)((entry.Param & 0x000003FF) << 6) >> 6;
            Normal[1] = (s16)((entry.Param & 0x000FFC00) >> 4) >> 6;
            Normal[2] = (s16)((entry.Param & 0x3FF00000) >> 14) >> 6;
            if (UseLightingResultReuse) CalculateLighting(entry.Param);
            else CalculateLightingUncached();
            break;

        case 0x22: // texcoord
            VertexPipelineCmdDelayed4();
            RawTexCoords[0] = entry.Param & 0xFFFF;
            RawTexCoords[1] = entry.Param >> 16;
            if ((TexParam >> 30) == 1)
            {
                if (UsePairedTextureCoordinates)
                    TransformTextureCoordinatesMode1(RawTexCoords, TexMatrix, TexCoords);
                else
                {
                    TexCoords[0] = (RawTexCoords[0]*TexMatrix[0] + RawTexCoords[1]*TexMatrix[4] + TexMatrix[8] + TexMatrix[12]) >> 12;
                    TexCoords[1] = (RawTexCoords[0]*TexMatrix[1] + RawTexCoords[1]*TexMatrix[5] + TexMatrix[9] + TexMatrix[13]) >> 12;
                }
            }
            else
            {
                TexCoords[0] = RawTexCoords[0];
                TexCoords[1] = RawTexCoords[1];
            }
            break;

        case 0x24: // 10-bit vertex
            VertexPipelineSubmitCmd();
            CurVertex[0] = (entry.Param & 0x000003FF) << 6;
            CurVertex[1] = (entry.Param & 0x000FFC00) >> 4;
            CurVertex[2] = (entry.Param & 0x3FF00000) >> 14;
            SubmitVertex();
            break;

        case 0x25: // vertex XY
            VertexPipelineSubmitCmd();
            CurVertex[0] = entry.Param & 0xFFFF;
            CurVertex[1] = entry.Param >> 16;
            SubmitVertex();
            break;

        case 0x26: // vertex XZ
            VertexPipelineSubmitCmd();
            CurVertex[0] = entry.Param & 0xFFFF;
            CurVertex[2] = entry.Param >> 16;
            SubmitVertex();
            break;

        case 0x27: // vertex YZ
            VertexPipelineSubmitCmd();
            CurVertex[1] = entry.Param & 0xFFFF;
            CurVertex[2] = entry.Param >> 16;
            SubmitVertex();
            break;

        case 0x28: // 10-bit delta vertex
            VertexPipelineSubmitCmd();
            CurVertex[0] += (s16)((entry.Param & 0x000003FF) << 6) >> 6;
            CurVertex[1] += (s16)((entry.Param & 0x000FFC00) >> 4) >> 6;
            CurVertex[2] += (s16)((entry.Param & 0x3FF00000) >> 14) >> 6;
            SubmitVertex();
            break;

        case 0x29: // polygon attributes
            VertexPipelineCmdDelayed8();
            PolygonAttr = entry.Param;
            break;

        case 0x2A: // texture param
            VertexPipelineCmdDelayed8();
            TexParam = entry.Param;
            break;

        case 0x2B: // texture palette
            VertexPipelineCmdDelayed8();
            TexPalette = entry.Param & 0x1FFF;
            break;

        case 0x30: // diffuse/ambient material
            LightingCacheValid = 0;
            VertexPipelineCmdDelayed6();
            MatDiffuse[0] = entry.Param & 0x1F;
            MatDiffuse[1] = (entry.Param >> 5) & 0x1F;
            MatDiffuse[2] = (entry.Param >> 10) & 0x1F;
            MatAmbient[0] = (entry.Param >> 16) & 0x1F;
            MatAmbient[1] = (entry.Param >> 21) & 0x1F;
            MatAmbient[2] = (entry.Param >> 26) & 0x1F;
            if (entry.Param & 0x8000)
            {
                VertexColor[0] = MatDiffuse[0];
                VertexColor[1] = MatDiffuse[1];
                VertexColor[2] = MatDiffuse[2];
            }
            AddCycles(3);
            break;

        case 0x31: // specular/emission material
            LightingCacheValid = 0;
            VertexPipelineCmdDelayed6();
            MatSpecular[0] = entry.Param & 0x1F;
            MatSpecular[1] = (entry.Param >> 5) & 0x1F;
            MatSpecular[2] = (entry.Param >> 10) & 0x1F;
            MatEmission[0] = (entry.Param >> 16) & 0x1F;
            MatEmission[1] = (entry.Param >> 21) & 0x1F;
            MatEmission[2] = (entry.Param >> 26) & 0x1F;
            UseShininessTable = (entry.Param & 0x8000) != 0;
            AddCycles(3);
            break;

        case 0x32: // light direction
            LightingCacheValid = 0;
            StallPolygonPipeline(8 + 1,  2); // 0x32 can run 6 cycles after a vertex
            {
                u32 l = entry.Param >> 30;
                s16 dir[3];
                dir[0] = (s16)((entry.Param & 0x000003FF) << 6) >> 6;
                dir[1] = (s16)((entry.Param & 0x000FFC00) >> 4) >> 6;
                dir[2] = (s16)((entry.Param & 0x3FF00000) >> 14) >> 6;
                // the order of operations here is very specific: discard bottom 12 bits -> negate -> then sign extend to convert to 11 bit signed int
                // except for when used to calculate the specular reciprocal; then it's: sign extend -> discard lsb -> negate.
                LightDirection[l][0] = (-((dir[0]*VecMatrix[0] + dir[1]*VecMatrix[4] + dir[2]*VecMatrix[8] ) >> 12) << 21) >> 21;
                LightDirection[l][1] = (-((dir[0]*VecMatrix[1] + dir[1]*VecMatrix[5] + dir[2]*VecMatrix[9] ) >> 12) << 21) >> 21;
                LightDirection[l][2] = (-((dir[0]*VecMatrix[2] + dir[1]*VecMatrix[6] + dir[2]*VecMatrix[10]) >> 12) << 21) >> 21;
                s32 den =              -(((dir[0]*VecMatrix[2] + dir[1]*VecMatrix[6] + dir[2]*VecMatrix[10]) << 9) >> 21) + (1<<9);

                if (den == 0) SpecRecip[l] = 0;
                else SpecRecip[l] = (1<<18) / den;
            }
            AddCycles(5);
            break;

        case 0x33: // light color
            LightingCacheValid = 0;
            VertexPipelineCmdDelayed8();
            {
                u32 l = entry.Param >> 30;
                LightColor[l][0] = entry.Param & 0x1F;
                LightColor[l][1] = (entry.Param >> 5) & 0x1F;
                LightColor[l][2] = (entry.Param >> 10) & 0x1F;
            }
            AddCycles(1);
            break;

        case 0x40: // begin polygons
            StallPolygonPipeline(1, 0);
            // TODO: check if there was a polygon being defined but incomplete
            // such cases seem to freeze the GPU
            PolygonMode = entry.Param & 0x3;
            VertexNum = 0;
            VertexNumInPoly = 0;
            NumConsecutivePolygons = 0;
            LastStripPolygon = NULL;
            CurPolygonAttr = PolygonAttr;
            // Only discard complete primitive lists that begin while the
            // external owner has marked this frame obsolete. This avoids
            // touching a legal primitive that happened to span the boundary
            // at which catch-up was requested.
            ExternalGeometryDiscardActive =
                ExternalGeometryDiscardRequested;
            if (ExternalGeometryDiscardActive)
                ExternalGeometryDiscardTainted = true;
            break;

        case 0x41: // end polygons
            VertexPipelineCmdDelayed8();
            // TODO: research this?
            // it doesn't seem to have any effect whatsoever, but
            // its timing characteristics are different from those of other
            // no-op commands
            ExternalGeometryDiscardActive = false;
            break;

        case 0x50: // flush
            VertexPipelineCmdDelayed4();
            ExternalGeometryDiscardActive = false;
            ExternalGeometryDiscardTainted = false;
            FlushRequest = 1;
            FlushAttributes = entry.Param & 0x3;
            CycleCount = 325;
            // probably safe to just reset all pipelines
            // but needs checked
            VertexPipeline = 0;
            NormalPipeline = 0;
            PolygonPipeline = 0;
            VertexSlotCounter = 0;
            VertexSlotsFree = 1;
            break;

        case 0x60: // viewport x1,y1,x2,y2
            VertexPipelineCmdDelayed8();
            // note: viewport Y coordinates are upside-down
            Viewport[0] = entry.Param & 0xFF;                             // x0
            Viewport[1] = (191 - ((entry.Param >> 8) & 0xFF)) & 0xFF;     // y0
            Viewport[2] = (entry.Param >> 16) & 0xFF;                     // x1
            Viewport[3] = (191 - (entry.Param >> 24)) & 0xFF;             // y1
            Viewport[4] = (Viewport[2] - Viewport[0] + 1) & 0x1FF;          // width
            Viewport[5] = (Viewport[1] - Viewport[3] + 1) & 0xFF;           // height
            break;

        case 0x72: // vec test
            VertexPipelineCmdDelayed6();
            NumTestCommands--;
            VecTest(entry.Param);
            break;

        default:
            VertexPipelineCmdDelayed4();
            //printf("!! UNKNOWN GX COMMAND %02X %08X\n", entry.Command, entry.Param);
            break;
        }
    }
    else
    {
        ExecParams[ExecParamCount] = entry.Param;
        ExecParamCount++;

        if (ExecParamCount == 1)
        {
            // delay the first command entry as needed
            switch (entry.Command)
            {
            // commands that stall the polygon pipeline
            case 0x23: VertexPipelineSubmitCmd(); break;
            case 0x34:
            case 0x71:
                VertexPipelineCmdDelayed8();
                break;
            case 0x70: StallPolygonPipeline(10 + 1, 0); break;
            default: VertexPipelineCmdDelayed4(); break;
            }
        }
        else
        {
            AddCycles(1);

            if (ExecParamCount >= paramsRequiredCount)
            {
                /*printf("[GXS:%08X] 0x%02X,  ", GXStat, entry.Command);
                for (int k = 0; k < ExecParamCount; k++) printf("0x%08X, ", ExecParams[k]);
                printf("\n");*/

                ExecParamCount = 0;

                switch (entry.Command)
                {
                case 0x16: // load 4x4
                    if (MatrixMode == 0)
                    {
                        MatrixLoad4x4(ProjMatrix, (s32*)ExecParams);
                        ClipMatrixDirty = true;
                        AddCycles(18);
                    }
                    else if (MatrixMode == 3)
                    {
                        TextureMatrixKnownIdentity = false;
                        MatrixLoad4x4(TexMatrix, (s32*)ExecParams);
                        AddCycles(10);
                    }
                    else
                    {
                        MatrixLoad4x4(PosMatrix, (s32*)ExecParams);
                        if (MatrixMode == 2)
                        {
                            LightingCacheValid = 0;
                            MatrixLoad4x4(VecMatrix, (s32*)ExecParams);
                        }
                        ClipMatrixDirty = true;
                        AddCycles(18);
                    }
                    break;

                case 0x17: // load 4x3
                    if (MatrixMode == 0)
                    {
                        MatrixLoad4x3(ProjMatrix, (s32*)ExecParams);
                        ClipMatrixDirty = true;
                        AddCycles(18);
                    }
                    else if (MatrixMode == 3)
                    {
                        TextureMatrixKnownIdentity = false;
                        MatrixLoad4x3(TexMatrix, (s32*)ExecParams);
                        AddCycles(7);
                    }
                    else
                    {
                        MatrixLoad4x3(PosMatrix, (s32*)ExecParams);
                        if (MatrixMode == 2)
                        {
                            LightingCacheValid = 0;
                            MatrixLoad4x3(VecMatrix, (s32*)ExecParams);
                        }
                        ClipMatrixDirty = true;
                        AddCycles(18);
                    }
                    break;

                case 0x18: // mult 4x4
                    if (MatrixMode == 0)
                    {
                        MatrixMult4x4(ProjMatrix, (s32*)ExecParams);
                        ClipMatrixDirty = true;
                        AddCycles(35 - 16);
                    }
                    else if (MatrixMode == 3)
                    {
                        TextureMatrixKnownIdentity = false;
                        MatrixMult4x4(TexMatrix, (s32*)ExecParams);
                        AddCycles(33 - 16);
                    }
                    else
                    {
                        MatrixMult4x4(PosMatrix, (s32*)ExecParams);
                        if (MatrixMode == 2)
                        {
                            LightingCacheValid = 0;
                            MatrixMult4x4(VecMatrix, (s32*)ExecParams);
                            AddCycles(35 + 30 - 16);
                        }
                        else AddCycles(35 - 16);
                        ClipMatrixDirty = true;
                    }
                    break;

                case 0x19: // mult 4x3
                    if (MatrixMode == 0)
                    {
                        MatrixMult4x3(ProjMatrix, (s32*)ExecParams);
                        ClipMatrixDirty = true;
                        AddCycles(35 - 12);
                    }
                    else if (MatrixMode == 3)
                    {
                        TextureMatrixKnownIdentity = false;
                        MatrixMult4x3(TexMatrix, (s32*)ExecParams);
                        AddCycles(33 - 12);
                    }
                    else
                    {
                        if (MatrixMode == 2 && MaterialVectorEnabled && ExecParams[0] == 0x4e485233u)
                            ResolveMapHand(true, (s32*)ExecParams, PosMatrixStack[3]);
                        MatrixMult4x3(PosMatrix, (s32*)ExecParams);
                        if (MatrixMode == 2)
                        {
                            LightingCacheValid = 0;
                            MatrixMult4x3(VecMatrix, (s32*)ExecParams);
                            AddCycles(35 + 30 - 12);
                        }
                        else AddCycles(35 - 12);
                        ClipMatrixDirty = true;
                    }
                    break;

                case 0x1A: // mult 3x3
                    if (MatrixMode == 0)
                    {
                        MatrixMult3x3(ProjMatrix, (s32*)ExecParams);
                        ClipMatrixDirty = true;
                        AddCycles(35 - 9);
                    }
                    else if (MatrixMode == 3)
                    {
                        TextureMatrixKnownIdentity = false;
                        s32 rows[9];
                        if (ResolveMaterialVector(MaterialVectorEnabled, (s32*)ExecParams, VecMatrix, rows))
                        {
                            MatrixMult3x3(TexMatrix, rows);
                        }
                        else
                            MatrixMult3x3(TexMatrix, (s32*)ExecParams);
                        AddCycles(33 - 9);
                    }
                    else
                    {
                        MatrixMult3x3(PosMatrix, (s32*)ExecParams);
                        if (MatrixMode == 2)
                        {
                            LightingCacheValid = 0;
                            MatrixMult3x3(VecMatrix, (s32*)ExecParams);
                            AddCycles(35 + 30 - 9);
                        }
                        else AddCycles(35 - 9);
                        ClipMatrixDirty = true;
                    }
                    break;

                case 0x1B: // scale
                    if (MatrixMode == 0)
                    {
                        MatrixScale(ProjMatrix, (s32*)ExecParams);
                        ClipMatrixDirty = true;
                        AddCycles(35 - 3);
                    }
                    else if (MatrixMode == 3)
                    {
                        TextureMatrixKnownIdentity = false;
                        MatrixScale(TexMatrix, (s32*)ExecParams);
                        AddCycles(33 - 3);
                    }
                    else
                    {
                        MatrixScale(PosMatrix, (s32*)ExecParams);
                        ClipMatrixDirty = true;
                        AddCycles(35 - 3);
                    }
                    break;

                case 0x1C: // translate
                    if (MatrixMode == 0)
                    {
                        MatrixTranslate(ProjMatrix, (s32*)ExecParams);
                        ClipMatrixDirty = true;
                        AddCycles(35 - 3);
                    }
                    else if (MatrixMode == 3)
                    {
                        TextureMatrixKnownIdentity = false;
                        MatrixTranslate(TexMatrix, (s32*)ExecParams);
                        AddCycles(33 - 3);
                    }
                    else
                    {
                        MatrixTranslate(PosMatrix, (s32*)ExecParams);
                        if (MatrixMode == 2)
                        {
                            LightingCacheValid = 0;
                            MatrixTranslate(VecMatrix, (s32*)ExecParams);
                            AddCycles(35 + 30 - 3);
                        }
                        else AddCycles(35 - 3);
                        ClipMatrixDirty = true;
                    }
                    break;

                case 0x23: // full vertex
                    CurVertex[0] = ExecParams[0] & 0xFFFF;
                    CurVertex[1] = ExecParams[0] >> 16;
                    CurVertex[2] = ExecParams[1] & 0xFFFF;
                    SubmitVertex();
                    break;

                case 0x34: // shininess table
                    {
                        LightingCacheValid = 0;
                        for (int i = 0; i < 128; i += 4)
                        {
                            u32 val = ExecParams[i >> 2];
                            ShininessTable[i + 0] = val & 0xFF;
                            ShininessTable[i + 1] = (val >> 8) & 0xFF;
                            ShininessTable[i + 2] = (val >> 16) & 0xFF;
                            ShininessTable[i + 3] = val >> 24;
                        }
                    }
                    break;

                case 0x71: // pos test
                    NumTestCommands -= 2;
                    CurVertex[0] = ExecParams[0] & 0xFFFF;
                    CurVertex[1] = ExecParams[0] >> 16;
                    CurVertex[2] = ExecParams[1] & 0xFFFF;
                    PosTest();
                    break;

                case 0x70: // box test
                    NumTestCommands -= 3;
                    BoxTest(ExecParams);
                    break;

                default:
                    __builtin_unreachable();
                }
            }
        }
    }
}

s32 GPU3D::CyclesToRunFor() const noexcept
{
    if (CycleCount < 0) return 0;
    return CycleCount;
}

void GPU3D::FinishWork(s32 cycles) noexcept
{
    AddCycles(cycles);
    if (NormalPipeline)
        NormalPipeline -= std::min(NormalPipeline, cycles);

    CycleCount = 0;

    if (VertexPipeline || NormalPipeline || PolygonPipeline)
        return;

    GXStat &= ~(1<<27);
}

// A ready slot takes one clock. A pipeline finishing at its next
// slot takes 10 - counter clocks. Only merge the following one-clock
// word when the first cannot exhaust this Run's remaining time.
static inline bool StepModelPair(GPU3D& g) noexcept
{
    if (g.VertexSlotsFree & 1u)
    {
        if (g.CycleCount >= 0) return false;
        g.NormalPipeline = 0;
        StepModelPipeline<2>(g);
        return true;
    }
    if (g.CycleCount > -10 || u32(g.VertexSlotCounter) > 9u ||
        g.PolygonPipeline <= 0 || g.PolygonPipeline > 10 - g.VertexSlotCounter)
        return false;

    const s32 clocks = 11 - g.VertexSlotCounter;
    g.CycleCount += clocks;
    if (g.VertexPipeline > 0)
        g.VertexPipeline = g.VertexPipeline > clocks ? g.VertexPipeline - clocks : 0;
    g.NormalPipeline = 0;
    g.PolygonPipeline = 0;
    g.VertexSlotCounter = 0;
    g.VertexSlotsFree = 1;
    return true;
}

void GPU3D::Run() noexcept
{
    const auto commandsEmpty = [this]() noexcept {
        return ExternalCommandReplay ?
            ExternalCommandsEmpty() : CmdPIPE.IsEmpty();
    };
    if (!GeometryEnabled || FlushRequest ||
        (commandsEmpty() && !(GXStat & (1<<27))))
    {
        Timestamp = NDS.ARM9Timestamp >> NDS.ARM9ClockShift;
        return;
    }

    s32 cycles = (NDS.ARM9Timestamp >> NDS.ARM9ClockShift) - Timestamp;
    CycleCount -= cycles;
    Timestamp = NDS.ARM9Timestamp >> NDS.ARM9ClockShift;

    if (CycleCount <= 0)
    {
        while (CycleCount <= 0 && !commandsEmpty())
        {
            // Avoid loading both command counts and rewriting GXStat when
            // the matrix stack and test units already report idle.
            if (GXStat & ((1u << 14) | 1u))
            {
                if (NumPushPopCommands == 0) GXStat &= ~(1<<14);
                if (NumTestCommands == 0)    GXStat &= ~(1<<0);
            }

            // Vertex and attribute words do not change the GX stack,
            // test flags or swap state. Consume a contiguous run with a
            // local cursor, preserving every command's cycle boundary.
            if (DenseModelGeometry && ExternalCommandReplay &&
                ExternalBatchRead != ExternalBatchCount)
            {
                const auto* const data = ExternalBatch.data();
                const u32 end = ExternalBatchCount;
                u32 i = ExternalBatchRead;
                // This loop consumes only vertex commands 0x20..0x28.
                // A material, light or texture-mode write breaks the run,
                // so each new batch observes the updated state.
                const bool litPair = KartModelRendering && !UseLightingResultReuse &&
                    (CurPolygonAttr & 15) == 1 && ((TexParam >> 30) == 0 || ((TexParam >> 30) == 1 && TextureMatrixKnownIdentity)) &&
                    !(MatSpecular[0] | MatSpecular[1] | MatSpecular[2]);
                const auto neutral = [](const u8* rgb) {
                    return rgb[0] == rgb[1] && rgb[1] == rgb[2];
                };
                const bool neutralLight = litPair && neutral(MatDiffuse) && neutral(MatAmbient) &&
                    neutral(MatEmission) && neutral(LightColor[0]);
                while (i < end && CycleCount <= 0)
                {
                    if (litPair && data[i].Command == 0x22 &&
                        i+1 < end && data[i+1].Command == 0x21 &&
                        CycleCount < 0 && !NormalPipeline)
                    {
                        const u32 uv = data[i++].Param;
                        RawTexCoords[0] = TexCoords[0] = s16(uv);
                        RawTexCoords[1] = TexCoords[1] = s16(uv >> 16);
                        // One clock per issue and one for light zero. No
                        // intermediate observer can see these two words.
                        StepModelPipeline<3>(*this);
                        const u32 param = data[i++].Param;
                        Normal[0] = (s16)((param & 0x000003FF) << 6) >> 6;
                        Normal[1] = (s16)((param & 0x000FFC00) >> 4) >> 6;
                        Normal[2] = (s16)((param & 0x3FF00000) >> 14) >> 6;
                        s32 normaltrans[3]; // should be 1 bit sign 10 bits frac
                        normaltrans[0] = ((Normal[0]*VecMatrix[0] + Normal[1]*VecMatrix[4] + Normal[2]*VecMatrix[8]) << 9) >> 21;
                        normaltrans[1] = ((Normal[0]*VecMatrix[1] + Normal[1]*VecMatrix[5] + Normal[2]*VecMatrix[9]) << 9) >> 21;
                        normaltrans[2] = ((Normal[0]*VecMatrix[2] + Normal[1]*VecMatrix[6] + Normal[2]*VecMatrix[10]) << 9) >> 21;
                        const s32 dot = ((LightDirection[0][0]*normaltrans[0]) >> 9) +
                                        ((LightDirection[0][1]*normaltrans[1]) >> 9) +
                                        ((LightDirection[0][2]*normaltrans[2]) >> 9);
                        const u32 diffuse = dot > 0 ? u32(s32(u32(dot) << 21) >> 21) : 0;
                        if (neutralLight)
                        {
                            const u32 light = LightColor[0][0];
                            const u32 value = (u32(MatEmission[0]) << 14) +
                                ((MatDiffuse[0] * light * diffuse) & 0xfffffu) +
                                ((MatAmbient[0] * light) << 9);
                            VertexColor[0] = VertexColor[1] = VertexColor[2] = std::min(value >> 14, 31u);
                        }
                        else
                        for (int ch = 0; ch < 3; ++ch)
                        {
                            const u32 light = LightColor[0][ch];
                            const u32 value = (u32(MatEmission[ch]) << 14) + ((MatDiffuse[ch] * light * diffuse) & 0xfffffu)
                                            + ((MatAmbient[ch] * light) << 9);
                            VertexColor[ch] = std::min(value >> 14, 31u);
                        }
                        NormalPipeline = 7;
                        if (i == end || CycleCount > 0) break;
                    }
                    if (GroupModelAttributes)
                    {
                        // The usual TEXCOORD is immediately followed by a
                        // vertex. Consume its word here only if the next word
                        // can still execute. A pending normal or an exhausted
                        // clock budget stays on the ordinary dispatch path.
                        if (data[i].Command == 0x22 && i+1 < end &&
                            CycleCount < 0 && NormalPipeline == 0 &&
                            ((TexParam >> 30) != 1 || TextureMatrixKnownIdentity))
                        {
                            const u32 uv = data[i++].Param;
                            RawTexCoords[0] = TexCoords[0] = s16(uv);
                            RawTexCoords[1] = TexCoords[1] = s16(uv >> 16);
                            StepModelPipeline<1>(*this);
                        }
                        // COLOR often separates TEXCOORD from VTX_16. When
                        // all possible delays fit, keep the next word local
                        // and preserve the six-cycle color dependency.
                        if (data[i].Command == 0x20 && i+1 < end &&
                            CycleCount <= -3 && NormalPipeline == 0 && VertexPipeline <= 4)
                        {
                            if (VertexPipeline == 4) StepModelPipeline<3>(*this);
                            else if (VertexPipeline == 3) StepModelPipeline<2>(*this);
                            else StepModelPipeline<1>(*this);
                            const u32 color = data[i++].Param;
                            VertexColor[0] = color & 31;
                            VertexColor[1] = (color >> 5) & 31;
                            VertexColor[2] = (color >> 10) & 31;
                        }
                    }
                    if (data[i].Command == 0x23 && !ExecParamCount &&
                        end - i >= 2 && data[i+1].Command == 0x23)
                    {
                        // VTX_16 is the dominant two-word command. Keep the
                        // partial state if only the first word fits in time.
                        const auto xy = data[i++].Param;
                        ExecParams[0] = xy;
                        if (!StepModelPair(*this))
                        {
                            VertexPipelineSubmitCmd();
                            if (CycleCount > 0)
                            {
                                ExecParamCount = 1;
                                break;
                            }
                            StepModelPipeline<1>(*this);
                        }
                        const auto z = data[i++].Param;
                        ExecParams[1] = z;
                        CurVertex[0] = xy & 0xFFFF;
                        CurVertex[1] = xy >> 16;
                        CurVertex[2] = z & 0xFFFF;
                        SubmitVertex();
                    }
                    else
                    {
                        if (!ExecuteExternalVertex(data[i].Command, data[i].Param)) break;
                        ++i;
                    }
                }
                if (i != ExternalBatchRead)
                {
#ifndef NDS4MISTER_DISABLE_GEOMETRY_WORK_COUNTERS
                    NDS4MiSTerGXExecuted += i - ExternalBatchRead;
#endif
                    if (i == end)
                        ExternalBatchRead = ExternalBatchCount = 0;
                    else
                        ExternalBatchRead = i;
                    continue;
                }
            }
            ExecuteCommand();
        }
    }

    if (CycleCount <= 0 && commandsEmpty())
    {
        if (GXStat & (1<<27)) FinishWork(-CycleCount);
        else                  CycleCount = 0;

        if (NumPushPopCommands == 0) GXStat &= ~(1<<14);
        if (NumTestCommands == 0)    GXStat &= ~(1<<0);
    }
}


void GPU3D::CheckFIFOIRQ() noexcept
{
    bool irq = false;
    switch (GXStat >> 30)
    {
    case 1: irq = (CmdFIFO.Level() < 128); break;
    case 2: irq = CmdFIFO.IsEmpty(); break;
    }

    if (irq) NDS.SetIRQ(0, IRQ_GXFIFO);
    else     NDS.ClearIRQ(0, IRQ_GXFIFO);
}

void GPU3D::CheckFIFODMA() noexcept
{
    if (CmdFIFO.Level() < 128)
        NDS.CheckDMAs(0, 0x07);
}


// The high bit selects translucency and the next two bytes contain
// bottom and top Y. Keep input order for ties and for manual translucency.
// Keep the smaller map scratch space. A full geometry bank needs eleven
// index bits. The combined 17-bit sort key and index still fit in u32.
template<unsigned Bits>
static bool OrderMapPolygons(Polygon* bank, u32 count, u32 opaque,
                             bool manual, Polygon** out) noexcept
{
    if (count < 500 || count > (1u << Bits) || opaque > count) return false;
    u32 ids[1u << Bits], topOrder[1u << Bits];
    u16 top[256] = {}, bottom[512] = {};
    u32 n = 0, trans = opaque;
    for (u32 i = 0; i < count; ++i)
    {
        const auto& p = bank[i];
        const u32 key = p.SortKey;
        if ((key >> 16) != u32(p.Translucent)) return false;
        if (manual && p.Translucent)
        {
            if (trans >= count) return false;
            out[trans++] = bank+i;
            continue;
        }
        ids[n++] = (key << Bits) | i;
        ++top[key & 255];
        ++bottom[key >> 8];
    }
    if (manual && trans != count) return false;
    const auto starts = [](u16* counts, unsigned size) {
        unsigned sum = 0;
        for (unsigned j = 0; j < size; ++j)
        {
            const unsigned next = sum + counts[j];
            counts[j] = sum;
            sum = next;
        }
    };
    starts(top, 256);
    starts(bottom, manual ? 256 : 512);
    for (u32 j = 0; j < n; ++j)
    {
        const u32 v = ids[j];
        topOrder[top[(v >> Bits) & 255]++] = v;
    }
    for (u32 j = 0; j < n; ++j)
    {
        const u32 v = topOrder[j];
        out[bottom[v >> (Bits + 8)]++] = bank + (v & ((1u << Bits) - 1));
    }
    return true;
}

static bool TrySortOpaqueRuns(Polygon* polygons, unsigned count, unsigned opaque,
                              Polygon** output)
{
    struct Run
    {
        u32 key;
        u16 first;
        u16 end;
    };
    Run runs[128];
    unsigned numRuns = 0;
    unsigned translucent = opaque;
    for (unsigned i = 0; i < count;)
    {
        if (polygons[i].Translucent)
        {
            output[translucent++] = &polygons[i++];
            continue;
        }
        if (numRuns == std::size(runs)) return false;
        const unsigned first = i++;
        const u32 key = polygons[first].SortKey;
        while (i < count && !polygons[i].Translucent && polygons[i].SortKey == key)
            ++i;
        runs[numRuns++] = {key, static_cast<u16>(first), static_cast<u16>(i)};
    }

    // Tied runs are ordered by their original position, as DS polygon sorting requires.
    std::sort(runs, runs + numRuns, [](const Run& a, const Run& b) {
        return a.key != b.key ? a.key < b.key : a.first < b.first;
    });
    unsigned dest = 0;
    for (unsigned r = 0; r < numRuns; ++r)
        for (unsigned i = runs[r].first; i < runs[r].end; ++i)
            output[dest++] = &polygons[i];
    return true;
}

bool YSort(Polygon* a, Polygon* b)
{
    // polygon sorting rules:
    // * opaque polygons come first
    // * polygons with lower bottom Y come first
    // * upon equal bottom Y, polygons with lower top Y come first
    // * upon equal bottom AND top Y, original ordering is used
    // the SortKey is calculated as to implement these rules

    return a->SortKey < b->SortKey;
}

void GPU3D::OrderModelBank(Polygon* bank, u32 count, u32 opaque, u32 attributes) noexcept
{
    const bool sortedMap = ExternalCommandReplay && !HighResolutionCoordinatesEnabled &&
        ((FixedWProjection && (attributes & 2) &&
          OrderMapPolygons<10>(bank, count, opaque,
              attributes & 1, RenderPolygonRAM.data())) ||
         (DenseModelGeometry &&
          OrderMapPolygons<11>(bank, count, opaque,
              attributes & 1, RenderPolygonRAM.data())));
    const bool sortedOpaqueRuns = !sortedMap && UseLightingResultReuse && (attributes & 1) &&
        opaque >= 128 && TrySortOpaqueRuns(
            bank, count, opaque, RenderPolygonRAM.data());
    if (count && !sortedMap && !sortedOpaqueRuns)
    {
        // separate translucent polygons from opaque ones

        u32 io = 0, it = opaque;
        for (u32 i = 0; i < count; i++)
        {
            Polygon* poly = &bank[i];
            if (poly->Translucent)
                RenderPolygonRAM[it++] = poly;
            else
                RenderPolygonRAM[io++] = poly;
        }

        // apply Y-sorting

        std::stable_sort(RenderPolygonRAM.begin(),
            RenderPolygonRAM.begin() + ((attributes & 0x1) ? opaque : count),
            YSort);
    }
}

void GPU3D::PrepareModelOutput() noexcept
{
    if (!LatchedModelTail) return;
    Polygon* bank = &PolygonRAM[CurRAMBank ? 0 : 2048];
    CompleteModelTail(bank, RenderNumPolygons, LatchedModelTail);
    OrderModelBank(bank, RenderNumPolygons, LatchedOpaque, LatchedOrder);
    LatchedModelTail = 0;
}

void GPU3D::VBlank() noexcept
{
    if (GeometryEnabled)
    {
        if (RenderingEnabled)
        {
            bool sameGeometry = !FlushRequest;
            if (FlushRequest)
            {
                // VBlank still latches and swaps both banks. Preserve the sorted
                // pointers to the previous immutable bank only until this swap.
                std::array<Polygon*, 64> previous;
                const bool compare = CompareSubmittedPolygons && NumPolygons != 0 &&
                    NumPolygons <= previous.size() && NumPolygons == RenderNumPolygons;
                if (compare)
                    std::copy_n(RenderPolygonRAM.begin(), NumPolygons, previous.begin());
                // Always exchange banks and latch the count and draw state.
                // A newer swap may supersede an undrawn bank as a whole.
                LatchedModelTail = ModelTail;
                if (LatchedModelTail)
                {
                    LatchedOpaque = NumOpaquePolygons;
                    LatchedOrder = FlushAttributes;
                }
                else
                    OrderModelBank(CurPolygonRAM, NumPolygons, NumOpaquePolygons, FlushAttributes);

                RenderNumPolygons = NumPolygons;
                if (compare)
                {
                    const auto* oldBank = &PolygonRAM[CurRAMBank ? 0 : 2048];
                    sameGeometry = true;
                    for (unsigned i = 0; i < NumPolygons; ++i)
                    {
                        const auto* old = previous[i];
                        // An aliased bank cannot establish previous contents.
                        if (!old || old < oldBank || old >= oldBank + 2048 ||
                            !SameSubmittedPolygon(*old, *RenderPolygonRAM[i]))
                        {
                            sameGeometry = false;
                            break;
                        }
                    }
                }
            }
            {
                RenderFrameIdentical = sameGeometry && RenderDispCnt == DispCnt
                    && RenderAlphaRef == AlphaRef
                    && RenderClearAttr1 == ClearAttr1
                    && RenderClearAttr2 == ClearAttr2
                    && RenderFogColor == FogColor
                    && RenderFogOffset == FogOffset * 0x200
                    && memcmp(RenderEdgeTable, EdgeTable, 8*2) == 0
                    && memcmp(RenderFogDensityTable + 1, FogDensityTable, 32) == 0
                    && (memcmp(RenderToonTable, ToonTable, sizeof(RenderToonTable)) == 0 ||
                        [this]() noexcept {
                            // Retained Kart and NSMB lists may not sample toon colors.
                            // Both toon and highlight need polygon mode 2. Always
                            // latch the new table below for subsequent lists.
                            if ((!KartModelRendering && (!FixedWProjection || !NarrowOverlaySpans)) || FlushRequest ||
                                RenderNumPolygons > RenderPolygonRAM.size())
                                return false;
                            for (u32 i = 0; i < RenderNumPolygons; ++i)
                            {
                                const auto* p = RenderPolygonRAM[i];
                                if (!p || (p->Attr & 0x30u) == 0x20u)
                                    return false;
                            }
                            return true;
                        }());
            }

            if (!RenderFrameIdentical) ++RenderStateRevision;

            RenderDispCnt = DispCnt;
            RenderAlphaRef = AlphaRef;

            memcpy(RenderEdgeTable, EdgeTable, 8*2);
            memcpy(RenderToonTable, ToonTable, 32*2);

            RenderFogColor = FogColor;
            RenderFogOffset = FogOffset * 0x200;
            RenderFogShift = (RenderDispCnt >> 8) & 0xF;
            RenderFogDensityTable[0] = FogDensityTable[0];
            memcpy(&RenderFogDensityTable[1], FogDensityTable, 32);
            RenderFogDensityTable[33] = FogDensityTable[31];

            RenderClearAttr1 = ClearAttr1;
            RenderClearAttr2 = ClearAttr2;
        }

        if (NDS4MiSTer::Trace2DEnabled())
            NDS4MiSTer::EmitTrace3DFrame(NDS.NumFrames, NDS.ARM9Timestamp,
                NumVertices, NumPolygons, FlushAttributes);

        if (FlushRequest)
        {
            ModelTail = 0;
            CurRAMBank = CurRAMBank?0:1;
            CurVertexRAM = &VertexRAM[CurRAMBank ? 6144 : 0];
            CurPolygonRAM = &PolygonRAM[CurRAMBank ? 2048 : 0];

            NumVertices = 0;
            NumPolygons = 0;
            NumOpaquePolygons = 0;

            FlushRequest = 0;
        }
    }
}


void GPU3D::SetRenderXPos(u16 xpos, u16 mask) noexcept
{
    if (!RenderingEnabled) return;

    RenderXPos = (RenderXPos & ~mask) | (xpos & mask & 0x01FF);
}


void GPU3D::WriteToGXFIFO(u32 val) noexcept
{
    if (!NDS4MiSTerGXStreamSeq && !NDS4MiSTerGXStream) {
        if (const char* path = std::getenv("NDS4MISTER_GX_STREAM")) {
            NDS4MiSTerGXStream = std::fopen(path, "w");
            const char* lim = std::getenv("NDS4MISTER_GX_STREAM_LIMIT");
            NDS4MiSTerGXStreamLimit = lim ? std::strtoull(lim, nullptr, 0)
                                          : 200000;
        }
    }
    if (NDS4MiSTerGXStream &&
        NDS4MiSTerGXStreamSeq < NDS4MiSTerGXStreamLimit) {
        std::fprintf(NDS4MiSTerGXStream, "%08x\n", val);
        if ((NDS4MiSTerGXStreamSeq & 0x3ff) == 0)
            std::fflush(NDS4MiSTerGXStream);
    }
    NDS4MiSTerGXStreamSeq++;

    if (!NDS4MiSTerGXTraceDone) {
        auto* r = NDS4MiSTerGXTrace[NDS4MiSTerGXTraceIdx & 63];
        r[0] = val; r[1] = NumCommands; r[2] = CurCommand;
        r[3] = ParamCount; r[4] = TotalParams;
        NDS4MiSTerGXTraceIdx++;
    }
    if (NumCommands == 0)
    {
        NumCommands = 4;
        CurCommand = val;
        ParamCount = 0;
        TotalParams = CmdNumParams[CurCommand & 0xFF];

        if (TotalParams > 0) return;
    }
    else
        ParamCount++;

    for (;;)
    {
        if ((CurCommand & 0xFF) || (NumCommands == 4 && CurCommand == 0))
        {
            CmdFIFOEntry entry;
            entry.Command = CurCommand & 0xFF;
            entry.Param = val;
            // Catch the desync where it is CREATED. Checking at execute time is
            // useless: the 256-deep FIFO decouples enqueue from execute, so the
            // write ring has already scrolled past the culprit by then.
            if (!NDS4MiSTerGXTraceDone) {
                const u8 ec = entry.Command;
                const bool eok =
                    ec == 0x00 || (ec >= 0x10 && ec <= 0x1C) ||
                    (ec >= 0x20 && ec <= 0x2B) || (ec >= 0x30 && ec <= 0x34) ||
                    (ec >= 0x40 && ec <= 0x41) || ec == 0x50 || ec == 0x60 ||
                    (ec >= 0x70 && ec <= 0x72);
                if (!eok) {
                    NDS4MiSTerGXTraceDone = true;
                    Platform::Log(Platform::LogLevel::Error,
                        "NDS4MISTER_GXDESYNC enqueue cmd=%02x param=%08x cur=%08x numcmd=%u pc=%u tot=%u\n",
                        ec, val, CurCommand, NumCommands, ParamCount, TotalParams);
                    const u32 n = NDS4MiSTerGXTraceIdx < 64 ? NDS4MiSTerGXTraceIdx : 64;
                    const u32 start = NDS4MiSTerGXTraceIdx >= 64 ? NDS4MiSTerGXTraceIdx - 64 : 0;
                    for (u32 k = 0; k < n; ++k) {
                        const auto* r = NDS4MiSTerGXTrace[(start + k) & 63];
                        Platform::Log(Platform::LogLevel::Error,
                            "GXW[%u] val=%08x numcmd=%u cur=%08x pc=%u tot=%u\n",
                            k, r[0], r[1], r[2], r[3], r[4]);
                    }
                }
            }
            if (NDS4MiSTer::Trace2DEnabled())
                NDS4MiSTer::EmitTrace3DCommand(NDS.NumFrames, NDS.ARM9Timestamp,
                    entry.Command, entry.Param);
            CmdFIFOWrite(entry);
        }

        if (ParamCount >= TotalParams)
        {
            CurCommand >>= 8;
            NumCommands--;
            if (NumCommands == 0) break;

            ParamCount = 0;
            TotalParams = CmdNumParams[CurCommand & 0xFF];
        }
        if (ParamCount < TotalParams)
            break;
    }
}

void GPU3D::WriteExternalNormalizedCommand(u8 command, u32 val) noexcept
{
    if (!GeometryEnabled) return;
    CmdFIFOEntry entry;
    entry.Command = command;
    entry.Param = val;
    if (NDS4MiSTer::Trace2DEnabled())
        NDS4MiSTer::EmitTrace3DCommand(
            NDS.NumFrames, NDS.ARM9Timestamp, entry.Command, entry.Param);
    if (ExternalCommandReplay) ExternalBatchWrite(entry);
    else                       CmdFIFOWrite(entry);
}

bool GPU3D::CanQueueModelVertices() const noexcept
{
    return DenseModelGeometry && ExternalCommandReplay && GeometryEnabled &&
           CmdPIPE.IsEmpty() && !NDS4MiSTer::Trace2DEnabled();
}

void GPU3D::QueueShapeWords(const std::array<u32,2>* words, u32 count) noexcept
{
#if defined(__BYTE_ORDER__) && __BYTE_ORDER__ == __ORDER_LITTLE_ENDIAN__
    static_assert(sizeof(CmdFIFOEntry) == sizeof(*words) &&
                  offsetof(CmdFIFOEntry, Param) == 0 &&
                  offsetof(CmdFIFOEntry, Command) == sizeof(u32));
    if (CanQueueModelVertices() && count && count <= ExternalBatch.size() - ExternalBatchCount)
    {
        std::memcpy(ExternalBatch.data() + ExternalBatchCount, words, count * sizeof(*words));
        ExternalBatchCount += count;
        GXStat |= (1u << 27);
        return;
    }
#endif
    // Preserve tracing, disabled geometry, mixed FIFO tails and compaction.
    for (u32 i = 0; i < count; ++i)
        WriteExternalNormalizedCommand(u8(words[i][1]), words[i][0]);
}

void GPU3D::WriteExternalNormalizedCommandTriple(
    u32 packedCommands, u32 val0, u32 val1, u32 val2) noexcept
{
    if (!GeometryEnabled) return;
    CmdFIFOEntry entries[3];
    entries[0].Command = packedCommands & 0xFF;
    entries[0].Param = val0;
    entries[1].Command = (packedCommands >> 8) & 0xFF;
    entries[1].Param = val1;
    entries[2].Command = (packedCommands >> 16) & 0xFF;
    entries[2].Param = val2;
    if (NDS4MiSTer::Trace2DEnabled())
    {
        for (const auto& entry : entries)
            NDS4MiSTer::EmitTrace3DCommand(
                NDS.NumFrames, NDS.ARM9Timestamp,
                entry.Command, entry.Param);
    }
    // These three commands cannot affect GX stack/test counters. Keep
    // command order, trace emission, geometry-enable and FIFO-tail behavior.
    // Only amortize queue admission when all entries fit without compaction.
    // P020 extends the already-qualified Portrait admission path to retail
    // MKDS's existing paired-coordinate policy. This only batches queue
    // bookkeeping; command execution and every fallback remain unchanged.
    // Dense geometry uses the same validated triples and slot checks.
    if (ExternalCommandReplay && (UseSpriteRasterSpans || DenseModelGeometry
#if NDS4MISTER_MKDS_BATCH_TRIPLES
        || UsePairedTextureCoordinates
#endif
        ) &&
        (packedCommands & 0x00E0E0E0u) == 0x00202020u &&
        CmdPIPE.IsEmpty() && ExternalBatch.size() - ExternalBatchCount >= 3)
    {
        ExternalBatch[ExternalBatchCount] = entries[0];
        ExternalBatch[ExternalBatchCount + 1] = entries[1];
        ExternalBatch[ExternalBatchCount + 2] = entries[2];
        ExternalBatchCount += 3;
        GXStat |= (1 << 27);
        return;
    }
    if (ExternalCommandReplay)
    {
        ExternalBatchWrite(entries[0]);
        ExternalBatchWrite(entries[1]);
        ExternalBatchWrite(entries[2]);
    }
    else
    {
        CmdFIFOWrite(entries[0]);
        CmdFIFOWrite(entries[1]);
        CmdFIFOWrite(entries[2]);
    }
}

u8 GPU3D::Read8(u32 addr) noexcept
{
    switch (addr)
    {
    case 0x04000600:
        Run();
        return GXStat & 0xFF;
    case 0x04000601:
        {
            Run();
            return ((GXStat >> 8) & 0xFF) |
                   (PosMatrixStackPointer & 0x1F) |
                   ((ProjMatrixStackPointer & 0x1) << 5);
        }
    case 0x04000602:
        {
            Run();

            u32 fifolevel = CmdFIFO.Level();

            return fifolevel & 0xFF;
        }
    case 0x04000603:
        {
            Run();

            u32 fifolevel = CmdFIFO.Level();

            return ((GXStat >> 24) & 0xFF) |
                   (fifolevel >> 8) |
                   (fifolevel < 128 ? (1<<1) : 0) |
                   (fifolevel == 0  ? (1<<2) : 0);
        }
    }

    Log(LogLevel::Debug, "unknown GPU3D read8 %08X\n", addr);
    return 0;
}

u16 GPU3D::Read16(u32 addr) noexcept
{
    switch (addr)
    {
    case 0x04000060:
        return DispCnt;

    case 0x04000320:
        return 46; // TODO, eventually

    case 0x04000600:
        {
            Run();

            return (GXStat & 0xFFFF) |
                   ((PosMatrixStackPointer & 0x1F) << 8) |
                   ((ProjMatrixStackPointer & 0x1) << 13);
        }
    case 0x04000602:
        {
            Run();

            u32 fifolevel = CmdFIFO.Level();

            return (GXStat >> 16) |
                   fifolevel |
                   (fifolevel < 128 ? (1<<9) : 0) |
                   (fifolevel == 0  ? (1<<10) : 0);
        }

    case 0x04000604:
        return NumPolygons;
    case 0x04000606:
        return NumVertices;

    case 0x04000630: return VecTestResult[0];
    case 0x04000632: return VecTestResult[1];
    case 0x04000634: return VecTestResult[2];
    }

    Log(LogLevel::Debug, "unknown GPU3D read16 %08X\n", addr);
    return 0;
}

u32 GPU3D::Read32(u32 addr) noexcept
{
    switch (addr)
    {
    case 0x04000060:
        return DispCnt;

    case 0x04000320:
        return 46; // TODO, eventually

    case 0x04000600:
        {
            Run();

            u32 fifolevel = CmdFIFO.Level();

            return GXStat |
                   ((PosMatrixStackPointer & 0x1F) << 8) |
                   ((ProjMatrixStackPointer & 0x1) << 13) |
                   (fifolevel << 16) |
                   (fifolevel < 128 ? (1<<25) : 0) |
                   (fifolevel == 0  ? (1<<26) : 0);
        }

    case 0x04000604:
        return NumPolygons | (NumVertices << 16);

    case 0x04000620: return PosTestResult[0];
    case 0x04000624: return PosTestResult[1];
    case 0x04000628: return PosTestResult[2];
    case 0x0400062C: return PosTestResult[3];

    case 0x04000680: return VecMatrix[0];
    case 0x04000684: return VecMatrix[1];
    case 0x04000688: return VecMatrix[2];
    case 0x0400068C: return VecMatrix[4];
    case 0x04000690: return VecMatrix[5];
    case 0x04000694: return VecMatrix[6];
    case 0x04000698: return VecMatrix[8];
    case 0x0400069C: return VecMatrix[9];
    case 0x040006A0: return VecMatrix[10];
    }

    if (addr >= 0x04000640 && addr < 0x04000680)
    {
        UpdateClipMatrix();
        return ClipMatrix[(addr & 0x3C) >> 2];
    }

    //printf("unknown GPU3D read32 %08X\n", addr);
    return 0;
}

void GPU3D::Write8(u32 addr, u8 val) noexcept
{
    if (!RenderingEnabled && addr >= 0x04000320 && addr < 0x04000400) return;
    if (!GeometryEnabled  && addr >= 0x04000400 && addr < 0x04000700) return;
    if (NDS4MiSTer::Trace2DEnabled())
        NDS4MiSTer::EmitTrace3DRegister(NDS.NumFrames, NDS.ARM9Timestamp, addr, val, 1);

    switch (addr)
    {
    case 0x04000340:
        AlphaRefVal = val & 0x1F;
        AlphaRef = (DispCnt & (1<<2)) ? AlphaRefVal : 0;
        return;

    case 0x04000601:
        if (val & 0x80)
        {
            GXStat &= ~0x8000;
            ProjMatrixStackPointer = 0;
            //PosMatrixStackPointer = 0;
            TexMatrixStackPointer = 0; // CHECKME
        }
        return;
    case 0x04000603:
        val &= 0xC0;
        GXStat &= 0x3FFFFFFF;
        GXStat |= (val << 24);
        CheckFIFOIRQ();
        return;
    }

    if (addr >= 0x04000330 && addr < 0x04000340)
    {
        ((u8*)EdgeTable)[addr - 0x04000330] = val;
        return;
    }

    if (addr >= 0x04000360 && addr < 0x04000380)
    {
        FogDensityTable[addr - 0x04000360] = val & 0x7F;
        return;
    }

    if (addr >= 0x04000380 && addr < 0x040003C0)
    {
        ((u8*)ToonTable)[addr - 0x04000380] = val;
        return;
    }

    Log(LogLevel::Debug, "unknown GPU3D write8 %08X %02X\n", addr, val);
}

void GPU3D::Write16(u32 addr, u16 val) noexcept
{
    if (!RenderingEnabled && addr >= 0x04000320 && addr < 0x04000400) return;
    if (!GeometryEnabled  && addr >= 0x04000400 && addr < 0x04000700) return;
    if (NDS4MiSTer::Trace2DEnabled())
        NDS4MiSTer::EmitTrace3DRegister(NDS.NumFrames, NDS.ARM9Timestamp, addr, val, 2);

    switch (addr)
    {
    case 0x04000060:
        DispCnt = (val & 0x4FFF) | (DispCnt & 0x3000);
        if (val & (1<<12)) DispCnt &= ~(1<<12);
        if (val & (1<<13)) DispCnt &= ~(1<<13);
        AlphaRef = (DispCnt & (1<<2)) ? AlphaRefVal : 0;
        return;

    case 0x04000340:
        AlphaRefVal = val & 0x1F;
        AlphaRef = (DispCnt & (1<<2)) ? AlphaRefVal : 0;
        return;

    case 0x04000350:
        ClearAttr1 = (ClearAttr1 & 0xFFFF0000) | val;
        return;
    case 0x04000352:
        ClearAttr1 = (ClearAttr1 & 0xFFFF) | (val << 16);
        return;
    case 0x04000354:
        ClearAttr2 = (ClearAttr2 & 0xFFFF0000) | val;
        return;
    case 0x04000356:
        ClearAttr2 = (ClearAttr2 & 0xFFFF) | (val << 16);
        return;

    case 0x04000358:
        FogColor = (FogColor & 0xFFFF0000) | val;
        return;
    case 0x0400035A:
        FogColor = (FogColor & 0xFFFF) | (val << 16);
        return;
    case 0x0400035C:
        FogOffset = val & 0x7FFF;
        return;

    case 0x04000600:
        if (val & 0x8000)
        {
            GXStat &= ~0x8000;
            ProjMatrixStackPointer = 0;
            //PosMatrixStackPointer = 0;
            TexMatrixStackPointer = 0; // CHECKME
        }
        return;
    case 0x04000602:
        val &= 0xC000;
        GXStat &= 0x3FFFFFFF;
        GXStat |= (val << 16);
        CheckFIFOIRQ();
        return;

    case 0x04000610:
        val &= 0x7FFF;
        ZeroDotWLimit = (val * 0x200) + 0x1FF;
        return;
    }

    if (addr >= 0x04000330 && addr < 0x04000340)
    {
        EdgeTable[(addr - 0x04000330) >> 1] = val;
        return;
    }

    if (addr >= 0x04000360 && addr < 0x04000380)
    {
        addr -= 0x04000360;
        FogDensityTable[addr] = val & 0x7F;
        FogDensityTable[addr+1] = (val >> 8) & 0x7F;
        return;
    }

    if (addr >= 0x04000380 && addr < 0x040003C0)
    {
        ToonTable[(addr - 0x04000380) >> 1] = val;
        return;
    }

    Log(LogLevel::Debug, "unknown GPU3D write16 %08X %04X\n", addr, val);
}

void GPU3D::Write32(u32 addr, u32 val) noexcept
{
    if (!RenderingEnabled && addr >= 0x04000320 && addr < 0x04000400) return;
    if (!GeometryEnabled  && addr >= 0x04000400 && addr < 0x04000700) return;
    if (NDS4MiSTer::Trace2DEnabled() && !(addr >= 0x04000400 && addr < 0x040005CC))
        NDS4MiSTer::EmitTrace3DRegister(NDS.NumFrames, NDS.ARM9Timestamp, addr, val, 4);

    switch (addr)
    {
    case 0x04000060:
        DispCnt = (val & 0x4FFF) | (DispCnt & 0x3000);
        if (val & (1<<12)) DispCnt &= ~(1<<12);
        if (val & (1<<13)) DispCnt &= ~(1<<13);
        AlphaRef = (DispCnt & (1<<2)) ? AlphaRefVal : 0;
        return;

    case 0x04000340:
        AlphaRefVal = val & 0x1F;
        AlphaRef = (DispCnt & (1<<2)) ? AlphaRefVal : 0;
        return;

    case 0x04000350:
        ClearAttr1 = val;
        return;
    case 0x04000354:
        ClearAttr2 = val;
        return;

    case 0x04000358:
        FogColor = val;
        return;
    case 0x0400035C:
        FogOffset = val & 0x7FFF;
        return;

    case 0x04000600:
        if (val & 0x8000)
        {
            GXStat &= ~0x8000;
            ProjMatrixStackPointer = 0;
            //PosMatrixStackPointer = 0;
            TexMatrixStackPointer = 0; // CHECKME
        }
        val &= 0xC0000000;
        GXStat &= 0x3FFFFFFF;
        GXStat |= val;
        CheckFIFOIRQ();
        return;

    case 0x04000610:
        val &= 0x7FFF;
        ZeroDotWLimit = (val * 0x200) + 0x1FF;
        return;
    }

    if (addr >= 0x04000400 && addr < 0x04000440)
    {
        WriteToGXFIFO(val);
        return;
    }

    if (addr >= 0x04000440 && addr < 0x040005CC)
    {
        CmdFIFOEntry entry;
        entry.Command = (addr & 0x1FC) >> 2;
        entry.Param = val;
        if (NDS4MiSTer::Trace2DEnabled())
            NDS4MiSTer::EmitTrace3DCommand(NDS.NumFrames, NDS.ARM9Timestamp,
                entry.Command, entry.Param);
        CmdFIFOWrite(entry);
        return;
    }

    if (addr >= 0x04000330 && addr < 0x04000340)
    {
        addr = (addr - 0x04000330) >> 1;
        EdgeTable[addr] = val & 0xFFFF;
        EdgeTable[addr+1] = val >> 16;
        return;
    }

    if (addr >= 0x04000360 && addr < 0x04000380)
    {
        addr -= 0x04000360;
        FogDensityTable[addr] = val & 0x7F;
        FogDensityTable[addr+1] = (val >> 8) & 0x7F;
        FogDensityTable[addr+2] = (val >> 16) & 0x7F;
        FogDensityTable[addr+3] = (val >> 24) & 0x7F;
        return;
    }

    if (addr >= 0x04000380 && addr < 0x040003C0)
    {
        addr = (addr - 0x04000380) >> 1;
        ToonTable[addr] = val & 0xFFFF;
        ToonTable[addr+1] = val >> 16;
        return;
    }

    Log(LogLevel::Debug, "unknown GPU3D write32 %08X %08X\n", addr, val);
}


// A rectangle crossing one plane emits one vertex per input corner. The
// neighbor on the clipped edge depends on which direction the quad is wound.
template<s32 w, bool horizontalFirst, int axis, int side>
static void ClipRectangleEdge(const Vertex* input, Vertex (&output)[4])
{
    constexpr unsigned adjacent = (axis == 0) == horizontalFirst ? 1 : 3;
    for (unsigned i = 0; i < 4; ++i)
    {
        output[i] = input[i];
        const s32 coordinate = input[i].Position[axis];
        if (side > 0 ? coordinate > w : coordinate < -w)
            ClipSegment<axis, side, true>(&output[i], &input[i], &input[i ^ adjacent]);
    }
}

// These games submit axis-aligned quads at fixed W. Aliens supplies the
// top edge first, while NSMB and Dawn supply the left edge first.
template<s32 w, bool horizontalFirst, bool colored>
bool GPU3D::TrySubmitOrthographicQuad() noexcept
{
    static_assert(w == 4096 || w == (1 << 22));
    static_assert(!horizontalFirst || w == (1 << 22));
    static_assert(!colored || horizontalFirst);
    constexpr s32 white = 0x1FFFF;
    const u32 format = (TexParam >> 26) & 7;
    if constexpr (w == 4096)
    {
        if (!(CurPolygonAttr & (1u << 7)) || ((CurPolygonAttr >> 16) & 31) != 31 ||
            (CurPolygonAttr & 0x30) == 0x30 || format == 1 || format == 6)
            return false;
    }
    else if constexpr (colored)
    {
        // Batman uses polygon IDs and partial alpha on normal indexed quads.
        // Wireframes, shadows, other texture formats and culling modes use the full path.
        if ((CurPolygonAttr & ~(0x3F1F1000u)) != 0xC0u ||
            !(CurPolygonAttr & 0x001F0000u) || (format != 3 && format != 4))
            return false;
    }
    else if ((CurPolygonAttr & ~0x1000u) != 0x001F00C0u || (format != 3 && format != 4))
        return false;

    if (HighResolutionCoordinatesEnabled || (FlushAttributes & 2) ||
        NumPolygons >= 2048 || NumVertices + 4 > 6144 ||
        Viewport[0] != 0 || Viewport[3] != 0 || Viewport[4] != 256 || Viewport[5] != 192)
        return false;

    const Vertex* v = TempVertexBuffer;
    const s32 left = v[0].Position[0], right = v[2].Position[0];
    constexpr unsigned bottomLeft = horizontalFirst ? 3 : 1;
    constexpr unsigned topRight = horizontalFirst ? 1 : 3;
    const s32 top = v[0].Position[1], bottom = v[2].Position[1];
    if (left != v[bottomLeft].Position[0] || right != v[topRight].Position[0] ||
        top != v[topRight].Position[1] || bottom != v[bottomLeft].Position[1] ||
        left >= right || bottom >= top)
        return false;

    const bool crossesEdge = left < -w || right > w || bottom < -w || top > w;
    const bool whollyOutside = horizontalFirst && (right < -w || left > w || top < -w || bottom > w);
    if constexpr (colored)
    {
        // Flat vertex colors survive the clipper's successive normalization passes.
        // Leave gradients at a screen edge to the full interpolation path.
        if (crossesEdge && !whollyOutside)
            for (unsigned i = 1; i < 4; ++i)
                if (!std::equal(v[0].Color, v[0].Color + 3, v[i].Color))
                    return false;
    }
    if (crossesEdge)
    {
        if constexpr (horizontalFirst)
        {
            // Preserve the full clipper's signed arithmetic for extreme coordinates.
            if (left < -2*w || right > 2*w || bottom < -2*w || top > 2*w)
                return false;
        }
        else if constexpr (w != 4096)
            return false;
        else if (left < -32768 || right > 32767 || bottom < -32768 || top > 32767)
            return false;

        // Boundary-only intersections can emit repeated vertices. Leave those
        // and multi-plane intersections to the full clipper.
        if (!whollyOutside && (int(left < -w) + int(right > w) + int(bottom < -w) + int(top > w) != 1 ||
            right <= -w || left >= w || bottom >= w || top <= -w))
            return false;
    }

    for (unsigned i = 0; i < 4; ++i)
    {
        if (v[i].Position[3] != w || v[i].Position[2] < -w || v[i].Position[2] > w ||
            v[i].Clipped)
            return false;
        if constexpr (w != 4096 && !colored)
        {
            if (v[i].Color[0] != white || v[i].Color[1] != white || v[i].Color[2] != white)
                return false;
        }
    }

    if (whollyOutside)
    {
        // All four vertices have the checked W and are outside the same plane.
        PolygonPipeline = 8;
        VertexSlotCounter = 1;
        VertexSlotsFree = 0b11110;
        LastStripPolygon = nullptr;
        return true;
    }

    constexpr auto projectX = [](s32 x) { return (x + w) / (w / 128); };
    constexpr auto projectY = [](s32 y) {
        if constexpr (w == 4096) return ((w - y) * 3) >> 7;
        else return (((w - y) >> 1) * 3) >> 16;
    };
    const s32 x0 = projectX(std::max(left, -w)), x1 = projectX(std::min(right, w));
    const s32 y0 = projectY(std::min(top, w)), y1 = projectY(std::max(bottom, -w));
    if (x0 == x1 || y0 == y1)
        return false;

    Vertex clipped[4];
    if constexpr (w == 4096 || horizontalFirst)
    {
        if (crossesEdge)
        {
            if constexpr (w == 4096)
            {
                // Z clipping normally normalizes color before X or Y clipping.
                for (unsigned i = 0; i < 4; ++i)
                    if ((v[i].Color[0] & v[i].Color[1] & v[i].Color[2] & 0xFFF) != 0xFFF)
                        return false;
            }
            if (left < -w)        ClipRectangleEdge<w, horizontalFirst, 0, -1>(v, clipped);
            else if (right > w)   ClipRectangleEdge<w, horizontalFirst, 0,  1>(v, clipped);
            else if (bottom < -w) ClipRectangleEdge<w, horizontalFirst, 1, -1>(v, clipped);
            else                  ClipRectangleEdge<w, horizontalFirst, 1,  1>(v, clipped);
            v = clipped;
        }
    }

    // The lighting cache also enables a dedicated orthographic path.
    // Keep its finished outputs outside the pending suffix. Only close the
    // suffix after all rejection tests, when the quad really will be added.
    if constexpr (w == 4096)
    {
        if (ModelTail)
        {
            CompleteModelTail(CurPolygonRAM, NumPolygons, ModelTail);
            ModelTail = 0;
        }
    }
    Polygon& poly = CurPolygonRAM[NumPolygons++];
    poly.NumVertices = 4;
    poly.Attr = CurPolygonAttr;
    poly.TexParam = TexParam;
    poly.TexPalette = TexPalette;
    poly.Degenerate = false;
    poly.Type = 0;
    poly.FacingView = !horizontalFirst;
    poly.Translucent = colored && ((CurPolygonAttr >> 16) & 31u) != 31u;
    poly.IsShadowMask = false;
    poly.IsShadow = false;
    poly.WBuffer = false;
    poly.VTop = 0;
    poly.VBottom = 2;
    poly.XTop = x0;
    poly.XBottom = x1;
    poly.YTop = y0;
    poly.YBottom = y1;
    poly.SortKey = (y1 << 8) | y0;
    if (poly.Translucent) poly.SortKey |= 0x10000u;
    else ++NumOpaquePolygons;

    for (unsigned i = 0; i < 4; ++i)
    {
        Vertex& out = CurVertexRAM[NumVertices++];
        // The projected position, color and hires coordinates are assigned below.
        static_assert(std::is_standard_layout_v<Vertex> && std::is_trivially_copyable_v<Vertex>);
        memcpy(&out, &v[i], offsetof(Vertex, FinalPosition));
        const s32 x = (i == 0 || i == bottomLeft) ? x0 : x1;
        const s32 y = (i == 2 || i == bottomLeft) ? y1 : y0;
        out.FinalPosition[0] = x;
        out.FinalPosition[1] = y;
        out.HiresPosition[0] = x << 4;
        out.HiresPosition[1] = y << 4;
        poly.Vertices[i] = &out;
        if constexpr (w == 4096 || colored)
        {
            // The clipper normalizes the low 12 color bits even on an
            // entirely visible face. Preserve both raw and displayed colors.
            for (unsigned channel = 0; channel < 3; ++channel)
            {
                out.Color[channel] |= 0xFFF;
                const s32 component = out.Color[channel] >> 12;
                out.FinalColor[channel] = component ? component * 16 + 15 : 0;
            }
        }
        else std::fill_n(out.FinalColor, 3, 0x1FF);
        if constexpr (w == 4096)
        {
            poly.FinalW[i] = w;
            poly.FinalZ[i] = std::clamp((out.Position[2] * 4 + 0x3FFF) * 0x200, 0, 0xFFFFFF);
        }
        else
        {
            poly.FinalW[i] = w >> 8;
            poly.FinalZ[i] = std::clamp((out.Position[2] / 256 + 0x3FFF) * 0x200, 0, 0xFFFFFF);
        }
    }
    PolygonPipeline = 35;
    VertexSlotCounter = 1;
    VertexSlotsFree = 0b11110;
    LastStripPolygon = nullptr;
    return true;
}

}
