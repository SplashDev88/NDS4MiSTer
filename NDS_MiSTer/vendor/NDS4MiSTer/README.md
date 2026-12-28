# Generated DS settings

[nds_nitro_firmware.mif](https://github.com/SplashDev88/NDS4MiSTer/blob/0405977f90a2ecf4e0ae918b7637c9eeef1cdd2a/rtl/nds_nitro_firmware.mif) is the synthetic 512-word startup image from NDS4MiSTer v1.1.5, distributed under the project's [GPLv3](../../LICENSE). The file is included in the GuardianDS source archive. The upstream [generator](https://github.com/SplashDev88/NDS4MiSTer/blob/0405977f90a2ecf4e0ae918b7637c9eeef1cdd2a/tools/generate_nitro_firmware_vhdl.py) credits InsaneFriend (saneFriend) for writable firmware. It builds on the synthetic profile from the melonDS project, uses the nickname MiSTer, and applies the touchscreen calibration to both user pages.

GuardianDS expands the pinned data into a 128 KiB SPI image at build time. Words 0–127 occupy the first 512 bytes. Words 128–511 occupy the final 1,536 bytes. The gap reads as FF. No BIOS or firmware dump, network access, or melonDS executable is needed to build or play. The expanded reference SHA-256 is `e8a5637a6abc0f1cdb039e3041e1e390d65ca4e63e6ec6c2378b19c07c8c775a`.

## GuardianDS offline profile

GuardianSoul's SPI hardware mirrors 128 KiB images and supports writes to the two user settings pages during play. The boot file stays unchanged on the SD card.

For offline startup, `scripts/nitro_firmware.py` writes the fixed six-byte value `11 22 33 44 55 01` at offset `F0` of pages `1FA00` and `1FB00`. It recalculates both CRC16 fields and initializes page `1FD00` to zeros, including its checksum. The header, third access point and both user pages remain byte-identical to the reference. This synthetic identifier is the same for every installation. It is intended solely for offline compatibility.

The packaged boot2.rom SHA-256 is `da6a5793f3dba805ba6b30f822cbc63b7ea4159b1718170386c5f2650f0a8ba7`. Run `python3 tests/test_nitro_firmware.py` from the source root to check both images and the SPI page layout.
