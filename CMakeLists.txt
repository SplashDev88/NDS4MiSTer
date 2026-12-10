cmake_minimum_required(VERSION 3.16)

project(NDS4MiSTer LANGUAGES CXX)

include(CTest)
find_package(Threads REQUIRED)

set(CMAKE_CXX_STANDARD 17)
set(CMAKE_CXX_STANDARD_REQUIRED ON)
set(CMAKE_CXX_EXTENSIONS OFF)

option(NDS4MISTER_USE_MELONDS "Build the benchmark against the vendored melonDS core" ON)
option(NDS4MISTER_ENABLE_LTO_RELEASE "Enable release LTO for the benchmark and melonDS core" OFF)
option(NDS4MISTER_ENABLE_JIT "Enable melonDS JIT on supported host architectures" OFF)
option(NDS4MISTER_CORE_TIMING "Diagnostic: enable intrusive coarse CPU/GPU/audio timing probes inside melonDS" OFF)
option(NDS4MISTER_GEOMETRY_TIMERS "Diagnostic: compile intrusive exclusive geometry-stage timers" OFF)
option(NDS4MISTER_LOGIC_MARKERS "Diagnostic: accept exact-ROM completed-update source timestamps" OFF)
option(NDS4MISTER_CULL_NORMAL_CLZ "Use exact constant-time polygon normal normalization" OFF)
option(NDS4MISTER_GEOMETRY_POLICY_PADDING "Keep the shadow policy in existing padding to restore geometry alignment" OFF)
option(NDS4MISTER_NATIVE_SHADOW_SINGLE_LAYER "Skip invisible backing-layer work while retaining native AA-off shadows" OFF)
option(NDS4MISTER_SHADOW_WEIGHTED_BANDS "Balance qualified MKDS shadow frames with boundary-checked raster bands" OFF)
option(NDS4MISTER_MKDS_BATCH_TRIPLES "Reuse exact three-command queue admission for retail MKDS" OFF)
option(NDS4MISTER_NO_VIDEO_RENDER "Diagnostic: skip melonDS video renderer output while preserving LCD timing" OFF)
option(NDS4MISTER_NO_2D_RENDER "Diagnostic: skip melonDS 2D scanline and sprite rendering while preserving LCD timing" OFF)
option(NDS4MISTER_NO_3D_RENDER "Diagnostic: skip melonDS 3D frame rendering while preserving LCD timing" OFF)
option(NDS4MISTER_NO_AUDIO_MIX "Diagnostic: skip melonDS audio mixer work while preserving SPU event timing" OFF)
option(NDS4MISTER_EXPERIMENTAL_FMV_PACKED_COLOR
    "Private prototype: consume explicitly marked planar movie uploads" OFF)
option(NDS4MISTER_EXPERIMENTAL_FMV_VIDEO_DECODE
    "Private prototype: decode explicitly marked MODSN3 movie packets" OFF)
option(NDS4MISTER_EXPERIMENTAL_FMV_VX_DECODE
    "Private prototype: also accept explicitly marked older VX packets" OFF)
set(NDS4MISTER_FFMPEG_ROOT "" CACHE PATH "Private minimal FFmpeg static installation")
option(NDS4MISTER_FPGA_AUDIO_OFFLOAD
    "Build default-off FPGA-audio offload support with a lightweight SPU status shadow"
    OFF)
option(NDS4MISTER_EXTERNAL_TIME_WINDOW
    "Build the default-off host/simulator external scheduler time-window proof API"
    OFF)

add_executable(nds_game_query_profile_test src/replay/GameQueryProfileTest.cpp)
target_include_directories(nds_game_query_profile_test PRIVATE src)
target_compile_options(nds_game_query_profile_test PRIVATE -Wall -Wextra -Wpedantic)
if(CMAKE_SYSTEM_NAME STREQUAL "Linux")
    add_executable(nds_task_sampler EXCLUDE_FROM_ALL perf/LinuxTaskSampler.cpp)
    target_link_libraries(nds_task_sampler PRIVATE Threads::Threads)
    target_compile_options(nds_task_sampler PRIVATE -Wall -Wextra -Wpedantic)
    add_executable(nds_scanout_collector EXCLUDE_FROM_ALL perf/ScanoutCollector.cpp)
    target_link_libraries(nds_scanout_collector PRIVATE Threads::Threads)
    target_compile_options(nds_scanout_collector PRIVATE -Wall -Wextra -Wpedantic)
endif()
if(BUILD_TESTING)
    add_test(NAME nds_game_query_profile COMMAND nds_game_query_profile_test)
    add_executable(nds_gx_packet_trace_test perf/tests/gx_packet_trace_test.cpp)
    target_include_directories(nds_gx_packet_trace_test PRIVATE src)
    target_link_libraries(nds_gx_packet_trace_test PRIVATE Threads::Threads)
    target_compile_options(nds_gx_packet_trace_test PRIVATE -Wall -Wextra -Wpedantic)
    add_test(NAME nds_gx_packet_trace COMMAND nds_gx_packet_trace_test)
    add_executable(nds_scanout_record_test perf/tests/scanout_record_test.cpp)
    add_test(NAME nds_scanout_record COMMAND nds_scanout_record_test)
    add_executable(nds_geometry_profile_test perf/tests/geometry_profile_test.cpp)
    add_test(NAME nds_geometry_profile COMMAND nds_geometry_profile_test)
    add_executable(nds_golden_sun_hud_test src/replay/GoldenSunHudTest.cpp)
    add_test(NAME nds_golden_sun_hud COMMAND nds_golden_sun_hud_test)
endif()

# Requires user-provided retail/No Touch ROM fixtures; never bundles game data.
add_executable(nds_dawn_no_touch_compatibility_test EXCLUDE_FROM_ALL
    tools/test_dawn_no_touch_compatibility.cpp)
target_include_directories(nds_dawn_no_touch_compatibility_test PRIVATE src tools)
target_compile_options(nds_dawn_no_touch_compatibility_test PRIVATE -Wall -Wextra -Wpedantic)

if(NDS4MISTER_USE_MELONDS AND APPLE AND NDS_SEGMENTED_MODEL_DIR)
    add_executable(nds_segmented_snapshot EXCLUDE_FROM_ALL
        tools/fpga3d/segmented_snapshot.cpp src/melonds/HeadlessPlatform.cpp
        ${NDS_VERILATOR_INCLUDE}/verilated.cpp ${NDS_VERILATOR_INCLUDE}/verilated_threads.cpp)
    target_link_libraries(nds_segmented_snapshot PRIVATE core ${NDS_SEGMENTED_MODEL_DIR}/Vnds_fpga3d__ALL.a)
    target_include_directories(nds_segmented_snapshot PRIVATE src third_party/melonDS/src
        ${NDS_SEGMENTED_MODEL_DIR} ${NDS_VERILATOR_INCLUDE} ${NDS_VERILATOR_INCLUDE}/vltstd)
    target_compile_options(nds_segmented_snapshot PRIVATE -fno-access-control)
endif()

add_executable(nds_matched_recovery_test src/replay/MatchedDisplayRecoveryTest.cpp)
target_include_directories(nds_matched_recovery_test PRIVATE src)
target_compile_options(nds_matched_recovery_test PRIVATE -Wall -Wextra -Wpedantic)
if(BUILD_TESTING)
    add_test(NAME nds_matched_recovery COMMAND nds_matched_recovery_test)
endif()

add_executable(nds_full_frame_publication_bench EXCLUDE_FROM_ALL
    tools/benchmark_full_frame_publication.cpp)
target_include_directories(nds_full_frame_publication_bench PRIVATE src)
target_compile_options(nds_full_frame_publication_bench PRIVATE
    -Wall -Wextra -Wpedantic)

if(NDS4MISTER_FPGA_AUDIO_OFFLOAD AND NDS4MISTER_NO_AUDIO_MIX)
    message(FATAL_ERROR
        "NDS4MISTER_FPGA_AUDIO_OFFLOAD preserves SPU status timing and cannot be combined with NDS4MISTER_NO_AUDIO_MIX")
endif()

add_executable(nds_layer_upload src/replay/LayerUpload.cpp)
target_include_directories(nds_layer_upload PRIVATE src)
target_compile_options(nds_layer_upload PRIVATE -Wall -Wextra -Wpedantic)

add_executable(nds_compact_upload src/replay/CompactFrameUpload.cpp)
target_include_directories(nds_compact_upload PRIVATE src)
target_compile_options(nds_compact_upload PRIVATE -Wall -Wextra -Wpedantic)

add_executable(nds_compact_receiver src/replay/CompactFrameReceiver.cpp)
target_include_directories(nds_compact_receiver PRIVATE src)
target_compile_options(nds_compact_receiver PRIVATE -Wall -Wextra -Wpedantic)

add_executable(nds_compact_frame_dump src/replay/CompactFrameDump.cpp)
target_include_directories(nds_compact_frame_dump PRIVATE src)
target_compile_options(nds_compact_frame_dump PRIVATE -Wall -Wextra -Wpedantic)

add_executable(nds_hps_oracle_sampler src/replay/HpsOracleSampler.cpp)
target_compile_options(nds_hps_oracle_sampler PRIVATE -Wall -Wextra -Wpedantic)

add_executable(nds_physical_memory_snapshot
    src/replay/PhysicalMemorySnapshot.cpp)
target_compile_options(nds_physical_memory_snapshot PRIVATE
    -Wall -Wextra -Wpedantic)

if(NDS4MISTER_USE_MELONDS)
    set(BUILD_QT_SDL OFF CACHE BOOL "" FORCE)
    set(ENABLE_OGLRENDERER OFF CACHE BOOL "" FORCE)
    set(ENABLE_GDBSTUB OFF CACHE BOOL "" FORCE)
    set(ENABLE_JIT ${NDS4MISTER_ENABLE_JIT} CACHE BOOL "" FORCE)
    set(ENABLE_LTO_RELEASE ${NDS4MISTER_ENABLE_LTO_RELEASE} CACHE BOOL "" FORCE)
    add_subdirectory(third_party/melonDS EXCLUDE_FROM_ALL)
    add_executable(nds_rectangle_x_test EXCLUDE_FROM_ALL
        tools/test_rectangle_x.cpp src/melonds/HeadlessPlatform.cpp)
    target_include_directories(nds_rectangle_x_test PRIVATE src third_party/melonDS/src)
    target_compile_options(nds_rectangle_x_test PRIVATE -fno-access-control)
    target_link_libraries(nds_rectangle_x_test PRIVATE core ${CMAKE_DL_LIBS})
    add_executable(nds_ncolor8_palette_test EXCLUDE_FROM_ALL
        tools/test_ncolor8_palette.cpp src/melonds/HeadlessPlatform.cpp)
    target_include_directories(nds_ncolor8_palette_test PRIVATE src third_party/melonDS/src)
    target_compile_options(nds_ncolor8_palette_test PRIVATE -fno-access-control)
    target_link_libraries(nds_ncolor8_palette_test PRIVATE core ${CMAKE_DL_LIBS})
    add_executable(nds_texture_range_hash_test EXCLUDE_FROM_ALL
        tools/test_texture_range_hash.cpp src/melonds/HeadlessPlatform.cpp)
    target_include_directories(nds_texture_range_hash_test PRIVATE src third_party/melonDS/src)
    target_compile_options(nds_texture_range_hash_test PRIVATE -fno-access-control)
    target_link_libraries(nds_texture_range_hash_test PRIVATE core ${CMAKE_DL_LIBS})
    add_executable(nds_umk3_sprite_profile_test EXCLUDE_FROM_ALL
        tools/test_umk3_sprite_profile.cpp src/melonds/HeadlessPlatform.cpp)
    target_include_directories(nds_umk3_sprite_profile_test PRIVATE src third_party/melonDS/src)
    target_compile_options(nds_umk3_sprite_profile_test PRIVATE -fno-access-control)
    target_link_libraries(nds_umk3_sprite_profile_test PRIVATE core ${CMAKE_DL_LIBS})
    add_executable(nds_neutral_white_snapshot_test EXCLUDE_FROM_ALL
        tools/test_neutral_white_snapshot.cpp src/melonds/HeadlessPlatform.cpp)
    target_include_directories(nds_neutral_white_snapshot_test PRIVATE src third_party/melonDS/src)
    target_compile_options(nds_neutral_white_snapshot_test PRIVATE -fno-access-control)
    target_link_libraries(nds_neutral_white_snapshot_test PRIVATE core ${CMAKE_DL_LIBS})
    add_executable(nds_approx_factor_profile_test EXCLUDE_FROM_ALL
        tools/test_approx_factor_profile.cpp src/melonds/HeadlessPlatform.cpp)
    target_include_directories(nds_approx_factor_profile_test PRIVATE src third_party/melonDS/src)
    target_compile_options(nds_approx_factor_profile_test PRIVATE -fno-access-control)
    target_link_libraries(nds_approx_factor_profile_test PRIVATE core ${CMAKE_DL_LIBS})
    add_executable(nds_approx_factor_snapshot_test EXCLUDE_FROM_ALL
        tools/test_approx_factor_snapshot.cpp src/melonds/HeadlessPlatform.cpp)
    target_include_directories(nds_approx_factor_snapshot_test PRIVATE src third_party/melonDS/src)
    target_compile_options(nds_approx_factor_snapshot_test PRIVATE -fno-access-control)
    target_link_libraries(nds_approx_factor_snapshot_test PRIVATE core ${CMAKE_DL_LIBS})
    add_executable(nds_solid_span_test EXCLUDE_FROM_ALL tools/test_solid_span.cpp)
    target_include_directories(nds_solid_span_test PRIVATE third_party/melonDS/src)
    add_executable(nds_solid_span_raster_test EXCLUDE_FROM_ALL
        tools/test_solid_span_raster.cpp src/melonds/HeadlessPlatform.cpp)
    target_include_directories(nds_solid_span_raster_test PRIVATE src third_party/melonDS/src)
    target_compile_options(nds_solid_span_raster_test PRIVATE -fno-access-control)
    target_link_libraries(nds_solid_span_raster_test PRIVATE core ${CMAKE_DL_LIBS})
    add_executable(nds_covered_sprite_tiles_test EXCLUDE_FROM_ALL
        tools/test_covered_sprite_tiles.cpp src/melonds/HeadlessPlatform.cpp)
    target_include_directories(nds_covered_sprite_tiles_test PRIVATE src third_party/melonDS/src)
    target_compile_options(nds_covered_sprite_tiles_test PRIVATE -fno-access-control)
    target_link_libraries(nds_covered_sprite_tiles_test PRIVATE core ${CMAKE_DL_LIBS})
    add_executable(nds_solid_span_snapshot_test EXCLUDE_FROM_ALL
        tools/test_solid_span_snapshot.cpp src/melonds/HeadlessPlatform.cpp)
    target_include_directories(nds_solid_span_snapshot_test PRIVATE src third_party/melonDS/src)
    target_compile_options(nds_solid_span_snapshot_test PRIVATE -fno-access-control)
    target_link_libraries(nds_solid_span_snapshot_test PRIVATE core ${CMAKE_DL_LIBS})
    if(NDS4MISTER_EXPERIMENTAL_FMV_PACKED_COLOR)
        target_compile_definitions(core PUBLIC NDS4MISTER_EXPERIMENTAL_FMV_PACKED_COLOR=1)
    endif()
    if(NDS4MISTER_EXPERIMENTAL_FMV_VX_DECODE)
        if(NOT NDS4MISTER_EXPERIMENTAL_FMV_VIDEO_DECODE)
            message(FATAL_ERROR "VX decoding requires the private movie decoder")
        endif()
        target_compile_definitions(core PUBLIC NDS4MISTER_EXPERIMENTAL_FMV_VX_DECODE=1)
    endif()
    if(NDS4MISTER_EXPERIMENTAL_FMV_VIDEO_DECODE)
        if(NOT NDS4MISTER_EXPERIMENTAL_FMV_PACKED_COLOR)
            message(FATAL_ERROR "Movie decoding requires the private packed-color receiver")
        endif()
        if(NOT EXISTS "${NDS4MISTER_FFMPEG_ROOT}/include/libavcodec/avcodec.h" OR
           NOT EXISTS "${NDS4MISTER_FFMPEG_ROOT}/lib/libavcodec.a" OR
           NOT EXISTS "${NDS4MISTER_FFMPEG_ROOT}/lib/libavutil.a")
            message(FATAL_ERROR "A matching minimal FFmpeg static installation is required")
        endif()
        target_compile_definitions(core PUBLIC NDS4MISTER_EXPERIMENTAL_FMV_VIDEO_DECODE=1)
        target_include_directories(core PUBLIC "${NDS4MISTER_FFMPEG_ROOT}/include")
        target_link_libraries(core PUBLIC
            "${NDS4MISTER_FFMPEG_ROOT}/lib/libavcodec.a"
            "${NDS4MISTER_FFMPEG_ROOT}/lib/libavutil.a" Threads::Threads m)
    endif()
    target_compile_definitions(core PUBLIC NDS4MISTER_CORE_TIMING=$<BOOL:${NDS4MISTER_CORE_TIMING}>)
    target_compile_definitions(core PUBLIC NDS4MISTER_GEOMETRY_TIMERS=$<BOOL:${NDS4MISTER_GEOMETRY_TIMERS}>)
    target_compile_definitions(core PUBLIC NDS4MISTER_LOGIC_MARKERS=$<BOOL:${NDS4MISTER_LOGIC_MARKERS}>)
    target_compile_definitions(core PUBLIC NDS4MISTER_CULL_NORMAL_CLZ=$<BOOL:${NDS4MISTER_CULL_NORMAL_CLZ}>)
    target_compile_definitions(core PUBLIC NDS4MISTER_GEOMETRY_POLICY_PADDING=$<BOOL:${NDS4MISTER_GEOMETRY_POLICY_PADDING}>)
    target_compile_definitions(core PUBLIC NDS4MISTER_NATIVE_SHADOW_SINGLE_LAYER=$<BOOL:${NDS4MISTER_NATIVE_SHADOW_SINGLE_LAYER}>)
    target_compile_definitions(core PUBLIC NDS4MISTER_SHADOW_WEIGHTED_BANDS=$<BOOL:${NDS4MISTER_SHADOW_WEIGHTED_BANDS}>)
    target_compile_definitions(core PUBLIC NDS4MISTER_MKDS_BATCH_TRIPLES=$<BOOL:${NDS4MISTER_MKDS_BATCH_TRIPLES}>)
    target_compile_definitions(core PUBLIC NDS4MISTER_NO_VIDEO_RENDER=$<BOOL:${NDS4MISTER_NO_VIDEO_RENDER}>)
    target_compile_definitions(core PUBLIC NDS4MISTER_NO_2D_RENDER=$<BOOL:${NDS4MISTER_NO_2D_RENDER}>)
    target_compile_definitions(core PUBLIC NDS4MISTER_NO_3D_RENDER=$<BOOL:${NDS4MISTER_NO_3D_RENDER}>)
    target_compile_definitions(core PUBLIC NDS4MISTER_NO_AUDIO_MIX=$<BOOL:${NDS4MISTER_NO_AUDIO_MIX}>)
    target_compile_definitions(core PUBLIC
        NDS4MISTER_FPGA_AUDIO_OFFLOAD=$<BOOL:${NDS4MISTER_FPGA_AUDIO_OFFLOAD}>)
    target_compile_definitions(core PUBLIC
        NDS4MISTER_EXTERNAL_TIME_WINDOW=$<BOOL:${NDS4MISTER_EXTERNAL_TIME_WINDOW}>)
endif()

add_library(nds_headless_save STATIC
    src/melonds/HeadlessSaveManager.cpp)
target_include_directories(nds_headless_save PUBLIC src)
target_compile_options(nds_headless_save PRIVATE -Wall -Wextra -Wpedantic)
target_link_libraries(nds_headless_save PUBLIC Threads::Threads)

if(BUILD_TESTING)
    add_executable(nds_scoped_timer_slack_test
        src/replay/ScopedTimerSlackTest.cpp)
    target_include_directories(nds_scoped_timer_slack_test PRIVATE src/replay)
    target_compile_options(nds_scoped_timer_slack_test PRIVATE -Wall -Wextra -Wpedantic)
    target_link_libraries(nds_scoped_timer_slack_test PRIVATE Threads::Threads)
    add_test(NAME nds_scoped_timer_slack COMMAND nds_scoped_timer_slack_test)

    add_executable(nds_scoped_query_priority_test
        src/replay/ScopedQueryPriorityTest.cpp)
    target_include_directories(nds_scoped_query_priority_test PRIVATE src/replay)
    target_compile_options(nds_scoped_query_priority_test PRIVATE -Wall -Wextra -Wpedantic)
    target_link_libraries(nds_scoped_query_priority_test PRIVATE Threads::Threads)
    add_test(NAME nds_scoped_query_priority COMMAND nds_scoped_query_priority_test)

    add_executable(nds_near_black_event_gate_test
        src/replay/NearBlackEventGateTest.cpp)
    target_include_directories(nds_near_black_event_gate_test PRIVATE src)
    target_compile_options(nds_near_black_event_gate_test PRIVATE
        -Wall -Wextra -Wpedantic)
    add_test(NAME nds_near_black_event_gate COMMAND nds_near_black_event_gate_test)

    add_executable(nds_h3d_memory_mapping_test
        src/replay/Hybrid3DMemoryMappingTest.cpp)
    target_include_directories(nds_h3d_memory_mapping_test PRIVATE src)
    target_compile_options(nds_h3d_memory_mapping_test PRIVATE
        -Wall -Wextra -Wpedantic)
    add_test(NAME nds_h3d_memory_mapping COMMAND nds_h3d_memory_mapping_test)

    add_executable(nds_full_frame_publication_test
        src/replay/FullFramePublicationTest.cpp)
    target_include_directories(nds_full_frame_publication_test PRIVATE src)
    target_compile_definitions(nds_full_frame_publication_test PRIVATE
        NDS4MISTER_H3D_TEST_INSTRUMENTATION)
    target_compile_options(nds_full_frame_publication_test PRIVATE
        -Wall -Wextra -Wpedantic)
    add_test(NAME nds_full_frame_publication COMMAND nds_full_frame_publication_test)

    add_executable(nds_headless_save_test
        src/replay/HeadlessSaveManagerTest.cpp)
    target_include_directories(nds_headless_save_test PRIVATE src)
    target_compile_options(nds_headless_save_test PRIVATE
        -Wall -Wextra -Wpedantic)
    target_link_libraries(nds_headless_save_test PRIVATE nds_headless_save)
    add_test(NAME nds_headless_save_lifecycle
        COMMAND nds_headless_save_test)

    if(NDS4MISTER_USE_MELONDS)
        add_executable(nds_save_chip_test
            src/replay/NdsSaveChipTest.cpp
            src/melonds/HeadlessPlatform.cpp)
        target_include_directories(nds_save_chip_test PRIVATE
            src third_party/melonDS/src)
        target_compile_options(nds_save_chip_test PRIVATE
            -Wall -Wextra -Wpedantic)
        target_link_libraries(nds_save_chip_test PRIVATE
            core nds_headless_save ${CMAKE_DL_LIBS})
        add_test(NAME nds_save_chip_semantics
            COMMAND nds_save_chip_test)
    endif()
endif()

add_executable(nds_bench
    src/bench/main.cpp
    src/bench/Benchmark.cpp
    src/bench/Options.cpp
    src/core/NullEmulatorBackend.cpp
)

target_include_directories(nds_bench PRIVATE src)

target_compile_options(nds_bench PRIVATE
    -Wall
    -Wextra
    -Wpedantic
)

if(NDS4MISTER_USE_MELONDS)
    # Opt-in CPU renderer differential. Set NDS4MISTER_OPAQUE3D_SEED_TEST
    # consistently for core and this executable in the dedicated test build.
    add_executable(nds_zero_brightness_test EXCLUDE_FROM_ALL
        tools/test_zero_brightness.cpp src/melonds/HeadlessPlatform.cpp)
    target_include_directories(nds_zero_brightness_test PRIVATE src third_party/melonDS/src)
    target_link_libraries(nds_zero_brightness_test PRIVATE core ${CMAKE_DL_LIBS})
    set_property(TARGET nds_zero_brightness_test PROPERTY
        INTERPROCEDURAL_OPTIMIZATION_RELEASE ${NDS4MISTER_ENABLE_LTO_RELEASE})

    add_executable(nds_opaque3d_seed_test EXCLUDE_FROM_ALL
        tools/test_opaque3d_seed.cpp src/melonds/HeadlessPlatform.cpp)
    target_include_directories(nds_opaque3d_seed_test PRIVATE src third_party/melonDS/src)
    target_link_libraries(nds_opaque3d_seed_test PRIVATE core ${CMAKE_DL_LIBS})
    set_property(TARGET nds_opaque3d_seed_test PROPERTY
        INTERPROCEDURAL_OPTIMIZATION_RELEASE ${NDS4MISTER_ENABLE_LTO_RELEASE})

    # Focused ARM arithmetic benchmark and optional user-supplied GX replay.
    add_executable(nds_texcoord_mode1_bench EXCLUDE_FROM_ALL
        tools/benchmark_texcoord_mode1.cpp)
    target_compile_options(nds_texcoord_mode1_bench PRIVATE -O3 -fwrapv)
    add_executable(nds_texcoord_mode1_replay EXCLUDE_FROM_ALL
        tools/replay_texcoord_mode1.cpp src/melonds/HeadlessPlatform.cpp)
    target_include_directories(nds_texcoord_mode1_replay PRIVATE src third_party/melonDS/src)
    target_compile_options(nds_texcoord_mode1_replay PRIVATE -fno-access-control)
    target_link_libraries(nds_texcoord_mode1_replay PRIVATE core ${CMAKE_DL_LIBS})
    set_property(TARGET nds_texcoord_mode1_replay PROPERTY
        INTERPROCEDURAL_OPTIMIZATION_RELEASE ${NDS4MISTER_ENABLE_LTO_RELEASE})
    # Focused ROM-free background oracle/timer; built explicitly.
    add_executable(nds_indexed_quad_test EXCLUDE_FROM_ALL
        tools/test_indexed_quad_submission.cpp src/melonds/HeadlessPlatform.cpp)
    target_include_directories(nds_indexed_quad_test PRIVATE src third_party/melonDS/src)
    target_compile_options(nds_indexed_quad_test PRIVATE -fno-access-control)
    target_link_libraries(nds_indexed_quad_test PRIVATE core ${CMAKE_DL_LIBS})

    add_executable(nds_background_palette_test EXCLUDE_FROM_ALL
        tools/test_background_palette_cache.cpp src/melonds/HeadlessPlatform.cpp)
    target_include_directories(nds_background_palette_test PRIVATE src third_party/melonDS/src)
    target_compile_options(nds_background_palette_test PRIVATE -fno-access-control)
    target_link_libraries(nds_background_palette_test PRIVATE core ${CMAKE_DL_LIBS})
    set_property(TARGET nds_background_palette_test PROPERTY
        INTERPROCEDURAL_OPTIMIZATION_RELEASE ${NDS4MISTER_ENABLE_LTO_RELEASE})
    add_executable(nds_background_palette_bench EXCLUDE_FROM_ALL
        tools/benchmark_background_palette.cpp src/melonds/HeadlessPlatform.cpp)
    target_include_directories(nds_background_palette_bench PRIVATE src third_party/melonDS/src)
    target_link_libraries(nds_background_palette_bench PRIVATE core ${CMAKE_DL_LIBS})
    set_property(TARGET nds_background_palette_bench PROPERTY
        INTERPROCEDURAL_OPTIMIZATION_RELEASE ${NDS4MISTER_ENABLE_LTO_RELEASE})
    add_executable(nds_alternate_rows_test EXCLUDE_FROM_ALL
        tools/test_alternate_3d_rows.cpp src/melonds/HeadlessPlatform.cpp)
    target_include_directories(nds_alternate_rows_test PRIVATE src third_party/melonDS/src)
    target_compile_options(nds_alternate_rows_test PRIVATE -fno-access-control)
    target_link_libraries(nds_alternate_rows_test PRIVATE core ${CMAKE_DL_LIBS})
    set_property(TARGET nds_alternate_rows_test PROPERTY
        INTERPROCEDURAL_OPTIMIZATION_RELEASE ${NDS4MISTER_ENABLE_LTO_RELEASE})

    add_executable(nds_tiny_3d_test EXCLUDE_FROM_ALL
        tools/test_tiny_3d.cpp src/melonds/HeadlessPlatform.cpp)
    target_include_directories(nds_tiny_3d_test PRIVATE src third_party/melonDS/src)
    target_compile_options(nds_tiny_3d_test PRIVATE -fno-access-control)
    target_link_libraries(nds_tiny_3d_test PRIVATE core ${CMAKE_DL_LIBS})
    set_property(TARGET nds_tiny_3d_test PROPERTY
        INTERPROCEDURAL_OPTIMIZATION_RELEASE ${NDS4MISTER_ENABLE_LTO_RELEASE})

    add_executable(nds_gray_tiny_test EXCLUDE_FROM_ALL
        tools/test_gray_tiny.cpp src/melonds/HeadlessPlatform.cpp)
    target_include_directories(nds_gray_tiny_test PRIVATE src third_party/melonDS/src)
    target_compile_options(nds_gray_tiny_test PRIVATE -fno-access-control)
    target_link_libraries(nds_gray_tiny_test PRIVATE core ${CMAKE_DL_LIBS})
    set_property(TARGET nds_gray_tiny_test PROPERTY
        INTERPROCEDURAL_OPTIMIZATION_RELEASE ${NDS4MISTER_ENABLE_LTO_RELEASE})

    add_executable(nds_gray_power_test EXCLUDE_FROM_ALL tools/test_gray_power.cpp)
    target_include_directories(nds_gray_power_test PRIVATE third_party/melonDS/src)

    add_executable(nds_gray_rectangle_test EXCLUDE_FROM_ALL
        tools/test_gray_rectangle_raster.cpp src/melonds/HeadlessPlatform.cpp)

    add_executable(nds_gray_regional_test EXCLUDE_FROM_ALL
        tools/test_gray_rectangle_raster.cpp src/melonds/HeadlessPlatform.cpp)
    target_include_directories(nds_gray_regional_test PRIVATE src third_party/melonDS/src)
    target_compile_options(nds_gray_regional_test PRIVATE -fno-access-control)
    target_compile_definitions(nds_gray_regional_test PRIVATE
        NDS_TEST_GRAY_PATH=1 NDS_TEST_RASTER_ONLY_PROFILE=1)
    target_link_libraries(nds_gray_regional_test PRIVATE core ${CMAKE_DL_LIBS})
    target_include_directories(nds_gray_rectangle_test PRIVATE src third_party/melonDS/src)
    target_compile_options(nds_gray_rectangle_test PRIVATE -fno-access-control)
    target_compile_definitions(nds_gray_rectangle_test PRIVATE NDS_TEST_GRAY_PATH=1)
    target_link_libraries(nds_gray_rectangle_test PRIVATE core ${CMAKE_DL_LIBS})
    set_property(TARGET nds_gray_rectangle_test PROPERTY
        INTERPROCEDURAL_OPTIMIZATION_RELEASE ${NDS4MISTER_ENABLE_LTO_RELEASE})

    # Focused ROM-free raster oracle/timer; explicitly built when benchmarking.
    add_executable(nds_raster_batch_bench EXCLUDE_FROM_ALL
        tools/benchmark_raster_batch.cpp src/melonds/HeadlessPlatform.cpp)
    target_include_directories(nds_raster_batch_bench PRIVATE
        src third_party/melonDS/src)
    target_link_libraries(nds_raster_batch_bench PRIVATE core ${CMAKE_DL_LIBS})
    set_property(TARGET nds_raster_batch_bench PROPERTY
        INTERPROCEDURAL_OPTIMIZATION_RELEASE ${NDS4MISTER_ENABLE_LTO_RELEASE})

    target_sources(nds_bench PRIVATE
        src/melonds/HeadlessPlatform.cpp
        src/melonds/MelonDsBackend.cpp
    )
    target_compile_definitions(nds_bench PRIVATE NDS4MISTER_USE_MELONDS)
    target_link_libraries(nds_bench PRIVATE
        core nds_headless_save ${CMAKE_DL_LIBS})

    add_executable(nds_gpu_replay
        src/replay/Replay3D.cpp
        src/melonds/MelonDsBackend.cpp
        src/melonds/HeadlessPlatform.cpp
    )
    target_include_directories(nds_gpu_replay PRIVATE src third_party/melonDS/src)
    target_link_libraries(nds_gpu_replay PRIVATE
        core nds_headless_save ${CMAKE_DL_LIBS})

    add_executable(nds_hybrid_3d_service
        src/replay/Hybrid3DService.cpp
        src/replay/Hybrid3DFramePacket.cpp
        src/replay/ArmVideoShadow.cpp
        src/replay/ArmCrashDump.cpp
        src/replay/FpgaCrashMonitor.cpp
        src/melonds/HeadlessPlatform.cpp
    )
    target_include_directories(nds_hybrid_3d_service PRIVATE
        src third_party/melonDS/src)
    target_compile_options(nds_hybrid_3d_service PRIVATE
        -Wall -Wextra -Wpedantic)
    # The vendored melonDS directory enables release IPO for libcore, but that
    # directory-scoped setting does not reach this executable. Keep the service
    # side of the hot replay/render boundary in the same LTO program so the ARM
    # linker can optimize across the static-library call edge as intended.
    set_property(TARGET nds_hybrid_3d_service PROPERTY
        INTERPROCEDURAL_OPTIMIZATION_RELEASE
        ${NDS4MISTER_ENABLE_LTO_RELEASE})
    target_link_libraries(nds_hybrid_3d_service PRIVATE
        core ${CMAKE_DL_LIBS})

    add_executable(nds_effective_render_write_test
        src/replay/EffectiveRenderWriteTest.cpp
        src/replay/Hybrid3DFramePacket.cpp src/replay/ArmVideoShadow.cpp
        src/replay/ArmCrashDump.cpp src/replay/FpgaCrashMonitor.cpp
        src/melonds/HeadlessPlatform.cpp)
    target_include_directories(nds_effective_render_write_test PRIVATE
        src third_party/melonDS/src)
    set_property(TARGET nds_effective_render_write_test PROPERTY
        INTERPROCEDURAL_OPTIMIZATION_RELEASE ${NDS4MISTER_ENABLE_LTO_RELEASE})
    target_link_libraries(nds_effective_render_write_test PRIVATE core ${CMAKE_DL_LIBS})

    add_executable(hps_gpu_ring_test src/replay/RingTest.cpp)
    target_include_directories(hps_gpu_ring_test PRIVATE src)

    add_executable(hgs_live_encoder_test src/replay/LiveEncoderTest.cpp)
    target_include_directories(hgs_live_encoder_test PRIVATE src third_party/melonDS/src)

    add_executable(arm_video_shadow_test
        src/replay/ArmVideoShadow.cpp
        src/replay/ArmVideoShadowTest.cpp)
    target_include_directories(arm_video_shadow_test PRIVATE
        src third_party/melonDS/src)
    target_compile_options(arm_video_shadow_test PRIVATE
        -Wall -Wextra -Wpedantic)

    add_executable(arm_video_event_test
        src/replay/ArmVideoEventTest.cpp)
    target_include_directories(arm_video_event_test PRIVATE src)
    target_compile_options(arm_video_event_test PRIVATE
        -Wall -Wextra -Wpedantic)

    add_executable(hgs_live_file_test src/replay/LiveFileTest.cpp)
    target_include_directories(hgs_live_file_test PRIVATE src third_party/melonDS/src)

    add_executable(nds_live_hgs_test
        src/replay/LiveProducerTest.cpp
        src/melonds/MelonDsBackend.cpp
        src/melonds/HeadlessPlatform.cpp)
    target_include_directories(nds_live_hgs_test PRIVATE src third_party/melonDS/src)
    target_link_libraries(nds_live_hgs_test PRIVATE
        core nds_headless_save ${CMAKE_DL_LIBS})

    foreach(oracle IN ITEMS TextureDirtyRange TextureHistory)
        string(TOLOWER "${oracle}" oracle_name)
        add_executable(nds_${oracle_name}_test
            src/replay/${oracle}Test.cpp src/melonds/HeadlessPlatform.cpp)
        target_include_directories(nds_${oracle_name}_test PRIVATE
            src third_party/melonDS/src)
        target_compile_options(nds_${oracle_name}_test PRIVATE -fno-access-control)
        target_link_libraries(nds_${oracle_name}_test PRIVATE
            core nds_headless_save ${CMAKE_DL_LIBS})
        if(BUILD_TESTING)
            add_test(NAME nds_${oracle_name} COMMAND nds_${oracle_name}_test)
        endif()
    endforeach()

    add_executable(nds_layer_capture
        src/replay/LayerCapture.cpp
        src/melonds/MelonDsBackend.cpp
        src/melonds/HeadlessPlatform.cpp)
    target_include_directories(nds_layer_capture PRIVATE src third_party/melonDS/src)
    target_link_libraries(nds_layer_capture PRIVATE
        core nds_headless_save ${CMAKE_DL_LIBS})

    add_executable(nds_display_capture_oracle_test
        src/replay/DisplayCaptureOracleTest.cpp
        src/melonds/HeadlessPlatform.cpp)
    target_include_directories(nds_display_capture_oracle_test PRIVATE
        src third_party/melonDS/src)
    target_compile_options(nds_display_capture_oracle_test PRIVATE
        -Wall -Wextra -Wpedantic)
    target_link_libraries(nds_display_capture_oracle_test PRIVATE
        core ${CMAKE_DL_LIBS})
    if(BUILD_TESTING)
        add_test(NAME nds_display_capture_oracle
            COMMAND nds_display_capture_oracle_test)
    endif()

    add_executable(nds_gx_overflow_order_test
        src/replay/GXOverflowOrderTest.cpp
        src/melonds/HeadlessPlatform.cpp)
    target_include_directories(nds_gx_overflow_order_test PRIVATE
        src third_party/melonDS/src)
    target_compile_options(nds_gx_overflow_order_test PRIVATE
        -Wall -Wextra -Wpedantic)
    target_link_libraries(nds_gx_overflow_order_test PRIVATE
        core ${CMAKE_DL_LIBS})
    if(BUILD_TESTING)
        add_test(NAME nds_gx_overflow_order COMMAND nds_gx_overflow_order_test)
    endif()

    add_executable(nds_gx_status_run_test
        src/replay/GXStatusRunTest.cpp src/melonds/HeadlessPlatform.cpp)
    target_include_directories(nds_gx_status_run_test PRIVATE
        src third_party/melonDS/src)
    target_compile_options(nds_gx_status_run_test PRIVATE
        -Wall -Wextra -Wpedantic -fno-access-control)
    target_link_libraries(nds_gx_status_run_test PRIVATE core ${CMAKE_DL_LIBS})
    if(BUILD_TESTING)
        add_test(NAME nds_gx_status_run COMMAND nds_gx_status_run_test)
    endif()

    add_executable(nds_gx_matrix_arithmetic_test
        src/replay/GXMatrixArithmeticTest.cpp src/melonds/HeadlessPlatform.cpp)
    target_include_directories(nds_gx_matrix_arithmetic_test PRIVATE
        src third_party/melonDS/src)
    target_compile_options(nds_gx_matrix_arithmetic_test PRIVATE -Wall -Wextra -Wpedantic)
    target_link_libraries(nds_gx_matrix_arithmetic_test PRIVATE core ${CMAKE_DL_LIBS})
    if(BUILD_TESTING)
        add_test(NAME nds_gx_matrix_arithmetic COMMAND nds_gx_matrix_arithmetic_test)
    endif()

    add_executable(nds_gx_texcoord_mode1_test
        src/replay/GXTexcoordMode1Test.cpp src/melonds/HeadlessPlatform.cpp)
    target_include_directories(nds_gx_texcoord_mode1_test PRIVATE
        src third_party/melonDS/src)
    target_compile_options(nds_gx_texcoord_mode1_test PRIVATE
        -Wall -Wextra -Wpedantic -fno-access-control)
    target_link_libraries(nds_gx_texcoord_mode1_test PRIVATE core ${CMAKE_DL_LIBS})
    if(BUILD_TESTING)
        add_test(NAME nds_gx_texcoord_mode1 COMMAND nds_gx_texcoord_mode1_test)
    endif()

    add_executable(nds_gx_lighting_reuse_test
        src/replay/GXLightingReuseTest.cpp src/melonds/HeadlessPlatform.cpp)
    target_include_directories(nds_gx_lighting_reuse_test PRIVATE
        src third_party/melonDS/src)
    target_compile_options(nds_gx_lighting_reuse_test PRIVATE
        -Wall -Wextra -Wpedantic -fno-access-control)
    target_link_libraries(nds_gx_lighting_reuse_test PRIVATE core ${CMAKE_DL_LIBS})
    if(BUILD_TESTING)
        add_test(NAME nds_gx_lighting_reuse COMMAND nds_gx_lighting_reuse_test)
    endif()

    add_executable(nds_gx_unlit_lighting_test
        src/replay/GXUnlitLightingTest.cpp src/melonds/HeadlessPlatform.cpp)
    target_include_directories(nds_gx_unlit_lighting_test PRIVATE
        src third_party/melonDS/src)
    target_compile_options(nds_gx_unlit_lighting_test PRIVATE
        -Wall -Wextra -Wpedantic -fno-access-control)
    target_link_libraries(nds_gx_unlit_lighting_test PRIVATE core ${CMAKE_DL_LIBS})
    if(BUILD_TESTING)
        add_test(NAME nds_gx_unlit_lighting COMMAND nds_gx_unlit_lighting_test)
    endif()

    add_executable(nds_gx_matrix_prefix_test
        src/replay/GxMatrixPrefixTest.cpp src/melonds/HeadlessPlatform.cpp)
    target_include_directories(nds_gx_matrix_prefix_test PRIVATE
        src third_party/melonDS/src)
    target_compile_options(nds_gx_matrix_prefix_test PRIVATE -Wall -Wextra -Wpedantic)
    target_link_libraries(nds_gx_matrix_prefix_test PRIVATE core ${CMAKE_DL_LIBS})
    if(BUILD_TESTING)
        add_test(NAME nds_gx_matrix_prefix COMMAND nds_gx_matrix_prefix_test)
    endif()

    add_executable(nds_2d_background_bench EXCLUDE_FROM_ALL
        tools/benchmark_2d_background.cpp src/melonds/HeadlessPlatform.cpp)
    target_include_directories(nds_2d_background_bench PRIVATE
        src src/replay src/melonds third_party/melonDS/src)
    target_compile_definitions(nds_2d_background_bench PRIVATE NDS_BENCH_DIRECT=1)
    target_link_libraries(nds_2d_background_bench PRIVATE core ${CMAKE_DL_LIBS})

    add_executable(nds_sprite_priority_index_test
        src/replay/SpritePriorityIndexTest.cpp src/melonds/HeadlessPlatform.cpp)
    target_include_directories(nds_sprite_priority_index_test PRIVATE
        src third_party/melonDS/src)
    target_link_libraries(nds_sprite_priority_index_test PRIVATE core ${CMAKE_DL_LIBS})
    if(BUILD_TESTING)
        add_test(NAME nds_sprite_priority_index COMMAND nds_sprite_priority_index_test)
    endif()

    add_executable(nds_sprite_setup_cache_test
        src/replay/SpriteSetupCacheTest.cpp src/melonds/HeadlessPlatform.cpp)
    target_include_directories(nds_sprite_setup_cache_test PRIVATE
        src third_party/melonDS/src)
    target_link_libraries(nds_sprite_setup_cache_test PRIVATE core ${CMAKE_DL_LIBS})
    if(BUILD_TESTING)
        add_test(NAME nds_sprite_setup_cache COMMAND nds_sprite_setup_cache_test)
    endif()

    add_executable(nds_sprite_row_index_test
        src/replay/SpriteRowIndexTest.cpp src/melonds/HeadlessPlatform.cpp)
    target_include_directories(nds_sprite_row_index_test PRIVATE src third_party/melonDS/src)
    target_compile_options(nds_sprite_row_index_test PRIVATE -fno-access-control)
    target_link_libraries(nds_sprite_row_index_test PRIVATE core ${CMAKE_DL_LIBS})

    add_executable(nds_sprite_row_pixel_test
        src/replay/SpriteRowPixelTest.cpp src/melonds/HeadlessPlatform.cpp)
    target_include_directories(nds_sprite_row_pixel_test PRIVATE src third_party/melonDS/src)
    target_link_libraries(nds_sprite_row_pixel_test PRIVATE core ${CMAKE_DL_LIBS})

    add_executable(nds_engine_a_only_test
        src/replay/EngineAOnlyTest.cpp src/melonds/HeadlessPlatform.cpp)
    target_include_directories(nds_engine_a_only_test PRIVATE src third_party/melonDS/src)
    target_compile_options(nds_engine_a_only_test PRIVATE -Wall -Wextra -Wpedantic)
    target_link_libraries(nds_engine_a_only_test PRIVATE core nds_headless_save ${CMAKE_DL_LIBS})
    if(BUILD_TESTING)
        add_test(NAME nds_engine_a_only COMMAND nds_engine_a_only_test)
    endif()

    add_executable(nds_paired_a_line_cache_test
        src/replay/PairedALineCacheTest.cpp src/melonds/HeadlessPlatform.cpp)
    target_include_directories(nds_paired_a_line_cache_test PRIVATE src third_party/melonDS/src)
    target_compile_options(nds_paired_a_line_cache_test PRIVATE -Wall -Wextra -Wpedantic -fno-access-control)
    target_link_libraries(nds_paired_a_line_cache_test PRIVATE core ${CMAKE_DL_LIBS})
    if(BUILD_TESTING)
        add_test(NAME nds_paired_a_line_cache COMMAND nds_paired_a_line_cache_test)
    endif()

    add_executable(nds_engine_b_line_cache_test
        src/replay/EngineBLineCacheTest.cpp
        src/melonds/HeadlessPlatform.cpp)
    target_include_directories(nds_engine_b_line_cache_test PRIVATE
        src third_party/melonDS/src)
    target_compile_options(nds_engine_b_line_cache_test PRIVATE
        -Wall -Wextra -Wpedantic)
    target_link_libraries(nds_engine_b_line_cache_test PRIVATE
        core ${CMAKE_DL_LIBS})
    if(BUILD_TESTING)
        add_test(NAME nds_engine_b_line_cache COMMAND nds_engine_b_line_cache_test)
        add_test(NAME nds_paired_b_line_cache COMMAND nds_engine_b_line_cache_test --paired)
        add_test(NAME nds_direct_framebuffer COMMAND nds_engine_b_line_cache_test --direct-output)
    endif()

    add_executable(nds_touch_oracle_probe
        src/replay/TouchOracleProbe.cpp
        src/melonds/MelonDsBackend.cpp
        src/melonds/HeadlessPlatform.cpp)
    target_include_directories(nds_touch_oracle_probe PRIVATE
        src third_party/melonDS/src)
    target_compile_options(nds_touch_oracle_probe PRIVATE
        -Wall -Wextra -Wpedantic)
    target_link_libraries(nds_touch_oracle_probe PRIVATE
        core nds_headless_save ${CMAKE_DL_LIBS})

    add_executable(nds_live_layer_publish
        src/replay/LiveLayerPublish.cpp
        src/melonds/MelonDsBackend.cpp
        src/melonds/HeadlessPlatform.cpp)
    target_include_directories(nds_live_layer_publish PRIVATE src third_party/melonDS/src)
    target_link_libraries(nds_live_layer_publish PRIVATE
        core nds_headless_save ${CMAKE_DL_LIBS})

    add_executable(nds_live_compact_stream
        src/replay/LiveCompactStream.cpp
        src/melonds/MelonDsBackend.cpp
        src/melonds/HeadlessPlatform.cpp)
    target_include_directories(nds_live_compact_stream PRIVATE src third_party/melonDS/src)
    target_link_libraries(nds_live_compact_stream PRIVATE
        core nds_headless_save ${CMAKE_DL_LIBS})

    add_executable(nds_hps_oracle_responder
        src/replay/HpsOracleResponder.cpp
        src/replay/ConsumedCreditAckDdrProducer.cpp
        src/replay/ConsumedCreditAckMappedDdrMemory.cpp
        src/replay/ExternalTimeWindowDdrProducer.cpp
        src/replay/ExternalTimeWindowDdrBridge.cpp
        src/replay/ExternalTimeWindowLwControl.cpp
        src/replay/ExternalTimeWindowRuntime.cpp
        src/replay/SoundPersistentEpoch.cpp
        src/melonds/MelonDsBackend.cpp
        src/melonds/HeadlessPlatform.cpp)
    target_include_directories(nds_hps_oracle_responder PRIVATE src third_party/melonDS/src)
    target_compile_options(nds_hps_oracle_responder PRIVATE -Wall -Wextra -Wpedantic)
    target_link_libraries(nds_hps_oracle_responder PRIVATE
        core nds_headless_save ${CMAKE_DL_LIBS})

    add_executable(nds_boot_image_probe
        src/replay/BootImageProbe.cpp
        src/melonds/MelonDsBackend.cpp
        src/melonds/HeadlessPlatform.cpp)
    target_include_directories(nds_boot_image_probe PRIVATE src third_party/melonDS/src)
    target_compile_options(nds_boot_image_probe PRIVATE -Wall -Wextra -Wpedantic)
    target_link_libraries(nds_boot_image_probe PRIVATE
        core nds_headless_save ${CMAKE_DL_LIBS})

    add_executable(nds_external_timing_test
        src/replay/ExternalTimingTest.cpp
        src/melonds/MelonDsBackend.cpp
        src/melonds/HeadlessPlatform.cpp)
    target_include_directories(nds_external_timing_test PRIVATE src third_party/melonDS/src)
    target_compile_options(nds_external_timing_test PRIVATE -Wall -Wextra -Wpedantic)
    target_link_libraries(nds_external_timing_test PRIVATE
        core nds_headless_save ${CMAKE_DL_LIBS})

    if(NDS4MISTER_EXTERNAL_TIME_WINDOW)
        add_executable(nds_external_time_window_test
            src/replay/ExternalTimeWindowTest.cpp
            src/melonds/MelonDsBackend.cpp
            src/melonds/HeadlessPlatform.cpp)
        target_include_directories(nds_external_time_window_test PRIVATE
            src third_party/melonDS/src)
        target_compile_options(nds_external_time_window_test PRIVATE
            -Wall -Wextra -Wpedantic)
        target_link_libraries(nds_external_time_window_test PRIVATE
            core nds_headless_save ${CMAKE_DL_LIBS})
    endif()

    if(NDS4MISTER_FPGA_AUDIO_OFFLOAD)
        add_executable(nds_fpga_audio_offload_test
            src/replay/FpgaAudioOffloadTest.cpp
            src/melonds/HeadlessPlatform.cpp)
        target_include_directories(nds_fpga_audio_offload_test PRIVATE
            src third_party/melonDS/src)
        target_compile_options(nds_fpga_audio_offload_test PRIVATE
            -Wall -Wextra -Wpedantic)
        target_link_libraries(nds_fpga_audio_offload_test PRIVATE
            core ${CMAKE_DL_LIBS})
    endif()
endif()

if(NDS4MISTER_USE_MELONDS)
    add_executable(nds_fpga3d_graphics_control_test EXCLUDE_FROM_ALL tools/fpga3d/graphics_control_test.cpp src/melonds/HeadlessPlatform.cpp)
    target_link_libraries(nds_fpga3d_graphics_control_test PRIVATE core)
    target_include_directories(nds_fpga3d_graphics_control_test PRIVATE src third_party/melonDS/src)
    target_compile_options(nds_fpga3d_graphics_control_test PRIVATE -fno-access-control)
    add_executable(nds_fpga3d_prepared_texture_test EXCLUDE_FROM_ALL tools/fpga3d/prepared_texture_test.cpp src/melonds/HeadlessPlatform.cpp)
    target_link_libraries(nds_fpga3d_prepared_texture_test PRIVATE core)
    target_include_directories(nds_fpga3d_prepared_texture_test PRIVATE src third_party/melonDS/src)
    target_compile_options(nds_fpga3d_prepared_texture_test PRIVATE -fno-access-control)
    add_executable(nds_fpga3d_span_cache_test EXCLUDE_FROM_ALL tools/fpga3d/span_cache_test.cpp src/melonds/HeadlessPlatform.cpp)
    target_link_libraries(nds_fpga3d_span_cache_test PRIVATE core)
    target_include_directories(nds_fpga3d_span_cache_test PRIVATE src third_party/melonDS/src)
    target_compile_options(nds_fpga3d_span_cache_test PRIVATE -fno-access-control)
    add_executable(nds_fpga3d_admission_test EXCLUDE_FROM_ALL tools/fpga3d/admission_test.cpp src/melonds/HeadlessPlatform.cpp)
    target_link_libraries(nds_fpga3d_admission_test PRIVATE core)
    target_include_directories(nds_fpga3d_admission_test PRIVATE src third_party/melonDS/src)
    target_compile_options(nds_fpga3d_admission_test PRIVATE -fno-access-control)
    add_executable(nds_fpga3d_emit_test EXCLUDE_FROM_ALL tools/fpga3d/emit_test.cpp src/melonds/HeadlessPlatform.cpp)
    target_link_libraries(nds_fpga3d_emit_test PRIVATE core)
    target_include_directories(nds_fpga3d_emit_test PRIVATE src third_party/melonDS/src)
    target_compile_options(nds_fpga3d_emit_test PRIVATE -fno-access-control)
    add_executable(nds_fpga3d_stream_timeout_test EXCLUDE_FROM_ALL tools/fpga3d/emit_test.cpp src/melonds/HeadlessPlatform.cpp)
    target_link_libraries(nds_fpga3d_stream_timeout_test PRIVATE core)
    target_include_directories(nds_fpga3d_stream_timeout_test PRIVATE src third_party/melonDS/src)
    target_compile_options(nds_fpga3d_stream_timeout_test PRIVATE -fno-access-control)
    target_compile_definitions(nds_fpga3d_stream_timeout_test PRIVATE FPGA3D_EARLY_TIMEOUT_TEST=1)
    foreach(shadow_target nds_fpga3d_shadow_test nds_fpga3d_shadow_timeout_test)
        add_executable(${shadow_target} EXCLUDE_FROM_ALL tools/fpga3d/shadow_emit_test.cpp src/melonds/HeadlessPlatform.cpp)
        target_link_libraries(${shadow_target} PRIVATE core)
        target_include_directories(${shadow_target} PRIVATE src third_party/melonDS/src)
        target_compile_options(${shadow_target} PRIVATE -fno-access-control)
    endforeach()
    target_compile_definitions(nds_fpga3d_shadow_timeout_test PRIVATE FPGA3D_EARLY_TIMEOUT_TEST=1)

endif()
if(NDS4MISTER_USE_MELONDS)
    add_executable(nds_fpga3d_demo_test EXCLUDE_FROM_ALL tools/fpga3d/demo_test.cpp src/melonds/HeadlessPlatform.cpp src/melonds/MelonDsBackend.cpp)
    target_link_libraries(nds_fpga3d_demo_test PRIVATE core nds_headless_save ${CMAKE_DL_LIBS})
    target_include_directories(nds_fpga3d_demo_test PRIVATE src third_party/melonDS/src)
    target_compile_options(nds_fpga3d_demo_test PRIVATE -fno-access-control)
endif()
