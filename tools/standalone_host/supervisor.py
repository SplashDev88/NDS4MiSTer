#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-only
"""NDS4MiSTer standalone launcher and recovery supervisor.
No system binary/init changes. Bootstrap display settings are journaled/restored.
"""
from pathlib import Path
import argparse, fcntl, hashlib, json, os, signal, subprocess, sys, time, shutil, tempfile, struct
import packet_memory
from video_target import restore_bootstrap, stage_bootstrap, startup_menu, save_target

KIT = Path(__file__).resolve().parent
LEASE = Path("/tmp/nds-standalone-lease.json")
BEAT = Path("/tmp/nds-standalone-heartbeat")
KICK = str(KIT / "Kickstart.sh")
CORE = KIT / "NDS_Standalone.rbf"
RUNTIME = Path("/tmp/nds-standalone")
EXPECTED_WC_618 = "c613e032ff795422453178d58bc89f5c282f3681ef0c5ecf303cb39807f81fe3"
EXPECTED_CLOCK = "1ff17e6b13f0fa1013ef9a7e1325f27572049b5dccf4b77da081e03181aaa46f"
EXPECTED_WC = "c3c67f88de36a853db7d4537ddce3202df6329a54b2600fa90b7104c803a7113"
NORMAL_HELPER_SHA = "91ce15eed06269380b78ba505e6f5cb19eeb99d3845ce21fb176566a390febe3"
HELPER = KIT / "support/nds_hybrid_3d_service"
SD_ROOT = Path("/media/fat")
# Documented installation paths, relative to the SD root. Only Main binaries
# belong here, never the UI children or background launcher services.
# Sources and compatibility limits: docs/LAUNCHER_COMPATIBILITY.md.
MAIN_PATHS = (
    "MiSTer",
    "MiSTer_Physical-CD",
    "MiSTer-disc",
    "MiSTer-disc-RA",
    "MiSTer_RA",
    "zaparoo/MiSTer_Zaparoo",
    "degauss/MiSTer_Degauss",
    "degauss/MiSTer_RA_Degauss",
    "ConsoleMode/MiSTer_ConsoleMode",
)
EXPECTED_HELPER = '70be587ef680b77c7b6c84a3e5caf8beed96b3dbea4d48083f26207b59bab722'
EXPECTED_CORE = "1ea29c287591b36c5b24500f5e8517adc22dd2a64d4cab32b1ad47dafe0bb371"
EXPECTED_KICKSTART = "dc09953f383ab273776a05d4ec7208bd197b77265c13c71b92f2b22e22f15919"
EXPECTED_PACKET_MEMORY = "2f077c88c208aa9756fcf03f9c4f59be65f03f7269dd25ee7e4db1ed444a01f9"
EXPECTED_SPEED_ENV = {
    "NDS4MISTER_PARALLEL_CLEAR": "0",
    "NDS4MISTER_PARALLEL_FINAL_PASS": "1",
    "NDS_GPU_AFFINE_PACKED_ROWS": "1",
    "NDS4MISTER_STANDALONE_QUERY_SHORT_IDLE": "1",
    "NDS4MISTER_GX_MATRIX_PREFIX": "auto",
    "NDS4MISTER_STANDALONE_REUSE_3D": "1",
    "NDS4MISTER_STANDALONE_FRAME_SKIP": "off",
    "NDS4MISTER_GX_QUERY_FAST_POLL": "1",
    "NDS4MISTER_PACKET_NC": "0",
    "NDS4MISTER_H3D_DIAGNOSTICS": "0",
    "NDS4MISTER_BLACK_EVENT_TRACE": "0",
    "NDS_GPU_STANDARD_PALETTE_CACHE": "1",
    "NDS4MISTER_H3D_DISABLE_WC": "0",
    "NDS4MISTER_DUAL_CORE_3D": "1",
    "NDS4MISTER_ADAPTIVE_RASTER_SPLIT": "1",
    "NDS4MISTER_RASTER_BAND_QUEUE": "1",
    "NDS4MISTER_WEIGHTED_RASTER_BANDS": "1",
    "NDS4MISTER_RASTER_X_PARTITION": "1",
    "NDS4MISTER_DIRECT_PLANE_PUBLICATION": "1",
    "NDS4MISTER_MATCHED_DISPLAY_TEST": "1",
    "NDS4MISTER_MATCHED_DISPLAY_FULL_RATE": "1",
    "NDS4MISTER_STANDALONE_PACING_PACKETS": "16",
    "NDS4MISTER_STANDALONE_QUERY_BURST": "0",
    "NDS4MISTER_STANDALONE_CAUSAL_TRACE": "1",
    "NDS4MISTER_STANDALONE_QUERY_PRIORITY": "1",
    "NDS4MISTER_STANDALONE_LOW_TIMER_SLACK": "1",
    "NDS4MISTER_STANDALONE_UPLOAD_CPU0": "1",
    "NDS4MISTER_STANDALONE_PACING_TRACE": "1",
    "NDS4MISTER_H3D_UPLOAD_SNAPSHOT": "1",
}


def renderer_environment(pid):
    return dict(
        item.decode().split("=", 1)
        for item in Path("/proc/%d/environ" % pid).read_bytes().split(b"\0")
        if item.startswith(b"NDS")
    )


def epoch(pid):
    try:
        s = Path("/proc/%d/stat" % pid).read_text().split(") ")[1].split()
        return s[19] if s[0] != "Z" else None
    except (FileNotFoundError, ProcessLookupError):
        return None


def ident(pid):
    return dict(pid=pid, epoch=epoch(pid))


def alive(p):
    return p and p["epoch"] is not None and epoch(p["pid"]) == p["epoch"]


def mains():
    # Linux truncates comm to 15 bytes; Physical-CD's name cannot fit there.
    # Match the actual executable, never argv or a broad MiSTer* prefix.
    executables = {str(SD_ROOT.resolve() / name) for name in MAIN_PATHS}
    out = []
    for p in Path("/proc").iterdir():
        try:
            if not p.name.isdigit():
                continue
            process = ident(int(p.name))
            executable = os.readlink(p / "exe")
            # Count an unlinked frontend as an owner too. Validation below
            # refuses takeover when that executable can no longer be restored.
            target = executable[:-10] if executable.endswith(" (deleted)") else executable
            if target in executables and alive(process):
                process["exe"] = executable
                out.append(process)
        except (FileNotFoundError, ProcessLookupError, NotADirectoryError):
            pass
    return out


def main_executable(value):
    """Validate a supported, installed frontend before executing it."""
    executable = Path(value)
    if (executable not in {SD_ROOT.resolve() / name for name in MAIN_PATHS}
            or executable.resolve(strict=True) != executable
            or not executable.is_file() or not os.access(executable, os.X_OK)):
        raise RuntimeError("Unsupported or unavailable MiSTer executable: " + str(executable))
    return executable


def require_main():
    processes = mains()
    prerequisite(len(processes) == 1,
                 "Expected one supported MiSTer Main process; found %d" % len(processes))
    process = processes[0]
    try:
        executable = main_executable(process["exe"])
        # A replacement installed over the running binary is not that process.
        same = executable.samefile(Path("/proc/%d/exe" % process["pid"]))
    except (OSError, RuntimeError, ValueError) as error:
        prerequisite(False, "Cannot restore the running MiSTer frontend: " + str(error))
    prerequisite(same and alive(process), "MiSTer frontend changed during validation; retry launch")
    return process


def kill(p):
    if not alive(p):
        return
    os.kill(p["pid"], signal.SIGCONT)
    os.kill(p["pid"], signal.SIGTERM)
    for _ in range(40):
        if not alive(p):
            return
        time.sleep(0.05)
    if alive(p):
        os.kill(p["pid"], signal.SIGKILL)
    for _ in range(20):
        if not alive(p):
            return
        time.sleep(0.05)
    raise RuntimeError("process did not exit")


def cmd(s, timeout=15):
    deadline = time.monotonic() + timeout
    while True:
        try:
            fd = os.open("/dev/MiSTer_cmd", os.O_WRONLY | os.O_NONBLOCK)
            break
        except OSError:
            if time.monotonic() > deadline:
                raise
            time.sleep(0.1)
    try:
        os.write(fd, (s + "\n").encode())
    finally:
        os.close(fd)


def core_name():
    try:
        return Path("/tmp/CORENAME").read_text().strip()
    except FileNotFoundError:
        return ""


def wait_for(test, timeout=45):
    end = time.monotonic() + timeout
    while not test():
        if time.monotonic() > end:
            raise RuntimeError("condition timed out")
        time.sleep(0.1)


def selected_core(path):
    """Validate a picker result again before passing it to Main's command FIFO."""
    try:
        if not path or any(c in path for c in "\0\r\n") or len(path.encode()) >= 1000:
            return None
        target = Path(path).resolve(strict=True)
        target.relative_to(SD_ROOT.resolve())
        if target.suffix.lower() not in (".rbf", ".mra", ".mgl"):
            return None
        return target if target.is_file() and target.stat().st_size else None
    except (OSError, ValueError):
        return None


def collect_core_request(returncode):
    request = KIT / "core-request.txt"
    try:
        return selected_core(request.read_text()) if returncode == 0 else None
    except (OSError, UnicodeError):
        return None
    finally:
        request.unlink(missing_ok=True)


def recover(state):
    # Never restart Main until our SPI owner is gone. Do not kill unrelated epochs.
    kill(state.get("host"))
    # The host can be spawned before its identity is journaled. It has a parent
    # death signal, and this lock proves its SPI owner is gone even in that gap.
    with open("/tmp/nds-standalone-host.lock", "a+") as ownership:
        deadline = time.monotonic() + 25
        while True:
            try:
                fcntl.flock(ownership, fcntl.LOCK_EX | fcntl.LOCK_NB)
                break
            except BlockingIOError:
                if time.monotonic() > deadline:
                    raise RuntimeError("SPI host remains alive; refusing a second owner")
                time.sleep(0.05)
        subprocess.run(
            ["sh", KICK, "stop"],
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            timeout=15,
        )
        packet_memory.release(state)
        control = Path(state.get("graphics_control", ""))
        if control.parent == RUNTIME and control.name.startswith("nds-graphics-"):
            control.unlink(missing_ok=True)
        control = Path(state.get("fps_control", ""))
        if control.parent == RUNTIME and control.name.startswith("nds-fps-"):
            control.unlink(missing_ok=True)
        restore_bootstrap(KIT, SD_ROOT)
        started_main = not mains()
        if started_main:
            # Old leases predate executable recording and used stock Main.
            executable = main_executable(state.get("original_main", {}).get(
                "exe", str(SD_ROOT.resolve() / "MiSTer")))
            with open(RUNTIME / "recovery-main.log", "wb", buffering=0) as log:
                subprocess.Popen(
                    [str(executable), str(CORE) if core_name() == "NDS" else "menu.rbf"],
                    cwd=str(SD_ROOT),
                    stdin=subprocess.DEVNULL,
                    stdout=log,
                    stderr=log,
                    start_new_session=True,
                )
        # Main's argv names the already-loaded FPGA; it does not program it.
        # A command FIFO with a live reader proves Main reached its event loop.
        wait_for(lambda: len(mains()) == 1, 15)
        previous_main = mains()[0]
        # Main forks route this alias to their own menu core. An absolute
        # stock-menu path bypasses that routing in Zaparoo and Degauss.
        cmd("load_core menu.rbf", 30)
        # Loading an RBF replaces Main. Require the previous epoch to exit so
        # an old CORENAME=MENU file cannot satisfy recovery prematurely.
        wait_for(lambda: not alive(previous_main) and core_name() == "MENU"
                 and len(mains()) == 1, 45)
        print("Normal MiSTer menu restored", flush=True)
        target = selected_core(state.get("selected_core")) if state.get("done") and state.get("host_returncode") == 0 else None
        if target and target.suffix.lower() == ".rbf" and target.stem.upper().startswith("NDS") and sha(target) != EXPECTED_CORE:
            state["selected_core_rejected"] = str(target)
            state["selected_core_message"] = (
                "This NDS core requires its matching helper. Normal MiSTer has been restored. "
                "Run that release's NDS_Kickstart, then select its core."
            )
            print("NDS4MiSTer: " + state["selected_core_message"], flush=True)
            target = None
        if target and target != SD_ROOT / "menu.rbf":
            # Only our exact FPGA may run with this package's renderer.
            # Other cores use Main alone; do not leave an NDS helper waiting.
            if target.suffix.lower() == ".rbf" and target.stem.upper().startswith("NDS"):
                assert sha(HELPER) == EXPECTED_HELPER and sha(Path(KICK)) == EXPECTED_KICKSTART
                env = {k: v for k, v in os.environ.items() if not k.startswith(("NDS", "H3D_"))}
                subprocess.run(["sh", KICK, "start"], check=True, env=env,
                               stdout=subprocess.DEVNULL, timeout=15)
            previous_main = mains()[0]
            cmd("load_core " + str(target), 30)
            wait_for(lambda: not alive(previous_main) and len(mains()) == 1, 45)
            print("Selected core loaded by normal MiSTer: " + str(target), flush=True)
        (RUNTIME / "recovery.json").write_text(
            json.dumps(
                dict(
                    at=time.time(),
                    core=core_name(),
                    reason=state.get("reason", "normal exit"),
                    original_main=state.get("original_main"),
                    selected_core=str(target) if target else None,
                    packet_input_module=state.get(packet_memory.KEY),
                    rejected_core=state.get("selected_core_rejected"),
                    message=state.get("selected_core_message"),
                )
            )
        )


def guard():
    # The guard owns cleanup; no competing recovery in the supervisor.
    state = json.loads(LEASE.read_text())
    Path("/tmp/nds-standalone-guard-ready").write_text(str(os.getpid()))
    host_exit_seen = None
    while True:
        try:
            state = json.loads(LEASE.read_text())
        except (FileNotFoundError, json.JSONDecodeError):
            pass
        if state.get("done"):
            state["reason"] = "host exited"
            break
        if not alive(state.get("supervisor")):
            state["reason"] = "supervisor disappeared"
            break
        if state.get("phase") == "running":
            if not alive(state.get("host")):
                # host.wait() and the supervisor's final journal can lag this
                # observer. Let it record the clean exit / selected core first.
                if host_exit_seen is None:
                    host_exit_seen = time.monotonic()
                if time.monotonic() - host_exit_seen < 2:
                    time.sleep(0.05)
                    continue
                state["reason"] = "host disappeared"
                break
            if not alive(state.get("helper")):
                state["reason"] = "renderer disappeared"
                break
            try:
                age = time.monotonic() - int(BEAT.read_text()) / 1000
            except (FileNotFoundError, ValueError):
                age = time.monotonic() - state["host_started"]
            if age > 20:
                state["reason"] = "host heartbeat expired"
                break
        elif time.monotonic() - state["started"] > 180:
            state["reason"] = "bootstrap timeout"
            break
        time.sleep(0.5)
    # Lock out a still-live supervisor before cleanup to avoid late startup.
    if state.get("reason") != "host exited" and alive(state.get("supervisor")):
        kill(state["supervisor"])
    try:
        recover(state)
    except Exception as e:
        (RUNTIME / "recovery-failed.txt").write_text(str(e))
        raise
    finally:
        Path("/tmp/nds-standalone-guard-ready").unlink(missing_ok=True)


def sha(p):
    return hashlib.sha256(p.read_bytes()).hexdigest()



def prerequisite(condition, message):
    if not condition:
        raise RuntimeError(message + "; normal MiSTer was not changed")


def validate_previous_renderer():
    """Read-only check; never stop an unrecognized renderer."""
    pidfile = Path("/tmp/nds-hybrid-3d-service.pid")
    if not pidfile.exists():
        return
    try:
        pid = int(pidfile.read_text())
    except (ValueError, OSError):
        raise RuntimeError("Invalid existing renderer PID file; reboot before launching NDS4MiSTer")
    process = Path("/proc/%d/exe" % pid)
    if not process.exists():
        return
    normal = SD_ROOT / "Scripts/NDS_Support/nds_hybrid_3d_service"
    actual = process.resolve()
    if actual == normal:
        prerequisite(sha(process) == NORMAL_HELPER_SHA,
                     "Unrecognized normal NDS helper; reboot before starting NDS4MiSTer")
        prerequisite((SD_ROOT / "Scripts/NDS_Kickstart.sh").is_file(),
                     "Existing NDS helper has no matching stop script; reboot first")
    else:
        prerequisite(actual == HELPER and sha(process) == EXPECTED_HELPER,
                     "Another NDS test helper is running; exit it or reboot first")


def validate_settings():
    """Preserve the complete selected 128-bit config; reject malformed input."""
    for path in (KIT / "NDS_v1.CFG", SD_ROOT / "config/NDS_v1.CFG"):
        if path.exists():
            prerequisite(path.is_file() and len(path.read_bytes()) == 16,
                         "Invalid 16-byte NDS settings file: " + str(path))
            return path
    return None


def initialize_settings():
    """Create defaults exclusively on first install, never replace user config."""
    if validate_settings() is not None:
        return
    path = KIT / "NDS_v1.CFG"
    # Digital Top/Bottom, independent native analog Main, both engines On.
    # The host also upgrades legacy CRT-Off settings after capability discovery.
    # Rotation/FPS Off. No per-controller input maps.
    payload = bytes((0x20, 0x44)) + bytes(14)
    try:
        fd = os.open(str(path), os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o644)
    except FileExistsError:
        validate_settings()
        return
    try:
        # A normal config may have appeared while obtaining the exclusive file.
        # It takes priority over newly generated defaults on this first run.
        if (SD_ROOT / "config/NDS_v1.CFG").exists():
            os.close(fd); fd = None
            path.unlink()
            validate_settings()
            return
        offset = 0
        while offset < len(payload):
            written = os.write(fd, payload[offset:])
            if written <= 0:
                raise OSError("Could not write first-run NDS settings")
            offset += written
        os.fsync(fd)
        os.close(fd); fd = None
        directory = os.open(str(KIT), os.O_RDONLY | os.O_DIRECTORY)
        try:
            os.fsync(directory)
        finally:
            os.close(directory)
    except BaseException:
        if fd is not None:
            os.close(fd)
        # Only this call could create this file because O_EXCL succeeded.
        path.unlink(missing_ok=True)
        raise


def wc_module():
    if os.uname().release == "6.18.38-MiSTer":
        return KIT / "support/modules/6.18.38-MiSTer/nds_mem_wc.ko", EXPECTED_WC_618
    return KIT / "support/nds_mem_wc.ko", EXPECTED_WC


def preflight():
    """Check public dependencies and package before core loads or process changes."""
    prerequisite(sys.version_info >= (3, 8), "Python 3.8 or newer is required")
    prerequisite(os.geteuid() == 0, "Launch this script as the MiSTer root user")
    for program in ("sh", "sha256sum", "taskset", "start-stop-daemon", "pidof", "insmod", "rmmod"):
        prerequisite(shutil.which(program) is not None, "Missing system command: " + program)
    for path in (SD_ROOT / "menu.rbf", Path("/dev/mem"), Path("/dev/MiSTer_cmd")):
        prerequisite(path.exists(), "Missing MiSTer system file: " + str(path))
    for path, expected in ((CORE, EXPECTED_CORE), (HELPER, EXPECTED_HELPER),
                           (Path(KICK), EXPECTED_KICKSTART),
                           (KIT / "clock_control.py", EXPECTED_CLOCK),
                           (KIT / "packet_memory.py", EXPECTED_PACKET_MEMORY), wc_module()):
        prerequisite(path.is_file() and sha(path) == expected,
                     "Package checksum mismatch or missing file: " + path.name)
    manifest = json.loads((KIT / "manifest.json").read_text())
    host = KIT / "nds_standalone_host"
    prerequisite(host.is_file() and sha(host) == manifest["host_sha256"],
                 "Standalone menu checksum mismatch")
    prerequisite(os.access(host, os.X_OK) and os.access(HELPER, os.X_OK),
                 "Standalone executables are not executable")
    # Pin the kernel family to the included module. A previously loaded module
    # can disappear when the outgoing renderer stops; do not rely on its node.
    vermagic = next((x[len(b"vermagic="):] for x in
                     wc_module()[0].read_bytes().split(b"\0")
                     if x.startswith(b"vermagic=")), b"").decode("ascii", "replace")
    prerequisite(vermagic.split() and vermagic.split()[0] == os.uname().release,
                 "The included write-combining module does not match this kernel")
    packet_memory.preflight(KIT, packet_memory.choice(os.environ) == "1")
    require_main()
    prerequisite(not Path("/tmp/nds-standalone-guard-ready").exists(),
                 "A standalone session or recovery is already active")
    validate_previous_renderer()
    validate_settings()
    # Driver registration is needed before sysfs exists on 6.18. It does not
    # enable boost or change clock policy; do it after package/ownership checks.
    subprocess.run([sys.executable, str(KIT / "clock_control.py"), "probe"],
                   check=True, timeout=15)
    # The shell preflight validates both support manifests without loading the
    # module, changing clocks, touching Wi-Fi or starting/stopping any process.
    subprocess.run(["sh", KICK, "preflight"], check=True, timeout=15,
                   stdout=subprocess.DEVNULL)


def stop_previous_renderer():
    pidfile = Path("/tmp/nds-hybrid-3d-service.pid")
    if pidfile.exists():
        pid = int(pidfile.read_text())
        process = Path("/proc/%d/exe" % pid)
        if process.exists():
            actual = process.resolve()
            normal = Path("/media/fat/Scripts/NDS_Support/nds_hybrid_3d_service")
            if actual == normal:
                assert sha(process) == NORMAL_HELPER_SHA
                subprocess.run(["sh", "/media/fat/Scripts/NDS_Kickstart.sh", "stop"], check=True, timeout=20)
            else:
                assert actual == HELPER and sha(process) == EXPECTED_HELPER, "Unknown renderer; refusing to replace it"
    subprocess.run(["sh", KICK, "stop"], check=True, stdout=subprocess.DEVNULL, timeout=15)


def create_graphics_control():
    return create_control("nds-graphics-", struct.pack("<I", 0x41410000))


def create_control(prefix, initial):
    fd, name = tempfile.mkstemp(prefix=prefix, dir=RUNTIME)
    try:
        if os.write(fd, initial) != len(initial):
            raise OSError("Incomplete shared control file")
    except BaseException:
        Path(name).unlink(missing_ok=True)
        raise
    finally:
        os.close(fd)
    return name


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--rom")
    ap.add_argument("--seconds", type=int, default=0)
    ap.add_argument("--guard", action="store_true")
    ap.add_argument("--advanced", action="store_true", help="Open startup Advanced Options")
    ap.add_argument("--direct-video-target", choices=("crt", "retrotink"),
                    help="Save the same preference used by the core's DV Target row")
    a = ap.parse_args()
    if a.guard:
        return guard()
    lock = open("/tmp/nds-standalone-supervisor.lock", "w")
    fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
    preflight()
    restore_bootstrap(KIT, SD_ROOT)
    from install_layout import migrate_legacy_settings
    migrate_legacy_settings(KIT, SD_ROOT)
    initialize_settings()
    if a.direct_video_target:
        save_target(KIT, a.direct_video_target)
    startup_menu(KIT, force=a.advanced)
    RUNTIME.mkdir(mode=0o700, exist_ok=True)
    os.sched_setaffinity(0, {0, 1})
    assert (
        sha(CORE) == EXPECTED_CORE and sha(HELPER) == EXPECTED_HELPER
    ), "Standalone core/helper mismatch; nothing changed"
    assert sha(Path(KICK)) == EXPECTED_KICKSTART, "Standalone Kickstart mismatch; nothing changed"
    assert (
        sha(KIT / "nds_standalone_host")
        == json.loads((KIT / "manifest.json").read_text())["host_sha256"]
    ), "Host mismatch"
    original_main = require_main()
    assert not Path(
        "/tmp/nds-standalone-guard-ready"
    ).exists(), "Recovery guard already active"
    if a.rom:
        assert Path(a.rom).is_file() and Path(a.rom).suffix.lower() == ".nds"
    state = dict(
        supervisor=ident(os.getpid()),
        started=time.monotonic(),
        phase="bootstrap",
        original_main=original_main,
        config=Path("/media/fat/config/NDS_v1.CFG").read_bytes().hex() if Path("/media/fat/config/NDS_v1.CFG").exists() else None,
    )

    def request_stop(_sig, _frame):
        raise KeyboardInterrupt("Standalone stop requested")

    signal.signal(signal.SIGTERM, request_stop)
    signal.signal(signal.SIGINT, request_stop)

    def write():
        tmp = LEASE.with_suffix(".new")
        tmp.write_text(json.dumps(state))
        os.replace(tmp, LEASE)

    write()
    def stage(name):
        state["stage"] = name
        write()
        print("Bootstrap: " + name, flush=True)

    stage("guard starting")
    BEAT.unlink(missing_ok=True)
    (KIT / "core-request.txt").unlink(missing_ok=True)
    (RUNTIME / "recovery-failed.txt").unlink(missing_ok=True)
    g_log = open(RUNTIME / "guard.log", "wb", buffering=0)
    g = subprocess.Popen(
        [sys.executable, __file__, "--guard"],
        stdin=subprocess.DEVNULL,
        stdout=g_log,
        stderr=g_log,
        start_new_session=True,
    )
    wait_for(lambda: Path("/tmp/nds-standalone-guard-ready").exists(), 10)
    try:
        stage("enter normal menu")
        if core_name() != "MENU":
            cmd("load_core menu.rbf")
            wait_for(lambda: core_name() == "MENU")
        stage("stop previous helper")
        stop_previous_renderer()
        # Use the exact release defaults; do not inherit an old experiment's
        # renderer flags or the launcher's offline lifecycle-test overrides.
        env = {k: v for k, v in os.environ.items()
               if not k.startswith(("NDS", "H3D_"))}
        texture_choice = os.environ.get("NDS4MISTER_TEXTURE_HISTORY", "1")
        assert texture_choice in ("0", "1"), "Invalid texture-history choice"
        env["NDS4MISTER_TEXTURE_HISTORY"] = texture_choice
        fpga3d_choice = os.environ.get("NDS4MISTER_FPGA3D", "1")
        assert fpga3d_choice in ("0", "1"), "Invalid FPGA3D choice"
        env["NDS4MISTER_FPGA3D"] = fpga3d_choice
        # The helper additionally requires the exact qualified MKDS USA identity.
        b_batch_choice = os.environ.get("NDS4MISTER_MKDS_B_BATCH", "1")
        assert b_batch_choice in ("0", "1"), "Invalid MKDS lower-screen batching choice"
        env["NDS4MISTER_MKDS_B_BATCH"] = b_batch_choice
        shadow_choice = os.environ.get("NDS4MISTER_MKDS_DROP_SHADOWS", "0")
        assert shadow_choice in ("0", "1"), "Invalid MKDS shadow choice"
        env["NDS4MISTER_MKDS_DROP_SHADOWS"] = shadow_choice
        b_regions_choice = os.environ.get("NDS4MISTER_MKDS_B_BATCH_REGIONS", "0")
        assert b_regions_choice in ("0", "1"), "Invalid MKDS regional batching choice"
        env["NDS4MISTER_MKDS_B_BATCH_REGIONS"] = b_regions_choice
        for option in ("NDS4MISTER_PACKET_NC", "NDS4MISTER_SOLID_SPANS",
                       "NDS4MISTER_POSITIONAL_DAMAGE_PROBE",
                       "NDS4MISTER_APPROX_FACTORS",
                       "NDS4MISTER_NEUTRAL_WHITE", "NDS4MISTER_OPAQUE3D_SEED", "NDS4MISTER_ZERO_BRIGHTNESS",
                       "NDS4MISTER_FPGA3D_HASH_TEXTURES",
                       "NDS4MISTER_FPGA3D_SEGMENTED",
                       "NDS4MISTER_FPGA3D_COMPACT",
                       "NDS4MISTER_FPGA3D_PROFILE",
                       "NDS4MISTER_FPGA3D_ALL_SUPPORTED",
                       "NDS4MISTER_FPGA3D_FAST_COMMANDS",
                       "NDS4MISTER_FPGA3D_PREPARED_TEXTURES",
                       "NDS4MISTER_FPGA3D_PACKED_TEXTURES",
                       "NDS4MISTER_FPGA3D_TEXTURE_RESIDENCY"):
            # Prepared reuse stays opt-in after a combined-mode Dawn startup failure.
            default = "auto" if option in ("NDS4MISTER_SOLID_SPANS", "NDS4MISTER_APPROX_FACTORS", "NDS4MISTER_NEUTRAL_WHITE", "NDS4MISTER_OPAQUE3D_SEED", "NDS4MISTER_ZERO_BRIGHTNESS") else ("1" if option == "NDS4MISTER_FPGA3D_PACKED_TEXTURES" else "0")
            choice = os.environ.get(option, default)
            assert choice in (("0", "1", "auto") if option in ("NDS4MISTER_SOLID_SPANS", "NDS4MISTER_APPROX_FACTORS", "NDS4MISTER_NEUTRAL_WHITE", "NDS4MISTER_OPAQUE3D_SEED", "NDS4MISTER_ZERO_BRIGHTNESS") else ("0", "1")), "Invalid " + option
            env[option] = choice
        if os.environ.get("NDS4MISTER_RENDER_CACHE_STATS") == "1":
            env["NDS4MISTER_RENDER_CACHE_STATS"] = "1"
        control_name = create_graphics_control()
        state["graphics_control"] = control_name
        env["NDS4MISTER_GRAPHICS_CONTROL"] = control_name
        # Six uint32_t words in fps::Shared, private to this launch.
        state["fps_control"] = create_control("nds-fps-", bytes(24))
        env["NDS4MISTER_FPS_CONTROL"] = state["fps_control"]
        write()
        stage("start verified helper")
        packet_memory.acquire(KIT, state, write, env["NDS4MISTER_PACKET_NC"] == "1")
        subprocess.run(
            ["sh", KICK, "start"],
            check=True,
            env=env,
            stdout=subprocess.DEVNULL,
            timeout=15,
        )
        release_pid = int(Path("/tmp/nds-hybrid-3d-service.pid").read_text())
        actual_env = renderer_environment(release_pid)
        for key, value in EXPECTED_SPEED_ENV.items():
            if key == "NDS4MISTER_PACKET_NC": value = env[key]
            assert actual_env.get(key) == value, (key, actual_env.get(key))
        assert actual_env.get("NDS4MISTER_TIMING_PROFILE", "0") == "0", "Timing profile must be off"
        assert Path("/dev/nds_mem_wc").exists(), "Expected write-combining device"
        for cpu in (0, 1):
            frequency=Path("/sys/devices/system/cpu/cpu%d/cpufreq/scaling_max_freq" % cpu)
            assert frequency.read_text().strip()=="1000000", "Expected 1 GHz"
        state["wc_mapping_present"] = "/dev/nds_mem_wc" in Path("/proc/%d/maps" % release_pid).read_text()
        assert state["wc_mapping_present"], "Renderer did not establish a write-combining mapping"
        assert actual_env.get("NDS4MISTER_TEXTURE_HISTORY") == texture_choice
        assert actual_env.get("NDS4MISTER_FPGA3D") == fpga3d_choice
        state["renderer_environment"] = actual_env
        state["release"] = json.loads((KIT / "manifest.json").read_text())["version"]
        write()
        stage("load standalone core")
        stage_bootstrap(KIT, SD_ROOT, validate_settings().read_bytes())
        state["bootstrap_video"] = "single-screen-240p"
        write()
        previous = mains()[0]
        cmd("load_core " + str(CORE))
        wait_for(lambda: core_name() == "NDS" and not alive(previous))
        time.sleep(3)
        stage("normal NDS core loaded, inspecting renderer")
        hp = int(Path("/tmp/nds-hybrid-3d-service.pid").read_text())
        assert sha(Path("/proc/%d/exe" % hp)) == EXPECTED_HELPER
        # Record the shared header before takeover to separate reload failures
        # from frontend failures. This is not proof of visible gameplay.
        import mmap
        with open("/dev/mem", "rb", buffering=0) as memory:
            with mmap.mmap(memory.fileno(), 4096, flags=mmap.MAP_SHARED,
                           prot=mmap.PROT_READ, offset=0x3fc00000) as page:
                state["before_takeover_header"] = list(struct.unpack("<32I",page[:128]))
        write()
        owned = mains()
        assert len(owned) == 1
        state["owned_main"] = owned[0]
        main_pid = owned[0]["pid"]
        state["main_scheduling"] = dict(affinity=sorted(os.sched_getaffinity(main_pid)),
                                        nice=os.getpriority(os.PRIO_PROCESS, main_pid),
                                        policy=os.sched_getscheduler(main_pid))
        state["cpu_frequency"] = {str(cpu): {name: Path(
            "/sys/devices/system/cpu/cpu%d/cpufreq/%s" % (cpu,name)).read_text().strip()
            for name in ("scaling_governor","scaling_min_freq","scaling_max_freq","scaling_cur_freq")}
            for cpu in (0,1)}
        state["renderer_threads"] = {p.name: dict(affinity=sorted(os.sched_getaffinity(int(p.name))),
            nice=os.getpriority(os.PRIO_PROCESS,int(p.name)),policy=os.sched_getscheduler(int(p.name)))
            for p in Path("/proc/%d/task" % hp).iterdir()}
        state["helper"] = ident(hp)
        write()
        # Preserve the transmitter bus selected by Main without probing other
        # I2C devices after takeover. Stock Main opens its HDMI submaps here.
        i2c_buses = set()
        for descriptor in Path("/proc/%d/fd" % main_pid).iterdir():
            try:
                device = os.readlink(descriptor)
                if device.startswith("/dev/i2c-") and device[9:].isdigit():
                    i2c_buses.add(device[9:])
            except OSError:
                pass
        host_env = os.environ.copy()
        host_env["NDS4MISTER_GRAPHICS_CONTROL"] = control_name
        host_env["NDS4MISTER_FPS_CONTROL"] = state["fps_control"]
        host_env.pop("NDS_VIDEO_I2C_BUS", None)
        if len(i2c_buses) == 1:
            host_env["NDS_VIDEO_I2C_BUS"] = next(iter(i2c_buses))
        state["video_i2c_bus"] = host_env.get("NDS_VIDEO_I2C_BUS")
        stage("stop normal Main")
        kill(owned[0])
        assert not mains()
        restore_bootstrap(KIT, SD_ROOT)
        state["bootstrap_settings_restored"] = True
        write()
        hlog = open(RUNTIME / "host.log", "wb", buffering=0)
        host = subprocess.Popen(
            [
                str(KIT / "nds_standalone_host"),
                str(KIT),
                "/media/fat/games/NDS",
                a.rom or "-",
                str(a.seconds),
                str(os.getpid()),
            ],
            env=host_env,
            stdin=subprocess.DEVNULL,
            stdout=hlog,
            stderr=hlog,
            start_new_session=True,
        )
        # Keep the normal frontend's measured placement and priority. Letting
        # this small polling loop migrate across both renderer CPUs worsened
        # frame cadence despite reducing its total CPU consumption.
        os.sched_setaffinity(host.pid, set(state["main_scheduling"]["affinity"]))
        os.setpriority(os.PRIO_PROCESS, host.pid, state["main_scheduling"]["nice"])
        state["host_scheduling"] = dict(affinity=sorted(os.sched_getaffinity(host.pid)),
                                        nice=os.getpriority(os.PRIO_PROCESS, host.pid),
                                        policy=os.sched_getscheduler(host.pid))
        state.update(
            host=ident(host.pid), host_started=time.monotonic(), phase="running"
        )
        write()
        print("Standalone host started", host.pid, flush=True)
        rc = host.wait()
        state["host_returncode"] = rc
        target = collect_core_request(rc)
        if target:
            state["selected_core"] = str(target)
        print("Host returned", rc, flush=True)
    finally:
        state["done"] = True
        write()
        g.wait(timeout=90)
        if state.get("graphics_control"):
            Path(state["graphics_control"]).unlink(missing_ok=True)
        if state.get("fps_control"):
            Path(state["fps_control"]).unlink(missing_ok=True)
        if (RUNTIME / "recovery-failed.txt").exists():
            raise RuntimeError((RUNTIME / "recovery-failed.txt").read_text())


if __name__ == "__main__":
    try:
        main()
    except (Exception, KeyboardInterrupt) as error:
        print("NDS4MiSTer: " + str(error), file=sys.stderr, flush=True)
        sys.exit(1)
