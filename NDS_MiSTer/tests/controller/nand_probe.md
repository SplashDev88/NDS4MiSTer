# NAND save diagnostic

Use a disposable cartridge name and keep the test save separate from real games. These homebrew images use the IDs UXBP and UORE to exercise the same NAND interface as retail software. They contain no retail game code. The program writes automatically when both of its test pages look erased.

## Generate the images

From the source tree, use Python 3 and Clang with the ARM target.

```sh
python3 tests/nand_probe.py
```

The script writes two 128 MiB images under `build/nand-probes/` and prints the SHA-256 digests expected for the complete save files. To run the CPU and DDR simulations for blank and prefilled saves, use `make sim-nand-game`.

## Check a board

1. Give each image a unique name. Verify there is no existing save or snapshot under that name. Use the four generated boot images in the active NDS folder.
2. Open the first image. Green means the program wrote and read back both 2 KiB pages on the emulated cartridge. It can appear before the SD card finishes writing.
3. Wait for storage activity to stop. The first flush writes the entire image and can take several minutes. Check the exact file length and SHA-256 in `saves/NDS/`. Do not start a second game during the write.
4. Reload the core from scratch with the same cartridge. Blue means the diagnostic found the expected page contents on boot. Confirm that the full file hash is unchanged. Red means a register, transfer or data check failed. A second green screen means the cartridge started with erased pages again.
5. Repeat for the other capacity. Exit the core before removing your disposable files.

| Cartridge filename | Save bytes | Expected save SHA-256 |
| --- | ---: | --- |
| NDS_NANDProbe_8M.nds | 8,388,608 | `6d67b91c44702704edea02b1a13ce383420e59208161ab879dae8bc6499092e3` |
| NDS_NANDProbe_16M.nds | 16,777,216 | `f56dd522207937bb089722ed75e4a8e248afc099e121028b4ea26d3d64415497` |

The two pages are at offset `0x100000` and at the end of the writable area. Every other byte in the reference file is `0xff`. This test covers the cartridge interface and automatic storage. Each game's own formatting and save logic require separate gameplay tests.
