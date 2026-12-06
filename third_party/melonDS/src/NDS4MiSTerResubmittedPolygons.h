// SPDX-License-Identifier: GPL-3.0-or-later
#pragma once
#include "GPU3D.h"
#include <cstring>

namespace melonDS {
inline bool SameSubmittedPolygon(const Polygon& a, const Polygon& b) noexcept
{
    if (a.NumVertices != b.NumVertices || a.NumVertices < 1 || a.NumVertices > 10 ||
        a.Attr != b.Attr || a.TexParam != b.TexParam || a.TexPalette != b.TexPalette ||
        a.WBuffer != b.WBuffer || a.Degenerate != b.Degenerate || a.FacingView != b.FacingView ||
        a.Translucent != b.Translucent || a.IsShadowMask != b.IsShadowMask || a.IsShadow != b.IsShadow ||
        a.Type != b.Type || a.VTop != b.VTop || a.VBottom != b.VBottom ||
        a.XTop != b.XTop || a.XBottom != b.XBottom || a.YTop != b.YTop || a.YBottom != b.YBottom ||
        a.SortKey != b.SortKey)
        return false;

    const auto used = a.NumVertices * sizeof(a.FinalZ[0]);
    if (std::memcmp(a.FinalZ, b.FinalZ, used) || std::memcmp(a.FinalW, b.FinalW, used))
        return false;
    for (unsigned i = 0; i < a.NumVertices; ++i)
    {
        const auto& v = *a.Vertices[i];
        const auto& w = *b.Vertices[i];
        if (std::memcmp(v.FinalPosition, w.FinalPosition, sizeof(v.FinalPosition)) ||
            std::memcmp(v.FinalColor, w.FinalColor, sizeof(v.FinalColor)) ||
            std::memcmp(v.TexCoords, w.TexCoords, sizeof(v.TexCoords)) ||
            std::memcmp(v.HiresPosition, w.HiresPosition, sizeof(v.HiresPosition)) ||
            std::memcmp(v.Position, w.Position, sizeof(v.Position)) ||
            std::memcmp(v.Color, w.Color, sizeof(v.Color)) || v.Clipped != w.Clipped)
            return false;
    }
    return true;
}
}
