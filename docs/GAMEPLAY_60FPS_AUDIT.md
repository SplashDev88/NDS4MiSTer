# Gameplay and frame rate audit

The detailed Mario Kart DS bridge profile on Dev measured **28.14 ms per fresh draw**, 11.42 ms above the 16.72 ms budget at 59.826 Hz. The largest costs were command generation (9.98 ms) and scanlines after 3D completion (7.85 ms). One-pass composition saved 0.76 ms on matched bridge pictures in a separate race. Sustained 60 FPS remains out of reach on this route. The host also had an independent gameplay bug that could lose a complete button tap during one poll.

This audit starts at the local v1.1.5 Dawn20 candidate `c20adc6`, which includes the accepted New Super Mario Bros. (NSMB) changes on top of v1.1.4 `2a040f7`. The measurements in the priority list come from the original audit. The most recent board tests appear first. Earlier decisions and offline results follow.

## 1.1.5 private baseline with the final NSMB changes

The build at `1097613` combines the earlier 1.1.5 gameplay package, the one-pass Kart compositor from `0c501ed` and the final NSMB changes from the Face trial. It retains ordered input events, contiguous command transfers, the Edge map fixes and the foggy stage path. The host and FPGA match the previous 1.1.5 package.

### NSMB on Play

The closing silhouette uses the software path for the large mirrored overlay and reuses color modulation across equal texels. For the verified US, European, Japanese and Korean layouts with packet lookup and reduced bone reads, the loader prepares 16 verified shape lists. Seven new lists cover Piranha Plant, Lakitu, the cloud and the Spiny models. The renderer preserves the final matrix scale as well as the restore. The original cartridge file stays unchanged.

Both prepared modes produced the same six model resources and 16-shape table for all four retail cartridges and the US Wii U reissue. The US prepared images are unchanged. The European and Japanese Wii U reissues use their corresponding regional profiles with separate identity checks. Their images were unavailable for this test. The performance measurements below are from the US cartridge.

**Visual tradeoff.** Culling back faces on Lakitu, the cloud, Spiny, its shell and the egg can change their silhouettes wherever they appear. In the original Dev trial, 38 closely matched images differed by a median of 35 pixels out of 49,152. Seventeen images had no close match. This comparison does not cover every pose. Load an in-game save and enter the level again so it gets the new models. A state from another build may fail its identity check or contain the old models.

The ARM service self-test passed. All seven virtual cartridge images matched the final Face trial. Both prepared modes expanded to the same 5,942 command and parameter words as the original stage lists. The segmented transfer test passed 12,517,516 checks. The package passed 191 Linux tests, 14 downloader tests and both simulated kernel preflights.

Two nine-second tests ran the exact combined ZIP on Play. The Lakitu test used a private checkpoint copy with the verified replacement lists that a fresh level load would use. The silhouette test started the observer before restoring the checkpoint. The meter counted distinct main-screen pictures. Both runs used all 16 lists, had zero faults and missed no samples. The protected files matched on exit. These are short checks of the merged build. The earlier Face results came from Dev.

| Scene | Measured time | Changed pictures | Visible FPS | p95 gap | Longest gap |
|---|---:|---:|---:|---:|---:|
| Closing silhouette | 0.55 s | 31 | 56.36 | 20.41 ms | 33.97 ms |
| Lakitu and Spinies | 4.55 s | 257 | 56.48 | 32.48 ms | 34.52 ms |
| Map after the castle | 5.00 s | 207 | 41.40 | 34.01 ms | 50.05 ms |

### Kart command generation on Play

One 39-second Figure-8 race per build with Large Main. All three changes were isolated against the one-pass Kart build before merging the NSMB changes. Each variant matched the recorded commands, decoded texture data, uploaded texture data and software fallback pixels for all 13 dense snapshots. The replay used simulated submission and cold allocations. Use live races to evaluate speed.

| Change | FPS, 8–35 s | Bridge FPS, 25–35 s | Bridge clock pace | Bridge p95 gap | Gaps over 50.15 ms | Matched bridge draws | Mean draw change |
|---|---:|---:|---:|---:|---:|---:|---:|
| One-pass control | 34.89 | 27.69 | 96.50% | 47.08 ms | 5 | — | — |
| Skip unlikely interior rows | 33.51 | 27.03 | 94.85% | 47.52 ms | 4 | 81 | +1.45 ms |
| Resume after a clipped row | 32.54 | 26.79 | 93.67% | 49.37 ms | 10 | 59 | +1.17 ms |
| Share the two edge fractions across W, Z, RGB and UV | 30.45 | 25.12 | 89.38% | 52.00 ms | 22 | 98 | +0.92 ms |

The control's two complete 120-draw bridge samples spent 9.68 and 8.31 ms generating 6,386 and 6,201 commands per draw. The earlier 9.98 ms figure came from Dev with different traffic and layout. The Play control averaged 26.46 ms for a complete bridge draw, 9.74 ms beyond the budget. The draw overrun exceeds even the slower of those two command samples. Reaching 60 FPS still requires savings elsewhere.

**Drop all three experiments.** The replay median per-frame changes were −1.20 ms, −0.12 ms and −0.03 ms, respectively. The live races all showed slower mean bridge draws after pairing pictures within 0.35 race seconds and 5% of polygon count or 20 polygons, whichever was greater. The final run had heavier traffic. A complete bridge sample averaged 7,206 commands per draw and 10.39 ms in command generation. Matching polygon count cannot account for the extra coverage. These short runs are enough to withhold the changes, but they do not isolate the cause of every slowdown.

The grouped fallback rows accounted for the largest share of the archived command profile (25% of CPU samples). Prepared interiors took 20%, memory copies 11%, strip traversal 11% and span preparation 5.5%. These samples include cold setup and simulated transport. For the next trial, count commands in the matched bridge window and focus on duplicate descriptor packing when a narrow polygon revisits its right edge. Keep both visits in the original order to preserve coverage and depth.

## Earlier 1.1.5 gameplay baseline and bridge follow-up

The private 1.1.5 package at `63e5303` adds the NSMB Edge fixes to the earlier controller and bulk-copy changes. Play launched that version in a separate test directory. The subsequent Kart build at `a353984` contains one more renderer change, `0c501ed`. Both use the same 1.1.5 host, FPGA and settings. The diagnostic timers and direct destination experiment are excluded from both builds.

### New Super Mario Bros. on Dev

The combined ZIP includes the accepted overworld, intro and dense foggy stage changes from `65415d0`. The moving map uses the packed renderer with fog preserved. Recognized overworld frames can reach 1,152 polygons and eligible scrolling maps can use 16-line strips. Dense layered gameplay with fog can use the existing dual-worker software path without a redundant scan. The separate iris wipe experiment was inconclusive and stays out.

An eight-second World 1 travel test on Dev used the **exact ZIP loaded on Play**. Across seconds 0.30–7.80, changed main-screen hashes rose from 24.93 per second on stock Dawn20 to 42.13 on the combined build. The p95 gap fell from 67.36 to 34.23 ms. Standalone Edge had reached 42.27. The display acknowledged 25.33, 42.93 and 42.80 pictures per second respectively.

The final framebuffer snapshot failed after the meter finished. The runner exited before copying raw images. The CSV and display logs survived, with zero reported faults and seven missed image samples in the combined run. Applying the same hash comparison to both controls reproduced their original rates and p95 values. The combined result is a lower bound on visible motion. This run did not establish visual fidelity. The host exited cleanly and the saved files and Dev fixture matched on return.

### Mario Kart DS on Dev

One 43-second Figure-8 race per build with Large Touch. Each experiment changes only the renderer relative to the combined 1.1.5 control. Race time defines the full window (8–35 seconds) and bridge window (25–35 seconds). The latter is part of the full window. Long gaps exceed 50.15 ms. All scored windows have complete samples. One compositor sample was missed outside these windows.

| Race window and build | Visible FPS | Clock pace | p95 gap | Worst gap | Long gaps | Polygons per draw | Mean draw |
|---|---:|---:|---:|---:|---:|---:|---:|
| Full, combined control | 29.68 | 89.44% | 50.74 ms | 66.84 ms | 55 | 839 | 24.13 ms |
| Full, one-pass composition | 33.06 | 94.06% | 47.29 ms | 60.06 ms | 25 | 705 | 22.33 ms |
| Full, direct destination | 34.06 | 96.30% | 46.33 ms | 61.00 ms | 25 | 665 | 21.94 ms |
| Bridge, combined control | 23.89 | 89.15% | 54.77 ms | 66.84 ms | 36 | 1,094 | 29.47 ms |
| Bridge, one-pass composition | 25.43 | 92.14% | 51.77 ms | 60.06 ms | 22 | 1,025 | 28.19 ms |
| Bridge, direct destination | 25.70 | 92.46% | 51.04 ms | 61.00 ms | 18 | 979 | 27.74 ms |

Traffic varied considerably. This control drew 24% more polygons per bridge picture than the earlier four-control average. Use the raw measurements to describe these runs only. For a second check, pair fresh draws one to one within 0.35 race seconds and within 5% of polygon count or 20 polygons, whichever is greater. Polygon count still misses differences in coverage, texture use and other work.

**Keep one-pass composition.** The race layout uses windowed BG0 plus sprites with blending off. [DrawScanline_BGOBJ](../third_party/melonDS/src/GPU2D_Soft.cpp) can select the winning pixel directly, after preparing windows and sprite mosaic. The regular path handles capture, effects, tracing and other layouts. A compiled ARM comparison matched the original on 512 randomized rows (131,072 pixels), including priorities, alpha, window masks and palette selection.

In 108 matched bridge pairs, mean draw fell from 29.79 to 29.03 ms and p95 from 35.35 to 35.06 ms. Mean draw for 86 matched earlier pairs rose from 20.86 to 21.11 ms. Across the full window, 194 pairs improved by 0.31 ms on average. Mean matched bridge draw also improved against each archived Dev control (0.42 to 1.44 ms). Earlier matched means improved against all four as well. The benefit on the bridge is more consistent than the benefit early in the race. Short passes cannot establish a sustained FPS increase.

**Exclude direct destination writes.** This separate trial drew into final screen memory, avoiding two intermediate 256-pixel copies per line. Its lighter race yielded the highest raw rate, but 97 matched bridge pairs improved by only 0.23 ms on average. Against the earlier controls, matched bridge mean was worse in three of four comparisons and p95 was worse in all four.

### Where Kart spends the extra 12 ms

A separate 38-second Dev pass timed the combined control. The replay timeline starts at LCD admission and ends at picture ready, before publication. The temporary clocks were placed at render entry, worker post and wake, polygon setup, the FPGA attempt, the return from the first 3D wait and picture ready. Replay can run during rendering. Adding a second charge for the entire blocked wait would double-count the worker.

During race seconds 25–35 the trace contained 286 pictures. Ten reused 3D and 55 carried detailed timers. The remaining 221 fresh draws averaged 951 polygons and **28.14 ms**, with a 33.74 ms p95. The timing rows below partition elapsed wall time. Rounding accounts for small differences.

| Stage | Mean ms | How to read it |
|---|---:|---|
| Admission to render entry | 0.806 | Output buffers and model preparation |
| Render entry to polygon setup | 0.201 | Includes 0.114 ms waiting for worker wakeup |
| Polygon setup to FPGA attempt | 2.950 | Texture binding, edge and scanline preparation before FPGA preflight |
| FPGA preflight | 1.600 | Start of the original named counters |
| Texture handling | 0.328 | Mean includes occasional expensive uploads |
| Command generation | 9.976 | Largest individual stage |
| Submission | 4.169 | Includes 3.123 ms hardware wait and 1.025 ms copy |
| Counter rounding and worker completion | 0.265 | Ends when the requesting thread resumes |
| Remaining scanline work | 7.847 | Both screens, sprites, caches, remaining replay and HBlank work |
| **Total** | **28.142** | Target per distinct picture is 16.72 ms |

The original four named stages cost 16.073 ms. The remaining **12.069 ms** consists primarily of scanlines after the 3D wait (65%) and polygon setup (24%). The requesting thread waited 16.46 ms for 3D on average, overlapping the work above. Detailed timers increase draw cost, so the separately sampled figures are useful for ranking only. The map engine took 3.33 ms, the main view 2.08 ms, sprite preparation 1.62 ms combined, and the two final output stages 0.80 ms combined. These do not sum to the uninstrumented tail. The detailed samples averaged 32.26 ms per draw.

**The late bridge slowdown coincides with higher FPGA wait.** From seconds 25–30 to 30–35, the polygon mean fell from 1,002 to 897, setup fell from 3.22 to 2.67 ms, and the post-wait tail barely changed (7.82 to 7.88 ms). FPGA wait rose from 2.20 to 4.09 ms and emission from 9.78 to 10.18 ms. The full draw grew from 27.34 to 28.98 ms.

#### Further work in priority order

1. Measure command count, covered pixels and texture traffic together on the late bridge. Emission and the exposed FPGA wait together consumed 14.27 ms there. Evaluate reduced command traffic against exact shadow order and both screens.
2. Reduce the rotating map's affine sample cost in `DrawKartLayers`. Preserve live palette changes and priority at the seam. Full-map tests in the archive already ruled out simple tile runs and endpoint checks.
3. Separate texture binding, edge setup and scanline list building in `SetupRenderPolygons` before changing polygon setup. Average setup grew from 1.38 ms before the bridge to 2.95 ms on it. Thread wakeup alone offers little headroom.

Private evidence lives in `evidence/kart113/large115/dev-touch-Aud{combined2,layers1,speeddst1,timers2}`, `experiments/gameplay-60fps-audit/parts.txt` and `evidence/v115-gameplay/REPORT.md`. The original startup check stopped before driving on a banner mismatch, and an earlier diagnostic log was trimmed on shutdown. Neither enters these measurements. No profiling code ships.

## Earlier board tests

**Kept the input fix and the bulk row copy. Reverted both Kart changes and Dawn intake batching.** None of the trials established 60 visible FPS. Both machines resumed their original sessions. The checks matched the original host, renderer, FPGA, save and quick state. The two retained changes were tested individually. No combined build was installed.

Each experimental build changes one component. Rebuilding the control produced the exact Dawn20 renderer, SHA-256 prefix `8bfd2d0da4d8`. All trials used the original FPGA. The renderer trials used the matching v1.1.4 host from the archived Dawn20 kit. The input test uses the v1.1.5 host. Each comparison stays on one board and layout. Controls are archived runs of the same route unless indicated otherwise.

### Mario Kart DS

Figure-8, 50cc, upper-screen motion. The race clock defines the windows. Dev uses Large Touch and the mean of four control drives. Play uses Large Main and one control drive. Long gaps exceed 50.15 ms. The final column counts polygons per picture to expose differences in traffic and camera position.

| Board and run | Race seconds | FPS | Clock pace | p95 gap | Worst gap | Long gaps | Polygons |
|---|---|---:|---:|---:|---:|---:|---:|
| Dev control | 8–35 | 33.71 | 95.44% | 43.79 ms | 61.82 ms | 11.75 | 680 |
| Dev narrow edges | 8–35 | 34.78 | 95.81% | 44.55 ms | 58.28 ms | 16 | 649 |
| Dev texture index | 8–35 | 32.67 | 90.19% | 48.96 ms | 64.71 ms | 37 | 729 |
| Dev control | 25–35 | 27.41 | 95.11% | 47.75 ms | 58.62 ms | 6.75 | 883 |
| Dev narrow edges | 25–35 | 27.23 | 93.56% | 47.93 ms | 58.28 ms | 11 | 893 |
| Dev texture index | 25–35 | 24.49 | 88.08% | 52.07 ms | 64.71 ms | 25 | 1,060 |
| Play control | 8–35 | 32.12 | 93.96% | 47.07 ms | 64.08 ms | 24 | 715 |
| Play narrow edges | 8–35 | 34.19 | 96.26% | 46.82 ms | 63.04 ms | 23 | 632 |
| Play control | 25–35 | 26.00 | 93.52% | 50.17 ms | 64.08 ms | 15 | 933 |
| Play narrow edges | 25–35 | 24.03 | 91.72% | 52.07 ms | 63.04 ms | 23 | 1,047 |

**Reverted narrow edges in `fd278b3`.** Both drives improved overall FPS with fewer polygons, then lost race pace and accumulated more long gaps on the bridge. In 104 Play bridge pairs matched within 0.35 race seconds and similar polygon count, average draw time improved from 29.43 to 28.66 ms. The equivalent Dev comparisons were mixed. Varying traffic prevents attributing every difference to code. The high-load gameplay results do not justify keeping the change.

**Reverted the texture index in `e6b1006`.** The isolated Dev drive fell below all four controls for race pace and had more than twice as many long gaps as the worst control. The bridge was about 20% denser than average. Draw time for similar pictures was sometimes lower, but the overall result did not demonstrate a gameplay win. All three new race captures had zero missed samples.

### Dawn of Sorrow

Both routes use the same scene-specific checkpoints as the original Dawn20 and Dawn34 trials. The shop window starts nine seconds into the walk. The fight covers the full eight-second action sequence. Times measure adoption of changed pictures on the moving screen. Each run had zero missed samples and all display acknowledgements were present.

| Board and route | Visible FPS | p95 gap | p99 gap | Worst gap |
|---|---:|---:|---:|---:|
| Dev shop control | 38.26 | 40.68 ms | 44.21 ms | 48.05 ms |
| Dev shop batched | 38.90 | 38.53 ms | 48.49 ms | 54.85 ms |
| Play fight control | 38.84 | 40.41 ms | 45.14 ms | 54.43 ms |
| Play fight batched | 39.26 | 36.98 ms | 47.18 ms | 65.17 ms |

**Reverted batching in `8d17499`.** Typical intervals improved, but p99 and worst-case stalls grew on both boards. The shop walk also exceeded the control's worst gap in the earlier isolated trial. All three matched walking segments were reached without a movement jump larger than three pixels.

### Controller input

**Kept `b19c391` for input correctness.** The queued chord regression passed on Dev's Cortex-A9 with simulated input reports and SPI. The host-only NSMB trial also used scripted keys through the live system. Both copies of the same checkpoint reached the map. The meter started at different points in the transition, so the six-second comparison starts 50 ms after the first lit frame following the blank in each run.

| Dev map return | Changed main pictures | FPS | p95 gap | Worst gap | Gaps over 50.25 ms | Guest Hz |
|---|---:|---:|---:|---:|---:|---:|
| v1.1.5 control | 170 | 28.33 | 51.65 ms | 72.99 ms | 16 | 59.52 |
| Queued reports | 169 | 28.17 | 51.60 ms | 71.32 ms | 17 | 59.54 |

One fewer changed picture, one extra long gap and a shorter maximum are inconclusive for speed in one short run. Both captures had zero missed samples and zero reported faults. The regression establishes delivery to the host's SPI interface. This run did not measure end-to-end controller latency.

### Spirit Tracks

**Kept the bulk row copy in `1846c0e` for lower upload cost.** Dev ran two fresh 18-second train captures. Scoring covered guest frames 240 through 1199. The control missed one sample at frame 178, outside the window. The trial missed none. Both runs showed 515 changed main pictures, 433 changed touch pictures and 529 changes on either screen.

| Dev train | Main FPS | Touch FPS | Main p95 gap | Longest main gap | Upload per accepted picture |
|---|---:|---:|---:|---:|---:|
| Control | 32.07 | 26.96 | 41.30 ms | 222.23 ms | 1.205 ms |
| Bulk copies | 32.10 | 26.99 | 41.39 ms | 227.17 ms | 0.994 ms |

Both runs had a single long main-screen hold between the same guest frames, 555 and 567. The new copy did not resolve it. At the same 840-attempt profile checkpoint, each run had 729 accepted pictures. Total upload time fell from 878,665 to 724,690 microseconds (17.5%), despite a small increase in commands. Upload time includes texture and descriptor work. FPGA wait time increased from 1.463 to 1.554 seconds in aggregate. The visible rate was effectively unchanged.

## How to read the measurements

Aim for a distinct picture every refresh in scenes that animate at 60 FPS. A game updating every other refresh normally takes 33.43 ms per picture. Keep native timing, both screens, 3D detail, shadows, audio and input response intact. No new frame skipping, clock changes or FPGA changes are included.

Track the moving screen, matched game progress and the tail of the frame intervals separately. [FrameActivity.h](../src/common/FrameActivity.h) detects RGB changes, including a blinking HUD. A display publication can repeat a picture. A 3D swap can happen without a new visible picture. Compare gameplay motion with the same route in melonDS and count missed capture samples.

| Archived scene and build | Visible FPS | Game pace | Longest gap | Gaps over 50 ms |
|---|---:|---:|---:|---:|
| Kart Figure-8, Ack653, 8–35 race seconds | 34.35 | 96.01% | 62.41 ms | 11 |
| Same run, 8–20 | 41.38 | 97.55% | 47.64 ms | 0 |
| Same run, bridge 25–35 | 26.99 | 93.71% | 60.81 ms | 9 |
| NSMB World 1 map, Layers512 | 39.24 | 100.1% | 32.79 ms | 0 |
| NSMB lightning and lead-in, Layers512 | 43.62 | 99.4% | 44.2 ms | 0 |

Kart pace uses the race clock. NSMB uses matched motion against the reference, with small measurement error. The first three rows overlap. The 26.57 ms draw estimate comes from a separate Dawn20 Large Touch sample averaging 883 polygons per bridge picture, with a 32.46 ms p95. Do not combine timings across these runs.

## Original priorities and offline evidence

### 1. Preserve queued button presses — fixed in `b19c391`

[Host::inputs](../tools/standalone_host/host.cpp) drained all pending events before sending one combined joystick state. A press and release in separate reports during the same poll disappeared. The host now reads up to 16 events at once, forwards changed states at each completed report and preserves other pads' held buttons. It still reconciles disconnects and menu changes. The poll descriptor vector keeps its allocation between iterations.

The added [regression](../tools/standalone_host/test_host_motion_input.cpp) failed on the original host and passed after the change. It verifies both SPI updates for a chord while another controller holds a button. A game can still miss a pulse shorter than its own sampling interval. The change adds no artificial hold.

### 2. Reduce Kart command generation time — trials `0d8aa4d` and `5ea753a` reverted

Two full 120-picture Ack653 bridge samples spent 9.53 and 9.59 ms emitting commands, 1.71 and 1.44 ms on setup, and 3.96 and 4.76 ms submitting. Submit includes wait and copy. Another 12.54 and 11.55 ms of draw time fell outside the named stages. The later bridge timing pass above breaks down that remainder. CPU and FPGA work overlap.

[TryFpgaFrame](../third_party/melonDS/src/GPU3D_Soft.cpp) abandoned the texture index on the first shadow or mask, rebuilt a tree from the polygon list and repeated lookups. All 41 sampled frames contained shadows or masks. They used 11–44 bindings, within the existing 64-entry index. The trial skipped masks during indexing, included textured shadows, validated tiled shapes and retained the full fallback on overflow. Mask handling and the order of shadow drawing stayed unchanged.

**Short spans.** Of 199,818 span commands decoded from those frames, 87,756 (43.9%) covered at most four pixels. They represented only 160,339 of 4,197,719 addressed pixels (3.8%, including overdraw). Of those short spans, 72,787 used perspective W-buffered textures, mode 0 and polygon alpha 31. Temporary counters found 16,283 in that group leaving the prepared loop at a single pixel and 23,634 at overlapping or touching edges.

Commit `0d8aa4d` reused the existing overlap rules for Kart's opaque 0x0d strips. It kept Kart's full coverage calculation and descriptor validation. Reversed edges and repeated right-edge draws kept the general path. The prepared loop handled **20,141 → 58,991** of the 72,787 selected short spans (27.7% → 81.0%). Across all lengths it emitted 94,315 → 141,358 commands. All 41 captures exercised the change. Commands and pixels were preserved. The increase in fast-path use cannot be converted to FPS without measuring the ARM cost.

**Risk.** An older narrow-row experiment (K85) improved bridge FPS from 19.26 to 21.61 while the whole 5–40 second route moved from 26.14 to 26.04. An older index experiment (K393) improved 5–35 second FPS from 29.43 to 30.56 while bridge FPS fell from 25.01 to 22.91 and bridge pace from 95.84% to 91.29%. Compare the two commits separately and match polygon density. Check both the bridge and the full drive.

### 3. Reduce Dawn of Sorrow intake overhead — trial `688b2d7` reverted

The Dawn20 trace saw about 468,000 records/s, with 77.3 ms/s in acquisition and 59.4 ms/s in intake. [Hybrid3DService](../src/replay/Hybrid3DService.cpp) grouped accounting in the trial for consecutive validated VRAM write pairs on the three existing retail Dawn profiles. It stopped at priority polls every 64 records and heartbeats every 256. Replay still processes every write. Diagnostic and model-tracking paths retain individual handling.

| Earlier isolated Dawn20 → Dawn34 comparison | Visible FPS | Display p95 | Worst gap |
|---|---:|---:|---:|
| Shop walk, development board | 38.26 → 38.47 | 40.68 → 36.51 ms | 48.05 → 52.61 ms |
| Fight, play board | 38.84 → 40.06 | 40.41 → 36.67 ms | 54.43 → 50.05 ms |

Each route had one trial on its respective board. The worst shop gap crossed 50 ms. Dawn20 mean draw time was still 22.93 ms in the shop and 21.38 ms in combat. Separate software 3D band time in `RenderScanlineBand` from 2D tile work in [DrawBG_TextImpl](../third_party/melonDS/src/GPU2D_Soft.cpp) on the slow pictures. Intake alone cannot close the gap.

### 4. Target the dense NSMB map separately from the castle

World 1 map preparation took 21.06 ms at the median. Two groups of 120 pictures spent 10.95 and 10.84 ms on emission, about 1.9 ms waiting and 0.68 ms copying. Compare interior encoding and edge transitions during camera movement using the same counters as Kart. Keep the map's existing dense edge path. The castle route to the door reached 59.62 FPS with one missed sample, so it makes a useful regression check.

Avoid shortening the texture rejection cooldown. All 352 earlier castle frames exceeded the 266,240-byte raw budget. Packing admitted them but added expensive emission. On the map an exact depth test removed 67,796 commands while FPS fell from 39.24 to 38.49. Measure total time per picture and the visible result.

### 5. Publish complete rows efficiently — implemented in `1846c0e`

[Frame::publish](../tools/fpga3d/transport.h) copied eligible rows one 64-byte descriptor at a time outside game-specific paths. It now uses the existing bulk copy for contiguous write-combined memory and splits segmented copies at each padding boundary and the transition to the texture tail. It retains capacity checks, ownership, fences and the same publication frequency. Device memory, padding-only layouts and depth-filtered rows keep their original paths.

Kart and NSMB already had bulk paths. The historical Spirit Tracks train log recorded 719 MB uploaded for 1,058 MB requested. Those are texture counters. To separate descriptor and texture costs, inspect misses in the existing camera texture reuse path during turns.

### 6. Identify where game pace falls behind

[MatchedDisplayAdmission.h](../src/replay/MatchedDisplayAdmission.h) normally admits a picture within one logical frame of the input head, subject to a packet limit. The service has extra rules for alternating Kart camera banks and for Dawn after a missed picture. Compare packet age, skipped pictures, late LCD lines and the race clock through the bridge. Separate slow guest progress from expensive presentation. Increasing queue depth can show older input for longer. Leave the policy alone until the cause is clear.

### 7. Revisit enlarged layouts only with matched work

An earlier FPGA experiment reused duplicate display rows. Large Touch improved from 33.71 to 36.02 FPS, with 824 versus 883 polygons per bridge draw. Large Main long gaps increased from 10.75 on average to 18. Keep that experiment separate. Require both layouts, comparable geometry, correct analog output and a timing review before adopting RTL changes. [Architecture notes](architecture.md) document unresolved static timing.

### 8. Check periodic host stalls

`Host::run` scans devices every 1.5 seconds, normally polls for up to 2 ms and calls `fdatasync` every 500 iterations with a save open. Saves also use `O_DSYNC`. If stutters are periodic, correlate slow input polls with scans and sync calls. There is no measured stall from either yet. Preserve save durability.

## Offline checks and evidence

* Six Linux host test programs passed, covering motion and mapping, touch mouse, touchpad, alternate controls, lid and microphone, and screen peek. The Cortex-A9 host and controller regression also built, and the test passed under ARM emulation.
* The combined ARM service self-test passed, including 98,304 VRAM pairs and 512 mapping masks. The existing Dawn differential test covered two archived streams in three prefix modes and 8,192 generated cases. It grouped 878,325 of 939,582 archived record visits without changing results or checkpoints. Profile-guided compilation warned about stale source locations and profile data. Use equivalent build settings for a timing comparison.
* Kart matched 164 files across 28 archived frames and 13 additional frames with at least 1,000 polygons. The references were the archived K653 outputs and a Dawn20 control for the dense set. All 219,121 descriptors, staged textures, tiled uploads and forced-timeout software images agreed. This check does not measure board rendering.
* Existing transport, tiled texture, NSMB reuse, segmented publication and game profile tests passed with undefined-behavior checks. Verilator passed the contiguous stream test with six fixtures and the segmented test with 66 completions, 18 rejections and 3,637,248 pixel comparisons.

The [existing performance workflow](../perf/WORKFLOW.md) and one short replay per board, scene and variant were used for the follow-up. Each trial checked the component identities, installed files, settings and saves. No physical controller latency or audio fidelity measurements were made. The short runs do not establish sustained performance across levels. The later bridge analysis above separates the previously unattributed work and compares nearby pictures of similar complexity.

New local records are under `evidence/kart113/large115/*-Aud*` for Kart, `evidence/kart113/ns115/{shop-audit34,dawn-playaudit34}` for Dawn, `experiments/gameplay-60fps-audit/runs/queued/mask` for input and `evidence/zelda-post112/Audtrain*` for Spirit Tracks. Kart controls are the Dev T1–T4 runs in `evidence/pocket-v060-trials/texture/touchruns` and Play’s `large115/play-main-reference`. The host control is `evidence/nsmb-feedback-115/runs/stock/mask`.

Historical inputs are in the private workspace under `evidence/kart113/`. The main records are `kartpace653.txt`, `curve83.md`, `reg393.txt`, `large115/{NOTES.md,lines-cost.txt}` and `ns115/{stages4.txt,intake33.txt,cost20.txt,tails34.txt,score6.txt,lead4.txt,triage.json,handoff.md}`. The temporary counter results are in `experiments/gameplay-60fps-audit/test/{probe,narrow}/rows.txt`. No game data or new benchmark framework is included.
