# SPDX-License-Identifier: GPL-3.0-or-later
"""Build and check the single six-file MiSTer SD card installer."""
from hashlib import sha256
from pathlib import Path
from tempfile import TemporaryDirectory
from zipfile import ZIP_DEFLATED, ZipFile, ZipInfo
from settings_disk import new_image

ROOT = Path(__file__).resolve().parents[1]
VERSION = "2.0.1"
NAME = f"NDS4MiSTer_{VERSION}.zip"
CORE = "_Console/NDS_20261228.rbf"
GAME = "games/NDS/"
BOOT_HASHES = (
    "7edf265704759aa42c7bb0ac44e69fd028a1621560bcfe3105eda854d03dc1e8",
    "78f9fd022b9ea0fa2f11d94d3772712dbc98b6ad48f3a25b269a729ed3cd6a1b",
    "da6a5793f3dba805ba6b30f822cbc63b7ea4159b1718170386c5f2650f0a8ba7",
    "31e774104c8345628fa3e34fd7de88248553333c552ec16ec00bb48e9f7e0602",
)
LICENSE_FILES = (
    "LICENSE", "vendor/FreeBIOS/drastic_bios_readme.txt", "vendor/MiSTer-LICENSE",
    "vendor/GuardianSoul/THIRD_PARTY_NOTICES.md",
    "vendor/GuardianSoul/licenses/Apache-2.0.txt",
    "vendor/GuardianSoul/licenses/MIT.txt", "vendor/NDS4MiSTer/README.md",
)
SOURCE = f"NDS4MiSTer v{VERSION} source tree, NDS_MiSTer/ and FPGA-NOTICES.txt"


def notices():
    heading = f"NDS4MiSTer v{VERSION} (FPGA)\nCorresponding source and license files\n{SOURCE}\n\n"
    return heading.encode() + b"\n\n".join((ROOT / f).read_bytes() for f in LICENSE_FILES)


def payload():
    rbf = (ROOT / "output_files/NDS.rbf").read_bytes()
    if len(rbf) < 4_000_000 or rbf != (ROOT / "output_files/GuardianDS.rbf").read_bytes():
        raise ValueError("Missing or inconsistent Quartus image")
    if f'"V,NDS4MiSTer {VERSION}"' not in (ROOT / "GuardianDS.sv").read_text():
        raise ValueError("The OSD version does not match the release")
    report = (ROOT / "verification/README.md").read_text()
    if not report.startswith(f"# NDS4MiSTer {VERSION}\n") or (
        f"The SHA-256 of the new NDS.rbf is {sha256(rbf).hexdigest()}." not in report
    ):
        raise ValueError("Verify this RBF and record its version and SHA-256 before packaging")
    files = {CORE: rbf}
    for index, expected in enumerate(BOOT_HASHES):
        name = f"boot{index}.rom"
        data = (ROOT / "build/free_boot" / name).read_bytes()
        if sha256(data).hexdigest() != expected:
            raise ValueError(f"Unexpected generated image {name}")
        files[GAME + name] = data
    settings = (ROOT / "build/fresh/boot1.vhd").read_bytes()
    if settings != new_image():
        raise ValueError("Refusing to package a used settings disk")
    files[GAME + "boot1.vhd"] = settings
    return files


def package():
    files = payload()
    # File comments retain all seven notices without adding SD card paths.
    text = notices()
    split = text.index(b"Custom NDS ARM7/ARM9 BIOS replacement")
    comments = {CORE: text[:split], GAME + "boot0.rom": text[split:]}
    if any(len(value) > 65535 for value in comments.values()):
        raise ValueError("A license comment exceeds the ZIP format limit")
    header = (f"NDS4MiSTer v{VERSION}\n{SOURCE}\n"
              "Full notices are in the file comments. Use unzip -Z -v to read them.\n").encode()
    dist = ROOT / "dist"
    dist.mkdir(exist_ok=True)
    with TemporaryDirectory(dir=dist) as tmp:
        path = Path(tmp) / NAME
        with ZipFile(path, "w") as archive:
            archive.comment = header
            for name, data in files.items():
                item = ZipInfo(name, (2026, 12, 28, 0, 0, 0))
                item.create_system = 3
                item.external_attr = 0o100644 << 16
                item.comment = comments.get(name, b"")
                archive.writestr(item, data, compress_type=ZIP_DEFLATED, compresslevel=9)
        with ZipFile(path) as archive:
            if archive.testzip() or archive.namelist() != list(files) or archive.comment != header:
                raise ValueError("Wrong ZIP contents")
            for item in archive.infolist():
                if archive.read(item) != files[item.filename] or item.comment != comments.get(item.filename, b""):
                    raise ValueError(f"Package verification failed for {item.filename}")
        line = f"{sha256(path.read_bytes()).hexdigest()}  {NAME}\n"
        sums = Path(tmp) / "SHA256SUMS"
        sums.write_text(line)
        path.replace(dist / NAME)
        sums.replace(dist / sums.name)
        print(line, end="")


if __name__ == "__main__":
    package()
