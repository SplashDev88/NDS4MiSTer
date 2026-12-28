# NDS4MiSTer 2.0.1

NDS4MiSTer runs the Nintendo DS hardware on the FPGA and uses stock MiSTer Main for menus, input, files and storage. The port is based on [GuardianSoul’s Nintendo DS FPGA core](https://github.com/GuardianSoul/openfpga-NintendoDS/tree/c26752804b66c9aaed18e8001d91191139a29ad4).

Version 2.0.1 opens the menu automatically on a direct launch. Game shortcuts start as usual. Display options now include a 48-pixel gap and screen swapping for Large Main and Large Touch. The layout button cycles through ten positions.

[Core documentation](NDS_MiSTer/README.md) · [Verification](NDS_MiSTer/verification/README.md) · [License notices](FPGA-NOTICES.txt)

## Build from source

Keep the SD installer zipped. The setup script reconstructs the boot image from `bootrom.hex` and reads the save-state program from the installer. It verifies both inputs before writing them.

~~~sh
cd NDS_MiSTer
python3 scripts/prepare_source.py /path/to/NDS4MiSTer_2.0.1.zip
make test
~~~

See the [build instructions](NDS_MiSTer/README.md#building-and-testing) for Quartus and simulation targets.
