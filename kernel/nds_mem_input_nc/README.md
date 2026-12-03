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

The renderer and direct supervisor default to `NDS4MISTER_PACKET_NC=0`. Private
perf8's normal NDS launcher selects 1; setting the variable to 0 before launching
disables it for comparisons. Enabled startup requires the exact included kernel
and module hash. It never forces an incompatible module into the kernel.

The existing recovery lease records ownership before `insmod`. Only a driver
loaded by that launch may be released by its guard, after the helper has stopped.
Normal exit and interrupted startup use the same cleanup path. A preloaded
foreign driver is refused; a busy driver is never forcibly unloaded. No boot
autoload hook or system/kernel replacement is installed.

P039 measured small enabled-build gains with mixed Dawn sampled minima and a
regressing disabled-build control. These are experimental results, not sustained
unique-frame 60 FPS, clean attribution of all gains to mapping, or proof of
improved audio/input latency. See `perf/REPORT.md` and the private raw report.
