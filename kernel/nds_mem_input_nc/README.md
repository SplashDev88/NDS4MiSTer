# Optional read-only packet driver

This separate GPL-2.0 Linux module maps only physical `0x3fc10000..0x3fc4ffff`
as read-only Normal Non-Cacheable memory. It rejects writes, execution, control
pages, publication pages and mappings outside the four packet slots. It does
not allocate RAM or change FPGA behavior, clocks, packet validation or barriers.
The helper replaces its own Device mapping; concurrent memory-type aliases
must not be created by diagnostics or other processes.

`BUILD_PROVENANCE.json` pins the existing 6.18.38-MiSTer module used by P039.
The matching Linux source, compiler archives and config are the recorded build
inputs. `build-release-6.18.sh` reproduces the kernel-module commands in the
same disposable builder described by `../nds_mem_wc/README.md`; no new kernel
image is required. The module and the GPLv3 userspace launcher are separate
programs. Keep this source and license with the module's source distribution.

`BUILD_PROVENANCE-5.15.1.json` records the build for **5.15.1-MiSTer** from the
same C source. `build-release-5.15.sh` uses the pinned 5.15 kernel and GCC archive
listed there, and `../nds_mem_wc/config-5.15.1-MiSTer`. Use the same container
layout as the 6.18 build. Two clean builds produced identical module bytes;
the prepared config matches the saved config exactly. All six module imports
are exported by the pinned kernel source. The private 5.15 compatibility beta
was subsequently reported working and accepted for the v1.0.9 baseline.
`QUALIFICATION-5.15.1.json` records the exact tested archive and user feedback.
Detailed kernel protection/lifetime logs and performance measurements were not
supplied with that report. The build provenance retains its original build-time
validation status.

The renderer and direct supervisor default to `NDS4MISTER_PACKET_NC=0`. The
normal public NDS launcher selects 1; setting the variable to 0 before launching
disables it for comparisons. The supervisor selects the exact included module
and checksum for the running kernel. Both 5.15.1 and 6.18.38 keep Packet NC
enabled, with identical renderer/host/FPGA binaries and optimization choices.
Other kernels, missing modules, wrong hashes and wrong vermagic fail preflight.
It never forces an incompatible module into the kernel.

The existing recovery lease records ownership before `insmod`. Only a driver
loaded by that launch may be released by its guard, after the helper has stopped.
The receipt records the selected kernel and its module hash. Receipts from the
previous 6.18-only launcher remain recoverable on that same boot.
Normal exit and interrupted startup use the same cleanup path. A preloaded
foreign driver is refused; a busy driver is never forcibly unloaded. No boot
autoload hook or system/kernel replacement is installed.

P039 measured small enabled-build gains with mixed Dawn sampled minima and a
regressing disabled-build control. These are experimental results, not sustained
unique-frame 60 FPS, clean attribution of all gains to mapping, or proof of
improved audio/input latency. See `perf/REPORT.md` and the private raw report.

## Packaging the compatibility beta

After committing the source, use `tools/package_packet_kernel_beta.py` with
`--base` pointing to the verified v1.0.8 standalone ZIP, `--module` pointing to
the new 5.15 module, and `--output` naming a new beta ZIP. It validates the
base release, both module pins and the module's source/config provenance,
updates runtime checksums, and preserves all other runtime components.
The beta installs in the normal `Scripts/NDS.sh` and `Scripts/.NDS` layout.
Its menu continues to show v1.0.8 because the host binary is unchanged.
