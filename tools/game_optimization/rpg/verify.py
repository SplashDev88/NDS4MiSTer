"""Reassemble guest instructions and verify their installed runtime profiles."""
import argparse
import json
from pathlib import Path
import re
import subprocess
import tempfile

from golden_sun import LAYOUTS, build_edits

ROOT = Path(__file__).resolve().parent
CATALOG = ROOT.parents[1] / "standalone_host/fmv/guest_catalog.json"


# Offsets from the US build for the joint routine and its SDK calls.
FFIII_OFFSETS = {"AFFE": (0, 0), "AFFP": (0x9D0, 0x958), "AFFJ": (-0x338, -0x224)}
FFIII_MOVIE_WAIT = {"AFFE": 0x0206E828, "AFFP": 0x0206F2EC, "AFFJ": 0x0206E5F8}
FFIII_MOVIE_HEADROOM = {"AFFE": 0x0206E964, "AFFP": 0x0206F428, "AFFJ": 0x0206E734}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--prefix", default="arm-linux-gnueabihf-",
                        help="GNU binutils executable prefix")
    args = parser.parse_args()
    entries = json.loads(CATALOG.read_text())["entries"]
    movies = json.loads(CATALOG.with_name("profiles.json").read_text())["profiles"]

    with tempfile.TemporaryDirectory() as directory:
        work = Path(directory)
        def tool(name, *arguments):
            return subprocess.check_output([args.prefix + name, *map(str, arguments)])

        def assemble(name, *link_options):
            obj, elf = work / (name + ".o"), work / name
            tool("as", "-march=armv5te", ROOT / (name + ".S"), "-o", obj)
            tool("ld", *link_options, "-T", ROOT / (name + ".ld"), obj, "-o", elf)
            return elf

        for code, (joint_delta, sdk_delta) in FFIII_OFFSETS.items():
            elf = assemble("ff_skin", "--defsym", f"joint_delta={joint_delta}",
                           "--defsym", f"sdk_delta={sdk_delta}")
            # FFIII's complete movie profile includes the gameplay edits in
            # the same guarded, hash-qualified virtual image.
            ff, = [p for p in movies if p["key"] == code + "0"]
            assert not any(e["manifest"]["game_code"] == code for e in entries)
            patches = [dict(id=p["id"], addr=hex(p["pc"]),
                            expect=p["before"], replace=p["after"])
                       for p in ff["code_patches"]
                       if p["id"].startswith("joint-") or p["id"].startswith("movie-audio-")]
            assert {p["id"] for p in patches} == {
                "joint-mix", "joint-request", "joint-weight", "joint-finish", "joint-final",
                "movie-audio-buffer-wait", "movie-audio-headroom"}
            section_headers = tool("objdump", "-h", elf).decode()
            for patch in patches:
                if patch["id"] == "movie-audio-buffer-wait":
                    assert int(patch["addr"], 0) == FFIII_MOVIE_WAIT[code]
                    assert patch["expect"] == "fbffff0a" and patch["replace"] == "f4ffff0a"
                    continue
                if patch["id"] == "movie-audio-headroom":
                    # Retain six frames of queued audio before taking the
                    # existing video-decode path. Heavy frames can exhaust the
                    # original three-frame reserve on the current FPGA build.
                    assert int(patch["addr"], 0) == FFIII_MOVIE_HEADROOM[code]
                    assert patch["expect"] == "0300a0e3" and patch["replace"] == "0600a0e3"
                    continue
                section = "." + patch["id"].removeprefix("joint-")
                row = re.search(r"^\s*\d+\s+" + re.escape(section) +
                                r"\s+\w+\s+(\w+)\s+", section_headers, re.MULTILINE)
                assert row and int(row[1], 16) == int(patch["addr"], 0)
                binary = work / "fragment"
                tool("objcopy", "-j", section, "-O", "binary", elf, binary)
                assert binary.read_bytes() == bytes.fromhex(patch["replace"])

        ffiv, = [entry["manifest"] for entry in entries
                 if entry["manifest"]["game_code"] == "YF4E" and entry["manifest"]["revision"] == 0]
        recipe, = ffiv["patches"]
        assert recipe["id"] == "ffiv-battle-joints"
        elf = assemble("ff_skin", "--defsym", "joint_delta=-0x4b674",
                       "--defsym", "copy_direction=0x02009340",
                       "--defsym", "geometry_mult3=0x02003d6c")
        headers = tool("objdump", "-h", elf).decode()
        joint_edits = [edit for edit in recipe["edits"] if edit["id"] != "joint-name-selection"]
        names, = [edit for edit in recipe["edits"] if edit["id"] == "joint-name-selection"]
        assert len(joint_edits) == 5 and names["offset"] == 0x43130
        names_obj = work / "ffiv_joint_names.o"
        names_bin = work / "ffiv_joint_names.bin"
        tool("as", "-march=armv5te", ROOT / "ffiv_joint_names.S", "-o", names_obj)
        tool("objcopy", "-j", ".text", "-O", "binary", names_obj, names_bin)
        assert names_bin.read_bytes() == bytes.fromhex(names["after"])
        for edit in joint_edits:
            section = "." + edit["id"].removeprefix("joint-")
            row = re.search(r"^\s*\d+\s+" + re.escape(section) + r"\s+\w+\s+(\w+)\s+",
                            headers, re.MULTILINE)
            assert row and int(row[1], 16) == 0x02000000 + edit["offset"]
            binary = work / "fragment"
            tool("objcopy", "-j", section, "-O", "binary", elf, binary)
            assert binary.read_bytes() == bytes.fromhex(edit["after"])

        for code in LAYOUTS:
            manifest, = [item["manifest"] for item in entries if item["manifest"]["game_code"] == code
                         and item["manifest"]["revision"] == 0]
            recipe, = manifest["patches"]
            assert recipe["id"] == "opening-display" and len(recipe["title_model"]["hidden"]) == 82
            expected = [(edit["offset"], bytes.fromhex(edit["after"])) for edit in recipe["edits"]]
            assert build_edits(code, work / code, args.prefix) == expected
    print("The RPG instruction profiles match the runtime registries.")


if __name__ == "__main__":
    main()
