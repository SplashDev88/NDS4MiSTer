# Performance optimization workflow

Primary target: **Dawn of Sorrow**, after completion of CLOSED P024. See `GOAL.md`. MKDS and NSMB are regression checks. For Dawn routine tests, follow `testing-rig/perf/AGENTS.md` and use its existing runner.

The current user priority is short native gameplay screens, useful speed/smoothness improvements (including small gains), and working private betas. Additional measurement infrastructure is not a prerequisite for optimization. The detailed native-60 contract below is a reference for eventual claims, not a gate on each experiment.

Current quality constraint (December2): retain native3Ddetail and shadows. Half Rows and shadow removal were rejected by the user. Do not trade picture detail, draw distance or effects for measured speed. Both MiSTers may be used for independent quick tests; restore the retained play beta with native resolution/shadows afterward. Record the installed launcher override when an archived ZIP has older defaults.

1. Read LEDGER.md and REPORT.md. Check existing implementations and closed ideas before choosing a measured ARM hotspot. Reopen a closed idea only with a named changed prerequisite.
2. Pin source and binary identities, ROM/region/revision, clock, graphics settings, save seed and inputs. Visually verify the actual scene. Keep personal saves and normal installations intact; private assets stay out of Git.
3. Implement one distinct change behind an independent build/runtime flag. Use focused arithmetic, ABI or ownership checks appropriate to the change.
4. Screen it with one short same-scene native A/B using the existing game-clock, publication and image checks. Do not run full-trace multi-minute ABBA tests before this screen. Name each metric accurately; publication rate is not unique physical FPS.
5. Close/revert a clear loss. Repeat promising or ambiguous small gains in reverse order. Use a longer trace/correctness run only when justified by a promising result or a specific functional risk.
6. Inspect both screens and pacing. Run the existing short NSMB/Dawn regressions before retaining a shared renderer improvement. Small measured gains are worth retaining; do not invent a minimum FPS threshold.
7. For game patches, use exact ROM identity and original-byte guards, documented addresses/replacements and independent flags. Never widen an identity match to cover an unverified revision. Check overlays/reset/lifetime as appropriate.
8. Record hypothesis, change, scenes, raw before/after, verdict, implementation commit, flag and limitations in LEDGER.md. Keep rejected evidence so the same idea is not repeated.
9. Package retained gains as private perfN betas with the matched helper, existing RBF when RTL is unchanged, patch files, checksums, corresponding source/provenance and honest notes. Preserve native detail/shadows and list remaining visible issues. Do not claim 60 FPS or solved pacing without evidence.
10. Resume FPGA work only for a concrete measured bottleneck or a necessary claim-validation step. Changed RTL needs utilization and timing review; do not call the existing baseline timing-closed.

## Measurement contract

`logic.csv`: one hardware-timestamped event per completed game-logic update, including session and monotonic logic frame ID. A DS LCD tick, GX swap or HPS publication is not automatically a game-logic frame.

`vblank.csv`: one row per physical display VBlank with session, monotonically contiguous VBlank ID, hardware timestamp, adopted guest-logic frame ID and source-frame ID, both visible RGB framebuffer hashes, underflow status and recorder-loss counter. Hashes refer to the bank actually scanned, not a newer published bank. Per-screen results are retained; paired hashes alone must not hide a held gameplay screen behind an animated map.

`stages.csv`: per-thread, per-frame stage spans with start/end timestamp, exclusive CPU nanoseconds, inclusive wall nanoseconds, parent/span identity and work counts. Required categories: GX dispatch, transform/lighting, clipping, texture decode/upload, rasterization, 2D/capture, ARM→FPGA transfer and synchronization waits. HPS guest CPU emulation is N/A in the hybrid path.

`fpga.csv`: same-session snapshots of total cycles, HPS-wait cycles, bridge/DDR read/write bytes and FIFO underflow counters. Define whether counters overlap; use seqlocks or snapshot latches. Record wrap/drop information.

`run.json`: provenance, scene/checkpoint/input validation, instrumentation capabilities and validation receipts for audio, input latency, visuals and functional lifetime. Missing information cannot pass. Static-frame hash equality is reported honestly even where game logic advanced.

One-percent low means 1e9 divided by the mean duration of the slowest ceil(1% * N) measured logic-frame intervals. Pacing enforces at most one miss in every rolling 600-VBlank window, not just an aggregate average. Unique FPS requires both changed visible pixel hashes and a new mapped logic frame; never infer it solely from sequence increments. Both top and bottom rates are reported to expose one-sided stalls.
