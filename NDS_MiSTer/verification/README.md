# NDS4MiSTer 2.0.0

The SHA-256 of the new NDS.rbf is 4e3811cc7b1b9250af32af15da6b77ad7e85b348c118016ea0478f66345021d8.

## Portrait display

The digital display now rotates the 12-pixel FPS strip together with the game canvas. The main menu’s display options offer Off, Simple and Detailed. An old Audio selection resolves to Off. Mixer, capture and sample rate settings are unchanged.

Dev ran the Catch diagnostic upright and in both 90-degree orientations. Native digital captures were checked for a single 12-pixel strip above the first panel in the viewer’s orientation, an eight-pixel gap and two complete 256 × 192 screens. Simple and Detailed showed the expected labels. Off and the previous Audio value left no strip. This check uses the scaler input. It does not measure the physical monitor.

An RTL test compared 930,816 pixels across the three orientations, including the internal audio glyph test. The display geometry test checked 148 configurations and 1,726,875 active pixels. MiSTer protocol simulation verified that the hidden status value cannot enable audio diagnostics in the released core.

### Loading bar

MiSTer Main writes a 16-row browser and an eight-row loading message into the same OSD memory. With `osd_rotate=2`, the old FPGA reader reversed all 16 rows and displayed the bottom half of the browser. The reader now reverses only the height of the current window.

The `make sim-osd` test sends menu, loading and information commands to the production OSD and checks its rendered pixels. It reproduced the stale rows on the prior version. The corrected reader matched 1,144,320 pixels across all three orientations at 1× and with a 1920 × 1080 raster. On Dev, Main loaded a 512 MiB cartridge (B2KJ) under a temporary save name. It took 298 seconds from requesting the launcher to mounting the test save. The ROM came from a CIFS share. The game displayed its tap-to-continue prompt. The test sampled 585 advancing file positions during the transfer, checked the cartridge header and verified that the original save was unchanged. Dev’s native framebuffer is captured before the OSD, so the loading window itself was checked in simulation.

## Automatic DS menu file loading

The three optional file selectors use stock Main’s FC mode. Each board remembers paths to the firmware, ARM9 BIOS and ARM7 BIOS separately. Main reads these files at core startup, then reads the numbered boot kit. The FPGA stores the two sets in different banks. Only **Boot DS firmware** activates the personal files. Normal game boot and **Reset** use FreeBIOS and generated settings.

All six display checks read back the three menu files and the three generated files from separate banks. On the preceding build, the Dev board also tested first-time file selection and launching NDS.rbf without any game. **Boot DS firmware** reached the original menu with an empty cartridge slot. **Reset** returned to the game with FreeBIOS.

The integration simulations checked the actual configuration string, menu masks, cold start, optional files before the numbered kit, generated BIOS fetches for games, explicit menu boot and return to gameplay. A second run checked manual file selection during gameplay. The tests also covered ordinary direct boot with no optional files present.

These checks used one compatible set of personal files. Size and reset-vector checks cannot guarantee that arbitrary images will work. The kit contains no personal paths, original BIOS, firmware dumps, game states or commercial games.

## C.O.P. The Recruit on MiSTer

The pre-fix build (ca9f6d50c48e100c1451cd166664070090ed513dde63c4a78848a11f74de6447) showed black horizontal lines through the city, map, dialogue and pause screen. The 2D engines share a scanline deadline. A rotated 8-bit map accessed 128 source rows but repeatedly evicted half of them from the background cache. When the engines missed a deadline, both panels could lose a row.

The retained cache correction distinguishes all 128 rows on engine B. The game clock, resolution and rendering path are unchanged. A separate safeguard handles a missing pair of rows in digital video. It can reuse a completed neighbor in the same eight-row strip. It never tests the color, and leaves genuine black rows intact.

On Dev, each run loaded a private copy of the same game state (BDUE). Captures used the native 256 × 192 panel areas before HDMI scaling. For clockwise rotation, the check counted panel rows along the corresponding display columns. The initial comparison build ran upright. Counts are mean fully black rows per panel per sample. The final column counts the maximum number of omitted rows before substitution across both panels in a sampled frame buffer. Coverage is read from the high bits of the FPGA frame buffer. This diagnostic field was added in the new build.

| Scene | Samples per build | Previous main | Previous touch | New main | New touch | Peak omitted |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Objective and map | 120 | 18.75 | 18.76 | 0.00 | 0.00 | 0 |
| Pause | 60 | 12.00 | 12.00 | 0.00 | 0.00 | 0 |
| Movement | 160 | 3.96 | 3.98 | 0.00 | 0.00 | 0 |

In the new build, all 340 samples had zero solid black rows on either panel. Every sampled strip had its original rows. The missing-row fallback did not account for the observed improvement. These are samples of one scene. They are neither an exhaustive game test nor a frame-rate measurement. The motion path uses the same sequence of directions and can differ slightly between runs.

On Dev the final build opened Dawn of Sorrow with the Detailed strip enabled for the test session. The previous controller and display configuration and the cartridge save were preserved. On Play the on-disk core was updated for the next launch. The running session continued on the preceding auto-loading build.

## FPGA tests

- `make bg-stride` checks cold and warm lookups, cache invalidation, tag collisions and generation changes.
- `make sim-rotated-map` checks the production 2D engine against an independent color calculation. Both mappings matched all 49,152 pixels. With a simulated ten-clock memory delay, the new mapping needed 512 block fetches and 122,936 engine cycles. The previous mapping needed 24,632 block fetches and 486,164 cycles. These counts describe the isolated background job.
- `make framebuffer` checks normal and transposed output, real black lines, a single blank panel, dropped pairs and strip boundaries. Other tests cover the DS CPUs, graphics, audio, automatic cursor, save states, NAND and cartridge capacity. See [simulation results](simulation.txt) and [synthesized hardware](hierarchy.txt).
- Both DS CPUs, sound, 2D and 3D graphics, cartridge and touch behavior run in the FPGA. Stock MiSTer Main provides files, input, initial time and the OSD. No external DS host or 3D service was used.

## Limits

The build misses timing. Worst setup slack was -3.042 ns in the HDMI scaler. Worst hold slack was −0.305 ns on the SDRAM input. See the [fit summary](GuardianDS.fit.summary), [timing summary](GuardianDS.sta.summary), [SDRAM paths](paths.txt) and [audio paths](audio-paths.txt). The hardware results apply to the tested setup. Physical CRT output, long sessions and every game scene have not been verified. Wait for cartridge storage to finish before switching games.

## Earlier 2.0.0 hardware coverage

These checks used the build immediately before the scanline correction, SHA-256 ca9f6d50c48e100c1451cd166664070090ed513dde63c4a78848a11f74de6447. They are historical results. The game files, states, saves and screen captures are excluded from the ZIPs.

### Play

Stock Main launched New Super Mario Bros. (USA, Wii U Virtual Console) on the installed core. The title menu appeared and three successive video samples differed. Readback matched the beginning, midpoint and final 4 KiB of the cartridge image. The existing 8 KiB save was mounted and its SHA-256 was unchanged at launch. The NDS configuration was also unchanged. The settings disk was mounted and the four generated boot images matched in both library locations. This was a startup check. It does not measure gameplay speed.

### Dev

The same RBF ran under an isolated path with separate cartridge names. All tests used stock Main with the generated boot files. No standalone host or software 3D service was running on either board.

- **Profile and clock**. The diagnostic displayed green on its first run, changed the test disk and displayed blue after a full core reload. The second boot validated the profile, both firmware pages, checksums, calibration and the edited calendar. The disposable profile was removed before installing a fresh disk on Play.
- **HeartGold**. Continued the game in New Bark Town, moved the trainer, saved in-game and allowed the FPGA to write the 512 KiB copy. A new core session loaded the changed file, restored the trainer by the roof and accepted movement.
- **Pokémon Black Version 2 and White Version 2**. Both ran from existing 281 MiB compact images using the direct transfer. In Black 2 the trainer moved in Aspertia City and in White 2 inside the Pokémon Center. Each in-game save changed its own 512 KiB test copy. Each fresh launch mounted the new file, resumed at the saved position and accepted movement in both directions. The file digest after writing matched the digest on the second boot and after the walk. These checks did not transfer the original 512 MiB images on hardware. The full-size transfer was covered in simulation.
- **8 MiB NAND diagnostic**. The initial programming and readback showed green. It took another 50 seconds to observe a stable 8,388,608-byte file matching the reference SHA-256. After fully reloading the core, the diagnostic found both programmed pages and showed blue. The file still matched.
- **16 MiB NAND diagnostic**. The first run programmed both pages and showed green. The 16,777,216-byte reference hash matched after a further 101 seconds. The next launch showed blue and the entire file still matched. Both durations include two checks of the completed file. Wait for storage activity to end even after the game returns to play. Subsequent writes can update a smaller range.
- **8 KiB EEPROM diagnostic**. Starting with no file, the cartridge created a save and displayed orange. The first cold boot showed one marker on green. After pressing A, the second save showed two markers on blue. A third boot showed two markers on cyan. Both files matched all 8,192 bytes of the corresponding reference.
- **Lid**. With the lid diagnostic running, selected Lid in the menu to close it. Both panels went black. Selecting the same row again woke the game on IRQ22 (00400000). The diagnostic reported one wake, zero errors, zero sleep VBlanks and zero timer advances while asleep. An earlier input sequence assumed the menu retained its focus. It did not reopen the lid. The passing sequence selected the Lid row explicitly both times.
- **Retail NAND cartridges**. Jam with the Band (UXBP) showed the introductory music shop scene. WarioWare D.I.Y. (UORE) reached its animated island intro. Neither title had created a save by this point. These were launch tests only. Full save creation and reload were verified with the diagnostics above.
