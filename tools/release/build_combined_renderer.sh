#!/bin/sh
# Run in the pinned ARM build container with the verified FFmpeg and PGO inputs.
set -eu
: "${NDS_FFMPEG_ROOT:?Set NDS_FFMPEG_ROOT to the minimal ARM FFmpeg installation}"
: "${NDS_PGO_ROOT:?Set NDS_PGO_ROOT to the selected compiler profiles}"
profile_mode=${NDS_PGO_MODE:-USE}
profile_strict=${NDS_PGO_STRICT:-OFF}
case "$profile_strict" in ON|OFF) ;; *) echo 'NDS_PGO_STRICT must be ON or OFF' >&2; exit 1;; esac
case "$profile_mode" in
  USE)
    profile_options="-fprofile-use=$NDS_PGO_ROOT -fprofile-partial-training -fprofile-correction"
    if [ "$profile_strict" = ON ]; then
      profile_options="$profile_options -Werror=coverage-mismatch"
    else
      profile_options="$profile_options -Wno-error=coverage-mismatch"
    fi
    ;;
  GENERATE)
    # Both renderer workers update shared counters. Training binaries are never
    # shipped or timed as gameplay candidates; profile use removes these writes.
    profile_options="-fprofile-generate=$NDS_PGO_ROOT -fprofile-update=atomic"
    ;;
  *) echo 'NDS_PGO_MODE must be USE or GENERATE' >&2; exit 1;;
esac
geometry_timers_build=${NDS_GEOMETRY_TIMERS_BUILD:-OFF}
case "$geometry_timers_build" in ON|OFF) ;; *) echo 'NDS_GEOMETRY_TIMERS_BUILD must be ON or OFF' >&2; exit 1;; esac
logic_markers_build=${NDS_LOGIC_MARKERS_BUILD:-OFF}
case "$logic_markers_build" in ON|OFF) ;; *) echo 'NDS_LOGIC_MARKERS_BUILD must be ON or OFF' >&2; exit 1;; esac
cull_normal_build=${NDS_CULL_NORMAL_BUILD:-OFF}
case "$cull_normal_build" in ON|OFF) ;; *) echo 'NDS_CULL_NORMAL_BUILD must be ON or OFF' >&2; exit 1;; esac
geometry_policy_padding_build=${NDS_GEOMETRY_POLICY_PADDING_BUILD:-OFF}
case "$geometry_policy_padding_build" in ON|OFF) ;; *) echo 'NDS_GEOMETRY_POLICY_PADDING_BUILD must be ON or OFF' >&2; exit 1;; esac
native_shadow_single_layer_build=${NDS_NATIVE_SHADOW_SINGLE_LAYER_BUILD:-OFF}
case "$native_shadow_single_layer_build" in ON|OFF) ;; *) echo 'NDS_NATIVE_SHADOW_SINGLE_LAYER_BUILD must be ON or OFF' >&2; exit 1;; esac
shadow_weighted_bands_build=${NDS_SHADOW_WEIGHTED_BANDS_BUILD:-OFF}
case "$shadow_weighted_bands_build" in ON|OFF) ;; *) echo 'NDS_SHADOW_WEIGHTED_BANDS_BUILD must be ON or OFF' >&2; exit 1;; esac
mkds_batch_triples_build=${NDS_MKDS_BATCH_TRIPLES_BUILD:-OFF}
case "$mkds_batch_triples_build" in ON|OFF) ;; *) echo 'NDS_MKDS_BATCH_TRIPLES_BUILD must be ON or OFF' >&2; exit 1;; esac
release_options="-O3 -g -DNDEBUG -DNDS4MISTER_EXACT_NEON_MATRICES=1 -DNDS4MISTER_DISABLE_GEOMETRY_WORK_COUNTERS=1 -DNDS4MISTER_DAWN_REGIONAL_INTEGRAL=1 -DNDS4MISTER_DAWN_REGIONAL_VRAM=1 $profile_options"
cmake -S /work -B /work/build-armhf \
  -DCMAKE_BUILD_TYPE=Release \
  -DCMAKE_TOOLCHAIN_FILE=/work/cmake/toolchains/arm-linux-gnueabihf.cmake \
  -DNDS4MISTER_USE_MELONDS=ON -DNDS4MISTER_ENABLE_LTO_RELEASE=ON \
  -DNDS4MISTER_ENABLE_JIT=OFF -DNDS4MISTER_CORE_TIMING=OFF \
  -DNDS4MISTER_GEOMETRY_TIMERS="$geometry_timers_build" \
  -DNDS4MISTER_LOGIC_MARKERS="$logic_markers_build" \
  -DNDS4MISTER_CULL_NORMAL_CLZ="$cull_normal_build" \
  -DNDS4MISTER_GEOMETRY_POLICY_PADDING="$geometry_policy_padding_build" \
  -DNDS4MISTER_NATIVE_SHADOW_SINGLE_LAYER="$native_shadow_single_layer_build" \
  -DNDS4MISTER_SHADOW_WEIGHTED_BANDS="$shadow_weighted_bands_build" \
  -DNDS4MISTER_MKDS_BATCH_TRIPLES="$mkds_batch_triples_build" \
  -DNDS4MISTER_NO_2D_RENDER=OFF -DNDS4MISTER_NO_3D_RENDER=OFF \
  -DNDS4MISTER_NO_AUDIO_MIX=ON \
  -DNDS4MISTER_EXPERIMENTAL_FMV_PACKED_COLOR=ON \
  -DNDS4MISTER_EXPERIMENTAL_FMV_VIDEO_DECODE=ON \
  -DNDS4MISTER_EXPERIMENTAL_FMV_VX_DECODE=ON \
  -DNDS4MISTER_FFMPEG_ROOT="$NDS_FFMPEG_ROOT" \
  -DCMAKE_C_FLAGS_RELEASE="$release_options" \
  -DCMAKE_CXX_FLAGS_RELEASE="$release_options"
cmake --build /work/build-armhf --parallel 6 --target \
  nds_hybrid_3d_service nds_game_query_profile_test \
  nds_gx_texcoord_mode1_test nds_gx_matrix_arithmetic_test
