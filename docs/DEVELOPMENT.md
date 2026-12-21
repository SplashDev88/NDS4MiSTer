# Developer guide

For installation and everyday use, start with the [README](../README.md) or
the [quick start](STANDALONE_QUICK_START.txt).

Current private build: [17 October freeze](PRIVATE_BETA_20261017.md).
Architecture and ownership: [current design](architecture.md).

## Compatibility and performance details


The accepted standalone pacing, drawing reuse and write-combining work remain.
Super Mario 64 DS's first-course horizontal-line problem is fixed in the tested
version. Supported larger layouts include tested Kingdom Hearts: 358/2 Days
and Pokémon White 2. File size alone is not a compatibility guarantee: files
up to 256 MiB require all-FF padding above 252 MiB; larger files up to 512 MiB
require it above 464 MiB on this experimental branch (316 MiB in the previous
runtime). The expanded layout requires the matching FPGA/host pair; see
[cartridge storage and ownership](ROM_CAPACITY_464.md). Unsupported layouts
are rejected before upload.

Delayed ROM reads run separately so a slow network transfer can keep loading.
A load stops after **120 seconds without file progress**, not 120 seconds total.
Network folder browsing and Recent Files checks can still stall. Local SD
loading avoids those delays.

Known limitations include slowdown, surging, uneven animation, movie/audio
hitches and incomplete compatibility. Strange Journey can still freeze in its
intro; GTA: Chinatown Wars can show near-camera clipping. The later Jackass,
King Kong and NFS Carbon bundle is not included. NAND cartridge saves, save
states, DS wireless multiplayer and physical microphone input are not implemented.
Button-driven synthetic blowing input is available.
DSi-enhanced game compatibility does not add DSi mode.

The current private beta uses full-rate matched drawing, including NSMB, with
frame skipping disabled. Older half-rate/recovery comparison modes remain in
source but are not selected by this package.

**Display options → FPS Counter** defaults to Off. Simple compares each
successfully published Main and Touch image to the previous image on that
panel. Only RGB666 bits count. Cursor, pixel grid and OSD composition happen
later. Detailed also counts accepted `SWAP_BUFFERS` commands, including
submissions that produce the same picture. These are activity rates per
second. They cannot determine the game's intended frame rate or simulation
speed.

The supervisor shares six 32-bit words between the host and renderer for
one launch. The host samples cumulative counts using elapsed monotonic time.
Opening the menu disables sampling. The next publication on resume or after
a session change seeds fresh history. The display shows `--` while warming up
and after three quiet seconds per field. Old saved On settings select
Simple. The host retains the enable flag in saved status bit 4 and keeps
it low on the FPGA wire. The host stores Detailed in `NDS_fps.cfg`.

Disconnected host Wi-Fi retries are stopped for the current boot to avoid
stalls. Saved network settings and active connections are preserved; normal
Wi-Fi startup returns after reboot. This does not implement DS wireless.


## Architecture

- The **FPGA** runs DS ARM9/ARM7 execution, timing, DMA, cartridge/memory/VRAM
  paths, sound, save/input interfaces and MiSTer video output. It transports
  ordered graphics events to the HPS.
- The **ARM/HPS helper** replays graphics work and composes Engine A,
  Engine B and 3D into complete screen pairs. The FPGA adopts completed banks.
  Write-combining is restricted to pixel-publication mappings; ownership,
  session checks and reset quiescence remain enforced.
- The **standalone host** owns menu/input/ROM/save SPI after normal MiSTer
  exits. A separate supervisor and recovery guard manage the handoff. They
  prevent simultaneous frontend ownership and restore normal MiSTer after a
  handled exit/failure; a kernel or FPGA hang may still require reboot.
- Dual-core raster work, cached drawing and unchanged-3D reuse reduce repeated
  work. Per-game query/cadence choices are in `src/replay/GameQueryProfile.h`
  and `Hybrid3DService.cpp`. They are not all global rendering defaults.
- Sound uses the GPL Nitro_DarkSide engine in
  `third_party/Nitro_DarkSide/d2dabe/rtl/nds_sound.vhd`, with `SOUND_ENABLE=1`.

## Source and builds

The release tag must contain the source matching every shipped component.
For published rc.8, see [SOURCE_PACKAGE.txt](../SOURCE_PACKAGE.txt) for source revisions;
for the private freeze, use its package manifest and [component record](PRIVATE_BETA_20261017.md).
These record binary identities, validation and timing limits. Focused tests and user
acceptance do not establish full playthrough coverage or FPGA timing closure.

The Quartus Prime 17.0.2 project is:

```text
fpga/mister_nitro_console_island/NDS4MiSTer.qpf
```

Build/test entry points:

```sh
./tools/test_nitro_console_island_host.sh
./tools/build_hybrid_3d_service_armhf.sh
./tools/standalone_host/build.sh
```

See [standalone frontend source](../tools/standalone_host/README.md) for menu,
input and recovery tests, and [WC module instructions](../kernel/nds_mem_wc/README.md)
for the pinned kernel/configuration and GPL-2.0 module source. Do not force-load
a module built for a different kernel. Run aggregate helper self-tests on a
host or under ARM emulation, not inside an active hardware game session.

Compiled release files, Quartus databases and private test evidence are not
source dependencies. The install ZIP and checksum are distributed on GitHub
Releases; matching source uses GitHub's automatic source archives without a
duplicate source ZIP asset.

| Path | Contents |
| --- | --- |
| `fpga/mister_nitro_console_island` | MiSTer Quartus project |
| `rtl` | FPGA integration, video, transport, save and test RTL |
| `src` | ARM/HPS services and melonDS integration |
| `tools/standalone_host` | Native menu/input/loader, supervisor and tests |
| `tools` | Build, test, generation and service-control scripts |
| `third_party/Nitro_DarkSide` | Vendored Nintendo DS FPGA source |
| `third_party/melonDS` | Vendored melonDS source |
| `kernel/nds_mem_wc` | Write-combining module, licence and build recipe |
| `docs` | User documentation and technical contracts |

Contributions and publication follow [PUBLIC_PUBLISHING.md](PUBLIC_PUBLISHING.md).
The publication audit excludes commercial ROMs, saves, credentials, personal
paths and other private artifacts.

## Credits

Built on the MiSTer framework, Nitro_DarkSide, melonDS, and FPGAzumSpass's GBA
ARM7 implementation, which formed the basis of the ARM9 work. Thanks to the
MiSTer community, FPGAzumSpass, srg320, ElectronAsh, Corn, skmp and heni.

InsaneFriend (GitHub: saneFriend) contributed Resident Evil: Deadly Silence,
Kirby Mass Attack, Kirby Super Star Ultra, GTA: Chinatown Wars and Mega Man ZX
fixes, plus earlier SPI firmware, ARM7 Wi-Fi boot-memory and cartridge-IR
compatibility work. Thanks to Corn for the standalone suggestion and skmp's
DreamSTer project for the process-handoff reference. The frontend retains the
MiSTer Main font/protocol/OSD attribution in
[THIRD_PARTY.md](../tools/standalone_host/THIRD_PARTY.md).

## License

NDS4MiSTer is distributed under GPLv3; see [LICENSE.txt](../LICENSE.txt). The
separate write-combining kernel module is GPL-2.0; see
[kernel/nds_mem_wc/COPYING](../kernel/nds_mem_wc/COPYING). Vendored components
retain their own licences and notices.
