# SPDX-License-Identifier: GPL-3.0-only
"""Optional read-only packet mapping driver, owned by the recovery lease."""
from pathlib import Path
import hashlib
import os
import stat
import subprocess

NAME = "nds_mem_input_nc"
KERNEL = "6.18.38-MiSTer"
SHA256 = "4634cf157ac5f2ff43ec9f98a074ac19d8ab901150b8da680c055bfb16ace3fb"
KEY = "packet_input_module"


def choice(environment):
    value = environment.get("NDS4MISTER_PACKET_NC", "0")
    if value not in ("0", "1"):
        raise RuntimeError("NDS4MISTER_PACKET_NC must be 0 or 1")
    return value


class System:
    def loaded(self):
        return Path("/sys/module", NAME).exists()

    def boot_id(self):
        return Path("/proc/sys/kernel/random/boot_id").read_text().strip()

    def verify(self, kit):
        if os.uname().release != KERNEL:
            raise RuntimeError("Packet NC requires the included " + KERNEL + " driver")
        path = Path(kit) / "support/modules" / KERNEL / (NAME + ".ko")
        if path.is_symlink() or not path.is_file():
            raise RuntimeError("Missing packet NC driver: " + str(path))
        data = path.read_bytes()
        if hashlib.sha256(data).hexdigest() != SHA256:
            raise RuntimeError("Packet NC driver checksum mismatch")
        version = next((v[9:].split()[0] for v in data.split(b"\0")
                        if v.startswith(b"vermagic=") and v[9:].split()), b"")
        if version != KERNEL.encode():
            raise RuntimeError("Packet NC driver kernel mismatch")
        return path

    def load(self, path):
        subprocess.run(["insmod", str(path)], check=True, timeout=15)

    def ready(self):
        try:
            info = Path("/dev", NAME).lstat()
            return (stat.S_ISCHR(info.st_mode) and info.st_uid == 0
                    and stat.S_IMODE(info.st_mode) == 0o400)
        except FileNotFoundError:
            return False

    def unload(self):
        subprocess.run(["rmmod", NAME], check=True, timeout=15)


def preflight(kit, enabled, ops=None):
    if not enabled:
        return
    ops = ops or System()
    ops.verify(kit)
    # Do not adopt an independently loaded module with unknown provenance.
    if ops.loaded():
        raise RuntimeError("Packet NC driver is already loaded outside this launch")


def acquire(kit, state, write_lease, enabled, ops=None):
    if not enabled:
        return
    ops = ops or System()
    path = ops.verify(kit)
    if ops.loaded():
        raise RuntimeError("Packet NC driver appeared before startup")
    # Journal intent BEFORE insmod. The guard can recover a supervisor killed
    # between kernel registration and the second lease write. It first stops
    # the helper, so all of our VMAs are gone before attempting rmmod.
    state[KEY] = dict(name=NAME, sha256=SHA256, boot_id=ops.boot_id(),
                      owned=True, phase="loading")
    write_lease()
    ops.load(path)
    if not ops.loaded() or not ops.ready():
        raise RuntimeError("Packet NC driver did not create its read-only device")
    state[KEY]["phase"] = "loaded"
    write_lease()


def release(state, ops=None):
    owner = state.get(KEY)
    if not owner or not owner.get("owned"):
        return
    ops = ops or System()
    if (owner.get("name") != NAME or owner.get("sha256") != SHA256
            or owner.get("boot_id") != ops.boot_id()):
        raise RuntimeError("Packet NC ownership receipt does not match this boot")
    if ops.loaded():
        ops.unload()  # Never force removal of a module with a live VMA.
    if ops.loaded():
        raise RuntimeError("Packet NC driver remains loaded")
    owner.update(owned=False, phase="released")
