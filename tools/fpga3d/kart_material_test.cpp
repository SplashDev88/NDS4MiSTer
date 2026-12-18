// SPDX-License-Identifier: GPL-3.0-only
#include "transport.h"
#include <algorithm>
#include <cassert>
#include <cstdio>

using namespace fpga3d;
int main() {
    packedTexturesEnabled = true;
    unsigned imports = 0, misses = 0;
    for (bool indexed : {false, true}) {
        Frame reuse, reference;
        std::vector<std::vector<uint32_t>> pixels(6, std::vector<uint32_t>(4096));
        for (unsigned i = 0; i < pixels.size(); ++i)
            for (unsigned j = 0; j < pixels[i].size(); ++j)
                pixels[i][j] = unpackTexture16(0x8000u + (i << 5) + (j & 31));
        uint64_t revision = 1;
        for (unsigned i = 0; i < 80; ++i) {
            if (i == 60) revision = 0; // wrap disables the revision shortcut
            if (i % 3 == 1) {
                auto& block = pixels[i % pixels.size()];
                block[17] = unpackTexture16(0x8000u + i);
                if (revision) ++revision;
            }
            reuse.reset();
            reference.reset();
            reuse.allowIndexed = reference.allowIndexed = indexed;
            std::vector<Frame::TextureUse> uses;
            for (unsigned j = 0; j < 4; ++j) {
                auto& block = pixels[(i+j) % pixels.size()];
                Frame::TextureUse use{block.data(),block.size(),1};
                uses.push_back(use);
                assert(reference.addTexture(use.pixels,use.count));
                assert(!reuse.importMapTexture(use,revision)); // certified-only callers
                if (reuse.importMapTexture(use,revision,true)) {
                    ++imports;
                } else {
                    ++misses;
                    assert(reuse.addTexture(use.pixels,use.count));
                }
            }
            assert(reuse.textures == reference.textures);
            assert(reuse.textureOffsets == reference.textureOffsets);
            reuse.preparedTextures.remember(uses,reuse.textures,reuse.textureOffsets,revision);
            auto invalid = uses[0];
            invalid.count -= 64;
            reuse.reset();
            assert(!reuse.importMapTexture(invalid,revision,true));
            reuse.active = true;
            assert(!reuse.importMapTexture(uses[0],revision,true));
            reuse.active = false;
        }
    }
    assert(imports > 400 && misses > 180);
    std::printf("PASS 160 Kart layouts, %u imported payloads, %u fallbacks\n",imports,misses);
}
