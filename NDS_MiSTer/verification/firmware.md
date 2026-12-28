> These results are from the earlier 256 MiB build. See [current verification](README.md) for the 512 MiB build.

# GuardianDS offline gameplay tests

On a DE10-Nano running stock MiSTer Main, four games reached interactive play using the same generated image and FreeBIOS. Each test opened the game from the owner's library with a fresh GuardianDS core load. All comparisons used the same game files and FPGA bitstream.

## Hardware results

| Game | Game ID | Check performed | Sample | Output | 3D swaps per 60 DS frames |
| --- | --- | --- | ---: | ---: | ---: |
| Mario Kart DS | AMCE | Accelerated and steered during a Grand Prix race | 12.04 s | 59.82 Hz | 60.0 |
| Animal Crossing Wild World, US Rev 1 | ADME | Continued a saved town and walked outdoors in four directions | 16.15 s | 59.82 Hz | 20.0 |
| The Legend of Zelda Phantom Hourglass | AZEE | Chose Adventure, advanced the opening dialogue and steered Link inland on Mercay Island | 8.98 s | 59.83 Hz | 27.4 |
| Grand Theft Auto Chinatown Wars | YGXE | Tapped the exit, left the safehouse and walked through the city | 11.58 s | 59.83 Hz | 30.0 |

The Mario Kart race clock advanced from 0:13.175 to 0:25.275 over a 12.12-second input recording. Both screens changed on every frame during steady driving. That stretch ran at full speed. The other rows measure output cadence and 3D activity. Individual games can redraw less often than the display refreshes. These short checks cover the scenes described and do not establish a whole-game speed or compatibility rating.

## Additional test · Castlevania Dawn of Sorrow (USA, ACVE)

On the same generated image, Soma loaded into the save room, walked into the bat cave, climbed the platforms and fought a Warg, an axe-wielding enemy and zombies. The four input recordings totalled 44.35 seconds. Each measured 59.82 Hz with no skipped scaler-counter steps. All steady readings showed 60 changes on the lower gameplay screen and 60 geometry swaps per 60 DS frames. The upper map changed about 22 times per 60 frames. This test used a disposable copy of the existing battery save and no save state. Bosses, touch seals and long sessions remain untested.

## Clean launches

After deleting the temporary copies, the four permanent MGLs each loaded the matching cartridge with no GuardianDS battery save. Mario Kart reached Single Player, Animal Crossing reached Touch to Start, Zelda showed the opening flight and GTA displayed its publisher credits. New Super Mario Bros. also reached Mario Game from its existing shortcut. All four boot hashes matched again for each launch. These clean starts tested the launchers. The in-game measurements above used copied battery saves to reach the target rooms quickly.

## Procedure

- Each run checked the cartridge ID, core name and absence of the NDS host and hybrid 3D renderer. Both CPUs, graphics engines, audio and cartridge emulation ran on GuardianDS. Stock Main handled files and input. The measurement tools sent virtual controls and observed scaler frames.
- All four boot files were verified by SHA-256 on storage and in read-only captures of their FPGA DDR windows at 0x38000000, 0x38100000, 0x38200000 and 0x39824000. No Nintendo BIOS or firmware dump was loaded. Each session used a copy of an existing cartridge save, including a test town for Animal Crossing. No save state was loaded to reach these scenes.
- Measured elapsed time using the monotonic clock. The output rate is the median of three scaler-buffer counters sampled independently. The sample length excludes boundary polls. The 3D value averages the detailed GuardianDS display after a 2.05-second warm-up. No skipped counter steps occurred in these four samples.
- No network play, audio quality check, full playthrough or persistent cartridge save cycle was attempted with these games. The board test covers digital video and input. The firmware supports offline direct boot.

## Firmware comparison

Using the same Mario Kart cartridge, battery save, RBF and FreeBIOS files, the unmodified 128 KiB NDS4MiSTer profile stalled at white. A 256 KiB version with the settings moved to the end of flash and an updated pointer stalled too. Initializing only the fourth Wi-Fi page with zeros also stalled. Keeping that page and adding matching synthetic IDs plus correct CRCs to the first two profiles reached Single Player and a race. The four games use this one 128 KiB image.

The [generation notes](../vendor/NDS4MiSTer/README.md) describe the source, offsets and checksums. The generated image is consumed through the existing FPGA SPI device. This change requires no RBF or MiSTer Main update for the verified GuardianDS build.
