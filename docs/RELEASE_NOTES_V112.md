# NDS4MiSTer v1.1.2

## Performance improvements

* The Legend of Zelda: Phantom Hourglass — 20 → 28 FPS on the Wind Temple crossing and 19 → 22 FPS on the walk.
* The Legend of Zelda: Spirit Tracks — 18 → 28 FPS indoors and 21 → 30 FPS in Aboda Village.
* Mario Kart DS — 16 → 22 FPS driving through the first turn of Figure-8 Circuit.

These figures compare the tested scenes with v1.1.1. Performance varies during gameplay.

## Bug fixes

* Fixed an ARM9 cache issue that could overwrite newer data in memory.

## Install

If you’re upgrading, exit NDS with **System → Reboot** and back up `saves/NDS` and `Scripts/.NDS`.

* **Update All** — Run **Scripts → update_all.sh** and press **Up** during the countdown. Enable **Other Cores → Hybrid Cores → NDS4MiSTer**, then choose **Save and Run**.
* **Manual install** — Extract the full standalone ZIP to the root of your SD card, including hidden files. Merge folders and replace package files.

If Update All updated MiSTer or Linux, reboot first. Launch **Scripts → NDS**.
