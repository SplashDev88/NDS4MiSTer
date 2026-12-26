// SPDX-License-Identifier: GPL-3.0-or-later
#pragma once

#include <array>
#include <cstddef>
#include <cstdint>

namespace nds4mister::replay {

// Private standalone experiment, tracked in GitHub issue #41. This is a
// session-start choice, never a live toggle of partially tracked matrix state.
using GameQueryHeader = std::array<std::uint8_t, 0x160>;
struct GameQueryIdentity {
    std::array<std::uint8_t, 4> code {};
    std::uint8_t revision = 0;
    std::uint32_t header_crc32 = 0;
};
enum class GameQueryProfile { Fast, CastlevaniaDosUsRevision0 };

inline std::uint32_t game_query_crc32(const std::uint8_t* data, std::size_t size)
{
    std::uint32_t crc = 0xffffffffu;
    for (std::size_t i = 0; i < size; ++i) {
        crc ^= data[i];
        for (unsigned bit = 0; bit < 8; ++bit)
            crc = (crc >> 1) ^ (0xedb88320u & (0u - (crc & 1u)));
    }
    return ~crc;
}

inline GameQueryIdentity game_query_identity(const GameQueryHeader& header)
{
    return {{{header[12], header[13], header[14], header[15]}}, header[30],
            game_query_crc32(header.data(), header.size())};
}

inline GameQueryProfile select_game_query_profile(const GameQueryIdentity& id)
{
    // Exact header fingerprint of the tested USA cartridge, not its filename
    // or title prefix. Other regions, revisions and headers retain fast replies.
    if (id.code == std::array<std::uint8_t, 4>{{'A','C','V','E'}} &&
        id.revision == 0 && id.header_crc32 == 0xc51a7d99u)
        return GameQueryProfile::CastlevaniaDosUsRevision0;
    return GameQueryProfile::Fast;
}

inline unsigned game_query_prefix_mode(GameQueryProfile profile)
{
    return profile == GameQueryProfile::CastlevaniaDosUsRevision0 ? 0u : 2u;
}

inline const char* game_query_profile_name(GameQueryProfile profile)
{
    return profile == GameQueryProfile::CastlevaniaDosUsRevision0 ?
        "castlevania-dos-us-r0-ordered" : "default-fast";
}

struct GameQuerySelection {
    GameQueryProfile profile = GameQueryProfile::Fast;
    GameQueryIdentity identity {};
    bool identified = false;
    std::uint32_t image_crc32 = 0; // Only needed by the two Japanese rev 1 releases.
};

// Phantom Hourglass and Spirit Tracks. Header matches only enable renderer options.
inline constexpr GameQueryIdentity ZeldaFieldCartridges[] = {
    {{{'A','Z','E','E'}}, 0, 0xd9eace40u},
    {{{'A','Z','E','J'}}, 0, 0x56565e54u},
    {{{'A','Z','E','K'}}, 0, 0xa5496126u},
    {{{'A','Z','E','P'}}, 0, 0x55ad1cdfu},
    {{{'B','K','I','E'}}, 0, 0xbaafed9du},
    {{{'B','K','I','E'}}, 1, 0x38026984u},
    {{{'B','K','I','J'}}, 0, 0x41401e07u},
    {{{'B','K','I','P'}}, 0, 0x02c7aba6u},
    {{{'B','K','I','P'}}, 1, 0x36725a49u},
};

// Original USA revision 0 and the prepared street-position-test image.
inline constexpr GameQueryIdentity CopStreetCartridges[] = {
    {{{'B','D','U','E'}}, 0, 0x496d8bb7u},
    {{{'B','D','U','E'}}, 0, 0x5987715bu},
};

inline constexpr GameQueryIdentity BowserRectangleCartridges[] = {
    {{{'C','L','J','E'}}, 0, 0xfbfb7d89u},
    {{{'C','L','J','P'}}, 0, 0x5723d818u},
    {{{'C','L','J','J'}}, 0, 0xa1b0ec93u},
    {{{'C','L','J','K'}}, 0, 0x0e00a3a8u},
};

inline constexpr GameQueryIdentity StrangeJourneyCartridges[] = {
    {{{'B','M','T','E'}}, 0, 0xae6c8af6u},
    {{{'B','M','T','E'}}, 0, 0x2042e6e2u},
    {{{'B','M','T','J'}}, 0, 0xef046fccu},
    {{{'B','M','T','J'}}, 0, 0x2d78dfc4u},
};

inline constexpr GameQueryIdentity RadiantHistoriaDrawCartridges[] = {
    {{{'B','R','J','E'}}, 0, 0xf523834du},
    {{{'B','R','J','J'}}, 0, 0xe74502c2u},
};

inline constexpr GameQueryIdentity LunarKnightsCartridges[] = {
    {{{'A','L','K','E'}}, 0, 0x1b9b79f6u},
    {{{'A','L','K','J'}}, 0, 0x792e74bau},
    {{{'A','L','K','J'}}, 1, 0xdb049644u},
    {{{'A','L','K','P'}}, 0, 0x934808dcu},
};

inline constexpr GameQueryIdentity PinballTableCartridges[] = {
    {{{'A','P','2','E'}}, 0, 0xb04a7abfu},
    {{{'A','P','2','P'}}, 0, 0x5963dd25u},
    {{{'A','P','2','J'}}, 0, 0xd08f11c4u},
};

inline constexpr GameQueryIdentity SummonNightCartridges[] = {
    {{{'A','S','7','E'}}, 0, 0x9b7a9d2bu},
    {{{'A','S','7','J'}}, 0, 0x562f6ea0u},
};

inline constexpr GameQueryIdentity AliensCartridges[] = {
    {{{'C','E','Y','E'}}, 0, 0x51e6c2dcu},
    {{{'B','7','9','P'}}, 0, 0x84a00a96u},
};

inline constexpr GameQueryIdentity DragonQuestVICartridges[] = {
    {{{'Y','I','V','E'}}, 0, 0x7e02ab94u},
    {{{'Y','I','V','J'}}, 0, 0xb4fd141au},
    {{{'Y','I','V','P'}}, 0, 0xd731205bu},
    {{{'Y','V','5','E'}}, 0, 0x22681771u},
    {{{'Y','V','5','J'}}, 0, 0x42a173ffu},
    {{{'Y','V','5','P'}}, 0, 0x204e24ffu},
    {{{'Y','V','I','E'}}, 0, 0x8e0b4899u},
    {{{'Y','V','I','J'}}, 0, 0xebe8070bu},
    {{{'Y','V','I','P'}}, 0, 0xbf253b94u},
};

inline constexpr GameQueryIdentity FieldHashCartridges[] = {
    {{{'Y','V','I','E'}}, 0, 0x8e0b4899u},
    {{{'Y','V','I','J'}}, 0, 0xebe8070bu},
    {{{'Y','V','I','P'}}, 0, 0xbf253b94u},
};

inline constexpr GameQueryIdentity WindowRowCartridges[] = {
    {{{'Y','V','I','E'}}, 0, 0x8e0b4899u},
    {{{'Y','V','I','J'}}, 0, 0xebe8070bu},
    {{{'Y','V','I','P'}}, 0, 0xbf253b94u},
};

inline constexpr GameQueryIdentity CabinViewCartridges[] = {
    {{{'Y','V','5','E'}}, 0, 0x22681771u},
    {{{'Y','V','5','J'}}, 0, 0x42a173ffu},
    {{{'Y','V','5','P'}}, 0, 0x204e24ffu},
};

inline constexpr GameQueryIdentity PackedFieldCartridges[] = {
    {{{'Y','I','V','E'}}, 0, 0x7e02ab94u},
    {{{'Y','I','V','J'}}, 0, 0xb4fd141au},
    {{{'Y','I','V','P'}}, 0, 0xd731205bu},
    {{{'Y','V','I','E'}}, 0, 0x8e0b4899u},
    {{{'Y','V','I','J'}}, 0, 0xebe8070bu},
    {{{'Y','V','I','P'}}, 0, 0xbf253b94u},
};

inline constexpr GameQueryIdentity TwoQueryGroupsCartridges[] = {
    {{{'Y','D','Q','E'}}, 0, 0x63c44e2du},
    {{{'Y','D','Q','J'}}, 0, 0x4891ace3u},
    {{{'Y','D','Q','P'}}, 0, 0x7083cd8au},
};

inline constexpr GameQueryIdentity InactiveBlendCartridges[] = {
    {{{'Y','D','Q','E'}}, 0, 0x63c44e2du},
    {{{'Y','D','Q','J'}}, 0, 0x4891ace3u},
    {{{'Y','D','Q','P'}}, 0, 0x7083cd8au},
};

inline constexpr GameQueryIdentity RetainPreparedCartridges[] = {
    {{{'Y','I','V','E'}}, 0, 0x7e02ab94u},
    {{{'Y','I','V','J'}}, 0, 0xb4fd141au},
    {{{'Y','I','V','P'}}, 0, 0xd731205bu},
    {{{'Y','D','Q','E'}}, 0, 0x63c44e2du},
    {{{'Y','D','Q','J'}}, 0, 0x4891ace3u},
    {{{'Y','D','Q','P'}}, 0, 0x7083cd8au},
};

// These headers include both guarded Pokemon overlay patches.
inline constexpr GameQueryIdentity JohtoCartridges[] = {
    {{{'I','P','G','D'}}, 0, 0x3e287f10u},
    {{{'I','P','G','E'}}, 0, 0xef708aa8u},
    {{{'I','P','G','E'}}, 10, 0x80c44f86u},
    {{{'I','P','G','F'}}, 0, 0xff81525fu},
    {{{'I','P','G','I'}}, 0, 0x56f136f7u},
    {{{'I','P','G','J'}}, 0, 0x1cba6645u},
    {{{'I','P','G','K'}}, 0, 0xa2c272e7u},
    {{{'I','P','G','S'}}, 0, 0x0aa05d88u},
    {{{'I','P','K','D'}}, 0, 0x96f81cb9u},
    {{{'I','P','K','E'}}, 0, 0xeb68de34u},
    {{{'I','P','K','E'}}, 10, 0x84dc1b1au},
    {{{'I','P','K','F'}}, 0, 0xca802dd8u},
    {{{'I','P','K','I'}}, 0, 0xe9abc711u},
    {{{'I','P','K','J'}}, 0, 0x66a3d3b7u},
    {{{'I','P','K','K'}}, 0, 0xdba45deau},
    {{{'I','P','K','S'}}, 0, 0x38e3f799u},
};

// Renderer settings only. Includes the English European revision.
inline constexpr GameQueryIdentity PlatinumFieldCartridges[] = {
    {{{'C','P','U','D'}}, 0, 0x78a9b901u},
    {{{'C','P','U','E'}}, 0, 0x15cd7c07u},
    {{{'C','P','U','E'}}, 1, 0x51253c1du},
    {{{'C','P','U','E'}}, 10, 0xbf1c7f4du},
    {{{'C','P','U','F'}}, 0, 0xc3e00b4bu},
    {{{'C','P','U','I'}}, 0, 0xa749e7abu},
    {{{'C','P','U','J'}}, 0, 0x9ead929au},
    {{{'C','P','U','K'}}, 0, 0x71654649u},
    {{{'C','P','U','S'}}, 0, 0x345b8d9bu},
};

// Diamond and Pearl use the retail header. Renderer only.
inline constexpr GameQueryIdentity DiamondPearlFieldCartridges[] = {
    {{{'A','D','A','D'}}, 5, 0x2ce2a0dcu},
    {{{'A','D','A','E'}}, 13, 0xa3136420u},
    {{{'A','D','A','E'}}, 5, 0x18863368u},
    {{{'A','D','A','F'}}, 5, 0x76c94446u},
    {{{'A','D','A','I'}}, 5, 0xe910b785u},
    {{{'A','D','A','J'}}, 0, 0x521aaaafu},
    {{{'A','D','A','J'}}, 5, 0x95f5cd67u},
    {{{'A','D','A','J'}}, 6, 0x1dfbcd49u},
    {{{'A','D','A','K'}}, 0, 0xbba3bb42u},
    {{{'A','D','A','S'}}, 5, 0x6a252548u},
    {{{'A','P','A','D'}}, 5, 0x55ebdc09u},
    {{{'A','P','A','E'}}, 13, 0xf9051641u},
    {{{'A','P','A','E'}}, 5, 0x42904109u},
    {{{'A','P','A','F'}}, 5, 0xf25e9199u},
    {{{'A','P','A','I'}}, 5, 0x74b6aca0u},
    {{{'A','P','A','J'}}, 0, 0x88caa8a8u},
    {{{'A','P','A','J'}}, 5, 0x4f25cf60u},
    {{{'A','P','A','J'}}, 6, 0xcd0d1787u},
    {{{'A','P','A','K'}}, 0, 0x8e001b13u},
    {{{'A','P','A','S'}}, 5, 0x642c9702u},
};

// The two 128 MiB Japanese rev 1 releases have whole-image checksums
// but no verified header fingerprints. Never route by revision alone.
inline std::uint32_t japanese_revision_one_crc(const GameQueryIdentity& id)
{
    if (id.revision != 1) return 0;
    if (id.code == std::array<std::uint8_t,4>{{'A','D','A','J'}}) return 0xe2a6a6cfu;
    if (id.code == std::array<std::uint8_t,4>{{'A','P','A','J'}}) return 0x9f9c293du;
    return 0;
}

inline constexpr GameQueryIdentity UnovaSequelCartridges[] = {
    {{{'I','R','D','D'}}, 0, 0xc758dc60u},
    {{{'I','R','D','F'}}, 0, 0xd63f3454u},
    {{{'I','R','D','I'}}, 0, 0x7a631c0fu},
    {{{'I','R','D','J'}}, 1, 0xd8f827adu},
    {{{'I','R','D','K'}}, 0, 0xa64da749u},
    {{{'I','R','D','O'}}, 0, 0xef2ee3f2u},
    {{{'I','R','D','S'}}, 0, 0x01a41356u},
    {{{'I','R','E','D'}}, 0, 0xff35c65du},
    {{{'I','R','E','F'}}, 0, 0x80f4e6f0u},
    {{{'I','R','E','I'}}, 0, 0x1d2b1604u},
    {{{'I','R','E','J'}}, 1, 0x45a9ce05u},
    {{{'I','R','E','K'}}, 0, 0xbf7317fbu},
    {{{'I','R','E','O'}}, 0, 0x2042aeccu},
    {{{'I','R','E','S'}}, 0, 0x96436ecfu},
};

inline constexpr GameQueryIdentity WordFieldCartridges[] = {
    {{{'Y','V','5','E'}}, 0, 0x22681771u},
    {{{'Y','V','5','J'}}, 0, 0x42a173ffu},
    {{{'Y','V','5','P'}}, 0, 0x204e24ffu},
};

inline constexpr GameQueryIdentity DirectFieldCartridges[] = {
    {{{'Y','I','V','E'}}, 0, 0x7e02ab94u},
    {{{'Y','I','V','J'}}, 0, 0xb4fd141au},
    {{{'Y','I','V','P'}}, 0, 0xd731205bu},
    {{{'Y','V','5','E'}}, 0, 0x22681771u},
    {{{'Y','V','5','J'}}, 0, 0x42a173ffu},
    {{{'Y','V','5','P'}}, 0, 0x204e24ffu},
    {{{'Y','V','I','E'}}, 0, 0x8e0b4899u},
    {{{'Y','V','I','J'}}, 0, 0xebe8070bu},
    {{{'Y','V','I','P'}}, 0, 0xbf253b94u},
    {{{'Y','D','Q','E'}}, 0, 0x63c44e2du},
    {{{'Y','D','Q','J'}}, 0, 0x4891ace3u},
    {{{'Y','D','Q','P'}}, 0, 0x7083cd8au},
};

inline constexpr GameQueryIdentity InfiniteSpaceCartridges[] = {
    {{{'C','6','C','E'}}, 0, 0x7ea972d8u},
    {{{'C','6','C','J'}}, 0, 0x9e9d02d0u},
    {{{'C','6','C','P'}}, 0, 0x17eeb520u},
};

inline constexpr GameQueryIdentity ColumnRunsCartridges[] = {
    {{{'A','D','2','E'}}, 0, 0x3a5bb145u},
    {{{'A','D','2','J'}}, 0, 0xb996bec2u},
    {{{'A','D','2','J'}}, 1, 0x3a463e0bu},
    {{{'A','D','2','K'}}, 0, 0xa9536cbau},
    {{{'A','D','2','P'}}, 0, 0x20d8f641u},
    {{{'A','D','3','E'}}, 0, 0xcae6d1acu},
    {{{'A','D','3','J'}}, 0, 0x67843d47u},
    {{{'A','D','3','J'}}, 1, 0x0ab932ebu},
    {{{'A','D','3','K'}}, 0, 0x440ad8c8u},
    {{{'A','D','3','P'}}, 0, 0xbac31623u},
    {{{'A','D','5','E'}}, 0, 0xeb50d784u},
    {{{'A','D','7','E'}}, 0, 0xc2c6fb39u},
    {{{'A','D','7','P'}}, 0, 0xef6207d3u},
    {{{'A','D','G','E'}}, 0, 0xefe4446du},
    {{{'A','D','G','J'}}, 0, 0x5924b865u},
    {{{'A','D','G','J'}}, 1, 0xdaf438acu},
    {{{'A','D','G','K'}}, 0, 0x2b4167fau},
    {{{'A','D','G','P'}}, 0, 0xaf794104u},
};

inline constexpr GameQueryIdentity BatmanCartridges[] = {
    {{{'B','3','B','E'}}, 0, 0x044a4b9fu},
    {{{'B','3','B','P'}}, 0, 0x7d9ec625u},
};

inline constexpr GameQueryIdentity ValkyrieCartridges[] = {
    {{{'Y','V','P','E'}}, 0, 0x8b623991u},
    {{{'Y','V','P','P'}}, 0, 0x340749c0u},
    {{{'Y','V','P','J'}}, 0, 0x811c4cfcu},
};

inline constexpr GameQueryIdentity NiNoKuniRendererCartridges[] = {
    {{{'B','2','K','J'}}, 0, 0x35d423a3u},
    {{{'B','2','K','J'}}, 0, 0xa909af4au},
};

inline constexpr GameQueryIdentity GoldenSunCartridges[] = {
    {{{'B','O','5','E'}}, 0, 0xda061ea1u},
    {{{'B','O','5','P'}}, 0, 0x70878a14u},
    {{{'B','O','5','J'}}, 0, 0x61c3ac55u},
};

inline constexpr GameQueryIdentity FinalFantasyIIICartridges[] = {
    {{{'A','F','F','E'}}, 0, 0x70de0241u},
    {{{'A','F','F','E'}}, 0, 0x3238c6aeu},
    {{{'A','F','F','P'}}, 0, 0xcd3e0d01u},
    {{{'A','F','F','P'}}, 0, 0xa3c3019bu},
    {{{'A','F','F','J'}}, 0, 0xffea23e9u},
    {{{'A','F','F','J'}}, 0, 0x9c9e5ef1u},
    {{{'A','F','F','E'}}, 0, 0x83d5740du},
    {{{'A','F','F','P'}}, 0, 0x08e22670u},
    {{{'A','F','F','J'}}, 0, 0xdecdd0b6u},
};

template<std::size_t N>
inline bool matches_game_cartridge(const GameQuerySelection& selected,
                                   const GameQueryIdentity (&cartridges)[N])
{
    if (!selected.identified) return false;
    for (const auto& id : cartridges) {
        if (id.code == selected.identity.code && id.revision == selected.identity.revision &&
            id.header_crc32 == selected.identity.header_crc32) return true;
    }
    return false;
}

// Fingerprints of the qualified virtual cartridge headers, after the loader
// has verified the full original ROM and assembled its guarded movie hooks.
// This only enables the receiver; it does not select or patch a guest player.
inline bool automatic_movie_receiver_profile(const GameQuerySelection& selected)
{
    if (!selected.identified) return false;
    constexpr GameQueryIdentity movies[] = {
#include "replay/AutomaticMovieProfiles.inc"





    };
    for (const auto& movie : movies)
        if (selected.identity.code == movie.code &&
            selected.identity.revision == movie.revision &&
            selected.identity.header_crc32 == movie.header_crc32)
            return true;
    return false;
}
// The measured sprite-raster shortcut is selected independently of query
// reply policy. Unknown/revised headers retain the established raster path.
inline bool castlevania_integral_texture_profile(const GameQuerySelection& selected)
{
    return selected.identified &&
        select_game_query_profile(selected.identity) ==
            GameQueryProfile::CastlevaniaDosUsRevision0;
}

// Regional Dawn cartridges opt into the exact rectangle/gray raster paths
// independently of the USA query, VRAM replay and integral-texture policies.
// Only these locally verified retail headers are admitted; demos and unknown
// revisions retain the general renderer.
inline bool dawn_regional_raster_only_profile(const GameQuerySelection& selected)
{
    if (!selected.identified) return false;
    static constexpr GameQueryIdentity identities[] = {
        {{{'A','C','V','P'}}, 0, 0x6396d24cu},
        {{{'A','C','V','J'}}, 1, 0x65777634u},
    };
    for (const auto& identity : identities)
        if (selected.identity.code == identity.code &&
            selected.identity.revision == identity.revision &&
            selected.identity.header_crc32 == identity.header_crc32) return true;
    return false;
}

// Exact lighting-result reuse is independent of the cartridge-specific
// query, raster and VRAM policies. Admit the three verified retail headers;
// unknown revisions, altered headers and the kiosk demo keep the old path.
inline bool dawn_lighting_result_reuse_profile(const GameQuerySelection& selected)
{
    return castlevania_integral_texture_profile(selected) ||
        dawn_regional_raster_only_profile(selected);
}

// Opaque3D seeding was measured on Dawn. Admit only the verified retail
// USA, Europe and Japan-revision1 identities; no cartridge-address patch.
inline bool dawn_opaque_3d_seed_profile(const GameQuerySelection& selected)
{
    return castlevania_integral_texture_profile(selected) ||
        dawn_regional_raster_only_profile(selected);
}

// Exact mode-1 arithmetic uses no guest addresses or revision-specific patches.
// Select the four retail game IDs across revisions, including reissues with
// modified headers. Keep this independent of approximate-factor eligibility.
inline bool mkds_paired_texcoord_profile(const GameQuerySelection& selected)
{
    if (!selected.identified) return false;
    const auto& code = selected.identity.code;
    return code[0] == 'A' && code[1] == 'M' && code[2] == 'C' &&
        (code[3] == 'E' || code[3] == 'P' || code[3] == 'J' || code[3] == 'K');
}

// Bounded approximate interpolation was measured on this owned Mario Kart
// cartridge. Other games and unqualified revisions keep exact factors.
inline bool mkds_approximate_factors_profile(const GameQuerySelection& selected)
{
    return selected.identified &&
        selected.identity.code == std::array<std::uint8_t, 4>{{'A','M','C','E'}} &&
        selected.identity.revision == 0 &&
        (selected.identity.header_crc32 == 0x388c990cu ||
         // Exact USA rev0 image delivered by the guarded frame-wait patch.
         selected.identity.header_crc32 == 0x04eee567u
#if NDS4MISTER_LOGIC_MARKERS
         // Exact guarded diagnostic preparation; preserve the USA baseline
         // interpolation policy while measuring callback completion.
         || selected.identity.header_crc32 == 0x62424ee7u
#endif
         );
}

// P014 quality tradeoff is opt-in and restricted to the tested prepared USA
// revision. Other cartridges retain all shadows, even when the flag is set.
inline bool mkds_shadow_omission_profile(const GameQuerySelection& selected, const char* flag)
{
    return flag && flag[0] == '1' && flag[1] == '\0' && selected.identified &&
        selected.identity.code == std::array<std::uint8_t,4>{{'A','M','C','E'}} &&
        selected.identity.revision == 0 && selected.identity.header_crc32 == 0x04eee567u;
}

// P011 USA admission; the kept P013 European port remains separately opt-in.
// Japanese retail/reissue trials traded picture rate for game-clock stability
// and are not admitted. Regional approximate interpolation remains disabled.
inline bool mkds_b_batch_profile(const GameQuerySelection& selected, const char* flag,
                                 const char* regional_flag = nullptr)
{
    if (!flag || flag[0] != '1' || flag[1] != '\0' ||
        !selected.identified || selected.identity.revision != 0) return false;
    if (mkds_approximate_factors_profile(selected) &&
        selected.identity.header_crc32 == 0x04eee567u) return true;
    if (!regional_flag || regional_flag[0] != '1' || regional_flag[1] != '\0') return false;
    constexpr GameQueryIdentity regions[] = {
        {{{'A','M','C','P'}}, 0, 0x28ceb5beu},
        {{{'A','M','C','J'}}, 0, 0xc30013a9u},
        {{{'A','M','C','K'}}, 0, 0x0ffc15f1u},
    };
    return matches_game_cartridge(selected, regions);
}

#if NDS4MISTER_LOGIC_MARKERS
inline bool mkds_logic_marker_profile(const GameQuerySelection& selected)
{
    constexpr GameQueryIdentity identities[] = {
        {{{'A','M','C','E'}}, 0, 0x62424ee7u},
        {{{'A','M','C','P'}}, 0, 0x6a9adf5fu},
        {{{'A','M','C','J'}}, 0, 0x1d351005u},
    };
    return matches_game_cartridge(selected, identities);
}
#endif

// The three catalogued retail GTA cartridges, all revision zero. Renderer
// policies use exact header identities independently of guest-query timing.
// Unknown revisions and altered headers retain their existing paths.
inline bool gta_retail_render_profile(const GameQuerySelection& selected)
{
    if (!selected.identified) return false;
    constexpr GameQueryIdentity identities[] = {
        {{{'Y','G','X','E'}}, 0, 0x1be14a3eu}, // USA
        {{{'Y','G','X','P'}}, 0, 0x05635a2bu}, // Europe
        {{{'Y','G','X','J'}}, 0, 0x63c7d103u}, // Japan
    };
    for (const auto& identity : identities)
        if (selected.identity.code == identity.code &&
            selected.identity.revision == identity.revision &&
            selected.identity.header_crc32 == identity.header_crc32) return true;
    return false;
}

// Post-castle NSMB launcher images. The secure-area CRC changes
// whenever the loader moves code in the first 16 KiB. Keep the
// material-only and four-matrix readers separate. The US Wii U
// reissue assembles to the same headers as the US cartridge.
inline bool nsmb_prepared_material_only(const GameQuerySelection& selected)
{
    constexpr GameQueryIdentity cartridges[] = {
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
        // Current map and castle patches with material batching only.
        {{{'A','2','D','E'}}, 0, 0x6f1b4497u},
        {{{'A','2','D','E'}}, 0, 0xfc48b9beu},
        {{{'A','2','D','P'}}, 0, 0x76d2b643u},
        {{{'A','2','D','P'}}, 0, 0xa1335bb7u},
        {{{'A','2','D','J'}}, 0, 0xa0ef2ffbu},
        {{{'A','2','D','J'}}, 0, 0x0de5a4c7u},
        {{{'A','2','D','K'}}, 0, 0x8c7f892fu},
        {{{'A','2','D','K'}}, 0, 0x511ea4a6u},
        // NSMB World 8 scenery and material IDs.
        {{{'A','2','D','E'}}, 0, 0xe209e218u},
        {{{'A','2','D','E'}}, 0, 0x715a1f31u},
        {{{'A','2','D','P'}}, 0, 0xb9558ff2u},
        {{{'A','2','D','P'}}, 0, 0x6eb46206u},
        {{{'A','2','D','J'}}, 0, 0x22dacd48u},
        {{{'A','2','D','J'}}, 0, 0x8fd04674u},
        {{{'A','2','D','K'}}, 0, 0x9a2ef2c8u},
        {{{'A','2','D','K'}}, 0, 0x474fdf41u},
        // NSMB World 8 scenery and material IDs.
        {{{'A','2','D','E'}}, 0, 0x95eacc29u},
        {{{'A','2','D','E'}}, 0, 0x06b93100u},
        {{{'A','2','D','E'}}, 0, 0x7113b92eu},
        {{{'A','2','D','P'}}, 0, 0xceb6a1c3u},
        {{{'A','2','D','P'}}, 0, 0x19574c37u},
        {{{'A','2','D','P'}}, 0, 0x6efdc419u},
        {{{'A','2','D','J'}}, 0, 0x5539e379u},
        {{{'A','2','D','J'}}, 0, 0xf8336845u},
        {{{'A','2','D','J'}}, 0, 0x8f99e06bu},
        {{{'A','2','D','K'}}, 0, 0xedcddcf9u},
        {{{'A','2','D','K'}}, 0, 0x30acf170u},
        {{{'A','2','D','K'}}, 0, 0x4706795eu},
        // NSMB World 8 scenery and material IDs.
        {{{'A','2','D','E'}}, 0, 0xabc5ac98u},
        {{{'A','2','D','E'}}, 0, 0xdc6f24b6u},
        {{{'A','2','D','E'}}, 0, 0x06b93100u},
        {{{'A','2','D','E'}}, 0, 0x7113b92eu},
        {{{'A','2','D','P'}}, 0, 0x24879a15u},
        {{{'A','2','D','P'}}, 0, 0x532d123bu},
        {{{'A','2','D','P'}}, 0, 0x19574c37u},
        {{{'A','2','D','P'}}, 0, 0x6efdc419u},
        {{{'A','2','D','J'}}, 0, 0x2f3de271u},
        {{{'A','2','D','J'}}, 0, 0x58976a5fu},
        {{{'A','2','D','J'}}, 0, 0xf8336845u},
        {{{'A','2','D','J'}}, 0, 0x8f99e06bu},
        {{{'A','2','D','K'}}, 0, 0xcddfc7e4u},
        {{{'A','2','D','K'}}, 0, 0xba754fcau},
        {{{'A','2','D','K'}}, 0, 0x30acf170u},
        {{{'A','2','D','K'}}, 0, 0x4706795eu},
        // NSMB World 8 scenery and material IDs.
        {{{'A','2','D','E'}}, 0, 0xabc5ac98u},
        {{{'A','2','D','E'}}, 0, 0xdc6f24b6u},
        {{{'A','2','D','E'}}, 0, 0x06b93100u},
        {{{'A','2','D','E'}}, 0, 0x7113b92eu},
        {{{'A','2','D','P'}}, 0, 0x24879a15u},
        {{{'A','2','D','P'}}, 0, 0x532d123bu},
        {{{'A','2','D','P'}}, 0, 0x19574c37u},
        {{{'A','2','D','P'}}, 0, 0x6efdc419u},
        {{{'A','2','D','J'}}, 0, 0x2f3de271u},
        {{{'A','2','D','J'}}, 0, 0x58976a5fu},
        {{{'A','2','D','J'}}, 0, 0xf8336845u},
        {{{'A','2','D','J'}}, 0, 0x8f99e06bu},
        {{{'A','2','D','K'}}, 0, 0xcddfc7e4u},
        {{{'A','2','D','K'}}, 0, 0xba754fcau},
        {{{'A','2','D','K'}}, 0, 0x30acf170u},
        {{{'A','2','D','K'}}, 0, 0x4706795eu},
    };
    return matches_game_cartridge(selected, cartridges);
}

// These prepared images contain the 16-shape table. Keep older tables
// distinct even for the same region and cartridge revision.
inline bool nsmb_stage_geometry_profile(const GameQuerySelection& selected)
{
    constexpr GameQueryIdentity cartridges[] = {
        {{{'A','2','D','E'}}, 0, 0x2ab18e77u},
        {{{'A','2','D','E'}}, 0, 0x87cd13efu},
        {{{'A','2','D','P'}}, 0, 0xd8aa06c3u},
        {{{'A','2','D','P'}}, 0, 0xe57ad0e1u},
        {{{'A','2','D','J'}}, 0, 0x6b178f02u},
        {{{'A','2','D','J'}}, 0, 0xbc190536u},
        {{{'A','2','D','K'}}, 0, 0x16d30f74u},
        {{{'A','2','D','K'}}, 0, 0xeba039e0u},
    };
    return matches_game_cartridge(selected, cartridges);
}

inline bool nsmb_prepared_material_and_player(const GameQuerySelection& selected)
{
    constexpr GameQueryIdentity cartridges[] = {
        {{{'A','2','D','E'}}, 0, 0x7120850fu},
        {{{'A','2','D','E'}}, 0, 0xfe1f0f62u},
        {{{'A','2','D','E'}}, 0, 0x48ddf8a3u},
        {{{'A','2','D','E'}}, 0, 0xe4baf472u},
        {{{'A','2','D','E'}}, 0, 0x86f99384u},
        {{{'A','2','D','E'}}, 0, 0x2e08b9b2u},
        {{{'A','2','D','E'}}, 0, 0x48d53da7u},
        {{{'A','2','D','E'}}, 0, 0x812fccf3u},
        {{{'A','2','D','E'}}, 0, 0x51dfd8e7u},
        {{{'A','2','D','E'}}, 0, 0xcc8b088cu},
        {{{'A','2','D','E'}}, 0, 0xe2737826u},
        {{{'A','2','D','E'}}, 0, 0x6d4cf24bu},
        {{{'A','2','D','E'}}, 0, 0xdb8e058au},
        {{{'A','2','D','E'}}, 0, 0x77e9095bu},
        {{{'A','2','D','E'}}, 0, 0x15aa6eadu},
        {{{'A','2','D','E'}}, 0, 0xbd5b449bu},
        {{{'A','2','D','E'}}, 0, 0xdb86c08eu},
        {{{'A','2','D','E'}}, 0, 0x127c31dau},
        {{{'A','2','D','E'}}, 0, 0xc28c25ceu},
        {{{'A','2','D','E'}}, 0, 0x5fd8f5a5u},
        {{{'A','2','D','P'}}, 0, 0x83ef8712u},
        {{{'A','2','D','P'}}, 0, 0x395b552au},
        {{{'A','2','D','P'}}, 0, 0xd94a0c01u},
        {{{'A','2','D','P'}}, 0, 0x6ce4016du},
        {{{'A','2','D','P'}}, 0, 0xc3aa0f0bu},
        {{{'A','2','D','P'}}, 0, 0x0edb4d65u},
        {{{'A','2','D','P'}}, 0, 0x4b95b75eu},
        {{{'A','2','D','P'}}, 0, 0xe20106eau},
        {{{'A','2','D','P'}}, 0, 0x656d1e9fu},
        {{{'A','2','D','P'}}, 0, 0x2e2ef4bcu},
        {{{'A','2','D','P'}}, 0, 0x540e6ae6u},
        {{{'A','2','D','P'}}, 0, 0xeebab8deu},
        {{{'A','2','D','P'}}, 0, 0x0eabe1f5u},
        {{{'A','2','D','P'}}, 0, 0xbb05ec99u},
        {{{'A','2','D','P'}}, 0, 0x144be2ffu},
        {{{'A','2','D','P'}}, 0, 0xd93aa091u},
        {{{'A','2','D','P'}}, 0, 0x9c745aaau},
        {{{'A','2','D','P'}}, 0, 0x35e0eb1eu},
        {{{'A','2','D','P'}}, 0, 0xb28cf36bu},
        {{{'A','2','D','P'}}, 0, 0xf9cf1948u},
        {{{'A','2','D','J'}}, 0, 0x2363dea6u},
        {{{'A','2','D','J'}}, 0, 0x11d1672fu},
        {{{'A','2','D','J'}}, 0, 0x30cdbda2u},
        {{{'A','2','D','J'}}, 0, 0xf52e7177u},
        {{{'A','2','D','J'}}, 0, 0x3d152220u},
        {{{'A','2','D','J'}}, 0, 0xf08578beu},
        {{{'A','2','D','J'}}, 0, 0x2f58c641u},
        {{{'A','2','D','J'}}, 0, 0x13c7b2e8u},
        {{{'A','2','D','J'}}, 0, 0x94abaa9du},
        {{{'A','2','D','J'}}, 0, 0xdfe840beu},
        {{{'A','2','D','J'}}, 0, 0x8e69559au},
        {{{'A','2','D','J'}}, 0, 0xbcdbec13u},
        {{{'A','2','D','J'}}, 0, 0x9dc7369eu},
        {{{'A','2','D','J'}}, 0, 0x5824fa4bu},
        {{{'A','2','D','J'}}, 0, 0x901fa91cu},
        {{{'A','2','D','J'}}, 0, 0x5d8ff382u},
        {{{'A','2','D','J'}}, 0, 0x82524d7du},
        {{{'A','2','D','J'}}, 0, 0xbecd39d4u},
        {{{'A','2','D','J'}}, 0, 0x39a121a1u},
        {{{'A','2','D','J'}}, 0, 0x72e2cb82u},
        {{{'A','2','D','K'}}, 0, 0x2fd4ee8eu},
        {{{'A','2','D','K'}}, 0, 0x764b54acu},
        {{{'A','2','D','K'}}, 0, 0xed24fa8eu},
        {{{'A','2','D','K'}}, 0, 0x312ccbebu},
        {{{'A','2','D','K'}}, 0, 0xa63d8534u},
        {{{'A','2','D','K'}}, 0, 0xe8d566deu},
        {{{'A','2','D','K'}}, 0, 0x0f1c1fb2u},
        {{{'A','2','D','K'}}, 0, 0x63e9e535u},
        {{{'A','2','D','K'}}, 0, 0xe485fd40u},
        {{{'A','2','D','K'}}, 0, 0xafc61763u},
        {{{'A','2','D','K'}}, 0, 0xf2b5c307u},
        {{{'A','2','D','K'}}, 0, 0xab2a7925u},
        {{{'A','2','D','K'}}, 0, 0x3045d707u},
        {{{'A','2','D','K'}}, 0, 0xec4de662u},
        {{{'A','2','D','K'}}, 0, 0x7b5ca8bdu},
        {{{'A','2','D','K'}}, 0, 0x35b44b57u},
        {{{'A','2','D','K'}}, 0, 0xd27d323bu},
        {{{'A','2','D','K'}}, 0, 0xbe88c8bcu},
        {{{'A','2','D','K'}}, 0, 0x39e4d0c9u},
        {{{'A','2','D','K'}}, 0, 0x72a73aeau},
        // NSMB World 8 scenery and material IDs.
        {{{'A','2','D','E'}}, 0, 0x4199ae03u},
        {{{'A','2','D','E'}}, 0, 0xd2ca532au},
        {{{'A','2','D','P'}}, 0, 0xe1a9cd0du},
        {{{'A','2','D','P'}}, 0, 0x364820f9u},
        {{{'A','2','D','J'}}, 0, 0x5ddda20du},
        {{{'A','2','D','J'}}, 0, 0xf0d72931u},
        {{{'A','2','D','K'}}, 0, 0xb9976c84u},
        {{{'A','2','D','K'}}, 0, 0x64f6410du},
        // NSMB World 8 scenery and material IDs.
        {{{'A','2','D','E'}}, 0, 0x367a8032u},
        {{{'A','2','D','E'}}, 0, 0xa5297d1bu},
        {{{'A','2','D','P'}}, 0, 0x964ae33cu},
        {{{'A','2','D','P'}}, 0, 0x41ab0ec8u},
        {{{'A','2','D','J'}}, 0, 0x2a3e8c3cu},
        {{{'A','2','D','J'}}, 0, 0x87340700u},
        {{{'A','2','D','K'}}, 0, 0xce7442b5u},
        {{{'A','2','D','K'}}, 0, 0x13156f3cu},
        // NSMB World 8 scenery and material IDs.
        {{{'A','2','D','E'}}, 0, 0x0855e083u},
        {{{'A','2','D','E'}}, 0, 0xa5297d1bu},
        {{{'A','2','D','P'}}, 0, 0x7c7bd8eau},
        {{{'A','2','D','P'}}, 0, 0x41ab0ec8u},
        {{{'A','2','D','J'}}, 0, 0x503a8d34u},
        {{{'A','2','D','J'}}, 0, 0x87340700u},
        {{{'A','2','D','K'}}, 0, 0xee6659a8u},
        {{{'A','2','D','K'}}, 0, 0x13156f3cu},
        // NSMB World 8 scenery and material IDs.
        {{{'A','2','D','E'}}, 0, 0xf3e1fc18u},
        {{{'A','2','D','E'}}, 0, 0x5e9d6180u},
        {{{'A','2','D','P'}}, 0, 0x5973a366u},
        {{{'A','2','D','P'}}, 0, 0x64a37544u},
        {{{'A','2','D','J'}}, 0, 0xf68d3030u},
        {{{'A','2','D','J'}}, 0, 0x2183ba04u},
        {{{'A','2','D','K'}}, 0, 0x9498b6d2u},
        {{{'A','2','D','K'}}, 0, 0x69eb8046u},
        // Prepared NSMB player attachment reads scoped to the normal map.
        {{{'A','2','D','E'}}, 0, 0x4abb8a00u},
        {{{'A','2','D','E'}}, 0, 0x3d11022eu},
        {{{'A','2','D','E'}}, 0, 0x37b3e735u},
        {{{'A','2','D','E'}}, 0, 0x323ca8c5u},
        {{{'A','2','D','E'}}, 0, 0x79c32bc3u},
        {{{'A','2','D','E'}}, 0, 0x48ed48afu},
        {{{'A','2','D','E'}}, 0, 0x507a7919u},
        {{{'A','2','D','E'}}, 0, 0xe7c71798u},
        {{{'A','2','D','E'}}, 0, 0x906d9fb6u},
        {{{'A','2','D','E'}}, 0, 0x9acf7aadu},
        {{{'A','2','D','E'}}, 0, 0x9f40355du},
        {{{'A','2','D','E'}}, 0, 0xd4bfb65bu},
        {{{'A','2','D','E'}}, 0, 0xe591d537u},
        {{{'A','2','D','E'}}, 0, 0xfd06e481u},
        {{{'A','2','D','P'}}, 0, 0xdb483ff7u},
        {{{'A','2','D','P'}}, 0, 0xace2b7d9u},
        {{{'A','2','D','P'}}, 0, 0x4d6af85du},
        {{{'A','2','D','P'}}, 0, 0x48e5b7adu},
        {{{'A','2','D','P'}}, 0, 0x8bd8a377u},
        {{{'A','2','D','P'}}, 0, 0xbaf6c01bu},
        {{{'A','2','D','P'}}, 0, 0xa261f1adu},
        {{{'A','2','D','P'}}, 0, 0xe698e9d5u},
        {{{'A','2','D','P'}}, 0, 0x913261fbu},
        {{{'A','2','D','P'}}, 0, 0x70ba2e7fu},
        {{{'A','2','D','P'}}, 0, 0x7535618fu},
        {{{'A','2','D','P'}}, 0, 0xb6087555u},
        {{{'A','2','D','P'}}, 0, 0x87261639u},
        {{{'A','2','D','P'}}, 0, 0x9fb1278fu},
        {{{'A','2','D','J'}}, 0, 0xe8165328u},
        {{{'A','2','D','J'}}, 0, 0x9fbcdb06u},
        {{{'A','2','D','J'}}, 0, 0x7e349482u},
        {{{'A','2','D','J'}}, 0, 0x7bbbdb72u},
        {{{'A','2','D','J'}}, 0, 0x38652ab6u},
        {{{'A','2','D','J'}}, 0, 0x094b49dau},
        {{{'A','2','D','J'}}, 0, 0x11dc786cu},
        {{{'A','2','D','J'}}, 0, 0x3f18d91cu},
        {{{'A','2','D','J'}}, 0, 0x48b25132u},
        {{{'A','2','D','J'}}, 0, 0xa93a1eb6u},
        {{{'A','2','D','J'}}, 0, 0xacb55146u},
        {{{'A','2','D','J'}}, 0, 0xef6ba082u},
        {{{'A','2','D','J'}}, 0, 0xde45c3eeu},
        {{{'A','2','D','J'}}, 0, 0xc6d2f258u},
        {{{'A','2','D','K'}}, 0, 0x6eb93b88u},
        {{{'A','2','D','K'}}, 0, 0x1913b3a6u},
        {{{'A','2','D','K'}}, 0, 0xf89bfc22u},
        {{{'A','2','D','K'}}, 0, 0xfd14b3d2u},
        {{{'A','2','D','K'}}, 0, 0x45a1aac0u},
        {{{'A','2','D','K'}}, 0, 0x748fc9acu},
        {{{'A','2','D','K'}}, 0, 0x6c18f81au},
        {{{'A','2','D','K'}}, 0, 0x93ca0d1cu},
        {{{'A','2','D','K'}}, 0, 0xe4608532u},
        {{{'A','2','D','K'}}, 0, 0x05e8cab6u},
        {{{'A','2','D','K'}}, 0, 0x00678546u},
        {{{'A','2','D','K'}}, 0, 0xb8d29c54u},
        {{{'A','2','D','K'}}, 0, 0x89fcff38u},
        {{{'A','2','D','K'}}, 0, 0x916bce8eu},
    };
    return nsmb_stage_geometry_profile(selected) || matches_game_cartridge(selected, cartridges);
}

// Only these prepared NSMB cartridges have the reader for batched matrices.
// Retail headers and earlier launcher builds keep the standard reply.
inline bool nsmb_material_vector_profile(const GameQuerySelection& selected)
{
    constexpr GameQueryIdentity cartridges[] = {
        {{{'A','2','D','E'}}, 0, 0xd8be32ddu},
        {{{'A','2','D','E'}}, 0, 0xbc10a47au},
        {{{'A','2','D','E'}}, 0, 0x4bedcff4u},
        {{{'A','2','D','E'}}, 0, 0x2f435953u},
        {{{'A','2','D','E'}}, 0, 0x9e7b908fu},
        {{{'A','2','D','E'}}, 0, 0xfad50628u},
        {{{'A','2','D','E'}}, 0, 0x0d286da6u},
        {{{'A','2','D','E'}}, 0, 0x6986fb01u},
        {{{'A','2','D','P'}}, 0, 0x2d965ffau},
        {{{'A','2','D','P'}}, 0, 0xc77bf0c3u},
        {{{'A','2','D','P'}}, 0, 0xfa77b20eu},
        {{{'A','2','D','P'}}, 0, 0x109a1d37u},
        {{{'A','2','D','P'}}, 0, 0x7434ad3du},
        {{{'A','2','D','P'}}, 0, 0x9ed90204u},
        {{{'A','2','D','P'}}, 0, 0xa3d540c9u},
        {{{'A','2','D','P'}}, 0, 0x4938eff0u},
        {{{'A','2','D','J'}}, 0, 0xd7db82fbu},
        {{{'A','2','D','J'}}, 0, 0xae3eb69du},
        {{{'A','2','D','J'}}, 0, 0x7ad109c7u},
        {{{'A','2','D','J'}}, 0, 0x03343da1u},
        {{{'A','2','D','J'}}, 0, 0xa9634576u},
        {{{'A','2','D','J'}}, 0, 0xd0867110u},
        {{{'A','2','D','J'}}, 0, 0x0469ce4au},
        {{{'A','2','D','J'}}, 0, 0x7d8cfa2cu},
        {{{'A','2','D','K'}}, 0, 0x07f9da6du},
        {{{'A','2','D','K'}}, 0, 0xeef38d4au},
        {{{'A','2','D','K'}}, 0, 0xda98f7e4u},
        {{{'A','2','D','K'}}, 0, 0x3392a0c3u},
        {{{'A','2','D','K'}}, 0, 0xa687559du},
        {{{'A','2','D','K'}}, 0, 0x4f8d02bau},
        {{{'A','2','D','K'}}, 0, 0x7be67814u},
        {{{'A','2','D','K'}}, 0, 0x92ec2f33u},
    };
    return nsmb_prepared_material_only(selected) || nsmb_prepared_material_and_player(selected) ||
           matches_game_cartridge(selected, cartridges);
}

inline bool nsmb_player_matrices_profile(const GameQuerySelection& selected)
{
    constexpr GameQueryIdentity cartridges[] = {
        {{{'A','2','D','E'}}, 0, 0x7b807a1du},
        {{{'A','2','D','E'}}, 0, 0xe8d38734u},
        {{{'A','2','D','J'}}, 0, 0x6ec6f4a7u},
        {{{'A','2','D','J'}}, 0, 0xc3cc7f9bu},
        {{{'A','2','D','K'}}, 0, 0x45e763c6u},
        {{{'A','2','D','K'}}, 0, 0x98864e4fu},
        {{{'A','2','D','P'}}, 0, 0x186bc860u},
        {{{'A','2','D','P'}}, 0, 0xcf8a2594u},
        {{{'A','2','D','E'}}, 0, 0x0d286da6u},
        {{{'A','2','D','E'}}, 0, 0x6986fb01u},
        {{{'A','2','D','E'}}, 0, 0x9e7b908fu},
        {{{'A','2','D','E'}}, 0, 0xfad50628u},
        {{{'A','2','D','P'}}, 0, 0xa3d540c9u},
        {{{'A','2','D','P'}}, 0, 0x4938eff0u},
        {{{'A','2','D','P'}}, 0, 0x7434ad3du},
        {{{'A','2','D','P'}}, 0, 0x9ed90204u},
        {{{'A','2','D','J'}}, 0, 0x0469ce4au},
        {{{'A','2','D','J'}}, 0, 0x7d8cfa2cu},
        {{{'A','2','D','J'}}, 0, 0xa9634576u},
        {{{'A','2','D','J'}}, 0, 0xd0867110u},
        {{{'A','2','D','K'}}, 0, 0x7be67814u},
        {{{'A','2','D','K'}}, 0, 0x92ec2f33u},
        {{{'A','2','D','K'}}, 0, 0xa687559du},
        {{{'A','2','D','K'}}, 0, 0x4f8d02bau},
    };
    return nsmb_prepared_material_and_player(selected) || matches_game_cartridge(selected, cartridges);
}

inline bool dawn_renderer_port_profile(const GameQuerySelection& selected)
{
    constexpr GameQueryIdentity cartridges[] = {
#include "replay/DawnRendererPortCartridges.inc"
    };
    return gta_retail_render_profile(selected) || nsmb_player_matrices_profile(selected) ||
           nsmb_prepared_material_only(selected) ||
           matches_game_cartridge(selected, cartridges);
}

// Black and White share the renderer's verified cartridge table.
// Keep sequels and unknown revisions on their existing paths.
inline bool unova_field_profile(const GameQuerySelection& selected)
{
    const auto& code = selected.identity.code;
    return code[0] == 'I' && code[1] == 'R' && (code[2] == 'A' || code[2] == 'B') &&
           dawn_renderer_port_profile(selected);
}

// Reuse the validated cartridge and launcher header list, including
// region, revision and CRC. Kiosk demos and unknown headers stay out.
inline bool nsmb_palette_profile(const GameQuerySelection& selected)
{
    const auto& code = selected.identity.code;
    return code[0] == 'A' && code[1] == '2' && code[2] == 'D' &&
           dawn_renderer_port_profile(selected);
}

// Existing bounded perspective shortcut and exact neutral-white shader.
// AA and span eligibility checks remain in the renderer, with exact fallback.
inline bool gta_approximate_factors_profile(const GameQuerySelection& selected)
{
    return gta_retail_render_profile(selected);
}

// Exact compressed-palette dependency bounds remain independently selectable.
inline bool gta_compressed_palette_range_profile(const GameQuerySelection& selected)
{
    return gta_retail_render_profile(selected);
}

// Exact full-texture opacity metadata remains independently selectable.
inline bool gta_texture_opacity_profile(const GameQuerySelection& selected)
{
    return gta_retail_render_profile(selected);
}

// Composition-only row reuse is qualified on these Resident Evil cartridges.
// It compares the current completed 3D row and every 2D input, without the
// legacy cache's future-row lookahead. Other cartridges keep their old path.
inline bool resident_evil_paired_a_profile(const GameQuerySelection& selected)
{
    if (!selected.identified) return false;
    constexpr GameQueryIdentity identities[] = {
        {{{'A','B','H','E'}}, 0, 0xc7e5cdf1u}, // USA
        {{{'A','B','H','P'}}, 0, 0x34b87b43u}, // Europe
        {{{'A','B','H','J'}}, 0, 0x244cb079u}, // Japan (Biohazard)
    };
    for (const auto& identity : identities)
        if (selected.identity.code == identity.code &&
            selected.identity.revision == identity.revision &&
            selected.identity.header_crc32 == identity.header_crc32) return true;
    return false;
}

// Resident Evil's room backgrounds contain flat textured quads. Qualify the
// existing exact rectangle raster and horizontal sampling paths separately
// from geometry, guest-query and approximate-interpolation policies.
inline bool resident_evil_background_profile(const GameQuerySelection& selected)
{
    return resident_evil_paired_a_profile(selected);
}

inline bool paired_a_cache_enabled(bool qualified, const char* requested)
{
    if (requested && requested[0] == '0' && requested[1] == '\0') return false;
    if (requested && requested[0] == '1' && requested[1] == '\0') return true;
    return qualified;
}

// USA and Europe are the two catalogued retail UMK cartridges, both revision
// zero. Share their exact renderer/cache policies, independently of query or
// guest-code patches. Unknown or altered headers retain the general path.
inline bool umk3_retail_render_profile(const GameQuerySelection& selected)
{
    if (!selected.identified) return false;
    static constexpr GameQueryIdentity identities[] = {
        {{{'Y','U','T','E'}}, 0, 0x6c631035u},
        {{{'Y','U','T','P'}}, 0, 0x1b8dde13u},
    };
    for (const auto& identity : identities)
        if (selected.identity.code == identity.code &&
            selected.identity.revision == identity.revision &&
            selected.identity.header_crc32 == identity.header_crc32) return true;
    return false;
}

// Exact source hashes can be shared within one flattened VRAM update.
inline bool umk3_texture_range_hash_profile(const GameQuerySelection& selected)
{
    return umk3_retail_render_profile(selected);
}

// Private qualification of the existing exact sprite raster paths. Keep it
// separate from geometry/query and changed-byte VRAM replay policies.
inline bool umk3_sprite_raster_profile(const GameQuerySelection& selected)
{
    return umk3_retail_render_profile(selected);
}

inline bool umk3_rectangle_x_profile(const GameQuerySelection& selected)
{
    return umk3_retail_render_profile(selected);
}

inline bool umk3_palette_decode_profile(const GameQuerySelection& selected)
{
    return umk3_retail_render_profile(selected);
}

inline bool nsmb_recovery_profile(const GameQuerySelection& selected)
{
    return selected.identified &&
        selected.identity.code == std::array<std::uint8_t, 4>{{'A','2','D','E'}} &&
        selected.identity.revision == 0 && selected.identity.header_crc32 == 0x01ebee25u;
}

// Exact Portrait identity selects its qualified raster and replay policy.
// Other cartridges keep their independent automatic policy.
inline bool portrait_sprite_raster_profile(const GameQuerySelection& selected)
{
    return selected.identified &&
        selected.identity.code == std::array<std::uint8_t, 4>{{'A','C','B','E'}} &&
        selected.identity.revision == 0 && ((selected.identity.header_crc32 == 0xa9935ea4u) | (selected.identity.header_crc32 == 0x2b8de1e5u));
}

// Exact retail and prepared Ecclesia identities share the qualified raster and
// replay policy. Unknown revisions and changed headers retain the default path.
inline bool ecclesia_sprite_raster_profile(const GameQuerySelection& selected)
{
    if (!selected.identified) return false;
    static constexpr GameQueryIdentity qualified[] = {
        {{{'Y','R','9','E'}}, 0, 0x89d2e308u},
        {{{'Y','R','9','E'}}, 0, 0x483c0674u},
        {{{'Y','R','9','P'}}, 0, 0x937e153fu},
        {{{'Y','R','9','P'}}, 0, 0xa1ec237au},
        {{{'Y','R','9','J'}}, 0, 0x6e9bc11du},
        {{{'Y','R','9','J'}}, 0, 0x2858119fu},
        {{{'Y','R','9','K'}}, 0, 0xc52083bcu},
        {{{'Y','R','9','K'}}, 0, 0x445983c3u},
    };
    for (const auto& identity : qualified)
        if (selected.identity.code == identity.code &&
            selected.identity.revision == identity.revision &&
            selected.identity.header_crc32 == identity.header_crc32) return true;
    return false;
}

// Keep North American Portrait's ordered GX replies independent of the
// renderer. The other Portrait cartridges retain their existing query mode.
inline bool castlevania_sibling_render_profile(const GameQuerySelection& selected)
{
    constexpr GameQueryIdentity regional_portrait[] = {
        {{{'A','C','B','P'}}, 0, 0x986730bcu}, // Retail, then movie-prepared.
        {{{'A','C','B','P'}}, 0, 0x6a6a7703u},
        {{{'A','C','B','J'}}, 0, 0x1f4abb85u},
        {{{'A','C','B','J'}}, 0, 0xc16c5c05u},
        {{{'A','C','B','J'}}, 1, 0x7fea1d6fu},
        {{{'A','C','B','J'}}, 1, 0x903e2dbeu},
    };
    return portrait_sprite_raster_profile(selected) ||
        ecclesia_sprite_raster_profile(selected) ||
        matches_game_cartridge(selected, regional_portrait);
}

// FFTA2's existing raster specialization is independent of the Castlevania
// replay/VRAM and query policies. Match each owned retail revision/header;
// unknown identities retain the established renderer path.
inline bool ffta2_raster_only_profile(const GameQuerySelection& selected)
{
    if (!selected.identified) return false;
    static constexpr GameQueryIdentity identities[] = {
        {{{'A','6','F','E'}}, 0, 0x8c766dbbu},
        {{{'A','6','F','P'}}, 0, 0x7a72b5f0u},
        {{{'A','6','F','J'}}, 0, 0xc724dea9u},
    };
    for (const auto& identity : identities)
        if (selected.identity.code == identity.code &&
            selected.identity.revision == identity.revision &&
            selected.identity.header_crc32 == identity.header_crc32) return true;
    return false;
}

// No remembered selection: every reset/reload starts from the fast default.
// A short/failed read or changing header cannot inherit an earlier game's mode.
template<class ReadHeader>
GameQuerySelection read_game_query_profile(ReadHeader&& read)
{
    GameQueryHeader first {}, second {};
    if (!read(first) || !read(second) || first != second) return {};
    const auto id = game_query_identity(first);
    return {select_game_query_profile(id), id, true};
}
}
