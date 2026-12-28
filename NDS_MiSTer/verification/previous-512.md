# GuardianDS 512 MiB verification

This was the serial transfer build. Its SHA-256 was a6e42cda4c6efc7527e7e12b1d8d1f7a3ba5e0dc2a4507c66db0660bdc7baaeb.

## MiSTer hardware

On a DE10-Nano, stock Main loaded three 536,870,912-byte images from storage using the ordinary 16-bit file interface. The program on the ARM side of the board supplied files, initial time, menus and inputs. Both DS processors and all game logic, including the cartridge, ran in FPGA hardware. Neither the standalone NDS host nor its software 3D renderer was running. The four boot images in memory matched the release. No personal BIOS or firmware was used.

| Image | Game code | File closed after | DDR3 samples checked |
| --- | --- | ---: | ---: |
| Cartridge diagnostic | GC51 | 269.9 s | 37 |
| Pokémon Black Version 2 | IREO | 273.0 s | 42 |
| Pokémon White Version 2 | IRDO | 273.5 s | 42 |

**Black 2** Loaded a copy of the test save and walked in both directions along the street. Entered a house and came back out. The season changed to winter and movement resumed. The measurements cover the first outdoor walk.

**White 2** Loaded a separate save, walked inside the Pokémon Center and went outside. Advanced the conversation with Mom and Bianca, received the Town Map, resumed walking and opened and closed the menu on the lower screen. The measurements cover the indoor walk.

| Movement sample | Video refresh | 3D swaps per 60 refreshes | Main screen changes per 60 refreshes |
| --- | ---: | ---: | ---: |
| Black 2, 9.73 s | 59.83 Hz | 30 | 25.4 |
| White 2, 9.73 s | 59.82 Hz | 30 | 29.5 |

The activity overlay counts changes in screen data and geometry swaps. Each sample uses the median refresh rate of the three observed scaler buffers. Static images and repeated frames are possible. These short measurements do not establish the internal game speed.

**Full cartridge diagnostic** Both DS processors passed their RAM tests. All 28,416 word checks matched, including the word at 0x1FFFFFFC ending at the last byte, 0x1FFFFFFF.

Times include core startup and end when Main closes the cartridge file. All DDR3 samples are 4 KiB aligned and compared with the source file. They cover the first and last pages of all five regions, both sides of the 256 MiB boundary and points near each game's declared used size. The FPGA checks the last 112 MiB line by line on the SDRAM bus. The standalone diagnostic exercises 111 selected 512-byte sectors in both directions through the DS card port.

The game tests used separate copies of existing test saves. No snapshot was imported. The protected files and original saves were verified after the test. These observations do not establish whole-game playability, long-term stability, save writeback or audio quality.

