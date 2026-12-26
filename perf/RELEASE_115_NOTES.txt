# NDS4MiSTer v1.1.5

## Performance improvements

* **New Super Mario Bros.** — Smoother world maps, opening sequence and castle transitions. Less slowdown around Lakitu and Spinies.
* **Castlevania: Dawn of Sorrow** — Smoother gameplay, especially during Frankenstein’s lightning attacks.
* **Mario Kart DS** — Reduced rendering overhead during races.
* Reduced CPU time spent sending 3D commands to the FPGA.

In **New Super Mario Bros.**, some enemy outlines may look slightly different. If you use an older save state, re-enter the stage from an in-game save to get the new optimizations.

## Controls

* Fixed an issue that could cause quick button taps to be missed.

## Install

If you’re upgrading, exit NDS with **System → Reboot** and back up `saves/NDS` and `Scripts/.NDS`.

* **Update All** — Run **Scripts → update_all.sh** and press **Up** during the countdown. Enable **Other Cores → Hybrid Cores → NDS4MiSTer**, then choose **Save and Run**.
* **Manual install** — Extract the full standalone ZIP to the root of your SD card, including hidden files. Merge folders and replace package files.

If Update All updated MiSTer or Linux, reboot first. Launch **Scripts → NDS**.
