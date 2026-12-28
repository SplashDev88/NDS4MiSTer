"""Restore two pinned build inputs for v2.0.1, offline, from the SD installer and bootrom.hex."""
import argparse
from hashlib import sha256
from pathlib import Path
import struct
from zipfile import ZipFile

ROOT = Path(__file__).resolve().parents[1]
SW = ROOT / "vendor/GuardianSoul/sw"
BOOT_SHA256 = "366efdbd3d8f14fde614f390d60b1dd9cd82fd4630bb5f9fc9b3bdd653c42fbb"
STATE_SHA256 = "31e774104c8345628fa3e34fd7de88248553333c552ec16ec00bb48e9f7e0602"


def prepare(installer):
    # Undo the one ARM9 instruction patch in scripts/boot.py, then remove ROM padding.
    words = (ROOT / "bootrom.hex").read_text().split()
    image = b"".join(struct.pack("<I", int(word, 16)) for word in words)
    if len(image) != 8192 or image[0x360:0x364] != bytes.fromhex("0000a0e1"):
        raise ValueError("Unexpected direct-boot ROM")
    boot = image[:0x360] + bytes.fromhex("a6fbffeb") + image[0x364:8100]
    with ZipFile(installer) as archive:
        name = "games/NDS/boot3.rom"
        if archive.namelist().count(name) != 1 or archive.getinfo(name).file_size != 16384:
            raise ValueError("Expected the complete NDS4MiSTer v2.0.1 SD installer")
        state = archive.read(name)
    files = [(SW / "boot/bootrom.bin", boot, BOOT_SHA256),
             (SW / "savestate/ss.bin", state, STATE_SHA256)]
    for path, data, expected in files:
        if sha256(data).hexdigest() != expected:
            raise ValueError(f"Wrong input for {path.name}. Check the v2.0.1 archive.")
        if path.is_symlink() or (path.exists() and path.read_bytes() != data):
            raise ValueError(f"Refusing to replace a different {path.name}")
    for path, data, _ in files:
        if not path.exists():
            with path.open("xb") as out:
                out.write(data)
        print("Verified", path.relative_to(ROOT))


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("installer", type=Path, help="Path to NDS4MiSTer_2.0.1.zip")
    prepare(parser.parse_args().installer)
