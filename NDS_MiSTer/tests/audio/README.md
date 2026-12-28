# Audio tests

Run `make test-audio` in the source root with Python 3, Clang, Icarus Verilog and Verilator. Run `make sim-workload` to include both DS CPUs, the memory fabric, graphics and the real MiSTer output ports. The diagnostics panel is also covered by `make test`.

## Sound engine

The five small synthetic fixtures come from NDS4MiSTer's `src/replay/fixtures/melonds-raw-*` tests. They contain generated register writes, sample-memory responses and raw signed stereo output from melonDS. They contain no retail game or recorded music. The converter checks the header, length, CRC and timestamp sequence. It supplies sample memory by word address and exercises ARM7 byte, halfword and word writes. It uses the final signed stereo pair before any output filtering as the reference.

After reset, melonDS schedules an initial mix with zero elapsed cycles. We verify its silent record separately. Each following mix advances the timers by 512 and corresponds to one GuardianSoul output step. The five tests compare 449 timed pairs. A sample fetch from an unseeded address fails. The memory model checks data and address ranges, and lets the core choose its prefetch timing.

## Filter and diagnostics

The filter derives from NDS4MiSTer's beta 7 sound reconstruction experiment. Its generated Q15 ROM has 32 phases with 32 taps each. Each phase sums to 32768. The spectrum test uses a 14 kHz stimulus with a 12000-count peak and measures the unwanted frequency near 18.73 kHz. The spectrum and drift simulations use a divider of 128 to shorten simulation time. Separate tests exercise the production 512 and 256 clock dividers with independent source and audio clocks.

The memory queue holds 64 pairs. Its nominal phase increment is the source rate divided by 48000 in Q32. Outside the 38 to 42 pair range, a bounded adjustment of 1/2048 source sample per 48 kHz output sample compensates for small differences in oscillator frequency. Both the step and adjustment halve at 96 kHz. A forced starvation must mute and re-prime. Forced input overload and saturation must increment the appropriate counters. The audio display decoder is `decode_audio` in `scripts/read_fps.py`.

## Dev probe

Run `make audio-probe` to build `build/audio-probe/NDS_AudioProbe_201.nds`. It plays two independent synthetic PCM16 loops for about 20 seconds and then mutes. Lower the listening volume before testing. One panel is red and the other green. The left channel has 31 cycles per 1024 samples, the right 438. Nominal frequencies are 990.8 Hz and 13999.1 Hz.

Capture the same part of each run through the same stereo input with filter, sample rate, volume, handling of stereo channels and all gain settings unchanged. Decode to 48 kHz interleaved little-endian stereo float32. Run `python3 scripts/measure_audio_probe.py capture.f32` with NumPy installed. It measures six one-second Hann windows starting one second into the capture, reporting the percentage of power within 20 Hz of each target. This includes the whole capture chain. Audio in real game scenes is variable and should be checked separately.
