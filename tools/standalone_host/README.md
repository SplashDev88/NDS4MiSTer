# NDS4MiSTer standalone frontend

See the [project README](../../README.md), [quick start](../../docs/STANDALONE_QUICK_START.txt), and [release notes](../../docs/RELEASE_NOTES_V10.md).

Public installations use `Scripts/NDS.sh` and `Scripts/.NDS/` across releases. `install_layout.py` imports legacy settings once after the supervisor validates the package and obtains ownership. The package never overwrites saved preferences.

Build this frontend using `build.sh`. Its menu options are generated from the included FPGA CONF_STR; the release label comes from `VERSION`. The accepted FPGA and renderer are separate components. `supervisor.py`, `Kickstart.sh` and `NDS.sh` supply the matching launch and recovery behavior. See [THIRD_PARTY.md](THIRD_PARTY.md) for font and MiSTer menu attribution.

Offline checks: `python3 -m unittest discover -s tools/standalone_host -p "test_*.py"` from the repository root, plus the C++ test programs in this directory (including `test_storage.cpp` and `test_host_storage.cpp`). These tests use a fake SPI bus; they do not operate hardware.

The supervisor recognizes the documented Main executable paths for stock,
Physical-CD, Zaparoo, Degauss, RetroAchievements, mister-disc and Console Mode
through `/proc/PID/exe`. It requires exactly one live Main and verifies that its
installed executable can be restarted. The original executable is recorded in
the recovery lease before any core reload. Recovery uses Main's `menu.rbf`
alias so forks can select their own menu core. UI child processes and launcher
services are not Main owners. `test_frontends.py` exercises discovery, reloads,
recovery, ambiguous owners, PID reuse and unavailable binaries without hardware.
See [launcher compatibility](../../docs/LAUNCHER_COMPATIBILITY.md) for exact
paths, sources, Zaparoo commands and the remaining hardware validation.

Private split.8.4 adds the existing-menu `DV Target` row and F4 startup Advanced
Options. Both use `NDS_video.cfg` (`NDS-DirectVideo-v1` followed by `crt` or
`retrotink`). Missing/unrecognized preferences safely default to CRT without a
disk write. Only an active Direct Video connection applies this restriction.
Standard HDMI and native analog retain their existing behavior. The target
overrides combined digital layouts on the wire only; Peek and mapped layout
cycling remain one-screen in CRT mode. Save settings persists the shared target.

`video_target.py` journals Main's temporary 16-byte bootstrap CFG on the SD
before changing it. The normal file is restored before host construction, on
guard recovery, and on the next launch after power loss. Unexpected concurrent
changes are never overwritten; the journal is retained for recovery. The first
host status write also stays at 240p until actual output flags are known.
`test_video_target.py` checks interrupted transactions and all 65,536 initial
status values; `test_host_dv_target.cpp` checks the real host SPI/menu paths.

In rc.6, HDMI menu and loading-dialog orientation follows
Video Rotation; the native analog menu stays upright. The legacy private
`NDS_osd.cfg` and INI `osd_rotate` settings no longer
override it. On the matched split-capable core, independent routing is automatic:
native analog stays at 240p while digital layout is independent. Legacy CRT-Off
settings are upgraded in memory after capability discovery; existing digital
preferences and other config words are preserved. The menu exposes Analog Screen
and a read-only Analog Output indicator. The old switches remain only in the
unsupported-core fallback. Explicit vga_scaler=1 retains scaled VGA output.
To verify actual rotation geometry, export commands with
`test_host_osd_direction.cpp`, then run `tools/test_osd_loading_rotation.py`
with `--host-trace <exported-file>`. This sends the real host's direction choices
through the FPGA OSD SPI decoder and checks every output pixel against the
user-facing CW/CCW direction, including CRT mode and loading dialogs.
For simultaneous outputs, export `test_host_dual_osd.cpp` transactions and
run `tools/test_dual_osd.py --host-trace <exported-file>`. That test uses the
actual sys_top chip-select decoder and two OSD modules to check HDMI rotation,
upright native analog, shared row data, independent controls, menu/message
transitions and exclusion of unrelated SPI functions.

The main menu's **Touch Rotation** row sits below
**Video Rotation**. It rotates right-stick and mouse touch input independently
of the picture, OSD and game buttons. On an upright display, match the **Video
Rotation** direction: **90 CCW** video uses **90 CCW** touch (for example, Brain
Age), and **90 CW** video uses **90 CW** touch. This also applies to Sony
touchpads. Input is mapped back through the inverse display transform so the
stylus follows the hand. Use **Normal** for ordinary DS games or TATE on a
physically rotated monitor.

Changes apply when returning to the game. **System → Save settings** preserves
the choice in the private kit's `NDS_touch.cfg`; **Reset settings** restores
Normal. Missing or invalid touch settings also default to Normal. Existing
display settings and controller mappings keep their formats. Old v1 touch
settings retain their effective movement and acquire the corrected label on
load; an explicit save writes v2, so existing opposite-direction workarounds
survive the upgrade. The separate
`test_host_touch_rotation.cpp` suite checks actual evdev-to-SPI transfers,
menu behavior and persistence. `test_touch_rotation_geometry.cpp` composes
input with the forward display geometry to check matching labels across all
195,075 nonsaturating stick positions. Run these and the mouse/touchpad/display
regressions with `bash tools/test_touch_rotation.sh` from the repository root.

## Controller motion sensors

DualShock 4 and DualSense touchpads work as relative mice in the standalone
frontend. Slide one finger to move the stylus; press the pad to touch, or hold
the press while sliding to drag. Finger lifts and changes reanchor the cursor.
Two-finger motion is ignored; tap-to-click and scrolling are not implemented.
The separate gamepad and motion-sensor interfaces retain their existing roles.
Touchpad motion does not navigate the menu or enter controller mappings.

**Touchpad Sensitivity** on the first NDS menu sets cursor speed to **100%, 125%, 150%, 200%,
300% or 400%**. Select cycles forward; minus/plus moves backward
or forward. **100%** is the original touchpad speed. The setting applies when
you return to the game. **System → Save settings** retains it in the kit's
`NDS_touchpad.cfg`; **Reset settings** restores 100%. Saved values below 100%
fall back to 100%. Slow motion retains its
fractional movement at every speed. This setting affects Sony touchpads only.

`test_host_touchpad.cpp` covers USB/Bluetooth profiles, dragging, fractional
movement, contact changes, rotation, menu/reset, dropped reports, reconnects,
and optional replay of a captured DualSense event stream.

A controller or keyboard button mapped to **Touch** presses at the current
mouse/trackball cursor after using that pointer. Hold Touch while rolling the
trackball to drag. Moving the right stick takes over; its centered noise does
not. The mouse's own left button remains usable independently. This host-side
fix for [issue #43](https://github.com/SplashDev88/NDS4MiSTer/issues/43) works
with the existing rc12 FPGA. `test_host_touch_mouse.cpp` exercises separate
evdev devices and the outgoing SPI messages, including menu, reset and
disconnect releases. Thanks to apeekaboo for the report and workaround.

The root menu’s **Right Stick Range** setting expands the stylus reach for controllers that
cannot reach the touchscreen corners. Choose **100%, 125%, 150%, 175% or 200%**.
Start at **150%** for limited diagonal travel, then use the lowest setting that
reaches all four corners. Higher values reach the edges earlier and leave less
stick travel for fine positioning. **100%** is the unchanged default.

The setting applies when closing the menu, including a stick already held off
center. **System → Save settings** keeps it in the kit's `NDS_stick.cfg`
(`NDS-StickRange-v1`, then the percentage on the next line). It applies to all
controllers using that kit. Missing/invalid files and **Reset settings** select
100%. Mouse input, the 3% stick dead zone, touch rotation and button mappings
retain their behavior. The host applies integer gain and clamps the coordinates
at input events; the FPGA and renderer are unchanged.

`test_host_touch_range.cpp` checks actual evdev-to-SPI corner reach, rotated
input, default coordinate equivalence, mouse/button isolation, menu paths and
settings persistence.

Motion-sensor devices are ignored automatically. This keeps DualSense and
DualShock 4 gyro reports from overwriting the right-stick stylus position,
including small sensor changes while the controller is resting. The regular
gamepad, keyboard and mouse remain available; no motion setting is required.
The filter uses the Linux `INPUT_PROP_ACCELEROMETER` device property, rather
than excluding a controller by name or USB/Bluetooth ID.

Right-stick touch input has a 3% dead zone around the center of each axis.
Small stick drift stays neutral and cannot repeatedly reveal the crosshair.
Movement outside the dead zone retains its existing coordinates and full
screen reach. Mouse input and the touch-press button are unchanged.

When a trigger exposes both a digital button and an analog axis, the button
mapping wizard uses its digital press/release events. A DualSense trigger pull
therefore maps one action; holding or releasing it does not advance to another
action. Existing analog-axis mappings outside the wizard remain supported.

## Experimental DS firmware support

In this release, `Load *.NDS` uses the built-in FreeBIOS and
generated firmware, with **MiSTer** as the default nickname. Games do not need
supplied BIOS/firmware files. When a valid saved GUI profile exists, only its
nickname, birthday, favorite color and language are shared into the generated
game profile. Games always keep built-in touch calibration. Missing or invalid
optional settings fall back without modifying the saved copy.

`Boot DS firmware` optionally opens the native GUI using `bios7.bin`,
`bios9.bin` and `firmware.bin` together in the selected games folder, or a
separate folder reached through **Boot DS firmware** and its `..` entries. Originals stay read-only;
saved personal settings use `/media/fat/saves/NDS/firmware.bin`, directly alongside
normal game saves. Its preceding copy is `firmware.bin.previous`; the session
lock is `firmware.bin.lock`. Atomic-write temporary files (`firmware.bin.tmp.*`
and `firmware.bin.previous.tmp.*`) use the same `saves/NDS` directory. The old
`saves/NDS/firmware/firmware-working.bin` path is not read or imported. These old paths were used only in private experiments; no public migration
is needed.
The stock `games/NDS/firmware.bin` remains read-only. The native calibration
guard and durable-save checks remain in force.
An active failed save must be resolved before switching away from the GUI.

Use the matching release host/core pair; the host refuses to release
a game if the core lacks the required direct-profile acknowledgement. See
[the firmware protocol and limitations](../../docs/DS_FIRMWARE_PROTOCOL.md).

## Games and BIOS browsing

**Load *.NDS** starts in the last games folder you browsed. Select `..` at the
top to go up, then enter another folder normally. From the root of a storage
device, `..` opens the mounted-device list, where you can enter SD (`fat`), USB
or network storage. The device list's `..` returns to the NDS menu. There is no
separate Storage menu or folder-selection command.

While a game is running, **Load *.NDS** instead opens that game's folder with
the running ROM highlighted and scrolled into view. Other folders start at
the top. The highlight lasts only for the current session: a fresh core launch
starts at the top of the remembered folder.

**Boot DS firmware** boots directly from its remembered folder when all three
files are available. Otherwise it opens the browser (or the device list if the
drive is unavailable), without holding the running game. Select
`firmware.bin` to boot, with `bios7.bin` and `bios9.bin` alongside it. Its first
use starts in the games folder. Merely browsing never boots the firmware or
modifies originals. Normal games retain the built-in BIOS and generated firmware.

Each browser saves its location automatically, including across restarts;
**Save settings** is not needed. On first game use, a single discovered
`games/NDS` folder on mounted storage opens automatically. Multiple or no matches
open the device list. An unavailable remembered games location offers Retry, Browse
and Back; firmware opens the browser. Neither erases the preference.

Saves and saved personal firmware stay on SD in `/media/fat/saves/NDS`.
Locations use `/media/fat/config/NDS_storage.cfg`; Recent Files share the MiSTer
list plus `NDS_recent_locations.cfg` in that config directory for drive identity.
The previous test candidate's root/last-subfolder preferences remain readable.

Devices must already be mounted. No shares or network configuration are changed.
USB UUIDs under `/dev/disk/by-uuid` let a remembered folder follow its drive if
`usb0`/`usb1` changes; without a UUID it uses the saved mount point. Network
locations also remember the mounted share source. Missing Recent Files remain
listed but cannot be loaded.

Directory and original-firmware reads run in a disposable worker, remain
cancellable and time out after 15 seconds. ROM transfers keep their existing
slow-network reader. FPGA, renderer, clock and gameplay scheduling are unchanged.

## Lid and microphone support

The standalone release provides **Lid:
Open (Close)** / **Lid: Closed (Open)** in the NDS menu, above Reset with a blank
row between them. Select that row to toggle. Lid control is available only in
the menu; previous controller lid assignments and F10 no longer toggle it.
Opening the OSD preserves the lid state so that a closed game can still be
reopened from the menu.

Hold **F11**, or the optional **Blow into Mic** controller binding, to produce
synthetic blowing noise. Release it for silence. Beta.7 uses symmetric clipped
noise held for four ADC conversions, which the NSMB Balloon Racing blow
detector accepts in a melonDS reference test; the earlier full-range noise
was rejected. The user also confirmed the revised blowing input on MiSTer. This is a button-driven input,
not speech recognition or a physical microphone. Blow into Mic follows Cycle
Video Layout in the standalone button wizard. Existing microphone and layout
bindings remain usable: the 32-word mapping format retains layout in slot 13,
reserves the former lid slot 14, and retains the microphone in slot 15.

Fresh launches, new ROMs, firmware boots and resets start with the lid open
and the mic released. Lid state is never written into display settings. The
mic is silent while the menu is open. Lost input events and disconnected
controllers release held inputs.

The FPGA supplies ARM7 EXTKEYIN lid state, the lid-open IRQ22, and touchscreen
ADC channel 6 microphone samples. HALTCNT Sleep also pauses ARM9, the LCD
raster and both CPU timers until an enabled ARM7 interrupt wakes the console.
The memory fabric remains active to finish outstanding transfers and deliver
wake input. Ordinary ARM7 Halt still leaves ARM9 running. Renderer, clock,
performance settings, and the active-ROM browser highlight are unchanged.

Run `tools/test_lid_mic_vhdl.sh` for guest SPI/interrupt checks. The authored
`tools/diagnostics/lid_mic` ROM reports lid state, sleep/wake counts and mic
sample levels on screen without game assets or save/firmware writes.
`tools/test_console_sleep.sh` checks ARM9 pause/resume with delayed memory
responses and includes the previous ARM7-only behavior as a negative control.

The rc.7 release intentionally retains the exact rc.6 host binary and VERSION.
Only the launcher release identifier and expected FPGA hash change. The
packager records HOST_VERSION separately from the package VERSION.

Private split.8.6 enables a shared game/firmware clock. `NDS_rtc.cfg` stores only
DS clock edits as an offset from MiSTer local time, with atomic durable writes.
The host requires the matching FPGA's IO 0x47 protocol, seeds once, polls at
500 ms intervals, and flushes the final edit after holding the CPUs on exit.
Explicit SIGUSR1 metadata requests include a coherent `game_clock` snapshot.
See [Game clock](../../docs/GAME_CLOCK.md) for scope and persistence behavior.
