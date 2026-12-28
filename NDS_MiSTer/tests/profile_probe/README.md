# Profile persistence diagnostic

Use a **disposable** settings disk. This homebrew edits the emulated DS
clock and user settings through ARM7 serial I/O. Those settings are shared
by games using the same mounted disk. Keep your normal disk separate.

From the core source directory, run

    make free-boot
    python3 -B tests/profile_probe/build.py
    python3 -B tests/profile_probe/simulate.py

The build creates `build/profile-probe/ProfileProbe.nds` and a blank
`build/profile-probe/boot1.vhd`. The simulation uses two fresh processes,
the standard core testbench's memory models, and an accelerated settings
write delay. The second run uses the first run's `updated.vhd` with one
minute elapsed on the simulated MiSTer clock. Both use the generated
firmware. No commercial BIOS or game image is needed.

For a board test use an isolated game directory with the generated boot
files and a new copy of the template. Launch the diagnostic twice, fully
reloading the core between runs. Leave the test disk in place. Wait until
storage activity stops before the relaunch.

* **Green** means the fresh profile matched the generated settings.
  ARM7 wrote the edited record to the first user page over SPI, read back
  its contents and CRC, and set and read the RTC at 2032-06-17 10:04:05.
  The first run alone cannot verify disk persistence.
* **Blue** means the new boot's user settings, both SPI pages and their
  checksums passed. The clock must still report Thursday, June 17, 2032,
  during 10:04–10:59. Relaunch within 55 minutes. The expected nickname is
  NDSFPGA, favorite color 9, birthday June 17 and language 2. Calibration
  and unrelated fields must match the original generated profile.
* **Red** indicates an unexpected record, calendar mismatch, failed I/O
  or timeout. A second green result indicates loss of the first edit.

The first run rejects a pre-existing clock set to year 2032 to detect
partial restoration. Reproduce a fresh run with a new copy of the blank
template. Restore the normal settings disk after exiting the diagnostic.
