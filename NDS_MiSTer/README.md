# NDS4MiSTer 2.0.1

A DE10-Nano port of [GuardianSoul's Nintendo DS FPGA core v0.6.0](https://github.com/GuardianSoul/openfpga-NintendoDS/tree/c26752804b66c9aaed18e8001d91191139a29ad4) with generated direct-boot firmware, player controls and display options from [NDS4MiSTer v1.1.5](https://github.com/SplashDev88/NDS4MiSTer/tree/0405977f90a2ecf4e0ae918b7637c9eeef1cdd2a). See [verification](verification/README.md) for the board results, test coverage and known risks.

ARM9 and ARM7, memory arbitration, DMA, the cartridge, 2D, 3D, sound, RTC, touch, the simulated microphone and screen composition run in the FPGA. The boot and snapshot routines run on the FPGA's DS CPUs. Stock MiSTer Main handles the OSD, file transfers, initial clock, controllers and SD storage. No separate emulator, renderer, Linux helper or replacement Main binary is required.

## Quick start

1. Extract **NDS4MiSTer_2.0.1.zip** to the root of a fresh MiSTer SD card. This installs the core, the four generated boot images and a fresh `games/NDS/boot1.vhd` settings disk. Use a DE10-Nano with a primary MiSTer SDRAM module.
2. Put your own `.nds` files in `games/NDS/`. If you use a network library, copy `boot0.rom` through `boot3.rom` and `boot1.vhd` to that library’s NDS folder. Keep an existing `boot1.vhd` if present.
3. Choose **Console → NDS**. The core menu opens automatically. Select **Load \*.NDS** and pick a game. Games require no original BIOS or firmware dumps.

## Storage

The internal MiSTer core name and menu entry are **NDS**. MiSTer reads the date from the installer filename and shows **26.12.28** beside **NDS** when date codes are visible. The Quartus project is still named GuardianDS. Opening `_Console/NDS_20261228.rbf` directly opens the MiSTer menu once, with **Load \*.NDS** at the top. Press **F12** to reopen it after closing it. Resetting a game does not trigger the startup menu. The standard NDS folders still apply. The core requests a matching raw save automatically. Each optional MGL shortcut loads the named cartridge automatically.

Stock Main selects the NDS library according to its normal storage search order. If you use a mounted share such as `/media/fat/cifs/games/NDS`, put the four generated `boot0.rom` through `boot3.rom` images and the writable `boot1.vhd` there too. Boards using the same folder share the clock and player profile. Use one writer at a time. With the share absent, local `games/NDS` works as a fallback. Keep matching `.sav` files in `saves/NDS` under Main's storage root. The save name uses the ROM filename without the extension. Back up existing files before migrating. Do not replace a conflicting save or ROM. Snapshots from the hybrid 1.x core have a different format.

If migrating a GuardianDS installation, use **NDS** in the menu and check the controller mapping. The menu stores settings in `config/NDS.CFG`. Earlier cursor settings are ignored. Avoid overwriting any existing NDS controller profiles.

**Use a 128 MiB primary MiSTer SDRAM module for full-size cartridges.** Games run directly with FreeBIOS and the included generated settings. A stock 512 MiB image needs no trimming, splitting, patching or conversion. This build supports DS mode on DSi-enhanced games.

Save states from another build are unverified. Wait for the file transfer to finish. Images up to 384 MiB use the direct DDR3 transfer on compatible versions of MiSTer Main. A larger original image uses the 16-bit transfer and can take several minutes.

Use **F12 → Right** to open System, define buttons and save settings. Normal MiSTer file browsing and recent lists work. Images larger than 256 MiB must end on a 4 KiB boundary. The screen stays blank during transfer.

1. For **New Super Mario Bros. (USA)**, choose **Mario Game**, pick a file, let the introduction play, move right on the map and press A at World 1-1. Press A or B to jump, hold X or Y to run, and press Start to pause. For a bigger gameplay view choose **Digital Layout → Large Main** or **Main**. Hold Screen Peek to see Touch in Main mode.
2. To try the optional homebrew diagnostics, run `make controller diagnostic` in the source tree. Copy the two test cartridges from `build/` to your game directory and load **Catch.nds**. Slide the paddle using Left/Right or B/A. Catch eight amber squares in a row to fill the meter on the other screen. Select resets the score. **GuardianDS_Test.nds** is a silent graphics check with a blue rectangle on red and a green second screen.

**Optional one-click launchers.** Copy the desired MGL files from the [source tree’s launchers folder](launchers/) to **_Console/**. Shortcuts are included for Dawn of Sorrow (USA, No Touch Hack), New Super Mario Bros., Mario Kart DS, Animal Crossing Wild World (USA Rev 1), Phantom Hourglass and Chinatown Wars. Each launcher points to a raw game image in **games/NDS/**. Adjust the path in the MGL if the name or location differs. Choose **Console → NDS Mario Kart DS**, for example, to load that game directly.

Existing NDS games and saves share this name. Preserve the previous core, profiles and snapshots in a separate backup before replacing any files.

## Fast loading

Open **Load \*.NDS** as usual. Standard Main transfers the ROM directly to DDR3 when it fits in the 384 MiB window. The transfer keeps both DS processors in reset and the game picture blank. The scaler updates its output dimensions only during blanking. Video returns on vertical sync after a complete frame. The standard OSD shows the filename and progress bar in both landscape and rotated setups. A 512 MiB cartridge with data throughout still uses the original 16-bit transfer.

### Optional copies for padded 512 MiB games

The [source tree’s fast_copy.py](scripts/fast_copy.py) is a one-time storage tool. It runs on a computer with Python 3. The FPGA and stock MiSTer Main handle the game without any helper running. Keep the original cartridge file. Create a separate Fast directory and run the following from your SD card root, using the path to the script on your computer.

```sh
mkdir -p games/NDS/Fast
python3 /path/to/scripts/fast_copy.py "/path/to/Game.nds" games/NDS/Fast
```

In the source tree the tool is under `scripts/`. Open the copy in **games/NDS/Fast** from the normal file browser. It has the original filename, so the regular cartridge save and snapshot paths are shared with the original. Back up saves first. Avoid loading a snapshot from an earlier build.

The tool scans the full 512 MiB, copies through the last occupied MiB, and verifies that appending erased bytes to that copy reproduces the full original SHA-256. It keeps at least 257 MiB to preserve the 512 MiB chip ID. It refuses existing destinations or images whose meaningful data extends beyond 384 MiB. It never changes the header, code, data, or original image. The DS cartridge hardware returns `0xff` for every omitted byte. If you change the original ROM, prepare a fresh copy in a separate folder.

See [fast-load verification](verification/previous-NDS.md), [the previous 512 MiB tests](verification/previous-512.md) and [earlier generated-firmware tests](verification/firmware.md).

## Controls

| Action | Controller | Keyboard |
| --- | --- | --- |
| Directions | D-pad or left stick | Arrows |
| A, B, X, Y | East, South, North, West | X, Z, S, A |
| L, R | Shoulders | Q, W |
| Select, Start | Select, Start | Right Shift, Enter |
| Aim and touch | Aim with the right stick and click it (R3) if mapped to Touch, or use the left mouse button | Space at pointer |
| Screen Peek | Hold mapped Peek in a single-screen view | Hold F10 |
| Blow into Mic | Hold mapped Mic | Hold F11 |
| Cycle Video Layout | Tap mapped Cycle | Use the OSD |
| Save / load state | OSD actions | Alt+F1 / F1 |
| Reset | USER button or Reset | OSD |

Map the extra controls in **System → Define NDS buttons**. Stock Main handles alternate bindings and player assignments. Close and open **Lid** from the core menu. The microphone produces wind noise at the DS ADC while held. Voice input is unavailable.

**Touch Controls** provides a 100–200% right-stick range, 100–400% touchpad sensitivity, and a left-stick D-pad toggle. The cursor is always automatic. Aiming shows a white cross with a thin black outline. Holding Touch or the left mouse button turns the cross red. Releasing it restores white while the cursor is visible. The right stick is absolute and centers the pen at rest. Main sends supported touchpads as relative mouse input, so sensitivity also affects the mouse. The core hides the cursor after 30 idle frames. Hold Touch to drag. Match **Touch Rotation** to **Video Rotation** for sideways games on an upright monitor. For a physically rotated monitor, start with Normal touch rotation.

To add right-stick click to an existing setup, open **F12 → Right → Define NDS buttons** and enter your usual controls. Choose **Yes** when asked about alternative buttons and assign **R3** to **Touch**. L3 is the left-stick click. MiSTer saves these assignments separately for each controller.

### When the right stick does nothing

1. Close the OSD, press a mapped button on the first controller, and select a layout that includes Touch. The Main-only view hides the touch panel.
2. Move the right stick halfway in each direction. The cursor should follow it, return to the center when released, then disappear after 30 idle frames. Hold the button assigned to **Touch** to draw or drag.
3. If the cursor appears when pressing Touch but stays in the center, check the controller setup in the main MiSTer menu. Assign both axes of Stick 1 and Stick 2, then reload NDS. These assignments are shared across cores for that pad. The NDS button menu assigns Touch and Cycle separately. Back up custom mappings before changing them.

## Display options

In the main menu, **Digital Layout** and **Analog Screen** sit immediately above **Display options**. The main menu keeps Lid separate from Reset. The scrolling line shows **NDS4MiSTer 2.0.1** followed by MiSTer's menu tips. The internal name stays `NDS` for folders, saves and controller profiles.

**Cycle Video Layout** advances once per press. Release the button for about 80 ms before pressing it again. Holding it does not repeat. If you use an analog trigger, MiSTer Main reports it as released once pressure falls below its button threshold. With Main First selected, the button starts from Top/bottom and follows this order.

| Stop | View | First panel |
| --- | --- | --- |
| 1 | Top/bottom | Main |
| 2 | Top/bottom | Touch |
| 3 | Large Main, Normal | Main |
| 4 | Large Main, Swapped | Touch |
| 5 | Large Touch, Swapped | Main |
| 6 | Large Touch, Normal | Touch |
| 7 | Main only | Main |
| 8 | Touch only | Touch |
| 9 | Side-by-side | Main |
| 10 | Side-by-side | Touch |

The next press wraps to stop 1. Starting with Touch First reverses the order for each two-screen pair. In landscape, the ten stops give eight distinct pictures. Each Large layout can show either DS screen on the left. The four Large stops alternate which screen appears there. Changing the layout or screen order manually starts a fresh pair. Each press advances once, even when held. In Direct Video with **Direct Video Target → CRT**, the button switches between Main and Touch on the native output. The digital layout is preserved. In other modes, changing the digital layout leaves the analog panel selection alone.

For fixed, buffered HDMI output, use the following per-core section in MiSTer.ini. Merge these entries into any existing NDS section. This keeps the OSD upright and prevents Main from adjusting the HDMI clock when the picture changes size. Buffering can add input latency. The FPGA keeps the DS frame rate unchanged. To restore the global sync policy, remove only the per-core `vsync_adjust` entry.

```ini
[NDS]
osd_rotate=0
vsync_adjust=0
```

For a portrait monitor, keep the matching `osd_rotate` setting (1 or 2) and set **Video Rotation** so that both the game and the menu are upright. The ROM browser and shorter loading window share this menu rotation.

If the global `waitmount` points at a network mount and NDS is installed on local storage, set `waitmount=/media/fat` in that section. This does not mount network games.

- The **Digital Layout** menu offers Top/bottom, Large Main, Large Touch, Main, Touch and Side-by-side. In the large views the left panel is doubled and the right panel is vertically centered. Choose **Display options → Screen Order → Swapped** to exchange the contents of the two panels. The larger area stays on the left, and the touch cursor follows the touch screen. Choose **Normal** to restore the selected layout. Rotation gives both panels equal size.
- In Top/bottom and Side-by-side, **Screen Order** selects Main First or Touch First. **Display options → Screen Gap** offers None, 8 (default), 16, 24 or 48 pixels. These are native DS pixels before scaling. The gap rotates with the screens. Existing gap choices carry over automatically. Rotate video 90° clockwise or counterclockwise.
- **Scaling** selects the largest integer zoom that fits or an aspect-preserving full-screen fit. **Pixel Grid** has Off, Light, Medium and Strong. The Pixel Grid row is grayed out in Full Screen and Direct Video. Return to Integer Scale to restore the selected strength. The mask operates on compatible 2× to 5× integer zooms on 720p and 1080p HDMI, before the OSD.
- **FPS Counter** shows changes to the two screens per elapsed second, using the FPGA system clock. On HDMI the strip rotates with the DS image, so the text stays upright above the first screen on a portrait monitor. Choose Off, Simple or Detailed. A legacy Audio setting is treated as Off. The native CRT keeps its own counter. Detailed adds completed 3D swaps. It compares pixel signatures, so it can miss a collision. A still screen can read zero even when the game is running.
- **3D Anti-aliasing** permits game-requested AA by default. **3D Resolution** offers Native, Half Rows, 128×96, 64×48 and Off for diagnosis. Reduced modes gray out AA, reuse rows and repeat columns on the 3D layer. They leave 2D text and sprites at their original resolution.
- **Analog Screen** selects Main or Touch for independent native 15 kHz analog output. MiSTer's scaled VGA mode follows the digital layout. In Direct Video use **Direct Video Target → CRT** for a single native panel or **Scaler** for the digital layouts. Use a display compatible with the selected signal.

## Audio

GuardianSoul's sound engine mixes all 16 channels and handles both DS capture units. On every completed stereo pair the FPGA passes both samples together into a 32-tap, 32-phase filter. It uses the existing MiSTer audio clock and selects 48 or 96 kHz with the MiSTer sample rate. A small buffer absorbs variations in the time between source samples. Reset and buffer starvation mute the output until 40 fresh pairs are available. All audio processing remains in the FPGA.

The [verification report](verification/README.md) describes the tests and limitations of this build. The source kit includes [instructions for the synthetic tests](tests/audio/README.md).

## Saves and snapshots

**Cartridge saves are automatic.** Use the game's own Save command. After about two seconds without further writes, the FPGA sends changed save data to MiSTer Main for storage in **saves/NDS/**. Wait for the transfer to finish and the activity light to go out before switching games, resetting or powering off. On a slow card, allow extra time. You can keep playing while the transfer runs. If the game writes again, the core repeats the transfer after another quiet interval.

While writeback is pending the core disables **Load \*.NDS**. MiSTer can still exit or receive an external command. Wait for the activity light before switching cores or using a shortcut. Stock Main acknowledges each sector transfer but does not report the final filesystem write result to the core. The automatic policy also applies to older configurations with Manual selected. A lit user LED can also indicate loading, a snapshot transfer or an error. Keep a backup of important files. If the light stays on, check available space, write permissions, and the save size.

To import a regular save, copy a raw **.sav** into that folder with the same basename as the ROM. Supported sizes are 512 bytes and 8, 64, 128, 256, 512 or 1,024 KiB. Keep the original backup. The FPGA checks whole 512-byte sectors up to 16 MiB. A recognized smaller chip can use a larger file if every excess byte is FF. The extra sectors stay intact. When a known 64 KiB chip has an 8 KiB file, the remaining bytes start as FF and the next in-game save expands the file. Other incompatible sizes, read-only files and failed transfers inhibit writeback. A save error warning means progress may be lost if you continue.

**NAND** uses the card command bus. Jam with the Band (UXBP) uses 8 MiB. WarioWare D.I.Y. (UORE, UORP and UORJ) uses 16 MiB. Use an original 128 MiB cartridge image. The FPGA reads the NAND location from the header and checks it against the cartridge size before boot. The first write creates the entire raw file sequentially and may take much longer than a normal save. Later writes cover the range of changed sectors. Imported NAND files must match the exact size. Band Brothers DX uses a separate protocol.

**Save state** and **Load state** use one experimental GuardianDS slot. **Save to SDCard** controls snapshots separately from cartridge saves.

| Policy | Result |
| --- | --- |
| Immediately | Publish a completed snapshot to Main for writing to **savestates/NDS/**. |
| On Open OSD | Keep the snapshot locally until the next time the OSD opens. |
| Off | Use only the local SDRAM snapshot. It survives a DS reset and is lost on cartridge change or core exit. |

Wait for the game's snapshot routine to return, then for Main to finish writing. Main checks for new data about once per second and supplies no disk-completion signal to the core. The FPGA checks header, length and checksum, and the DS handler checks game identity. Some games cannot enter a safe state. Close the OSD and keep the lid open when using the shortcut keys. Hybrid NDS4MiSTer snapshots are incompatible. Use an in-game save to move progress between cores.

For a read-only check of a copy from the SD card, run the following from the source package. This verifies the container, game ID, lengths and checksum.

    python3 scripts/check_snapshot.py path/to/game_1.ss --game path/to/game.nds

## Clock, profile and sleep

MiSTer Main mounts `games/NDS/boot1.vhd` as a second disk, separate from the cartridge save. It is a 1,024-byte raw settings image. The FPGA alternates between two checksummed records, reads back each write and uses the latest valid record on restart. The installer supplies a blank settings disk. Replacing an existing disk resets the profile and clock adjustments. Stock Main mounts it only if it already exists. An unrecognized disk is left alone. Games can still boot without the disk, but edits will only last for that session.

The FPGA uses MiSTer local time, stores DS clock and weekday adjustments and counts elapsed time across launches when valid host time is available. Without the initial clock packet it starts at January 1, 2000 or the last offline checkpoint. An offline edit or subsequent cartridge change saves the guest date. A powered-off console without a valid time source cannot count time away. The disk does not import the hybrid launcher's `NDS_rtc.cfg`.

Valid settings written by DS software update the nickname, birthday, favorite color and language. The FPGA restores these fields into checked copies of the firmware user pages, recomputes their checksums and keeps the original calibration. The numbered ROMs stay unchanged. A fresh generated profile starts in English as MiSTer.

**Lid** reports the physical lid state to the game. When software requests console sleep, the FPGA pauses the CPUs, timers and DS raster and silences the audio output. The RTC and interrupt logic continue. Open the lid to wake a game that enables the lid interrupt. Ordinary ARM7 Halt leaves ARM9 running.

## Boot files

| File | Contents | Bytes |
| --- | --- | ---: |
| boot0.rom | FreeBIOS ARM9 with state vector | 4,096 |
| boot1.rom | FreeBIOS ARM7 with state vector | 16,384 |
| boot2.rom | Generated direct-boot settings | 131,072 |
| boot3.rom | GuardianSoul ARM9/ARM7 state program | 16,384 |
| boot1.vhd | Clock and player settings, writable | 1,024 |

The kit uses Gilead Kutnick's FreeBIOS replacements and [NDS4MiSTer's generated settings](vendor/NDS4MiSTer/README.md). The build initializes a fixed offline network ID, Wi-Fi page checksums, an English profile named MiSTer and a calibrated touch screen. These settings let games that check network data start in single-player mode. There is no online service or multiplayer support.

Keep legacy **boot.rom** and **NDS.ROM** files out of the folder. The four numbered files still load automatically. A separate cartridge or BIOS submenu is unnecessary.

### Optional DS system menu

**Load \*.NDS** always starts games with FreeBIOS and the generated 128 KiB settings image. Keep the kit’s numbered files in place. The FPGA checks the lengths and CRC-32 values of `boot0.rom`, `boot1.rom` and `boot2.rom` before starting a game. If a numbered file was replaced, restore the generated files from the full ZIP and reopen the core. Preserve your `boot1.vhd` settings disk.

**Boot DS firmware** starts the original system menu. Once configured, that single action is all you need. Stock MiSTer Main remembers the three paths and reads the files into separate FPGA-controlled memory each time you open the core. A game starts only when you load a cartridge or use a game launcher.

For first-time setup, keep your own compatible files under separate names in the active `games/NDS` folder. Open the MiSTer menu after each selection. The same row offers the next missing file.

1. Choose **Load DS firmware** and select `firmware.bin` (256 KiB).
2. Choose **Load ARM9 BIOS** and select `bios9.bin` (4 KiB).
3. Choose **Load ARM7 BIOS** and select `bios7.bin` (16 KiB).
4. Save any progress, then choose **Boot DS firmware** to leave the game and start the DS menu with an empty cartridge slot.

Main saves the paths separately on each board in `config/NDS.f4` (firmware), `config/NDS.f2` (ARM9) and `config/NDS.f3` (ARM7). Keep these files across core upgrades. For a network library, mount the share before opening NDS. If a file is missing or moved, select it again when prompted. If you replace a file at the same path, reopen the core to read the new copy. The ZIP leaves saved paths alone.

The first three steps only stage files. A running game continues, so time in the game can still pass. With no game loaded, the DS stays idle. A wrong size or known FreeBIOS reset stub leaves that step incomplete. The boot action is disabled during file transfers and pending writes.

Choose **Load \*.NDS** to start a game, or **Reset** to restart the last loaded game. Both use the generated kit. The menu files stay in separate FPGA-controlled memory until the core is reloaded. The DS menu cannot launch the mounted cartridge. Its firmware pages are separate from the game profile. Changes to those pages last for this session only. The clock remains shared. Save states are available only in games.

The optional menu is experimental. Compatibility depends on the supplied images. The ZIP contains no commercial games, original BIOS or console firmware dumps.

## Building and testing

Run `python3 scripts/prepare_source.py /path/to/NDS4MiSTer_2.0.1.zip` in this directory before your first build. The script verifies and restores the two compiled inputs offline from the installer and `bootrom.hex`.

The source tree contains the RTL, MiSTer framework and boot source. No upstream checkout or network is needed for the normal build. Run these commands from this directory with Python 3, Make and the indicated tool in PATH.

| Command | What it runs |
| --- | --- |
| `make test-audio` | Check the five reference formats, stereo conversion, rate changes, clock drift, buffer recovery and audio diagnostics. |
| `make hardware` | Quartus Prime Lite 17.0.2 with Cyclone V support. Produces `output_files/NDS.rbf`. Check the fitter and TimeQuest reports before use. |
| `python3 scripts/check_map.py` | Checks the synthesized hierarchy and selected parameters after Quartus map. |
| `make -j4 test` | Component and interface tests using Icarus Verilog and vvp, plus Python checks for menus, generated firmware and profiling. |
| `make bg-stride` | Check 128-byte bitmap strides, invalidation and cache replacement with Icarus. |
| `make sim-rotated-map` | Compare both cache mappings against an independent 49,152-pixel reference in the full 2D engine using Verilator. |
| `make test-512` | Run component checks, simulated card commands, randomized Avalon waits and the dual-chip SDRAM pin tests. |
| `make sim-scaler` | Use NVC with VHDL 2008 to test asynchronous input and output clocks, dropped and repeated frames, pixel colors, screen edges, and both video filters. |
| `make sim-scaler-hd` | Run the longer NVC check with full DS canvas sizes and a 1920 × 1080 HDMI raster. |
| `make sim-stream512` | Send 268,435,456 sequential 16-bit writes through the loader and mapper under backpressure. |
| `make smoke` | Verilator with timing support and a C++ compiler. Boots the generated diagnostic with a shortened memory clear. |
| `make sim-osd` | Render the file list, an advancing loading bar and a pop-up in all three orientations. Check output pixels at 1× and 1080p with Verilator. |
| `make startup` | Check the one-time menu request, its timeout and cancellation for direct launches and manual menu actions. |
| `make sim-startup` | Exercise the MiSTer status protocol, saved gap migration, the startup button press and release, and a full game frame with a 48-pixel gap. |
| `make sim-mister` | Verilator test through the stock MiSTer file protocol, save initialization and full hardware boot clear. |
| `tests/run_mister.sh +slow_ddr` | Same test with a longer, variable DDR response delay and additional wait states. |
| `make sim-workload` | Adds eight overlapping quads, VBlank DMA and sound generation to the slower DDR test. |
| `make auto-probe` | Build the [disposable cartridge save diagnostic](tests/controller/auto_probe.md) and reference files. |
| `make save_parity` | Test 512 KiB and 1 MiB automatic saves, imports, interrupted switching and cold reload. |
| `make profile sim-rtc-edit sim-profile` | Exercise the disk journal, ARM7 RTC transactions and the [two-boot profile diagnostic](tests/profile_probe/README.md). |
| `make sim-sleep` | Check Halt, sleep, timers, IRQ wake and delayed transactions. |
| `make sim-cart-nand sim-nand-storage sim-nand-game` | Test card commands, full 8 and 16 MiB files, and [NAND diagnostics](tests/controller/nand_probe.md) on both DS CPUs. |
| `make sim-save` | Loads an 8 KiB save through the stock MiSTer protocol and checks automatic writeback and a mid-transfer retry. |
| `make timing` | Generates post-fit timing reports for all operating corners under `build/paths/`. |
| `make free-boot` | Writes the four ROMs to `build/free_boot/` and a fresh profile disk to `build/fresh/`. |
| `make sim-direct` | Simulate the stock size announcement, direct DDR copy, save mount and complete DS boot. |
| `make sim-menu-auto` | Replay the remembered menu files before the numbered kit. Verify idle startup, generated game boot, explicit menu entry and return to a game. |
| `make sim-menu` | Stage synthetic menu files over MiSTer I/O, check uninterrupted game execution, enter the menu boot path, then switch back to a cartridge and verify its graphics and sound. |
| `make sim-pack` | Full MiSTer simulation with those boot files and the diagnostic. |
| `tests/run_game.sh "+game=/path/to/game.nds" +frames=12` | Observes a private image with FreeBIOS, directly preloaded in simulated DDR3. Add `+press` to pulse A and Start. |
| `make controller` | Builds `build/Catch.nds` from `tests/controller/catch.s` using Clang with an ARM target. |
| `make sim-states` | Runs the actual snapshot program on both DS CPUs with Catch, reduced main RAM coverage and shortened waits. |
| `make sim-controller` | Confirms that simulated gamepad input moves the paddle and checks both screen outputs. |
| `make package` | Creates one six-file installer and its checksum after `make hardware`. Verify the RBF and record its SHA-256 in `verification/README.md` before packaging. |
| `make diagnostic` | Emits the testbench cartridge as `build/GuardianDS_Test.nds`. |

The optional `scripts/build-local.sh` wrapper targets the pre-existing offline Quartus container in the development workspace. For a normal Quartus installation use `make hardware`. The tool versions used in development were Icarus 13 and Verilator 5.054. Set `JOBS` for Verilator compile parallelism.

## Design and scope

The requested PLL outputs are 67.027964 MHz for system logic, 100.541946 MHz for SDRAM, 134.055928 MHz for double-pumped blocks and a phase-advanced system clock for ARM9 instruction tags. A frame uses 263 × 4,260 system clocks, about 59.826 Hz at the target frequency. Cartridge and main memory latency, timing closure and the number of pixels rendered on schedule all matter for actual game speed.

| Memory | Use |
| --- | --- |
| FPGA M10K | 128 KiB ARM7 work RAM, shared work RAM and BIOS window, plus independent boot, cache, video and other core memories |
| Primary SDRAM, first 8 MiB | VRAM, capture writes, 3D queues, cartridge save memory and 4 MiB state workspace |
| DDR3 `0x24000000`, `0x24100000`, `0x24200000` | Game FreeBIOS ARM9, FreeBIOS ARM7 and generated settings |
| DDR3 `0x24080000`, `0x24180000`, `0x24280000` | Optional DS menu ARM9 BIOS, ARM7 BIOS and firmware |
| DDR3 `0x24400000–0x247fffff` | Display slots and rotation copies |
| DDR3 `0x24800000–0x24ffffff` | Cartridge offset 384 to 392 MiB |
| DDR3 `0x25000000–0x257fffff` | DS main memory and polygon data |
| DDR3 `0x25820000–0x25827fff` | I/O register mirrors and writable handler |
| DDR3 `0x26000000–0x27003fff` | Four regions reserved for Main's snapshot protocol. The core uses the first. |
| DDR3 `0x27800000–0x27ffffff` | Cartridge offset 392 to 400 MiB |
| DDR3 `0x28000000–0x3fffffff` | Cartridge offset 0 to 384 MiB |
| SDRAM chip 0, 16 to 64 MiB | Cartridge offset 400 to 448 MiB |
| SDRAM chip 1, 0 to 64 MiB | Cartridge offset 448 to 512 MiB |

For the supported 128 MiB NAND cartridges only, the FPGA uses the space above the ROM at `0x30000000–0x30ffffff` for temporary NAND backing. Larger cartridges retain their full ROM mapping. The MiB ranges exclude the upper bound. Hexadecimal ranges include the last byte. The stock Main FS1 entry requests a file destination of `0x28000000`. With direct loading, Main supplies a 32-bit byte count and writes the file before ending the transfer. A direct load relies on Main for correct storage reads. The FPGA validates the declared length and blocks boot during the transfer. If the image does not fit the window, Main transmits the file over the regular interface. The 30-bit loader cursor checks the file size and the wrapping 27-bit address including the optional size offset. Untagged serial loads are supported. No DS bank uses the scaler or Linux framebuffer area below `0x24000000`.

The mapper reads back every 16-byte line written to SDRAM through the gameplay port. It also checks a non-erased test word on the second chip before replacing the word with cartridge data. A failed comparison keeps the DS in reset and the user LED lit. If a full-size game remains black after transfer, verify the SDRAM module and use the separately packaged GD512.nds diagnostic. A new cartridge load clears that error.

The secondary 2D engine maps each row of a rotated 128-byte-wide background to a distinct cache entry. This prevents repeated memory fetches from dropping scanlines across both screens in C.O.P. The Recruit. On a missed deadline the digital output can use a completed neighboring row within the same eight-row strip. This applies only when the DS omitted both rows. The contents of a real black line have no effect on the decision.

Each captured display has row-major and column-major copies for rotation. The digital scanout fetches one pair of rows or columns in advance and swaps only completed frames during blanking. The independent analog output reads a four-line store. The DS clients have priority over display and snapshot transfers in DDR3.

This port omits the Pocket shell and cheats. Wireless networking, real voice capture, Slot-2, DSi mode and images over 512 MiB are unsupported. The Pocket compatibility list does not establish MiSTer compatibility.

## Source and licensing

- NDS4MiSTer v1.1.5, commit 0405977f90a2ecf4e0ae918b7637c9eeef1cdd2a. The [generated SPI data](vendor/NDS4MiSTer/README.md) comes from its synthetic firmware MIF. The display options, stylus behavior and input conventions follow its standalone frontend. The pixel grid and FPS glyphs adapt its FPGA sources under GPLv3. The standard MiSTer menus provide file browsing and system settings.

- GuardianSoul v0.6.0, commit `c26752804b66c9aaed18e8001d91191139a29ad4`. See [GPLv3](LICENSE) and [upstream notices](vendor/GuardianSoul/THIRD_PARTY_NOTICES.md). The notices describe the larger Pocket project. This port builds the subset in `guardian.f`. The APF and Pocket management CPU are absent.
- The standard MiSTer framework in `sys/` comes from [GBA_MiSTer](https://github.com/MiSTer-devel/GBA_MiSTer/tree/eb32a3fd00e7f343de068b6b6591817415c677e8/sys). See the source headers and [MiSTer license](vendor/MiSTer-LICENSE).
- [FreeBIOS](vendor/FreeBIOS/drastic_bios_readme.txt) is Gilead Kutnick's BSD-licensed BIOS replacement, from the local melonDS tree. `ntr.h` contains the NTR portions of its `src/FreeBIOS_Data.h`. The replacement code runs on the DS CPUs implemented in FPGA logic. `scripts/free_boot.py` pads those images and generates a 128 KiB settings flash.
- The port is GPL-3.0-or-later, with individual files retaining their own notices. This is an independent development port.
- Build with the modified RTL supplied in the source ZIP. The historical bootstrap script `scripts/import_rtl.py` imports the upstream base into an empty staging tree. It omits later changes to sleep, clock and cartridge behavior. Never use that import to replace the release RTL. One combinational pointer decoder uses `always_comb` so four-state simulators run it at time zero. `scripts/boot.py` removes the direct-boot call to the absent Pocket cheat loader and generates both boot ROM formats. The import also reapplies the dual-chip SDRAM, microphone, state-window, anti-aliasing and resolution changes. Original boot assembly is in `vendor/GuardianSoul/sw/boot/`.
- After setup, the state-handler sources and binary are in `vendor/GuardianSoul/sw/savestate/`. To rebuild the binary use its build.sh with Clang, ld.lld and llvm-objcopy. The FPGA does not run the Pocket management CPU.
