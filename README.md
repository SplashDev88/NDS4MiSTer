# NDS4MiSTer v2.0.0 prerelease

This FPGA port is based on [GuardianSoul’s Nintendo DS core for Analogue Pocket v0.6.0](https://github.com/GuardianSoul/openfpga-NintendoDS/tree/c26752804b66c9aaed18e8001d91191139a29ad4).

[Install the prerelease](https://github.com/SplashDev88/NDS4MiSTer/releases/tag/v2.0.0) · [Core documentation](NDS_MiSTer/README.md) · [Verification](NDS_MiSTer/verification/README.md) · [License](NDS_MiSTer/LICENSE)

For a complete build tree, extract [NDS_MiSTer_source.zip](https://github.com/SplashDev88/NDS4MiSTer/releases/download/v2.0.0/NDS_MiSTer_source.zip) and work inside `NDS_MiSTer/`. The Git tag includes the sources and omits two compiled inputs. To build from a checkout, copy `vendor/GuardianSoul/sw/boot/bootrom.bin` and `vendor/GuardianSoul/sw/savestate/ss.bin` from the release source ZIP into the matching directories under `NDS_MiSTer/`.

Verify the archive against [SHA256SUMS](https://github.com/SplashDev88/NDS4MiSTer/releases/download/v2.0.0/SHA256SUMS). Its SHA-256 is `81dbdbceffebf1a2015e5a1b0e5f0d8506bbd296bd42eaecffd31857a24c4cc0`.
