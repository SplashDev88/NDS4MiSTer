// SPDX-License-Identifier: GPL-3.0-or-later
// Pass a captured Aliens hangar GPU state and worker count (1 or 2).
#include "Args.h"
#include "GPU_Soft.h"
#include "GPU3D_Soft.h"
#include "NDS.h"
#include "Savestate.h"
#include <array>
#include <cstdlib>
#include <cstring>
#include <fstream>
#include <iostream>
#include <memory>
#include <stdexcept>
#include <string>
#include <vector>

using namespace melonDS;

static void require(bool condition, const char* message)
{
    if (!condition) throw std::runtime_error(message);
}

static SoftRenderer3D& raster(NDS& machine)
{
    return *static_cast<SoftRenderer3D*>(static_cast<SoftRenderer&>(machine.GetRenderer()).Rend3D.get());
}

static std::unique_ptr<NDS> load(std::vector<u8>& bytes, bool covered)
{
    NDSArgs args;
    args.JIT = std::nullopt;
    auto machine = std::make_unique<NDS>(std::move(args));
    machine->Reset();
    RendererSettings settings{};
    settings.ScaleFactor = 1;
    settings.FullFrame3D = true;
    settings.PackedOutput = true;
    machine->GetRenderer().SetRenderSettings(settings);
    Savestate state(bytes.data(), bytes.size(), false);
    machine->GPU.DoSavestate(&state);
    require(!state.Error, "invalid GPU snapshot");
    machine->GetRenderer().Finish3DRendering();
    raster(*machine).SetFullFrameCompletion(true);
    auto& engine = machine->GPU.GPU3D;
    engine.SetEnabled(true, true);
    engine.SetExternalCommandReplay(true);
    engine.SetIntegralTextureSpansEnabled(false);
    engine.SetSpriteRasterSpansWithoutAA(true);
    engine.SetSpriteTilesWithoutAA(true);
    engine.SetCoveredSpriteTiles(covered);
    return machine;
}

static std::array<u8*,4> textureBanks(NDS& machine)
{
    auto& gpu = machine.GPU;
    return {gpu.VRAM_A, gpu.VRAM_B, gpu.VRAM_C, gpu.VRAM_D};
}

int main(int argc, char** argv) try
{
    require(argc == 3, "expected a hangar GPU snapshot and worker count (1 or 2)");
    const std::string workers = argv[2];
    require(workers == "1" || workers == "2", "invalid worker count");
    setenv("NDS4MISTER_DUAL_CORE_3D", workers == "2" ? "1" : "0", 1);
    unsetenv("NDS4MISTER_DISABLE_3D_AA");
    fpga3d::bind(nullptr, nullptr, false);

    std::ifstream file(argv[1], std::ios::binary | std::ios::ate);
    require(file && file.tellg() > 0 && file.tellg() < 16*1024*1024, "bad snapshot size");
    std::vector<u8> bytes(file.tellg());
    file.seekg(0);
    require(bool(file.read(reinterpret_cast<char*>(bytes.data()), bytes.size())), "short snapshot");

    auto control = load(bytes, false);
    auto candidate = load(bytes, true);
    constexpr unsigned bankSize = 128 * 1024;
    std::array<std::vector<u8>,4> original;
    const auto banks = textureBanks(*control);
    for (unsigned bank = 0; bank < banks.size(); ++bank)
        original[bank].assign(banks[bank], banks[bank] + bankSize);

    unsigned originalCount = 0;
    for (int frame = 0; frame < 4; ++frame)
    {
        const bool aa = frame == 3;
        for (auto* machine : {control.get(), candidate.get()})
        {
            const auto texture = textureBanks(*machine);
            if (frame == 1 || frame == 2)
            {
                for (unsigned bank = 0; bank < texture.size(); ++bank)
                {
                    if (frame == 1) std::memset(texture[bank], 0, bankSize);
                    else std::memcpy(texture[bank], original[bank].data(), bankSize);
                    auto& dirty = machine->GPU.VRAMDirty[bank].Data;
                    std::memset(dirty, 255, sizeof(dirty));
                }
            }
            auto& engine = machine->GPU.GPU3D;
            engine.RenderDispCnt = (engine.RenderDispCnt & ~16u) | (aa ? 16u : 0u);
            engine.RenderFrameIdentical = false;
            machine->GetRenderer().Start3DRendering();
            machine->GetRenderer().Finish3DRendering();
        }
        auto& ref = raster(*control);
        auto& test = raster(*candidate);
        require(test.DualCoreRaster == (workers == "2"), "wrong worker count");
        for (unsigned y = 0; y < 192; ++y)
            require(!std::memcmp(control->GetRenderer().Get3DScanline(y),
                                 candidate->GetRenderer().Get3DScanline(y), 256*sizeof(u32)), "visible pixels differ");
        require(!std::memcmp(ref.ColorBuffer, test.ColorBuffer, sizeof(ref.ColorBuffer)), "color differs");
        require(!std::memcmp(ref.DepthBuffer, test.DepthBuffer, sizeof(ref.DepthBuffer)), "depth differs");
        require(!std::memcmp(ref.AttrBuffer, test.AttrBuffer, sizeof(ref.AttrBuffer)), "attributes differ");
        require(test.UseSpriteTiles == !aa, "wrong AA policy");
#if defined(__ARM_NEON)
        if (!aa)
        {
            unsigned count = 0;
            for (int i = 0; i < test.CurrentPolygonCount; ++i)
                for (unsigned j = 0; j < test.PolygonList[i].PixelState.TileRunLength; ++j)
                    count += __builtin_popcount(test.TileSources[i+j].HiddenRows);
            if (frame == 0) { require(count != 0, "no covered rows in fixture"); originalCount = count; }
            if (frame == 1) require(count == 0, "coverage survived transparent texture upload");
            if (frame == 2) require(count == originalCount, "restored coverage differs");
        }
#endif
    }
    std::cout << "COVERED_TILE_SNAPSHOT_PASS " << originalCount << '\n';
    return 0;
}
catch (const std::exception& e)
{
    std::cerr << e.what() << '\n';
    return 1;
}
