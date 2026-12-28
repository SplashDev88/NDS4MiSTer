# Historical NDS hardware and simulation checks

These observations refer to an earlier build. In 2.0.0 cartridge saves are automatic. See the [current instructions](../README.md#saves-and-snapshots) and [current board tests](README.md).

The SHA-256 of the earlier NDS.rbf was eb9d14744de18162ba0443e92798e97495d5d2da9a78737edb084404cac62091.

## Controls and display

On Dev, the diagnostic cartridge produced the expected complete images in all eight layouts and returned to the original pixels on the ninth view. A further 24 layout changes produced 400 readable samples with no mismatched rows or sizes. The previous six-stop build produced 15 mismatches among 310 readable samples. These measurements inspect the scaler buffer. A physical HDMI display may behave differently.

The before-and-after stick test on the previous Dev build used an Xbox-style virtual pad. With the legacy profile and blank analog assignments, the crosshair stayed hidden. Explicit axes let the right stick control both coordinates. The current NDS build repeated the explicit-axis test through stock Main. It displayed an 11 by 11 cursor, moved in both directions, recentered and hid at rest. The left trigger held the centered stylus down and released it. Mouse movement, hold and release passed separately. On Play, both right-stick axes of the physical Xbox-compatible pad moved during Dawn of Sorrow. Eight off-center samples showed the crosshair at five distinct positions in the Touch panel. The original controller profile was retained. MiSTer uses the new shared analog assignments across cores for this pad.

Full Screen disables Pixel Grid. Integer Scale restores the selected strength if a usable integer fit exists. A Main protocol simulation checked all four strengths, switching Full Screen on and off. The scaler simulations covered nearest and bilinear output including all active borders at 1080p.

## Launch times

Each measurement runs from requesting a shortcut through the first varied scaler image. It includes startup and excludes later title screens and gameplay. Each time is a single observation. Storage and caches matter. Both older columns are from the earlier local tests. The NDS column uses the shared library for the 32 MiB titles and local fast copies for the two 281 MiB titles.

| Dev game | MiB | Serial | First fast build | NDS | NDS data checks |
| --- | ---: | ---: | ---: | ---: | ---: |
| New Super Mario Bros. | 32 | 19.72 s | 3.62 s | 5.24 s | 6 |
| Mario Kart DS | 32 | 20.57 s | 5.11 s | 5.64 s | 6 |
| Pokémon Black 2 | 281 | 157.81 s | 17.41 s | 20.36 s | 40 |
| Pokémon White 2 | 281 | 159.28 s | 16.74 s | 14.54 s | 40 |

The DDR3 samples matched all images. All four generated boot files matched memory on both boards. Each Pokémon copy omits 231 MiB of trailing FF. Reconstructing those bytes reproduced the original 512 MiB SHA-256. Larger images still use the serial path. The earlier fast build passed the full 512 MiB diagnostic on Dev, sampling through byte 0x1FFFFFFF. The current simulation repeated a complete 512 MiB transfer.

Dawn of Sorrow (No Touch Hack) launched from the NDS share on Dev and Play. Stock Main attached the existing 8 KiB cartridge save on each board. The files were unchanged at launch. The Play NDS section uses upright menus, buffered HDMI and disabled rumble. No software DS host or hybrid 3D service ran.

## Limits

Quartus Prime Lite built the Cyclone V image with negative timing slack. The worst reported slack was -2.636 ns. The build is experimental. Save persistence across all games, physical HDMI transitions, controller vibration and long-term stability need separate checks.

Keep backups. With Manual enabled, save in-game and choose **Cartridge and BIOS → Write cartridge save** before exiting. Wait for the transfer to finish. Keep snapshots from different builds separate.
