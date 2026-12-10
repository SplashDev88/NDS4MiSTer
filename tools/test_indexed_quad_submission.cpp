// SPDX-License-Identifier: GPL-3.0-only
#include "Args.h"
#include "NDS.h"

#include <algorithm>
#include <iostream>
#include <memory>
#include <stdexcept>
#include <tuple>

using namespace melonDS;

namespace
{
constexpr s32 W = 1 << 22;
struct Shape
{
    s32 left, right, top, bottom;
};

std::unique_ptr<NDS> make_machine()
{
    NDSArgs args;
    args.JIT = std::nullopt;
    auto machine = std::make_unique<NDS>(std::move(args));
    machine->Reset();
    return machine;
}

void prepare(GPU3D& gpu, Shape shape, unsigned alpha, unsigned format, bool gradient)
{
    gpu.NumPolygons = gpu.NumOpaquePolygons = gpu.NumVertices = 0;
    gpu.PolygonMode = 1;
    gpu.CurPolygonAttr = (19u << 24) | (alpha << 16) | 0xC0u;
    gpu.TexParam = format << 26;
    gpu.TexPalette = 7;
    gpu.FlushAttributes = 0;
    gpu.Viewport[0] = gpu.Viewport[3] = 0;
    gpu.Viewport[4] = 256;
    gpu.Viewport[5] = 192;
    gpu.HighResolutionCoordinatesEnabled = false;
    gpu.LastStripPolygon = nullptr;
    gpu.PolygonPipeline = 11;
    gpu.VertexSlotCounter = 2;
    gpu.VertexSlotsFree = 0;
    for (unsigned i = 0; i < 4; ++i)
    {
        auto& vertex = gpu.TempVertexBuffer[i];
        vertex = {};
        vertex.Position[0] = (i == 1 || i == 2) ? shape.right : shape.left;
        vertex.Position[1] = i >= 2 ? shape.bottom : shape.top;
        vertex.Position[2] = static_cast<s32>(i) * 16381 - 131071;
        vertex.Position[3] = W;
        for (unsigned c = 0; c < 3; ++c)
            vertex.Color[c] = (0x8163 + c * 0x1357 + (gradient ? i * 0x1537 : 0)) & 0x1FFFF;
        vertex.TexCoords[0] = i & 1 ? 32767 : -32768;
        vertex.TexCoords[1] = i < 2 ? -211 : 307;
    }
}

auto state(const GPU3D& gpu)
{
    return std::make_tuple(gpu.NumVertices, gpu.NumPolygons, gpu.NumOpaquePolygons,
        gpu.PolygonPipeline, gpu.VertexSlotCounter, gpu.VertexSlotsFree, gpu.LastStripPolygon == nullptr);
}

auto header(const Polygon& p)
{
    return std::make_tuple(p.NumVertices, p.Attr, p.TexParam, p.TexPalette,
        p.WBuffer, p.Degenerate, p.FacingView, p.Translucent, p.IsShadowMask, p.IsShadow,
        p.Type, p.VTop, p.VBottom, p.XTop, p.XBottom, p.YTop, p.YBottom, p.SortKey);
}

template<typename T, size_t N>
bool equal(const T (&a)[N], const T (&b)[N])
{
    return std::equal(std::begin(a), std::end(a), std::begin(b));
}

bool same_vertex(const Vertex& a, const Vertex& b)
{
    return equal(a.Position, b.Position) && equal(a.Color, b.Color) &&
        equal(a.TexCoords, b.TexCoords) && a.Clipped == b.Clipped &&
        equal(a.FinalColor, b.FinalColor) && equal(a.FinalPosition, b.FinalPosition) &&
        equal(a.HiresPosition, b.HiresPosition);
}

void compare(const GPU3D& reference, const GPU3D& candidate)
{
    if (state(reference) != state(candidate)) throw std::runtime_error("geometry counter mismatch");
    if (!reference.NumPolygons) return;
    const Polygon& a = reference.CurPolygonRAM[0];
    const Polygon& b = candidate.CurPolygonRAM[0];
    if (header(a) != header(b)) throw std::runtime_error("polygon metadata mismatch");
    for (unsigned i = 0; i < a.NumVertices; ++i)
    {
        if (a.FinalZ[i] != b.FinalZ[i] || a.FinalW[i] != b.FinalW[i] ||
            a.Vertices[i] - reference.CurVertexRAM != b.Vertices[i] - candidate.CurVertexRAM ||
            !same_vertex(*a.Vertices[i], *b.Vertices[i]))
            throw std::runtime_error("vertex mismatch");
    }
}
void check_fixed_w_clip(GPU3D& reference, GPU3D& candidate)
{
    constexpr s32 w = 1 << 19;
    candidate.SetFixedWClipRejectEnabled(true);
    unsigned cases = 0, rejected = 0;
    for (int primitive : {0, 1, 2, 3})
        for (int axis : {0, 1})
            for (int sign : {-1, 1})
                for (int offset : {-1, 0, 1})
                    for (bool varyingW : {false, true})
                    {
                        for (auto* gpu : {&reference, &candidate})
                        {
                            prepare(*gpu, {-w/2, w/2, w/3, -w/3}, 31, 4, true);
                            gpu->PolygonMode = primitive;
                            for (int i = 0; i < 3 + (primitive & 1); ++i)
                            {
                                auto& position = gpu->TempVertexBuffer[i].Position;
                                position[axis] = sign * (w + (i == 0 ? offset : i + 1));
                                position[3] = w - (varyingW && i == 1 ? 16 : 0);
                            }
                        }
                        const bool outside = candidate.OutsideFixedWViewport(3 + (primitive & 1));
                        if (outside != (offset == 1 && !varyingW))
                            throw std::runtime_error("fixed-W boundary classification mismatch");
                        reference.SubmitPolygon();
                        candidate.SubmitPolygon();
                        compare(reference, candidate);
                        if (primitive < 2 && outside)
                        {
                            if (reference.NumPolygons)
                                throw std::runtime_error("discarded polygon was visible");
                            ++rejected;
                        }
                        ++cases;
                    }
    candidate.SetFixedWClipRejectEnabled(false);
    std::cout << "FIXED_W_CLIP_PASS cases=" << cases << " rejected=" << rejected << '\n';
}

}

int main() try
{
    auto base = make_machine();
    auto trial = make_machine();
    auto& reference = base->GPU.GPU3D;
    auto& candidate = trial->GPU.GPU3D;
    check_fixed_w_clip(reference, candidate);
    candidate.SetColoredQuadsEnabled(true);
    const Shape shapes[] = {{-W/2, W/2, W/2, -W/2}, {-W-183, W/3, W/2, -W/2},
        {-W/3, W+101, W/2, -W/2}, {-W/3, W/3, W+79, -W/2},
        {-W/3, W/3, W/2, -W-129}, {W+8, W+791, W/4, -W/2},
        {-W-91, W/2, W+31, -W/2}, {W, W+312, W/2, -W/2},
        {0, 1, W/4, -W/2}};
    unsigned cases = 0, hits = 0, edge_hits = 0, outside_hits = 0;
    for (const Shape& shape : shapes)
        for (unsigned format : {1u, 3u, 4u, 6u})
            for (unsigned alpha : {0u, 1u, 5u, 30u, 31u})
                for (bool gradient : {false, true})
                {
                    prepare(candidate, shape, alpha, format, gradient);
                    if (candidate.TrySubmitOrthographicQuad<W, true, true>())
                    {
                        ++hits;
                        if (!candidate.NumPolygons) ++outside_hits;
                        else if (shape.left < -W || shape.right > W ||
                                 shape.top > W || shape.bottom < -W) ++edge_hits;
                    }
                    prepare(reference, shape, alpha, format, gradient);
                    prepare(candidate, shape, alpha, format, gradient);
                    reference.SubmitPolygon();
                    candidate.SubmitPolygon();
                    compare(reference, candidate);
                    ++cases;
                }
    if (!edge_hits || !outside_hits || hits >= cases) throw std::runtime_error("incomplete coverage");
    std::cout << "INDEXED_QUAD_PASS cases=" << cases << " hits=" << hits
              << " edges=" << edge_hits << " outside=" << outside_hits << '\n';
}
catch (const std::exception& error)
{
    std::cerr << error.what() << '\n';
    return 1;
}
