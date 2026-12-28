# NDS4MiSTer 2.0.1

The SHA-256 of the new NDS.rbf is 7b1a8c30208194b17d4532f20a36ae5fabc80db0262d01a95c49e0e80e7748a7.

## Startup and display

Opening NDS directly brings up the regular MiSTer menu once. A short FPGA button press waits for Main to finish its initial reset and poll the core. Main opens the menu on release. A game shortcut, a manual menu action or the DS firmware command cancels any pending request. Closing the menu and resetting a game leave it closed.

**Display options → Screen Gap** now includes 48 native pixels. The default remains 8. The enlarged field uses bits 42–40. When a previous configuration contains a nonzero gap selection in bits 16–15, the FPGA requests the same choice in the new field and clears the two old bits. It preserves scaling and screen order.

**Screen Order** in Large Main and Large Touch swaps the screen contents between the large left panel and the small right panel. The two choices are Normal and Swapped. The cycle button now has ten stops. The two Large layouts each offer both orders, so there are eight distinct pictures in landscape. Consecutive stops alternate which screen is enlarged.

## Verification for 2.0.1

The MiSTer host test read the core ID NDS and version NDS4MiSTer 2.0.1 over UIO_GET_STRING in four simulated boots. The footer test checked menu transitions, redraws, scrolling tips and prefix suppression. The installer carries the same four generated images and blank profile disk as the public 2.0.0 installer.

- `make startup` covers 11 startup and cancellation scenarios. `make sim-startup` uses the MiSTer file and status protocol, exercises all five gap settings and checks 110,592 output pixels for a 256 × 432 game frame.
- `make sim-menu-auto` checks a shortcut that transfers a cartridge during startup and verifies game boot with the generated firmware.
- The framebuffer waits for the first DS frame boundary before displaying a newly loaded cartridge. This can add one blank frame at startup. A regression test placed two fetches 16 clocks apart during the initial sync and verified the first complete frame survived.
- Display tests checked 188 configurations and 3,419,262 pixels. The rotated FPS strip tests checked 1,953,792 pixels including both the 8- and 48-pixel gaps. The pixel grid test made 59,738 checks.
- The Quartus check requires a nonempty startup controller in addition to the DS CPUs, graphics, sound, memory and input logic. See the [synthesis hierarchy](hierarchy.txt) and [simulation results](simulation.txt).

## Limits

The FPGA build misses timing. Worst TimeQuest slack was -3.538 ns. See the [fit summary](GuardianDS.fit.summary), [timing summary](GuardianDS.sta.summary), [SDRAM paths](paths.txt) and [audio paths](audio-paths.txt). This exact 2.0.1 bitstream has not been tested on a physical board.

## Previous hardware results

The last 2.0.0 development build, `54007447b67d42e2a72fd382ba88d6a7809dc1d9871480582665c82403d1c31c`, used the same FPGA inputs except for the version string. On a DE10-Nano, the menu opened once on direct launch and stayed closed during game shortcuts. Portrait captures showed gaps of 8, 24 and 48 pixels. In landscape, 21 captures covering 3,686,400 pixels matched the ten expected cycle positions, including sustained presses, releases and wraparound. Tests with a virtual controller confirmed that an R3 binding and the left trigger both activated Touch.

The following tests used the earlier public 2.0.0 build, `4e3811cc7b1b9250af32af15da6b77ad7e85b348c118016ea0478f66345021d8`.

### Portrait display

The digital display now rotates the 12-pixel FPS strip together with the game canvas. The main menu’s display options offer Off, Simple and Detailed. An old Audio selection resolves to Off. Mixer, capture and sample rate settings are unchanged.

Dev ran the Catch diagnostic upright and in both 90-degree orientations. Native digital captures were checked for a single 12-pixel strip above the first panel in the viewer’s orientation, an eight-pixel gap and two complete 256 × 192 screens. Simple and Detailed showed the expected labels. Off and the previous Audio value left no strip. This check uses the scaler input. It does not measure the physical monitor.

An RTL test compared 930,816 pixels across the three orientations, including the internal audio glyph test. The display geometry test checked 148 configurations and 1,726,875 active pixels. MiSTer protocol simulation verified that the hidden status value cannot enable audio diagnostics in the released core.

#### Loading bar

MiSTer Main writes a 16-row browser and an eight-row loading message into the same OSD memory. With `osd_rotate=2`, the old FPGA reader reversed all 16 rows and displayed the bottom half of the browser. The reader now reverses only the height of the current window.

The `make sim-osd` test sends menu, loading and information commands to the production OSD and checks its rendered pixels. It reproduced the stale rows on the prior version. The corrected reader matched 1,144,320 pixels across all three orientations at 1× and with a 1920 × 1080 raster. On Dev, Main loaded a 512 MiB cartridge (B2KJ) under a temporary save name. It took 298 seconds from requesting the launcher to mounting the test save. The ROM came from a CIFS share. The game displayed its tap-to-continue prompt. The test sampled 585 advancing file positions during the transfer, checked the cartridge header and verified that the original save was unchanged. Dev’s native framebuffer is captured before the OSD, so the loading window itself was checked in simulation.

### Automatic DS menu file loading

The three optional file selectors use stock Main’s FC mode. Each board remembers paths to the firmware, ARM9 BIOS and ARM7 BIOS separately. Main reads these files at core startup, then reads the numbered boot kit. The FPGA stores the two sets in different banks. Only **Boot DS firmware** activates the personal files. Normal game boot and **Reset** use FreeBIOS and generated settings.

All six display checks read back the three menu files and the three generated files from separate banks. On the preceding build, the Dev board also tested first-time file selection and launching NDS.rbf without any game. **Boot DS firmware** reached the original menu with an empty cartridge slot. **Reset** returned to the game with FreeBIOS.

The integration simulations checked the actual configuration string, menu masks, cold start, optional files before the numbered kit, generated BIOS fetches for games, explicit menu boot and return to gameplay. A second run checked manual file selection during gameplay. The tests also covered ordinary direct boot with no optional files present.

These checks used one compatible set of personal files. Size and reset-vector checks cannot guarantee that arbitrary images will work. The kit contains no personal paths, original BIOS, firmware dumps, game states or commercial games.

### C.O.P. The Recruit on MiSTer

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
