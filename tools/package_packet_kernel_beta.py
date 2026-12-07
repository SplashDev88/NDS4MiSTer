#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-only
"""Build the old-kernel compatibility beta from the verified v1.0.8 runtime."""
import argparse
import ast
import hashlib
import json
from pathlib import Path
import stat
import subprocess
import zipfile

from build_downloader_database import managed_path, validate_archive

ROOT = Path(__file__).resolve().parents[1]
HOST = ROOT / "tools/standalone_host"
PREFIX = "Scripts/.NDS/"
BASE_SHA256 = "cca358cfe0c783d0aa0c2bee83c55cdc23eb4fd9f6f809ef50738b90e2ea693d"
VERSION = "v1.0.8-kernel515.1"
KERNEL = "5.15.1-MiSTer"
MODULE = "support/modules/" + KERNEL + "/nds_mem_input_nc.ko"
PROVENANCE = "support/modules/" + KERNEL + "/PACKET_NC_BUILD_PROVENANCE.json"


def sha(data):
    return hashlib.sha256(data).hexdigest()


def encoded(value):
    return (json.dumps(value, indent=2) + "\n").encode()


def require(condition, message):
    if not condition:
        raise ValueError(message)


def package(base_path, module_path, output):
    require(not output.exists(), "Preserve existing beta archives")
    require(not subprocess.check_output(["git", "-C", str(ROOT), "status", "--porcelain"]),
            "Commit the reviewed source before packaging")
    revision = subprocess.check_output(["git", "-C", str(ROOT), "rev-parse", "HEAD"], text=True).strip()
    original = validate_archive(base_path.read_bytes(), "v1.0.8", BASE_SHA256, 1)
    files = dict(original)
    with zipfile.ZipFile(base_path) as z:
        entries = {i.filename: i for i in z.infolist()}
    provenance_path = ROOT / "kernel/nds_mem_input_nc/BUILD_PROVENANCE-5.15.1.json"
    provenance = json.loads(provenance_path.read_bytes())
    module = module_path.read_bytes()
    require(sha(module) == provenance["module_sha256"], "Unreviewed old-kernel module")
    require(module[:4] == b"\x7fELF" and module[18:20] == b"\x28\x00", "Expected an ARM module")
    require(b"vermagic=5.15.1-MiSTer SMP mod_unload ARMv7 p2v8" in module, "Wrong module vermagic")
    require(sha((ROOT / "kernel/nds_mem_input_nc/nds_mem_input_nc.c").read_bytes()) ==
            provenance["source_sha256"], "Module source differs from build provenance")
    require(sha((ROOT / "kernel/nds_mem_wc/config-5.15.1-MiSTer").read_bytes()) ==
            provenance["config_sha256"], "Kernel config differs from build provenance")
    pins = {n.targets[0].id: ast.literal_eval(n.value) for n in
            ast.parse((HOST / "packet_memory.py").read_bytes()).body
            if isinstance(n, ast.Assign) and isinstance(n.targets[0], ast.Name)
            and n.targets[0].id == "MODULE_SHA256"}["MODULE_SHA256"]
    require(pins[KERNEL] == sha(module), "Launcher does not pin the built module")
    for kernel, digest in pins.items():
        blob = module if kernel == KERNEL else files[PREFIX + "support/modules/" + kernel + "/nds_mem_input_nc.ko"]
        require(sha(blob) == digest, "Packet module pin mismatch for " + kernel)
    # Retain the exact public launcher, FPGA, host, renderer and optimization
    # data. Only module selection/recovery and the added module need an update.
    require((HOST / "NDS.sh").read_bytes() == original["Scripts/NDS.sh"], "Unplanned launcher change")
    for name in ("packet_memory.py", "supervisor.py"):
        files[PREFIX + name] = (HOST / name).read_bytes()
    supervisor = ast.parse(files[PREFIX + "supervisor.py"])
    packet_pin = next(ast.literal_eval(n.value) for n in supervisor.body
                      if isinstance(n, ast.Assign) and isinstance(n.targets[0], ast.Name)
                      and n.targets[0].id == "EXPECTED_PACKET_MEMORY")
    require(packet_pin == sha(files[PREFIX + "packet_memory.py"]), "Supervisor packet checksum mismatch")
    files[PREFIX + MODULE] = module
    files[PREFIX + MODULE + ".sha256"] = (sha(module) + "  nds_mem_input_nc.ko\n").encode()
    files[PREFIX + PROVENANCE] = provenance_path.read_bytes()
    files[PREFIX + "RELEASE_NOTES.txt"] = (
        "NDS4MiSTer v1.0.8 old-kernel compatibility beta 1\n\n"
        "Adds the Packet NC driver for Linux 5.15.1-MiSTer. Both supported kernels\n"
        "retain Packet NC and the same v1.0.8 optimization settings. The host,\n"
        "renderer and FPGA binaries are identical to the v1.0.8 release.\n"
        "Old-kernel module build and offline checks passed; physical old-kernel\n"
        "loading, mapping checks and gameplay validation are still pending.\n\n"
    ).encode() + original[PREFIX + "RELEASE_NOTES.txt"]
    manifest = json.loads(original[PREFIX + "manifest.json"])
    manifest.update(name="NDS4MiSTer v1.0.8 old-kernel compatibility beta 1",
                    version=VERSION, menu_version="v1.0.8", release_channel="private test beta",
                    base_version="v1.0.8", base_zip_sha256=BASE_SHA256,
                    source_revision=revision, corresponding_source_revision=revision,
                    packaging_source_revision=revision, supervisor_source_revision=revision,
                    corresponding_source_url=None, source_download=None,
                    package_revision=manifest["package_revision"] + 1,
                    supervisor_sha256=sha(files[PREFIX + "supervisor.py"]),
                    packet_nc_module_sha256=pins,
                    validation_scope="Offline build and launcher validation; physical 5.15.1 qualification pending.")
    required = set(manifest["automatic_movie_files"]) | {MODULE, MODULE + ".sha256", PROVENANCE, "packet_memory.py"}
    manifest["automatic_movie_files"] = {n: sha(files[PREFIX + n]) for n in sorted(required)}
    files[PREFIX + "manifest.json"] = encoded(manifest)
    sums = PREFIX + "SHA256SUMS"
    files[sums] = "".join(sha(data) + "  " + name[len(PREFIX):] + "\n"
                           for name, data in sorted(files.items()) if name.startswith(PREFIX) and name != sums).encode()
    additions = {PREFIX + MODULE, PREFIX + MODULE + ".sha256", PREFIX + PROVENANCE}
    changed = {PREFIX + n for n in ("packet_memory.py", "supervisor.py", "manifest.json", "SHA256SUMS", "RELEASE_NOTES.txt")}
    require(set(files) - set(original) == additions, "Unexpected added runtime file")
    require({n for n in original if files[n] != original[n]} == changed, "Unexpected changed runtime file")
    require(all(managed_path(n) for n in files), "Unmanaged runtime path")
    output.parent.mkdir(parents=True, exist_ok=True)
    with zipfile.ZipFile(output, "x", compression=zipfile.ZIP_DEFLATED, compresslevel=9) as z:
        for name, data in files.items():
            entry = entries.get(name)
            if entry is None:
                entry = zipfile.ZipInfo(name, (2026, 12, 7, 0, 0, 0))
                entry.create_system = 3
                entry.external_attr = (stat.S_IFREG | 0o644) << 16
                entry.compress_type = zipfile.ZIP_DEFLATED
            z.writestr(entry, data)
    with zipfile.ZipFile(output) as z:
        require(z.testzip() is None and len(z.namelist()) == len(set(z.namelist())) == len(files), "ZIP verification failed")
        require({n: z.read(n) for n in z.namelist()} == files, "ZIP readback differs")
    return dict(version=VERSION, source_revision=revision, archive=str(output), sha256=sha(output.read_bytes()),
                files=len(files), added=sorted(additions), changed=sorted(changed),
                unchanged_host_renderer_fpga_launcher=True, packet_nc_enabled_on_both_kernels=True,
                old_kernel_hardware_tested=False, published=False)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--base", type=Path, required=True)
    parser.add_argument("--module", type=Path, required=True)
    parser.add_argument("--output", type=Path, required=True)
    args = parser.parse_args()
    print(json.dumps(package(args.base, args.module, args.output), indent=2))


if __name__ == "__main__":
    main()
