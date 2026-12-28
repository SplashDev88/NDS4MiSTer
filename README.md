# NDS4MiSTer v2.0.0 prerelease

This FPGA port is based on [GuardianSoul’s Nintendo DS core for Analogue Pocket v0.6.0](https://github.com/GuardianSoul/openfpga-NintendoDS/tree/c26752804b66c9aaed18e8001d91191139a29ad4).

[Install the prerelease](https://github.com/SplashDev88/NDS4MiSTer/releases/tag/v2.0.0) · [Core documentation](NDS_MiSTer/README.md) · [Verification](NDS_MiSTer/verification/README.md) · [License](NDS_MiSTer/LICENSE)

## Build from GitHub’s source archive

Download [Source code (zip)](https://github.com/SplashDev88/NDS4MiSTer/archive/refs/tags/v2.0.0.zip) and the [MiSTer SD card installer](https://github.com/SplashDev88/NDS4MiSTer/releases/download/v2.0.0/NDS4MiSTer_2.0.0.zip). Extract the source archive and keep the installer zipped. From the extracted source directory, run the following with the actual path to your installer.

~~~sh
cd NDS_MiSTer
python3 scripts/prepare_source.py /path/to/NDS4MiSTer_2.0.0.zip
make test
~~~

The setup script works offline. It reconstructs the upstream boot image from `bootrom.hex` and uses `games/NDS/boot3.rom` for GuardianSoul’s save-state program. It checks both SHA-256 hashes before writing. The installer SHA-256 is `45e9260d668cfbdbc67f7fcddd891b2e4232ae6b75584fe01455e1792f145f4e`.

The code for the two programs is in [boot](NDS_MiSTer/vendor/GuardianSoul/sw/boot/) and [savestate](NDS_MiSTer/vendor/GuardianSoul/sw/savestate/). See [build instructions](NDS_MiSTer/README.md#building-and-testing) and [third-party notices](FPGA-NOTICES.txt).
