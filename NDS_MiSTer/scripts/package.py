"""Package the development build and corresponding source. Run in the project root."""
from hashlib import sha256
from pathlib import Path
from zipfile import ZIP_DEFLATED, ZipFile, ZipInfo
from xml.etree import ElementTree
import os
from settings_disk import new_image

root = Path(__file__).resolve().parents[1]
os.chdir(root)
dist = Path("dist")
dist.mkdir(exist_ok=True)
diagnostic = Path("build/GuardianDS_Test.nds")
bitstream = Path("output_files/NDS.rbf")
if bitstream.read_bytes() != Path("output_files/GuardianDS.rbf").read_bytes():
    raise SystemExit("NDS.rbf does not match the compiled image")

def digest(file):
    return sha256(file.read_bytes()).hexdigest()

if digest(diagnostic) != "d95c239e1d53ed41ffe8c77889faaca0c30166a6a9759a26a974462cedffdd0e":
    raise SystemExit("Unexpected test image. Run make diagnostic first.")
if digest(Path("build/Catch.nds")) != "b9463a1178d630cb22fcf871df22055f7c77577739df6f69f4b585115aeb0e5e":
    raise SystemExit("Unexpected controller test image. Run make controller first.")
# Only include open files that exactly match the generated kit. Keep
# private BIOS, saves, captures and user games outside both archives.
for index, expected in enumerate((
    "7edf265704759aa42c7bb0ac44e69fd028a1621560bcfe3105eda854d03dc1e8",
    "78f9fd022b9ea0fa2f11d94d3772712dbc98b6ad48f3a25b269a729ed3cd6a1b",
    "da6a5793f3dba805ba6b30f822cbc63b7ea4159b1718170386c5f2650f0a8ba7",
    "31e774104c8345628fa3e34fd7de88248553333c552ec16ec00bb48e9f7e0602",
)):
    if digest(Path(f"build/free_boot/boot{index}.rom")) != expected:
        raise SystemExit(f"Unexpected boot{index}.rom. Run make free-boot first.")
if bitstream.stat().st_size < 1_000_000:
    raise SystemExit("Incomplete build")
if f"The SHA-256 of the new NDS.rbf is {digest(bitstream)}." not in Path("verification/README.md").read_text():
    raise SystemExit("The verification notes must identify this bitstream by SHA-256")

def archive(name, files):
    path = dist/name
    with ZipFile(path, "w") as z:
        for key, file in sorted(files.items()):
            info = ZipInfo(key)
            info.create_system = 3
            info.external_attr = (0o100755 if file.suffix == ".sh" else 0o100644) << 16
            z.writestr(info, file.read_bytes(), compress_type=ZIP_DEFLATED, compresslevel=9)
    with ZipFile(path) as z:
        if z.testzip() or set(z.namelist()) != files.keys():
            raise ValueError(f"Archive verification failed for {name}")
        for key, file in files.items():
            if z.read(key) != file.read_bytes():
                raise ValueError(f"File mismatch in {key}")
    print(f"{path}   {len(files)} files   {path.stat().st_size:,} bytes")
    return path

fixed = """.gitignore GuardianDS.qpf GuardianDS.qsf GuardianDS.sdc GuardianDS.sv files.qip
vendor/NDS4MiSTer/nds_nitro_firmware.mif guardian.f bootrom.hex bootrom.mif LICENSE README.md Makefile vendor/MiSTer-LICENSE
vendor/GuardianSoul/sw/boot/bootrom.bin vendor/GuardianSoul/sw/savestate/ss.bin vendor/FreeBIOS/Makefile vendor/FreeBIOS/Makefile.bios vendor/FreeBIOS/ntr.h"""
launchers = {Path(f"launchers/NDS {name}.mgl") for name in (
    "NSMB", "Dawn of Sorrow", "Mario Kart DS", "Animal Crossing", "Phantom Hourglass", "Chinatown Wars"
)}
for launcher in launchers:
    mgl = ElementTree.parse(launcher)
    image = mgl.find("file")
    if (mgl.findtext("rbf") != "_Console/NDS" or image is None
            or image.get("type") != "f" or image.get("index") != "1"
            or Path(image.get("path", "")).parent != Path(".")
            or not image.get("path", "").endswith(".nds")):
        raise SystemExit(f"Invalid NDS launcher {launcher}")
source = {Path(name) for name in fixed.split()} | launchers
source.add(Path("rtl/nds_audio_polyphase_q15.hex"))
fixtures = set(Path("tests/audio").glob("melonds-raw-*-v1.ndstrace*.b64"))
if len(fixtures) != 5:
    raise SystemExit("Missing synthetic reference traces")
source |= fixtures
allowed = ".c .cpp .h .md .txt .tcl .qip .sdc .vhd .sv .svh .vh .v .s .ld .py .sh .summary".split()
for directory in ("scripts", "tests", "rtl", "sys", "vendor", "verification"):
    for file in Path(directory).rglob("*"):
        if file.is_file() and not file.is_symlink() and file.suffix in allowed:
            source.add(file)
if any(Path(p) not in source for p in Path("guardian.f").read_text().splitlines()):
    raise ValueError("RTL missing from source package")
src = archive("NDS_MiSTer_source.zip", {f"NDS_MiSTer/{f}":f for f in source})
prefs = Path("build/fresh/boot1.vhd")
if prefs.read_bytes() != new_image():
    raise SystemExit("Refusing to ship a used settings disk")
kit = {
    "games/NDS/boot1.vhd":prefs,
    "_Console/NDS.rbf":bitstream,
    **{f"games/NDS/boot{i}.rom":Path(f"build/free_boot/boot{i}.rom") for i in range(4)},
    "NDS-docs/vendor/FreeBIOS/drastic_bios_readme.txt":Path("vendor/FreeBIOS/drastic_bios_readme.txt"),
    "games/NDS/GuardianDS_Test.nds":diagnostic,
    "games/NDS/Catch.nds":Path("build/Catch.nds"),
    "NDS-docs/README.md":Path("README.md"),
    "NDS-docs/tests/audio/README.md":Path("tests/audio/README.md"),
    "NDS-docs/tests/audio/measure_audio_probe.py":Path("scripts/measure_audio_probe.py"),
    "NDS-docs/fast_copy.py":Path("scripts/fast_copy.py"),
    "NDS-docs/tests/controller/auto_probe.md":Path("tests/controller/auto_probe.md"),
    "NDS-docs/tests/controller/nand_probe.md":Path("tests/controller/nand_probe.md"),
    "NDS-docs/tests/profile_probe/README.md":Path("tests/profile_probe/README.md"),
    **{f"NDS-docs/{launcher}":launcher for launcher in launchers},
    "NDS-docs/LICENSE":Path("LICENSE"),
    "NDS-docs/verification/README.md":Path("verification/README.md"),
    "NDS-docs/vendor/NDS4MiSTer/README.md":Path("vendor/NDS4MiSTer/README.md"),
    "NDS-docs/vendor/MiSTer-LICENSE":Path("vendor/MiSTer-LICENSE"),
    "NDS-docs/vendor/GuardianSoul/THIRD_PARTY_NOTICES.md":Path("vendor/GuardianSoul/THIRD_PARTY_NOTICES.md"),
    **{f"NDS-docs/{f}":f for f in source if f.parent == Path("verification") or f.parent.name == "licenses"},
}
bench = archive("NDS4MiSTer_2.0.0.zip", kit)
# Keep the previous download path available for local build tooling.
legacy = dist/"NDS_experimental.zip"
legacy.write_bytes(bench.read_bytes())
update = archive("NDS4MiSTer_2.0.0_core_only.zip", {
    path: file for path, file in kit.items() if not path.startswith("games/")
})
artifacts = [src, bench, legacy, update]
for name in ("GuardianDS_512_tests.zip", "GuardianDS_CartTest.zip", "NDS_fast_tests.zip", "NDS_autosave_tests.zip"):
    if (dist/name).is_file():
        artifacts.append(dist/name)
(dist/"SHA256SUMS").write_text("".join(f"{digest(f)}  {f.name}\n" for f in sorted(artifacts)))
