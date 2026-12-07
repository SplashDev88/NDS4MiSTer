# SPDX-License-Identifier: GPL-3.0-only
"""Optional read-only packet mapping driver, owned by the recovery lease."""
from pathlib import Path
import hashlib
import os
import stat
import subprocess

NAME = "nds_mem_input_nc"
MODULE_SHA256 = {
    "5.15.1-MiSTer": "6bf1ab1f751d1bb365b5fd15f7cc7c19bb755b7e45a808bfeecde2f2e4250eef",
    "6.18.38-MiSTer": "4634cf157ac5f2ff43ec9f98a074ac19d8ab901150b8da680c055bfb16ace3fb",
}
KEY = "packet_input_module"


def choice(environment):
    value = environment.get("NDS4MISTER_PACKET_NC", "0")
    if value not in ("0", "1"):
        raise RuntimeError("NDS4MISTER_PACKET_NC must be 0 or 1")
    return value


class System:
    def kernel(self):
        return os.uname().release

    def loaded(self):
        return Path("/sys/module", NAME).exists()

    def boot_id(self):
        return Path("/proc/sys/kernel/random/boot_id").read_text().strip()

    def verify(self, kit):
        kernel = self.kernel()
        expected = MODULE_SHA256.get(kernel)
        if expected is None:
            raise RuntimeError("Packet NC has no included driver for " + kernel +
                               "; supported kernels: " + ", ".join(MODULE_SHA256))
        path = Path(kit) / "support/modules" / kernel / (NAME + ".ko")
        if path.is_symlink() or not path.is_file():
            raise RuntimeError("Missing packet NC driver: " + str(path))
        data = path.read_bytes()
        if hashlib.sha256(data).hexdigest() != expected:
            raise RuntimeError("Packet NC driver checksum mismatch")
        version = next((v[9:].split()[0] for v in data.split(b"\0")
                        if v.startswith(b"vermagic=") and v[9:].split()), b"")
        if version != kernel.encode():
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
    kernel = ops.kernel()
    state[KEY] = dict(name=NAME, kernel=kernel, sha256=MODULE_SHA256[kernel], boot_id=ops.boot_id(),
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
    kernel = ops.kernel()
    expected = MODULE_SHA256.get(kernel)
    # Existing 6.18 receipts predate the kernel field. Their exact hash and
    # current boot ID still identify the module this launch owns.
    if (expected is None or owner.get("name") != NAME
            or owner.get("kernel", kernel) != kernel or owner.get("sha256") != expected
            or owner.get("boot_id") != ops.boot_id()):
        raise RuntimeError("Packet NC ownership receipt does not match this boot")
    if ops.loaded():
        ops.unload()  # Never force removal of a module with a live VMA.
    if ops.loaded():
        raise RuntimeError("Packet NC driver remains loaded")
    owner.update(owned=False, phase="released")
