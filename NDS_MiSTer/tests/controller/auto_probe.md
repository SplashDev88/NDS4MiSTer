# NDS cartridge autosave diagnostic

This original homebrew cartridge exercises the DS ARM9, AUXSPI and an 8 KiB serial EEPROM. The display reports the data read through the DS cartridge. To confirm persistence, compare the SD file and start a fresh core session.

## Build

With Python 3 and Clang supporting the ARM target, run the following from the NDS project directory.

```sh
python3 scripts/auto_probe.py
```

The output directory is `build/auto-probe`. It contains `NDS_AutoProbe_7D42.nds` and three 8 KiB reference files, `blank.bin`, `generation1.bin` and `generation2.bin`. The program uses its own game code `0SV1`. Its ARM9 image starts at 0x8000, which allows the boot program to select the EEPROM fallback.

## Run on a disposable save

1. Use a new, unique ROM basename. Check that the corresponding `saves/NDS/<basename>.sav` and snapshot paths are unused. Keep the standard four generated boot images in the NDS game directory.
2. For a new-file test, start with no matching save. For an existing-file test, use a copy of `blank.bin` as the matching save. This program writes automatically when all sixteen marker slots are blank. Never point it at a real game save.
3. Start the cartridge and leave the OSD closed. Expect orange on both panels with one white bar. Allow at least four seconds for automatic writeback, then compare the entire save with `generation1.bin`.
4. Reload the core and cartridge from scratch. Expect green with one white bar. A cold launch at this stage reads the data without changing it. Release A, then press A to request a second write.
5. Expect blue with two white bars. Wait for writeback again and compare the entire save with `generation2.bin`. Another cold launch should display cyan and two white bars without further writes.

The display colors are native RGB555. Scaling and display settings can affect their appearance.

| Display | RGB555 | Cartridge result |
| --- | --- | --- |
| Orange | 0x01DF | First generation written and read back in the same run |
| Green | 0x03E0 | First generation present at launch |
| Blue | 0x7C00 | Second generation written and read back after pressing A |
| Cyan | 0x7FE0 | Second generation present at launch |
| Red | 0x001F | Unexpected or inconsistent markers, timeout or failed readback |

An orange or blue result only establishes in-memory readback. For the disk check use `cmp path/to/test.sav build/auto-probe/generation1.bin` or substitute `generation2.bin`. Each 512-byte sector ends with the three ASCII bytes NDS followed by 0x10 through 0x1F for the first generation, or 0x20 through 0x2F for the second. All remaining bytes in the reference files are 0xFF.
