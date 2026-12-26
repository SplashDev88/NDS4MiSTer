// SPDX-License-Identifier: GPL-3.0-or-later
#include "replay/GameQueryProfile.h"
#include <cstdlib>
#include <fstream>
#include <iostream>
#include <string>

using namespace nds4mister::replay;
static void check(bool ok, const char* message)
{
    if (!ok) { std::cerr << message << '\n'; std::exit(1); }
}

static GameQueryHeader load_header(const char* path)
{
    GameQueryHeader header {};
    std::ifstream input(path, std::ios::binary);
    input.read(reinterpret_cast<char*>(header.data()), header.size());
    check(input.gcount() == static_cast<std::streamsize>(header.size()), "short fixture");
    return header;
}

static void check_player_matrices()
{
    // Prepared headers measured across all four releases. Preserve
    // the generic matrix response in modes without the player reader.
    constexpr GameQueryIdentity material_only[] = {
        {{{'A','2','D','E'}}, 0, 0x37e5275du},
        {{{'A','2','D','E'}}, 0, 0xb8daad30u},
        {{{'A','2','D','E'}}, 0, 0x0e185af1u},
        {{{'A','2','D','E'}}, 0, 0xa27f5620u},
        {{{'A','2','D','E'}}, 0, 0xc03c31d6u},
        {{{'A','2','D','E'}}, 0, 0xa4b6da74u},
        {{{'A','2','D','E'}}, 0, 0x2b895019u},
        {{{'A','2','D','E'}}, 0, 0x9d4ba7d8u},
        {{{'A','2','D','E'}}, 0, 0x312cab09u},
        {{{'A','2','D','E'}}, 0, 0x536fccffu},
        {{{'A','2','D','P'}}, 0, 0xda4d75d5u},
        {{{'A','2','D','P'}}, 0, 0x60f9a7edu},
        {{{'A','2','D','P'}}, 0, 0x80e8fec6u},
        {{{'A','2','D','P'}}, 0, 0x3546f3aau},
        {{{'A','2','D','P'}}, 0, 0x9a08fdccu},
        {{{'A','2','D','P'}}, 0, 0x0dac9821u},
        {{{'A','2','D','P'}}, 0, 0xb7184a19u},
        {{{'A','2','D','P'}}, 0, 0x57091332u},
        {{{'A','2','D','P'}}, 0, 0xe2a71e5eu},
        {{{'A','2','D','P'}}, 0, 0x4de91038u},
        {{{'A','2','D','J'}}, 0, 0x5ddb192bu},
        {{{'A','2','D','J'}}, 0, 0x6f69a0a2u},
        {{{'A','2','D','J'}}, 0, 0x4e757a2fu},
        {{{'A','2','D','J'}}, 0, 0x8b96b6fau},
        {{{'A','2','D','J'}}, 0, 0x43ade5adu},
        {{{'A','2','D','J'}}, 0, 0xf0d19217u},
        {{{'A','2','D','J'}}, 0, 0xc2632b9eu},
        {{{'A','2','D','J'}}, 0, 0xe37ff113u},
        {{{'A','2','D','J'}}, 0, 0x269c3dc6u},
        {{{'A','2','D','J'}}, 0, 0xeea76e91u},
        {{{'A','2','D','K'}}, 0, 0x8eaa617eu},
        {{{'A','2','D','K'}}, 0, 0xd735db5cu},
        {{{'A','2','D','K'}}, 0, 0x4c5a757eu},
        {{{'A','2','D','K'}}, 0, 0x9052441bu},
        {{{'A','2','D','K'}}, 0, 0x07430ac4u},
        {{{'A','2','D','K'}}, 0, 0x53cb4cf7u},
        {{{'A','2','D','K'}}, 0, 0x0a54f6d5u},
        {{{'A','2','D','K'}}, 0, 0x913b58f7u},
        {{{'A','2','D','K'}}, 0, 0x4d336992u},
        {{{'A','2','D','K'}}, 0, 0xda22274du},
    };
    constexpr GameQueryIdentity stage[] = {
        {{{'A','2','D','E'}}, 0, 0x2ab18e77u},
        {{{'A','2','D','E'}}, 0, 0x87cd13efu},
        {{{'A','2','D','P'}}, 0, 0xd8aa06c3u},
        {{{'A','2','D','P'}}, 0, 0xe57ad0e1u},
        {{{'A','2','D','J'}}, 0, 0x6b178f02u},
        {{{'A','2','D','J'}}, 0, 0xbc190536u},
        {{{'A','2','D','K'}}, 0, 0x16d30f74u},
        {{{'A','2','D','K'}}, 0, 0xeba039e0u},
    };
    constexpr GameQueryIdentity material_player[] = {
        // The previous nine-shape images must never select the larger table.
        {{{'A','2','D','E'}}, 0, 0x507a7919u},
        {{{'A','2','D','E'}}, 0, 0xfd06e481u},
        {{{'A','2','D','P'}}, 0, 0xa261f1adu},
        {{{'A','2','D','P'}}, 0, 0x9fb1278fu},
        {{{'A','2','D','J'}}, 0, 0x11dc786cu},
        {{{'A','2','D','J'}}, 0, 0xc6d2f258u},
        {{{'A','2','D','K'}}, 0, 0x6c18f81au},
        {{{'A','2','D','K'}}, 0, 0x916bce8eu},
        {{{'A','2','D','E'}}, 0, 0x7120850fu},
        {{{'A','2','D','E'}}, 0, 0xfe1f0f62u},
        {{{'A','2','D','E'}}, 0, 0x48ddf8a3u},
        {{{'A','2','D','E'}}, 0, 0xe4baf472u},
        {{{'A','2','D','E'}}, 0, 0x86f99384u},
        {{{'A','2','D','E'}}, 0, 0x2e08b9b2u},
        {{{'A','2','D','E'}}, 0, 0x48d53da7u},
        {{{'A','2','D','E'}}, 0, 0x812fccf3u},
        {{{'A','2','D','E'}}, 0, 0xe2737826u},
        {{{'A','2','D','E'}}, 0, 0x6d4cf24bu},
        {{{'A','2','D','E'}}, 0, 0xdb8e058au},
        {{{'A','2','D','E'}}, 0, 0x77e9095bu},
        {{{'A','2','D','E'}}, 0, 0x15aa6eadu},
        {{{'A','2','D','E'}}, 0, 0xbd5b449bu},
        {{{'A','2','D','E'}}, 0, 0xdb86c08eu},
        {{{'A','2','D','E'}}, 0, 0x127c31dau},
        {{{'A','2','D','P'}}, 0, 0x83ef8712u},
        {{{'A','2','D','P'}}, 0, 0x395b552au},
        {{{'A','2','D','P'}}, 0, 0xd94a0c01u},
        {{{'A','2','D','P'}}, 0, 0x6ce4016du},
        {{{'A','2','D','P'}}, 0, 0xc3aa0f0bu},
        {{{'A','2','D','P'}}, 0, 0x0edb4d65u},
        {{{'A','2','D','P'}}, 0, 0x4b95b75eu},
        {{{'A','2','D','P'}}, 0, 0xe20106eau},
        {{{'A','2','D','P'}}, 0, 0x540e6ae6u},
        {{{'A','2','D','P'}}, 0, 0xeebab8deu},
        {{{'A','2','D','P'}}, 0, 0x0eabe1f5u},
        {{{'A','2','D','P'}}, 0, 0xbb05ec99u},
        {{{'A','2','D','P'}}, 0, 0x144be2ffu},
        {{{'A','2','D','P'}}, 0, 0xd93aa091u},
        {{{'A','2','D','P'}}, 0, 0x9c745aaau},
        {{{'A','2','D','P'}}, 0, 0x35e0eb1eu},
        {{{'A','2','D','J'}}, 0, 0x2363dea6u},
        {{{'A','2','D','J'}}, 0, 0x11d1672fu},
        {{{'A','2','D','J'}}, 0, 0x30cdbda2u},
        {{{'A','2','D','J'}}, 0, 0xf52e7177u},
        {{{'A','2','D','J'}}, 0, 0x3d152220u},
        {{{'A','2','D','J'}}, 0, 0xf08578beu},
        {{{'A','2','D','J'}}, 0, 0x2f58c641u},
        {{{'A','2','D','J'}}, 0, 0x13c7b2e8u},
        {{{'A','2','D','J'}}, 0, 0x8e69559au},
        {{{'A','2','D','J'}}, 0, 0xbcdbec13u},
        {{{'A','2','D','J'}}, 0, 0x9dc7369eu},
        {{{'A','2','D','J'}}, 0, 0x5824fa4bu},
        {{{'A','2','D','J'}}, 0, 0x901fa91cu},
        {{{'A','2','D','J'}}, 0, 0x5d8ff382u},
        {{{'A','2','D','J'}}, 0, 0x82524d7du},
        {{{'A','2','D','J'}}, 0, 0xbecd39d4u},
        {{{'A','2','D','K'}}, 0, 0x2fd4ee8eu},
        {{{'A','2','D','K'}}, 0, 0x764b54acu},
        {{{'A','2','D','K'}}, 0, 0xed24fa8eu},
        {{{'A','2','D','K'}}, 0, 0x312ccbebu},
        {{{'A','2','D','K'}}, 0, 0xa63d8534u},
        {{{'A','2','D','K'}}, 0, 0xe8d566deu},
        {{{'A','2','D','K'}}, 0, 0x0f1c1fb2u},
        {{{'A','2','D','K'}}, 0, 0x63e9e535u},
        {{{'A','2','D','K'}}, 0, 0xf2b5c307u},
        {{{'A','2','D','K'}}, 0, 0xab2a7925u},
        {{{'A','2','D','K'}}, 0, 0x3045d707u},
        {{{'A','2','D','K'}}, 0, 0xec4de662u},
        {{{'A','2','D','K'}}, 0, 0x7b5ca8bdu},
        {{{'A','2','D','K'}}, 0, 0x35b44b57u},
        {{{'A','2','D','K'}}, 0, 0xd27d323bu},
        {{{'A','2','D','K'}}, 0, 0xbe88c8bcu},
    };
    auto verify_prepared = [](GameQueryIdentity id, bool player, bool stage_lists = false) {
        GameQuerySelection sel {GameQueryProfile::Fast, id, true};
        check(nsmb_stage_geometry_profile(sel) == stage_lists, "NSMB stage geometry selection");
        check(nsmb_palette_profile(sel) && nsmb_material_vector_profile(sel) &&
              nsmb_player_matrices_profile(sel) == player, "NSMB prepared reader");
        auto excluded = [](const GameQuerySelection& other) {
            return !nsmb_palette_profile(other) && !nsmb_player_matrices_profile(other) &&
                   !nsmb_material_vector_profile(other);
        };
        sel.identified = false;
        check(excluded(sel), "NSMB missing prepared identity");
        sel.identified = true;
        for (unsigned bit = 0; bit < 32; ++bit) {
            sel.identity.header_crc32 = id.header_crc32 ^ (1u << bit);
            check(excluded(sel), "NSMB altered prepared header");
        }
        sel.identity = id;
        ++sel.identity.revision;
        check(excluded(sel), "NSMB unknown prepared revision");
        sel.identity = id;
        sel.identity.code[3] = 'X';
        check(excluded(sel), "NSMB wrong region");
    };
    for (const auto& header : stage) verify_prepared(header, true, true);
    for (const auto& header : material_only) verify_prepared(header, false);
    for (const auto& header : material_player) verify_prepared(header, true);
    constexpr GameQueryIdentity readers[] = {
        {{{'A','2','D','E'}}, 0, 0x7b807a1du},
        {{{'A','2','D','E'}}, 0, 0xe8d38734u},
        {{{'A','2','D','J'}}, 0, 0x6ec6f4a7u},
        {{{'A','2','D','J'}}, 0, 0xc3cc7f9bu},
        {{{'A','2','D','K'}}, 0, 0x45e763c6u},
        {{{'A','2','D','K'}}, 0, 0x98864e4fu},
        {{{'A','2','D','P'}}, 0, 0x186bc860u},
        {{{'A','2','D','P'}}, 0, 0xcf8a2594u},
    };
    for (const auto& id : readers) {
        GameQuerySelection sel {GameQueryProfile::Fast, id, true};
        check(nsmb_player_matrices_profile(sel) && nsmb_palette_profile(sel),
              "NSMB player reader and renderer selected together");
        sel.identified = false;
        check(!nsmb_player_matrices_profile(sel), "NSMB missing identity");
        sel.identified = true;
        for (unsigned rev = 1; rev < 256; ++rev) {
            sel.identity.revision = static_cast<std::uint8_t>(rev);
            check(!nsmb_player_matrices_profile(sel), "NSMB unqualified revision");
        }
        for (unsigned bit = 0; bit < 32; ++bit) {
            sel.identity = id;
            sel.identity.header_crc32 ^= 1u << bit;
            check(!nsmb_player_matrices_profile(sel), "NSMB changed header");
        }
        sel.identity = id;
        sel.identity.code[3] = '?';
        check(!nsmb_player_matrices_profile(sel), "NSMB different game code");
    }
    constexpr GameQueryIdentity previous[] = {
        {{{'A','2','D','E'}}, 0, 0x20d326b2u},
        {{{'A','2','D','E'}}, 0, 0x3d45d84fu},
        {{{'A','2','D','E'}}, 0, 0xae162566u},
        {{{'A','2','D','E'}}, 0, 0xb380db9bu},
        {{{'A','2','D','J'}}, 0, 0x107e332au},
        {{{'A','2','D','J'}}, 0, 0x19af411fu},
        {{{'A','2','D','J'}}, 0, 0xb4a5ca23u},
        {{{'A','2','D','J'}}, 0, 0xbd74b816u},
        {{{'A','2','D','K'}}, 0, 0x1c1f0498u},
        {{{'A','2','D','K'}}, 0, 0x39f8c1bfu},
        {{{'A','2','D','K'}}, 0, 0xc17e2911u},
        {{{'A','2','D','K'}}, 0, 0xe499ec36u},
        {{{'A','2','D','P'}}, 0, 0x41c93aa7u},
        {{{'A','2','D','P'}}, 0, 0x46c1cd9bu},
        {{{'A','2','D','P'}}, 0, 0x9120206fu},
        {{{'A','2','D','P'}}, 0, 0x9628d753u},
    };
    for (const auto& id : previous) {
        const GameQuerySelection sel {GameQueryProfile::Fast, id, true};
        check(nsmb_palette_profile(sel) && !nsmb_player_matrices_profile(sel),
              "Earlier NSMB builds retain ordinary replies");
    }
}

static void check_regional_profiles()
{
    enum Game { DQ4, DQ5, DQ6, DQ9, SPACE, DOGS };
    constexpr struct { GameQueryIdentity id; Game game; } cases[] = {
        {{{{'Y','I','V','E'}}, 0, 0x7e02ab94u}, DQ4},
        {{{{'Y','I','V','J'}}, 0, 0xb4fd141au}, DQ4},
        {{{{'Y','I','V','P'}}, 0, 0xd731205bu}, DQ4},
        {{{{'Y','V','5','E'}}, 0, 0x22681771u}, DQ5},
        {{{{'Y','V','5','J'}}, 0, 0x42a173ffu}, DQ5},
        {{{{'Y','V','5','P'}}, 0, 0x204e24ffu}, DQ5},
        {{{{'Y','V','I','E'}}, 0, 0x8e0b4899u}, DQ6},
        {{{{'Y','V','I','J'}}, 0, 0xebe8070bu}, DQ6},
        {{{{'Y','V','I','P'}}, 0, 0xbf253b94u}, DQ6},
        {{{{'Y','D','Q','E'}}, 0, 0x63c44e2du}, DQ9},
        {{{{'Y','D','Q','J'}}, 0, 0x4891ace3u}, DQ9},
        {{{{'Y','D','Q','P'}}, 0, 0x7083cd8au}, DQ9},
        {{{{'C','6','C','E'}}, 0, 0x7ea972d8u}, SPACE},
        {{{{'C','6','C','J'}}, 0, 0x9e9d02d0u}, SPACE},
        {{{{'C','6','C','P'}}, 0, 0x17eeb520u}, SPACE},
        {{{{'A','D','2','E'}}, 0, 0x3a5bb145u}, DOGS},
        {{{{'A','D','2','J'}}, 0, 0xb996bec2u}, DOGS},
        {{{{'A','D','2','J'}}, 1, 0x3a463e0bu}, DOGS},
        {{{{'A','D','2','K'}}, 0, 0xa9536cbau}, DOGS},
        {{{{'A','D','2','P'}}, 0, 0x20d8f641u}, DOGS},
        {{{{'A','D','3','E'}}, 0, 0xcae6d1acu}, DOGS},
        {{{{'A','D','3','J'}}, 0, 0x67843d47u}, DOGS},
        {{{{'A','D','3','J'}}, 1, 0x0ab932ebu}, DOGS},
        {{{{'A','D','3','K'}}, 0, 0x440ad8c8u}, DOGS},
        {{{{'A','D','3','P'}}, 0, 0xbac31623u}, DOGS},
        {{{{'A','D','5','E'}}, 0, 0xeb50d784u}, DOGS},
        {{{{'A','D','7','E'}}, 0, 0xc2c6fb39u}, DOGS},
        {{{{'A','D','7','P'}}, 0, 0xef6207d3u}, DOGS},
        {{{{'A','D','G','E'}}, 0, 0xefe4446du}, DOGS},
        {{{{'A','D','G','J'}}, 0, 0x5924b865u}, DOGS},
        {{{{'A','D','G','J'}}, 1, 0xdaf438acu}, DOGS},
        {{{{'A','D','G','K'}}, 0, 0x2b4167fau}, DOGS},
        {{{{'A','D','G','P'}}, 0, 0xaf794104u}, DOGS},
    };
    for (const auto& fixture : cases) {
        const auto game = fixture.game;
        auto verify = [game](const GameQuerySelection& selected, bool known) {
            check(matches_game_cartridge(selected, DragonQuestVICartridges) ==
                  (known && (game == DQ4 || game == DQ5 || game == DQ6)), "DragonQuestVI regional profile");
            check(matches_game_cartridge(selected, FieldHashCartridges) ==
                  (known && (game == DQ6)), "FieldHash regional profile");
            check(matches_game_cartridge(selected, WindowRowCartridges) ==
                  (known && (game == DQ6)), "WindowRow regional profile");
            check(matches_game_cartridge(selected, CabinViewCartridges) ==
                  (known && (game == DQ5)), "CabinView regional profile");
            check(matches_game_cartridge(selected, PackedFieldCartridges) ==
                  (known && (game == DQ4 || game == DQ6)), "PackedField regional profile");
            check(matches_game_cartridge(selected, TwoQueryGroupsCartridges) ==
                  (known && (game == DQ9)), "TwoQueryGroups regional profile");
            check(matches_game_cartridge(selected, InactiveBlendCartridges) ==
                  (known && (game == DQ9)), "InactiveBlend regional profile");
            check(matches_game_cartridge(selected, RetainPreparedCartridges) ==
                  (known && (game == DQ4 || game == DQ9)), "RetainPrepared regional profile");
            check(matches_game_cartridge(selected, WordFieldCartridges) ==
                  (known && (game == DQ5)), "WordField regional profile");
            check(matches_game_cartridge(selected, DirectFieldCartridges) ==
                  (known && (game == DQ4 || game == DQ5 || game == DQ6 || game == DQ9)), "DirectField regional profile");
            check(matches_game_cartridge(selected, InfiniteSpaceCartridges) ==
                  (known && (game == SPACE)), "InfiniteSpace regional profile");
            check(matches_game_cartridge(selected, ColumnRunsCartridges) ==
                  (known && (game == DOGS)), "ColumnRuns regional profile");
        };
        GameQuerySelection item {GameQueryProfile::Fast, fixture.id, true};
        verify(item, true);
        verify({GameQueryProfile::Fast, fixture.id, false}, false);
        for (unsigned rev = 0; rev < 256; ++rev) {
            item.identity.revision = static_cast<std::uint8_t>(rev);
            verify(item, rev == fixture.id.revision);
        }
        for (unsigned bit = 0; bit < 32; ++bit) {
            item.identity = fixture.id;
            item.identity.header_crc32 ^= 1u << bit;
            verify(item, false);
        }
        item.identity = fixture.id;
        item.identity.code[3] = '?';
        verify(item, false);
    }
}

int main(int argc, char** argv)
{
    check_regional_profiles();
    check_player_matrices();
    constexpr GameQueryIdentity logic_cartridges[] = {
        {{{'A','M','C','E'}}, 0, 0x62424ee7u},
        {{{'A','M','C','P'}}, 0, 0x6a9adf5fu},
        {{{'A','M','C','J'}}, 0, 0x1d351005u},
    };
    for (const auto& id : logic_cartridges) {
        const GameQuerySelection selected {GameQueryProfile::Fast, id, true};
#if NDS4MISTER_LOGIC_MARKERS
        check(mkds_logic_marker_profile(selected), "exact diagnostic identity");
        check(!mkds_logic_marker_profile({GameQueryProfile::Fast, id, false}), "unknown diagnostic identity");
        check(mkds_approximate_factors_profile(selected) == (id.code[3] == 'E'),
              "diagnostic retains regional interpolation policy");
        auto changed = id;
        ++changed.revision;
        check(!mkds_logic_marker_profile({GameQueryProfile::Fast, changed, true}), "diagnostic revision guard");
        for (unsigned bit = 0; bit < 32; ++bit) {
            changed = id;
            changed.header_crc32 ^= 1u << bit;
            check(!mkds_logic_marker_profile({GameQueryProfile::Fast, changed, true}), "diagnostic CRC guard");
        }
        for (unsigned byte = 0; byte < 4; ++byte) {
            changed = id;
            changed.code[byte] ^= 1;
            check(!mkds_logic_marker_profile({GameQueryProfile::Fast, changed, true}), "diagnostic code guard");
        }
#else
        check(!mkds_approximate_factors_profile(selected), "default helper excludes diagnostic header");
#endif
    }
    const std::uint8_t crc_example[] = {'1','2','3','4','5','6','7','8','9'};
    check(game_query_crc32(crc_example, sizeof(crc_example)) == 0xcbf43926u, "CRC32 vector");
    const GameQueryIdentity conquest0 {{{'V','P','Y','T'}}, 0, 0xca3298a1u};
    const GameQueryIdentity conquest1 {{{'V','P','Y','T'}}, 1, 0x8edad8bbu};
    const GameQueryIdentity nsmb_prepared {{{'A','2','D','E'}}, 0, 0xb380db9bu};
    for (const auto& id : {conquest0, conquest1, nsmb_prepared}) {
        check(dawn_renderer_port_profile({GameQueryProfile::Fast,id,true}), "regional renderer profile");
        check(!dawn_renderer_port_profile({GameQueryProfile::Fast,id,false}), "unidentified game");
        auto changed = id;
        ++changed.revision;
        check(!dawn_renderer_port_profile({GameQueryProfile::Fast,changed,true}), "revision with wrong header");
    }
    for (const auto& id : GoldenSunCartridges)
        check(!dawn_renderer_port_profile({GameQueryProfile::Fast,id,true}), "Golden Sun uses its own display path");
    constexpr GameQueryIdentity regionalPorts[] = {
#include "replay/DawnRendererPortCartridges.inc"
        {{{'Y','G','X','E'}},0,0x1be14a3eu},
        {{{'Y','G','X','P'}},0,0x05635a2bu},
        {{{'Y','G','X','J'}},0,0x63c7d103u},
    };
    for (const auto& id : regionalPorts) {
        const GameQuerySelection selected {GameQueryProfile::Fast,id,true};
        check(dawn_renderer_port_profile(selected), "combined build lost regional renderer");
        check(!mkds_paired_texcoord_profile(selected), "regional renderer inherited Mario Kart arithmetic");
    }
    for (const auto& id : {GameQueryIdentity{{{'A','C','B','E'}},0,0xa9935ea4u},
                          GameQueryIdentity{{{'Y','R','9','E'}},0,0x89d2e308u}}) {
        check(castlevania_sibling_render_profile({GameQueryProfile::Fast,id,true}), "combined build lost Castlevania renderer");
        check(!mkds_paired_texcoord_profile({GameQueryProfile::Fast,id,true}), "Castlevania inherited Mario Kart arithmetic");
    }
    const GameQueryIdentity known {{{'A','C','V','E'}}, 0, 0xc51a7d99u};
    const GameQueryIdentity copRetail {{{'B','D','U','E'}}, 0, 0x496d8bb7u};
    const GameQueryIdentity copPrepared {{{'B','D','U','E'}}, 0, 0x5987715bu};
    for (auto id : {copRetail, copPrepared}) {
        check(matches_game_cartridge({GameQueryProfile::Fast, id, true}, CopStreetCartridges),
              "C.O.P. texture filter recognizes the USA cartridge and prepared image");
        check(!matches_game_cartridge({GameQueryProfile::Fast, id, false}, CopStreetCartridges),
              "unidentified cartridge leaves C.O.P. texture filtering off");
        id.header_crc32 ^= 1;
        check(!matches_game_cartridge({GameQueryProfile::Fast, id, true}, CopStreetCartridges),
              "modified C.O.P. header leaves texture filtering off");
    }
    const GameQueryIdentity bowser {{{'C','L','J','E'}}, 0, 0xfbfb7d89u};
    check(matches_game_cartridge({GameQueryProfile::Fast, bowser, true}, BowserRectangleCartridges),
          "Bowser USA revision 0 row-depth rectangles");
    check(!matches_game_cartridge({GameQueryProfile::Fast, bowser, false}, BowserRectangleCartridges),
          "unidentified Bowser header");
    const GameQueryIdentity bowserRegions[] = {
    {{{'C','L','J','P'}}, 0, 0x5723d818u},
    {{{'C','L','J','J'}}, 0, 0xa1b0ec93u},
    {{{'C','L','J','K'}}, 0, 0x0e00a3a8u},
    };
    for (auto cart : bowserRegions) {
        check(matches_game_cartridge({GameQueryProfile::Fast, cart, true}, BowserRectangleCartridges),
              "Bowser retail region");
        cart.header_crc32 ^= 1u;
        check(!matches_game_cartridge({GameQueryProfile::Fast, cart, true}, BowserRectangleCartridges),
              "Bowser changed regional header");
    }
    auto otherBowser = bowser;
    otherBowser.revision = 1;
    check(!matches_game_cartridge({GameQueryProfile::Fast, otherBowser, true}, BowserRectangleCartridges),
          "unqualified Bowser revision");
    otherBowser = bowser;
    otherBowser.header_crc32 ^= 1u;
    check(!matches_game_cartridge({GameQueryProfile::Fast, otherBowser, true}, BowserRectangleCartridges),
          "different Bowser header");
    const GameQueryIdentity kart {{{'A','M','C','E'}}, 0, 0x388c990cu};
    // This mirrors live GPU3D policy selection, which P018 intersects without
    // adding a geometry member. Keep other games/regions/revisions excluded.
    const auto shadowSingleLayerProfile = [](const GameQuerySelection& selected) {
        return mkds_paired_texcoord_profile(selected) &&
            (mkds_approximate_factors_profile(selected) ||
             gta_approximate_factors_profile(selected) ||
             matches_game_cartridge(selected, CopStreetCartridges));
    };
    for (char region : {'E','P','J','K'}) for (unsigned revision=0;revision<256;++revision)
    for (auto crc : {0x388c990cu,0x04eee567u,0x13579bdfu}) {
        const GameQueryIdentity id {{{'A','M','C',std::uint8_t(region)}},std::uint8_t(revision),crc};
        check(shadowSingleLayerProfile({GameQueryProfile::Fast,id,true})==
              (region=='E' && revision==0 && crc!=0x13579bdfu),
              "native shadow profile escaped qualified MKDS identity");
        check(!shadowSingleLayerProfile({GameQueryProfile::Fast,id,false}),
              "unidentified cartridge admitted native shadow profile");
    }
    for (const auto& id : {known, nsmb_prepared, copRetail, copPrepared,
                          GameQueryIdentity{{{'Y','G','X','E'}},0,0x1be14a3eu}})
        check(!shadowSingleLayerProfile({GameQueryProfile::Fast,id,true}),
              "other game admitted native shadow profile");
    unsigned pairedCases = 0;
    for (char region : {'E','P','J','K'}) for (unsigned revision=0;revision<256;++revision) {
        GameQueryIdentity identity {{{'A','M','C',std::uint8_t(region)}},std::uint8_t(revision),0x13579bdfu};
        check(mkds_paired_texcoord_profile({GameQueryProfile::Fast,identity,true}), "Mario Kart revision not selected");
        check(!dawn_renderer_port_profile({GameQueryProfile::Fast,identity,true}) &&
              !castlevania_sibling_render_profile({GameQueryProfile::Fast,identity,true}), "Mario Kart inherited another renderer profile");
        check(!mkds_paired_texcoord_profile({GameQueryProfile::Fast,identity,false}), "unidentified Mario Kart selected");
        identity.header_crc32 ^= 0xffffffffu;
        check(mkds_paired_texcoord_profile({GameQueryProfile::Fast,identity,true}), "Mario Kart reissue header rejected");
        ++pairedCases;
    }
    for (const char* code : {"A2DE","ACVE","A39E","A39J","AM3P","AMCQ","BMCJ","AMDE","AAAA"}) {
        for(unsigned revision=0;revision<256;++revision) {
            GameQueryIdentity identity {{{std::uint8_t(code[0]),std::uint8_t(code[1]),std::uint8_t(code[2]),std::uint8_t(code[3])}},std::uint8_t(revision),0x388c990cu};
            check(!mkds_paired_texcoord_profile({GameQueryProfile::Fast,identity,true}), "non-retail-Kart code selected");
        }
    }
    std::cout << "MKDS_PAIRED_TEXCOORD_PROFILE_PASS regions=4 revision_combinations=" << pairedCases
              << " unidentified_off=1 other_games_off=1 demos_off=1 reissue_headers=1\n";
    for (const auto crc : {0x388c990cu, 0x04eee567u}) {
        auto prepared = kart; prepared.header_crc32 = crc;
        check(mkds_approximate_factors_profile({GameQueryProfile::Fast,prepared,true}), "tested Kart delivery factors on");
        check(mkds_paired_texcoord_profile({GameQueryProfile::Fast,prepared,true}), "tested Kart delivery paired arithmetic on");
        check(!mkds_approximate_factors_profile({GameQueryProfile::Fast,prepared,false}), "unidentified Kart delivery off");
        for (unsigned bit=0; bit<32; ++bit) {
            auto wrong=prepared; wrong.header_crc32 ^= 1u<<bit;
            check(!mkds_approximate_factors_profile({GameQueryProfile::Fast,wrong,true}), "changed Kart delivery off");
        }
        for (unsigned revision=1; revision<256; ++revision) {
            auto wrong=prepared; wrong.revision=revision;
            check(!mkds_approximate_factors_profile({GameQueryProfile::Fast,wrong,true}), "unqualified Kart delivery revision off");
        }
    }
    check(mkds_approximate_factors_profile({GameQueryProfile::Fast,kart,true}), "tested Kart factors on");
    check(!mkds_approximate_factors_profile({GameQueryProfile::Fast,kart,false}), "unidentified Kart factors off");
    check(!mkds_approximate_factors_profile({GameQueryProfile::Fast,known,true}), "Dawn factors off");
    for(unsigned bit=0;bit<32;++bit) {
        auto changed=kart;changed.header_crc32^=1u<<bit;
        check(!mkds_approximate_factors_profile({GameQueryProfile::Fast,changed,true}), "changed Kart CRC off");
    }
    for(unsigned byte=0;byte<4;++byte)for(unsigned value=0;value<256;++value) {
        if(value==kart.code[byte])continue;
        auto changed=kart;changed.code[byte]=value;
        check(!mkds_approximate_factors_profile({GameQueryProfile::Fast,changed,true}), "changed Kart code off");
    }
    for(unsigned revision=1;revision<256;++revision) {
        auto changed=kart;changed.revision=revision;
        check(!mkds_approximate_factors_profile({GameQueryProfile::Fast,changed,true}), "unqualified Kart revision off");
    }
    std::cout << "MKDS_APPROX_PROFILE_PASS retail_profiles=1 prepared_profiles=1 mutations=1881 unidentified_off=1 other_games_off=1\n";
    const GameQueryIdentity gta_regions[] = {
        {{{'Y','G','X','E'}}, 0, 0x1be14a3eu},
        {{{'Y','G','X','P'}}, 0, 0x05635a2bu},
        {{{'Y','G','X','J'}}, 0, 0x63c7d103u},
    };
    for (const auto& gta : gta_regions) {
        for (auto profile : {gta_approximate_factors_profile, gta_compressed_palette_range_profile, gta_texture_opacity_profile}) {
            check(profile({GameQueryProfile::Fast,gta,true}), "GTA factors on");
            check(!profile({GameQueryProfile::Fast,gta,false}), "unidentified GTA off");
            check(!profile({GameQueryProfile::Fast,known,true}) &&
                  !profile({GameQueryProfile::Fast,kart,true}), "GTA policy excludes other games");
            check(!dawn_lighting_result_reuse_profile({GameQueryProfile::Fast,gta,true}), "GTA lighting cache stays off");
            check(game_query_prefix_mode(select_game_query_profile(gta)) == 2u, "GTA query timing unchanged");
            for(unsigned bit=0;bit<32;++bit) {
                auto changed=gta;changed.header_crc32^=1u<<bit;
                check(!profile({GameQueryProfile::Fast,changed,true}), "changed GTA CRC off");
            }
            for(unsigned byte=0;byte<4;++byte)for(unsigned value=0;value<256;++value) {
                if(value==gta.code[byte])continue;
                auto changed=gta;changed.code[byte]=value;
                check(!profile({GameQueryProfile::Fast,changed,true}), "changed GTA code off");
            }
            for(unsigned revision=1;revision<256;++revision) {
                auto changed=gta;changed.revision=revision;
                check(!profile({GameQueryProfile::Fast,changed,true}), "unqualified GTA revision off");
            }
        }
    }
    std::cout << "GTA_APPROX_PROFILE_PASS retail_profiles=3 mutations=3921 unidentified_off=1 lighting_cache_off=1 query_timing_unchanged=1\n";
    std::cout << "GTA_OPACITY_PROFILE_PASS retail_profiles=3 mutations=3921 unidentified_off=1 other_games_off=1\n";
    std::cout << "GTA_PALETTE_PROFILE_PASS retail_profiles=3 mutations=3921 unidentified_off=1 other_games_off=1\n";
    const GameQueryIdentity resident_evil_regions[] = {
        {{{'A','B','H','E'}}, 0, 0xc7e5cdf1u},
        {{{'A','B','H','P'}}, 0, 0x34b87b43u},
        {{{'A','B','H','J'}}, 0, 0x244cb079u},
    };
    for (const auto& resident_evil : resident_evil_regions) {
        for (auto profile : {resident_evil_paired_a_profile, resident_evil_background_profile}) {
            check(profile({GameQueryProfile::Fast,resident_evil,true}), "Resident Evil render profile on");
            check(!profile({GameQueryProfile::Fast,resident_evil,false}), "unidentified Resident Evil off");
            check(!profile({GameQueryProfile::Fast,known,true}) &&
                  !profile({GameQueryProfile::Fast,kart,true}), "other game render profile off");
            for(unsigned bit=0;bit<32;++bit) {
                auto changed=resident_evil;changed.header_crc32^=1u<<bit;
                check(!profile({GameQueryProfile::Fast,changed,true}), "changed Resident Evil CRC off");
            }
            for(unsigned byte=0;byte<4;++byte)for(unsigned value=0;value<256;++value) {
                if(value==resident_evil.code[byte])continue;
                auto changed=resident_evil;changed.code[byte]=value;
                check(!profile({GameQueryProfile::Fast,changed,true}), "changed Resident Evil code off");
            }
            for(unsigned revision=1;revision<256;++revision) {
                auto changed=resident_evil;changed.revision=revision;
                check(!profile({GameQueryProfile::Fast,changed,true}), "unqualified Resident Evil revision off");
            }
        }
        check(!mkds_approximate_factors_profile({GameQueryProfile::Fast,resident_evil,true}), "Resident Evil keeps exact perspective factors");
    }
    std::cout << "RE_BACKGROUND_PROFILE_PASS retail_profiles=3 mutations=3921 unidentified_off=1 other_games_off=1 exact_factors=1\n";
    for(bool qualified : {false,true}) {
        check(paired_a_cache_enabled(qualified,nullptr)==qualified &&
              paired_a_cache_enabled(qualified,"auto")==qualified &&
              paired_a_cache_enabled(qualified,"invalid")==qualified &&
              paired_a_cache_enabled(qualified,"")==qualified, "paired A default selection");
        check(!paired_a_cache_enabled(qualified,"0") && paired_a_cache_enabled(qualified,"1"), "paired A explicit overrides");
    }
    std::cout << "RE_PAIRED_A_PROFILE_PASS retail_profiles=3 mutations=3921 unidentified_off=1 other_games_off=1 overrides=1\n";
    const GameQueryIdentity lighting_regions[] = {
        known,
        {{{'A','C','V','P'}}, 0, 0x6396d24cu},
        {{{'A','C','V','J'}}, 1, 0x65777634u},
    };
    for(const auto& id:lighting_regions) {
        check(dawn_lighting_result_reuse_profile({GameQueryProfile::Fast,id,true}), "Dawn lighting exact retail identity on");
        check(!dawn_lighting_result_reuse_profile({GameQueryProfile::CastlevaniaDosUsRevision0,id,false}), "Dawn lighting unidentified off");
        for(unsigned bit=0;bit<32;++bit) {
            auto changed=id;changed.header_crc32^=1u<<bit;
            check(!dawn_lighting_result_reuse_profile({GameQueryProfile::CastlevaniaDosUsRevision0,changed,true}), "Dawn lighting changed CRC off");
        }
        for(unsigned byte=0;byte<4;++byte)for(unsigned value=0;value<256;++value) {
            if(value==id.code[byte])continue;
            auto changed=id;changed.code[byte]=value;
            check(!dawn_lighting_result_reuse_profile({GameQueryProfile::CastlevaniaDosUsRevision0,changed,true}), "Dawn lighting changed code off");
        }
        for(unsigned rev=0;rev<256;++rev) {
            if(rev==id.revision)continue;
            auto changed=id;changed.revision=rev;
            check(!dawn_lighting_result_reuse_profile({GameQueryProfile::CastlevaniaDosUsRevision0,changed,true}), "Dawn lighting changed revision off");
        }
    }
    check(!dawn_lighting_result_reuse_profile({GameQueryProfile::Fast,{{{'A','5','9','E'}},0,0xa228cd45u},true}), "Dawn kiosk demo excluded");
    std::cout << "DAWN_LIGHTING_REUSE_PROFILE_PASS retail_profiles=3 mutations=3921 unidentified_off=1 demo_off=1\n";
    for(const auto& id:lighting_regions) {
        check(dawn_opaque_3d_seed_profile({GameQueryProfile::Fast,id,true}), "Dawn opaque seed exact retail identity on");
        check(!dawn_opaque_3d_seed_profile({GameQueryProfile::CastlevaniaDosUsRevision0,id,false}), "Dawn opaque seed unidentified off");
        for(unsigned bit=0;bit<32;++bit) {
            auto changed=id;changed.header_crc32^=1u<<bit;
            check(!dawn_opaque_3d_seed_profile({GameQueryProfile::CastlevaniaDosUsRevision0,changed,true}), "Dawn opaque seed changed CRC off");
        }
        for(unsigned byte=0;byte<4;++byte)for(unsigned value=0;value<256;++value) {
            if(value==id.code[byte])continue;
            auto changed=id;changed.code[byte]=value;
            check(!dawn_opaque_3d_seed_profile({GameQueryProfile::CastlevaniaDosUsRevision0,changed,true}), "Dawn opaque seed changed code off");
        }
        for(unsigned rev=0;rev<256;++rev) {
            if(rev==id.revision)continue;
            auto changed=id;changed.revision=rev;
            check(!dawn_opaque_3d_seed_profile({GameQueryProfile::CastlevaniaDosUsRevision0,changed,true}), "Dawn opaque seed changed revision off");
        }
    }
    check(!dawn_opaque_3d_seed_profile({GameQueryProfile::Fast,{{{'A','5','9','E'}},0,0xa228cd45u},true}), "Dawn kiosk demo excluded");
    std::cout << "DAWN_OPAQUE_SEED_PROFILE_PASS retail_profiles=3 mutations=3921 unidentified_off=1 demo_off=1\n";
    const GameQueryIdentity portrait {{{'A','C','B','E'}}, 0, 0xa9935ea4u};
    const GameQueryIdentity dawn_regions[] = {
        {{{'A','C','V','P'}}, 0, 0x6396d24cu},
        {{{'A','C','V','J'}}, 1, 0x65777634u},
    };
    for (const auto& identity : dawn_regions) {
        const GameQuerySelection selected {select_game_query_profile(identity), identity, true};
        check(dawn_regional_raster_only_profile(selected), "regional Dawn raster enabled");
        check(game_query_prefix_mode(selected.profile) == 2 &&
              !castlevania_integral_texture_profile(selected) &&
              !portrait_sprite_raster_profile(selected) &&
              !ecclesia_sprite_raster_profile(selected) &&
              !ffta2_raster_only_profile(selected) &&
              !automatic_movie_receiver_profile(selected),
              "regional Dawn must retain independent query, replay and movie policies");
        check(!dawn_regional_raster_only_profile({selected.profile, identity, false}),
              "Dawn raster requires identified header");
        for (unsigned bit = 0; bit < 32; ++bit) {
            auto changed = identity; changed.header_crc32 ^= 1u << bit;
            check(!dawn_regional_raster_only_profile({selected.profile, changed, true}),
                  "modified Dawn fingerprint falls back");
        }
        for (unsigned byte = 0; byte < 4; ++byte)
            for (unsigned value = 0; value < 256; ++value) {
                if (value == identity.code[byte]) continue;
                auto changed = identity; changed.code[byte] = value;
                check(!dawn_regional_raster_only_profile({selected.profile, changed, true}),
                      "wrong Dawn code/fingerprint falls back");
            }
        for (unsigned revision = 0; revision < 256; ++revision) {
            if (revision == identity.revision) continue;
            auto changed = identity; changed.revision = revision;
            check(!dawn_regional_raster_only_profile({selected.profile, changed, true}),
                  "unknown Dawn revision falls back");
        }
    }
    const GameQueryIdentity demo {{{'A','5','9','E'}}, 0, 0xa228cd45u};
    for (const auto& identity : {known, portrait, demo})
        check(!dawn_regional_raster_only_profile({GameQueryProfile::Fast, identity, true}),
              "USA Dawn, unrelated games and kiosk demo retain existing policy");
    std::cout << "DAWN_REGIONAL_RASTER_PROFILE_PASS regions=2 mutations=2614 other_policies_unchanged=1\n";
    const GameQueryIdentity ffta2_regions[] = {
        {{{'A','6','F','E'}}, 0, 0x8c766dbbu},
        {{{'A','6','F','P'}}, 0, 0x7a72b5f0u},
        {{{'A','6','F','J'}}, 0, 0xc724dea9u},
    };
    for (const auto& ffta2 : ffta2_regions) {
        check(ffta2_raster_only_profile({GameQueryProfile::Fast, ffta2, true}),
              "exact FFTA2 retail identity enables its raster choice");
        check(game_query_prefix_mode(select_game_query_profile(ffta2)) == 2 &&
              !castlevania_integral_texture_profile({GameQueryProfile::Fast, ffta2, true}) &&
              !portrait_sprite_raster_profile({GameQueryProfile::Fast, ffta2, true}) &&
              !ecclesia_sprite_raster_profile({GameQueryProfile::Fast, ffta2, true}) &&
              !automatic_movie_receiver_profile({GameQueryProfile::Fast, ffta2, true}),
              "FFTA2 retains fast queries and independent service/movie policies");
        check(!ffta2_raster_only_profile({GameQueryProfile::Fast, ffta2, false}),
              "unidentified FFTA2 header retains existing raster choice");
        for (unsigned bit = 0; bit < 32; ++bit) {
            auto changed = ffta2; changed.header_crc32 ^= 1u << bit;
            check(!ffta2_raster_only_profile({GameQueryProfile::Fast, changed, true}),
                  "changed FFTA2 header falls back");
        }
        for (unsigned byte = 0; byte < 4; ++byte) {
            for (unsigned value = 0; value < 256; ++value) {
                if (value == ffta2.code[byte]) continue;
                auto changed = ffta2; changed.code[byte] = value;
                check(!ffta2_raster_only_profile({GameQueryProfile::Fast, changed, true}),
                      "wrong code/header combination falls back");
            }
        }
        for (unsigned revision = 1; revision < 256; ++revision) {
            auto changed = ffta2; changed.revision = revision;
            check(!ffta2_raster_only_profile({GameQueryProfile::Fast, changed, true}),
                  "unknown FFTA2 revision falls back");
        }
    }
    check(!ffta2_raster_only_profile({GameQueryProfile::Fast, known, true}) &&
          !ffta2_raster_only_profile({GameQueryProfile::Fast, portrait, true}),
          "other games retain their raster choices");
    std::cout << "FFTA2_RASTER_ONLY_PROFILE_PASS regions=3 unknown_off=1 query_fast=1\n";
    check(portrait_sprite_raster_profile({GameQueryProfile::Fast, portrait, true}),
          "Portrait exact raster identity");
    check(select_game_query_profile(portrait) == GameQueryProfile::Fast &&
          !castlevania_integral_texture_profile({GameQueryProfile::Fast, portrait, true}),
          "Portrait must not inherit Dawn query or runtime policy");
    check(!portrait_sprite_raster_profile({GameQueryProfile::Fast, portrait, false}) &&
          !portrait_sprite_raster_profile({GameQueryProfile::Fast, known, true}),
          "unidentified and other cartridges keep their existing raster policy");
    for (unsigned bit = 0; bit < 32; ++bit) {
        auto changed = portrait; changed.header_crc32 ^= 1u << bit;
        check(!portrait_sprite_raster_profile({GameQueryProfile::Fast, changed, true}),
              "changed Portrait header must use fallback");
    }
    for (unsigned byte = 0; byte < 4; ++byte) {
        auto changed = portrait; changed.code[byte] ^= 1;
        check(!portrait_sprite_raster_profile({GameQueryProfile::Fast, changed, true}),
              "changed Portrait code must use fallback");
    }
    auto revised_portrait = portrait; ++revised_portrait.revision;
    check(!portrait_sprite_raster_profile({GameQueryProfile::Fast, revised_portrait, true}),
          "untested Portrait revision must use fallback");
    const GameQueryIdentity ecclesia[] = {
        {{{'Y','R','9','E'}}, 0, 0x89d2e308u}, {{{'Y','R','9','E'}}, 0, 0x483c0674u},
        {{{'Y','R','9','P'}}, 0, 0x937e153fu}, {{{'Y','R','9','P'}}, 0, 0xa1ec237au},
        {{{'Y','R','9','J'}}, 0, 0x6e9bc11du}, {{{'Y','R','9','J'}}, 0, 0x2858119fu},
        {{{'Y','R','9','K'}}, 0, 0xc52083bcu}, {{{'Y','R','9','K'}}, 0, 0x445983c3u},
    };
    for (unsigned i = 0; i < 8; ++i) {
        const auto& identity = ecclesia[i];
        check(ecclesia_sprite_raster_profile({GameQueryProfile::Fast, identity, true}),
              "every qualified Ecclesia retail/prepared image enables gameplay policy");
        check(automatic_movie_receiver_profile({GameQueryProfile::Fast, identity, true}) == bool(i & 1),
              "only prepared Ecclesia images enable the movie receiver");
        check(!ecclesia_sprite_raster_profile({GameQueryProfile::Fast, identity, false}) &&
              !automatic_movie_receiver_profile({GameQueryProfile::Fast, identity, false}),
              "Ecclesia requires a stable identified header");
        check(game_query_prefix_mode(select_game_query_profile(identity)) == 2 &&
              !portrait_sprite_raster_profile({GameQueryProfile::Fast, identity, true}),
              "Ecclesia retains its independent query policy");
        for (unsigned bit = 0; bit < 32; ++bit) {
            auto changed = identity; changed.header_crc32 ^= 1u << bit;
            check(!ecclesia_sprite_raster_profile({GameQueryProfile::Fast, changed, true}) &&
                  !automatic_movie_receiver_profile({GameQueryProfile::Fast, changed, true}),
                  "changed Ecclesia header must use fallback");
        }
        for (unsigned byte = 0; byte < 4; ++byte) {
            auto changed = identity; changed.code[byte] ^= 1;
            check(!ecclesia_sprite_raster_profile({GameQueryProfile::Fast, changed, true}) &&
                  !automatic_movie_receiver_profile({GameQueryProfile::Fast, changed, true}),
                  "changed Ecclesia code must use fallback");
        }
        for (unsigned revision = 1; revision < 256; ++revision) {
            auto changed = identity; changed.revision = revision;
            check(!ecclesia_sprite_raster_profile({GameQueryProfile::Fast, changed, true}) &&
                  !automatic_movie_receiver_profile({GameQueryProfile::Fast, changed, true}),
                  "untested Ecclesia revision must use fallback");
        }
    }
    check(!ecclesia_sprite_raster_profile({GameQueryProfile::Fast, portrait, true}),
          "other games must not inherit Ecclesia gameplay policy");
    std::cout << "ECCLESIA_REGIONS_PASS regions=4 retail_and_prepared_headers=8 unknown_off=1\n";
    check(game_query_prefix_mode(select_game_query_profile(known)) == 0, "known identity");
    check(castlevania_integral_texture_profile({GameQueryProfile::Fast, known, true}),
          "Castlevania raster choice is independent of query mode");
    check(!castlevania_integral_texture_profile({GameQueryProfile::CastlevaniaDosUsRevision0, known, false}),
          "unidentified raster choice defaults off");
    for (unsigned i = 0; i < 4; ++i) {
        auto other = known; other.code[i] ^= 1;
        check(select_game_query_profile(other) == GameQueryProfile::Fast, "code mismatch");
        check(!castlevania_integral_texture_profile({GameQueryProfile::CastlevaniaDosUsRevision0, other, true}),
              "code mismatch must not inherit Castlevania raster choice");
    }
    auto other = known; ++other.revision;
    check(select_game_query_profile(other) == GameQueryProfile::Fast, "revision mismatch");
    check(!castlevania_integral_texture_profile({GameQueryProfile::Fast, other, true}), "raster revision mismatch");
    other = known; other.header_crc32 ^= 1;
    check(select_game_query_profile(other) == GameQueryProfile::Fast, "header mismatch");
    check(!castlevania_integral_texture_profile({GameQueryProfile::Fast, other, true}), "raster header mismatch");
    check(read_game_query_profile([](GameQueryHeader&) { return false; }).profile ==
          GameQueryProfile::Fast, "read failure default");
    unsigned calls = 0;
    auto raced = read_game_query_profile([&](GameQueryHeader& h) { h[0] = ++calls; return true; });
    check(!raced.identified && raced.profile == GameQueryProfile::Fast, "changing header default");
    check(!castlevania_integral_texture_profile(raced), "changing header disables raster shortcut");
    check(!ffta2_raster_only_profile(raced), "changing header disables FFTA2 raster choice");
    check(!dawn_regional_raster_only_profile(raced), "changing header disables Dawn regional raster");
    check(!mkds_approximate_factors_profile(raced), "changing header disables approximate factors");
    calls = 0;
    auto short_second = read_game_query_profile([&](GameQueryHeader&) { return ++calls == 1; });
    check(!short_second.identified && short_second.profile == GameQueryProfile::Fast, "second read failure");
    check(!castlevania_integral_texture_profile(short_second), "failed second read disables raster shortcut");
    check(!ffta2_raster_only_profile(short_second), "failed second read disables FFTA2 raster choice");
    check(!dawn_regional_raster_only_profile(short_second), "failed second read disables Dawn regional raster");
    check(!mkds_approximate_factors_profile(short_second), "failed second read disables approximate factors");
    check(!automatic_movie_receiver_profile(raced) &&
          !automatic_movie_receiver_profile(short_second), "unstable identity disables movie receiver");
    check(!automatic_movie_receiver_profile({GameQueryProfile::Fast, known, true}),
          "Castlevania guest-only optimization does not enable movie receiver");
    const GameQueryIdentity ffiii_prepared[] = {
        {{{'A','F','F','E'}}, 0, 0x83d5740du},
        {{{'A','F','F','P'}}, 0, 0x08e22670u},
        {{{'A','F','F','J'}}, 0, 0xdecdd0b6u},
    };
    for (auto id : ffiii_prepared) {
        const GameQuerySelection prepared {GameQueryProfile::Fast, id, true};
        check(matches_game_cartridge(prepared, FinalFantasyIIICartridges) &&
              automatic_movie_receiver_profile(prepared), "FFIII retains gameplay and movie policies");
        id.header_crc32 ^= 1;
        check(!automatic_movie_receiver_profile({GameQueryProfile::Fast, id, true}),
              "unqualified FFIII header uses the original movie path");
    }
    const GameQueryIdentity movies[] = {
        {{{'B','2','K','J'}}, 0, 0x35d423a3u},
        {{{'B','2','K','J'}}, 0, 0xa909af4au},
        {{{'Y','Q','U','E'}}, 0, 0x93bba687u},
        {{{'B','M','T','E'}}, 0, 0xae6c8af6u},
        {{{'A','X','F','E'}}, 0, 0x4fa8f939u},
        {{{'Y','W','S','E'}}, 0, 0x28886fdau},
        {{{'Y','Q','U','P'}}, 0, 0x61413913u},
        {{{'Y','Q','U','J'}}, 0, 0x8e64c114u},
        {{{'A','X','F','P'}}, 0, 0xeaf70a5fu},
        {{{'A','X','F','J'}}, 0, 0x743ad9b4u},
        {{{'C','S','N','P'}}, 0, 0x00d6c211u},
        {{{'C','5','R','J'}}, 0, 0xabea3452u},
        {{{'B','M','T','J'}}, 0, 0xef046fccu},
        {{{'A','C','B','E'}}, 0, 0x2b8de1e5u},
        {{{'A','C','B','P'}}, 0, 0x6a6a7703u},
        {{{'A','C','B','J'}}, 0, 0xc16c5c05u},
        {{{'A','C','B','J'}}, 1, 0x903e2dbeu},
        {{{'A','R','F','E'}}, 0, 0x77721a8du},
    };
    for (const auto& movie : movies) {
        check(automatic_movie_receiver_profile({GameQueryProfile::Fast, movie, true}),
              "qualified virtual header enables receiver");
        check(!automatic_movie_receiver_profile({GameQueryProfile::Fast, movie, false}),
              "missing header does not inherit movie receiver");
        auto changed = movie; ++changed.revision;
        check(!automatic_movie_receiver_profile({GameQueryProfile::Fast, changed, true}),
              "other revision disables movie receiver");
        changed = movie; changed.header_crc32 ^= 1;
        check(!automatic_movie_receiver_profile({GameQueryProfile::Fast, changed, true}),
              "other header disables movie receiver");
        for (unsigned byte = 0; byte < 4; ++byte) {
            changed = movie; changed.code[byte] ^= 1;
            check(!automatic_movie_receiver_profile({GameQueryProfile::Fast, changed, true}),
                  "other game disables movie receiver");
        }
    }
    check(portrait_sprite_raster_profile({GameQueryProfile::Fast, movies[13], true}),
          "prepared Portrait USA retains its qualified gameplay policy");
    for (unsigned i = 14; i < 17; ++i)
        check(!portrait_sprite_raster_profile({GameQueryProfile::Fast, movies[i], true}),
              "regional Portrait keeps its existing query policy");
    check(!automatic_movie_receiver_profile({GameQueryProfile::Fast, {{{'A','R','F','E'}}, 0, 0x30068002u}, true}),
          "unprepared Rune Factory uses the cartridge decoder");
    std::cout << "MOVIE_RECEIVER_PROFILE_PASS qualified_headers=18 unknown_off=1 reset_default_off=1\n";

    constexpr GameQueryIdentity siblings[] = {
        {{{'A','C','B','E'}}, 0, 0xa9935ea4u}, {{{'A','C','B','E'}}, 0, 0x2b8de1e5u},
        {{{'A','C','B','P'}}, 0, 0x986730bcu}, {{{'A','C','B','P'}}, 0, 0x6a6a7703u},
        {{{'A','C','B','J'}}, 0, 0x1f4abb85u}, {{{'A','C','B','J'}}, 0, 0xc16c5c05u},
        {{{'A','C','B','J'}}, 1, 0x7fea1d6fu}, {{{'A','C','B','J'}}, 1, 0x903e2dbeu},
        {{{'Y','R','9','E'}}, 0, 0x89d2e308u}, {{{'Y','R','9','E'}}, 0, 0x483c0674u},
        {{{'Y','R','9','P'}}, 0, 0x937e153fu}, {{{'Y','R','9','P'}}, 0, 0xa1ec237au},
        {{{'Y','R','9','J'}}, 0, 0x6e9bc11du}, {{{'Y','R','9','J'}}, 0, 0x2858119fu},
        {{{'Y','R','9','K'}}, 0, 0xc52083bcu}, {{{'Y','R','9','K'}}, 0, 0x445983c3u},
    };
    for (const auto& id : siblings) {
        check(castlevania_sibling_render_profile({GameQueryProfile::Fast, id, true}),
              "Portrait and Ecclesia retail and movie-prepared headers select renderer caches");
        check(!castlevania_sibling_render_profile({GameQueryProfile::Fast, id, false}),
              "unidentified cartridges keep default caches");
        for (unsigned bit = 0; bit < 32; ++bit) {
            auto changed = id;
            changed.header_crc32 ^= 1u << bit;
            check(!castlevania_sibling_render_profile({GameQueryProfile::Fast, changed, true}),
                  "changed Castlevania header keeps generic rendering");
        }
        auto changed = id;
        ++changed.revision;
        check(!castlevania_sibling_render_profile({GameQueryProfile::Fast, changed, true}),
              "new cartridge revision must be qualified separately");
    }
    check(!castlevania_sibling_render_profile({GameQueryProfile::Fast, known, true}),
          "Dawn retains its own renderer policy");
    std::cout << "CASTLEVANIA_SIBLING_RENDER_PASS retail=8 prepared=8\n";

    // Optional private fixtures stay outside the source tree and release.
    if (argc == 3 || argc == 5 || argc == 6) {
        const auto cast = load_header(argv[1]);
        const auto nsmb = load_header(argv[2]);
        const GameQueryHeader unknown {};
        for (const auto* header : {&cast, &nsmb, &unknown, &cast, &cast, &nsmb}) {
            auto selected = read_game_query_profile([&](GameQueryHeader& out) { out = *header; return true; });
            check(selected.identified, "stable header read");
            check(game_query_prefix_mode(selected.profile) == (header == &cast ? 0u : 2u), "reload/reset choice");
            check(castlevania_integral_texture_profile(selected) == (header == &cast), "reload/reset raster choice");
        }
        for (std::size_t byte = 0; byte < cast.size(); ++byte) {
            auto changed = cast; changed[byte] ^= 1;
            check(select_game_query_profile(game_query_identity(changed)) == GameQueryProfile::Fast,
                  "modified header must default fast");
        }
        calls = 0;
        auto switched = read_game_query_profile([&](GameQueryHeader& out) { out = ++calls == 1 ? cast : nsmb; return true; });
        check(!switched.identified && switched.profile == GameQueryProfile::Fast, "ROM changed during identification");
        std::cout << "GAME_QUERY_PROFILE_FIXTURES_PASS reload_reset_sequence=6 changed_bytes=352 cast=ordered nsmb=fast\n";
        if (argc >= 5) {
            const auto europe = load_header(argv[3]), japan = load_header(argv[4]);
            for (const auto* header : {&europe, &japan, &cast, &nsmb, &europe, &unknown, &japan}) {
                const auto selected = read_game_query_profile([&](GameQueryHeader& out) { out = *header; return true; });
                check(dawn_lighting_result_reuse_profile(selected) == (header == &cast || header == &europe || header == &japan),
                      "real Dawn lighting selection across reloads");
                check(dawn_opaque_3d_seed_profile(selected) == (header == &cast || header == &europe || header == &japan),
                      "real Dawn opaque seed selection across reloads");
                check(dawn_regional_raster_only_profile(selected) == (header == &europe || header == &japan),
                      "real Dawn headers select regional raster across reloads");
                check(game_query_prefix_mode(selected.profile) == (header == &cast ? 0u : 2u),
                      "regional raster must not change real-header query policy");
            }
            for (const auto* header : {&europe, &japan})
                for (std::size_t byte = 0; byte < header->size(); ++byte) {
                    auto changed = *header; changed[byte] ^= 1;
                    const auto selected = read_game_query_profile([&](GameQueryHeader& out) { out = changed; return true; });
                    check(!dawn_regional_raster_only_profile(selected), "changed real Dawn header falls back");
                    check(!dawn_lighting_result_reuse_profile(selected), "changed Dawn header lighting falls back");
                }
            calls = 0;
            auto changed = read_game_query_profile([&](GameQueryHeader& out) { out = ++calls == 1 ? europe : japan; return true; });
            check(!changed.identified && !dawn_regional_raster_only_profile(changed) && !dawn_lighting_result_reuse_profile(changed),
                  "regional ROM switch during identification falls back");
            std::cout << "DAWN_REGIONAL_HEADER_FIXTURES_PASS reloads=7 changed_bytes=704 torn_read=1\n";
        }
        if (argc == 6) {
            const auto mkds=load_header(argv[5]);
            for(const auto* header : {&mkds,&nsmb,&cast,&unknown,&mkds,&nsmb}) {
                const auto selected=read_game_query_profile([&](GameQueryHeader& out){out=*header;return true;});
                check(mkds_approximate_factors_profile(selected)==(header==&mkds), "real Kart header reload/reset choice");
            }
            for(std::size_t byte=0;byte<mkds.size();++byte) {
                auto changed=mkds;changed[byte]^=1;
                const auto selected=read_game_query_profile([&](GameQueryHeader& out){out=changed;return true;});
                check(!mkds_approximate_factors_profile(selected), "changed real Kart header falls back");
            }
            calls=0;
            const auto torn=read_game_query_profile([&](GameQueryHeader& out){out=++calls==1?mkds:nsmb;return true;});
            check(!mkds_approximate_factors_profile(torn), "torn Kart header falls back");
            std::cout << "MKDS_APPROX_HEADER_FIXTURES_PASS reloads=6 changed_bytes=352 torn_read=1\n";
        }
    } else check(argc == 1, "usage: test [castlevania-header nsmb-header [dawn-europe-header dawn-japan-header [mkds-header]]]");
    // Region selection is tied to the prepared image. Test the modes
    // without player matrices independently of the default combined mode.
    constexpr GameQueryIdentity materialOnly[] = {
        {{{'A','2','D','E'}}, 0, 0x6f1b4497u},
        {{{'A','2','D','E'}}, 0, 0xfc48b9beu},
        {{{'A','2','D','P'}}, 0, 0x76d2b643u},
        {{{'A','2','D','P'}}, 0, 0xa1335bb7u},
        {{{'A','2','D','J'}}, 0, 0xa0ef2ffbu},
        {{{'A','2','D','J'}}, 0, 0x0de5a4c7u},
        {{{'A','2','D','K'}}, 0, 0x8c7f892fu},
        {{{'A','2','D','K'}}, 0, 0x511ea4a6u},
    };
    for (auto id : materialOnly) {
        const GameQuerySelection s{GameQueryProfile::Fast, id, true};
        check(nsmb_palette_profile(s) && nsmb_material_vector_profile(s) &&
              !nsmb_player_matrices_profile(s), "NSMB material-only profile");
    }
    static_assert(sizeof(JohtoCartridges)/sizeof(GameQueryIdentity) == 16);
    static_assert(sizeof(PlatinumFieldCartridges)/sizeof(GameQueryIdentity) == 9);
    static_assert(sizeof(DiamondPearlFieldCartridges)/sizeof(GameQueryIdentity) == 20);
    static_assert(sizeof(UnovaSequelCartridges)/sizeof(GameQueryIdentity) == 14);
    for (const auto& id : UnovaSequelCartridges) {
        GameQuerySelection s{GameQueryProfile::Fast, id, true};
        check(matches_game_cartridge(s, UnovaSequelCartridges) &&
              !unova_field_profile(s), "keep sequels separate from original games");
        s.identity.header_crc32 ^= 1;
        check(!matches_game_cartridge(s, UnovaSequelCartridges), "reject altered sequel header");
    }
    check(japanese_revision_one_crc({{{'A','D','A','J'}},1,0})==0xe2a6a6cfu &&
          japanese_revision_one_crc({{{'A','P','A','J'}},1,0})==0x9f9c293du &&
          !japanese_revision_one_crc({{{'A','P','A','J'}},0,0}) &&
          !japanese_revision_one_crc({{{'A','D','A','E'}},1,0}), "Japanese revision guard");
    std::cout << "GAME_QUERY_PROFILE_PASS exact_identity=1 unknown_fast=1 read_fail_fast=1 torn_fast=1\n";
}
