# ARM9 data-cache writeback

Decision of December 14, 2026, based on v1.1.0 at `921cb2165057c6d446b7a796e3698d14c4ed3784`.

Retain [#65](https://github.com/SplashDev88/NDS4MiSTer/issues/65) for correctness. The retained RTL excludes the [#66 victim buffer](https://github.com/SplashDev88/NDS4MiSTer/issues/66). These findings describe the private candidate. The published v1.1.0 package predates the fix.

## What the fix preserves

A cached store can modify the lower 16 bytes of a 32-byte line while an uncached write updates the upper 16 bytes in RAM. Cleaning or evicting the cached line used to overwrite the newer value in the upper half with the stale cached copy. The same problem occurred in the opposite direction.

The [ARM9 cache](../third_party/Nitro_DarkSide/d2dabe/rtl/nds_cache9.vhd) tracks two dirty bits per data line. Both store-hit paths mark the addressed half when a byte lane is enabled. A clean, clean-and-invalidate or replacement takes the corresponding writeback path.

| Dirty halves | Word indices sent to memory | Writes |
|---|---|---:|
| Neither | None | 0 |
| Lower only | 0–3 | 4 |
| Upper only | 4–7 | 4 |
| Both | 0–7 | 8 |

The last write must be acknowledged before the operation finishes or a replacement fill starts. A newer external write **within a dirty half** can still be overwritten. Tests use a write through the 4 MiB uncached mirror to reproduce the hazard. They do not exercise a separate DMA engine or establish general cache coherence.

## Reproduction and results

Run from the repository root with NVC or the project's NVC Docker image available.

```sh
bash tools/test_nds_cache_dirty_half.sh
bash tools/test_nds_cache_data_return.sh
bash tools/test_nds_cache_instruction_return.sh
bash tools/test_nds_cache_line_stream.sh
bash tools/test_nds_cache_swp_lock.sh
bash tools/test_nds_cache_write_return.sh
```

The [directed testbench](../rtl/tb_nds_cache_dirty_half.vhd) covers 32 sets, all four ways, four dirty masks and five actions. Each geometry runs with paired and streamed fills and five memory-delay profiles. The checks include byte and halfword stores, queued operations, address and index maintenance, write addresses and payloads, replacement, aliases and reset. The swap suite exercises pending SWP.

| Check | Published v1.1.0 | With #65 |
|---|---:|---:|
| Newer clean-half writes lost in simulation | 12,800 / 12,800 | 0 / 12,800 |
| Newer clean-half writes lost on the development MiSTer | 2,304 / 2,304 | 0 / 2,304 |
| Writes for a single dirty half | 8 | 4 |

All 25,600 directed cases and five existing suites passed on #65. The hardware diagnostic also found no bad stores, bypass errors, stale fills or unrelated word changes. The FPGA fit used 40,810 of 41,910 adaptive logic modules, 546 of 553 RAM blocks and 83 of 112 DSP blocks. Qualification covered functionality. Separate timing sign-off was outside its scope.

At 1 GHz with native rendering and anti-aliasing off, two short comparisons per scene measured the following changes in visible updates per second. The same ARM software ran in both builds.

| Scene | v1.1.0 | #65 |
|---|---:|---:|
| Mario Kart DS, Figure-8 Circuit opening | 21.87 | 22.54 |
| New Super Mario Bros., World 1 castle | 59.50 | 59.58 |
| New Super Mario Bros., World 1 map | 34.37 | 34.17 |
| Ni no Kuni, Morton Street to Mark | 17.12 | 17.25 |

These figures count changes in sampled colors on the gameplay display. They are specific to these routes and do not imply an increase in emulation speed. A back-and-forth Ni no Kuni route produced different camera positions, so the table uses the matched straight walk.

## Why the buffer was dropped

Returning a new line before finishing the buffered writes exposed stale RAM to ARM7 and could discard a write on reset. An ordered prototype preserved the tested ordering by placing the writes and the demand in a single request to the RAM controller. It waited for the writes to complete before the read. Simulated response time improved by 14–26 cache cycles for one dirty half and 28–44 for both.

The first ordered build produced blank screens and a graphics-service fault. A revised build passed the tested gameplay routes but used 211 more logic modules than #65, leaving 889 free. The repeated Mario Kart and NSMB tests showed little change. In four matched six-second Dawn of Sorrow Warg and zombie fights per build, visible FPS rose from 47.56 to 47.99. The mean 95th-percentile gap fell from 32.5 to 30.6 ms, while the longest observed gap rose from 44.3 to 48.1 ms. Enemy positions and damage varied. The revised build omitted the profiling counters, so live dirty-miss frequency remains unquantified.

The measured gain was too small to justify the extra FPGA area and complexity. Keep the half-line fix alone.
