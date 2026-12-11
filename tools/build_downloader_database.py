#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-only
"""Build a MiSTer Downloader feed from a complete, published NDS runtime ZIP."""
from __future__ import annotations

import argparse
import hashlib
import io
import json
import re
import stat
import tempfile
import urllib.request
import zipfile
from datetime import datetime
from pathlib import Path, PurePosixPath

from audit_public_repo import privacy_patterns, secret_patterns

REPOSITORY = "SplashDev88/NDS4MiSTer"
DB_ID = "nds4mister"
PREFIX = "Scripts/.NDS/"
LAUNCHER = "Scripts/NDS.sh"
MAX_ARCHIVE = 256 * 1024 * 1024
MAX_UNPACKED = 512 * 1024 * 1024
TOP_FILES = {
    "Kickstart.sh", "NDS_Standalone.rbf", "SHA256SUMS", "auto_movies.py",
    "clock_control.py", "install_layout.py", "manifest.json",
    "nds_standalone_host", "nds_standalone_host.sha256", "supervisor.py",
    "video_target.py", "packet_memory.py", "RELEASE_NOTES.txt", "defaults/NDS_speed.cfg",
}


def require(condition, message):
    if not condition:
        raise ValueError(message)


def sha256(data):
    return hashlib.sha256(data).hexdigest()


def safe_path(name):
    return (bool(name) and not name.startswith("/") and "\\" not in name
            and ":" not in name and not any(ord(c) < 32 for c in name)
            and all(p not in ("", ".", "..") for p in name.split("/")))


def managed_path(name):
    if not safe_path(name):
        return False
    if name == LAUNCHER:
        return True
    if not name.startswith(PREFIX):
        return False
    rel = name[len(PREFIX):]
    if rel in TOP_FILES:
        return True
    # These are shipped code, patches, modules and notices, never user state.
    if not rel.startswith(("fmv/", "support/", "licenses/")):
        return False
    if any(p.lower() in {"inputs", "saves", "settings", "cache", "__pycache__", ".git", ".github"}
           for p in rel.split("/")):
        return False
    return PurePosixPath(rel).suffix.lower() not in {
        ".cfg", ".ini", ".map", ".sav", ".dsv", ".nds", ".srl", ".rom",
        ".bios", ".pyc", ".bak", ".tmp",
    }


def asset_url(version):
    require(re.fullmatch(r"v[0-9]+\.[0-9]+\.[0-9]+", version),
            "Only stable vMAJOR.MINOR.PATCH releases are supported")
    return (f"https://github.com/{REPOSITORY}/releases/download/{version}/"
            f"NDS4MiSTer_{version}_Standalone.zip")


def validate_manifest_privacy(value):
    """Reject private metadata before it becomes immutable feed history."""
    if isinstance(value, dict):
        for key, item in value.items():
            validate_manifest_privacy(key)
            validate_manifest_privacy(item)
    elif isinstance(value, (list, tuple)):
        for item in value:
            validate_manifest_privacy(item)
    elif isinstance(value, str):
        # Inspect decoded strings, including JSON-escaped Windows paths.
        data = value.encode("utf-8")
        for label, pattern in secret_patterns() + privacy_patterns():
            require(not pattern.search(data), "Private release manifest metadata: " + label)


def validate_archive(archive, version, expected_sha256, timestamp):
    asset_url(version)
    require(re.fullmatch(r"[0-9a-f]{64}", expected_sha256), "Invalid SHA256")
    require(0 < len(archive) <= MAX_ARCHIVE, "Invalid archive size")
    require(sha256(archive) == expected_sha256, "Release ZIP SHA256 mismatch")
    require(isinstance(timestamp, int) and timestamp > 0, "Invalid release timestamp")
    files = {}
    with zipfile.ZipFile(io.BytesIO(archive)) as z:
        require(sum(i.file_size for i in z.infolist()) <= MAX_UNPACKED,
                "Unpacked release is too large")
        seen = set()
        for info in z.infolist():
            name = info.filename
            require(safe_path(name.rstrip("/")), "Unsafe ZIP path: " + name)
            require(name.casefold() not in seen, "Duplicate ZIP path: " + name)
            seen.add(name.casefold())
            mode = stat.S_IFMT(info.external_attr >> 16)
            require(mode in (0, stat.S_IFDIR if info.is_dir() else stat.S_IFREG),
                    "Nonregular ZIP member: " + name)
            if info.is_dir():
                continue
            require(managed_path(name), "Unmanaged/user-data ZIP path: " + name)
            files[name] = z.read(info)  # ZipFile also checks each member's CRC.

    manifest_data = files[PREFIX + "manifest.json"]
    # Preserve every decoded value for privacy checks, even duplicate keys that
    # normal JSON object parsing would overwrite.
    validate_manifest_privacy(json.loads(manifest_data, object_pairs_hook=list))
    manifest = json.loads(manifest_data)
    require(manifest["version"] == version, "Manifest version differs from release")
    require(manifest["remote_kit"] == "/media/fat/Scripts/.NDS", "Unexpected install layout")
    pins = {
        LAUNCHER: "launcher_sha256",
        PREFIX + "NDS_Standalone.rbf": "core_sha256",
        PREFIX + "nds_standalone_host": "host_sha256",
        PREFIX + "supervisor.py": "supervisor_sha256",
        PREFIX + "support/nds_hybrid_3d_service": "helper_sha256",
    }
    for name, key in pins.items():
        require(sha256(files[name]) == manifest[key], "Component mismatch: " + name)
    for name, digest in manifest["automatic_movie_files"].items():
        require(managed_path(PREFIX + name), "Unsafe manifest path: " + name)
        require(sha256(files[PREFIX + name]) == digest, "Runtime mismatch: " + name)
    sums = "".join(sha256(data) + "  " + name[len(PREFIX):] + "\n"
                   for name, data in sorted(files.items())
                   if name.startswith(PREFIX) and name != PREFIX + "SHA256SUMS")
    require(files[PREFIX + "SHA256SUMS"] == sums.encode(), "Incomplete/incorrect SHA256SUMS")

    return files


def build_database(archive, version, expected_sha256, timestamp, revision="downloader"):
    files = validate_archive(archive, version, expected_sha256, timestamp)
    require(revision == "downloader" or re.fullmatch(r"[0-9a-f]{40}", revision),
            "Expected a complete payload commit ID")
    entries, folders = {}, {}
    for name, data in sorted(files.items()):
        entries[name] = {"hash": hashlib.md5(data).hexdigest(), "size": len(data), "tags": [DB_ID]}
        for parent in PurePosixPath(name).parents:
            if str(parent) != ".":
                folders[str(parent)] = {"tags": [DB_ID]}
    return {
        "v": 1, "db_id": DB_ID, "timestamp": timestamp,
        "files": entries, "folders": dict(sorted(folders.items())),
        "default_options": {"filter": "all"},
        "base_files_url": f"https://raw.githubusercontent.com/{REPOSITORY}/{revision}/files/",
    }


def fetch(url, limit):
    request = urllib.request.Request(url, headers={"User-Agent": "NDS4MiSTer-release-feed"})
    with urllib.request.urlopen(request, timeout=120) as response:
        data = response.read(limit + 1)
    require(len(data) <= limit, "Download exceeds size limit")
    return data


def latest_release():
    release = json.loads(fetch(f"https://api.github.com/repos/{REPOSITORY}/releases/latest", 4 * 1024 * 1024))
    require(not release["draft"] and not release["prerelease"], "Not a published stable release")
    version = release["tag_name"]
    url = asset_url(version)
    assets = [a for a in release["assets"] if a["browser_download_url"] == url]
    require(len(assets) == 1, "Expected exactly one standalone runtime asset")
    asset = assets[0]
    require(asset.get("state") == "uploaded", "Release asset upload is incomplete")
    digest = asset.get("digest") or ""
    require(re.fullmatch(r"sha256:[0-9a-f]{64}", digest), "GitHub asset SHA256 is missing")
    require(0 < asset["size"] <= MAX_ARCHIVE, "Invalid release asset size")
    archive = fetch(url, MAX_ARCHIVE)
    require(len(archive) == asset["size"], "Release asset size mismatch")
    timestamp = int(datetime.fromisoformat(release["published_at"].replace("Z", "+00:00")).timestamp())
    return archive, version, digest[7:], timestamp


def write_database(database, output):
    output.parent.mkdir(parents=True, exist_ok=True)
    # Validate everything before replacing the previous usable feed.
    with tempfile.NamedTemporaryFile(mode="w", dir=output.parent, delete=False) as f:
        temporary = Path(f.name)
        json.dump(database, f, indent=2, sort_keys=True)
        f.write("\n")
    temporary.replace(output)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    source = parser.add_mutually_exclusive_group(required=True)
    source.add_argument("--latest", action="store_true", help="Use GitHub's latest published stable release")
    source.add_argument("--archive", type=Path, help="Use a locally verified release ZIP")
    parser.add_argument("--version")
    parser.add_argument("--sha256")
    parser.add_argument("--timestamp", type=int, help="Release publication time in Unix seconds")
    parser.add_argument("--output", type=Path, required=True)
    parser.add_argument("--revision", default="downloader", help="Payload commit ID; pin before publishing")
    parser.add_argument("--payload-dir", type=Path, help="Stage verified package files for the distribution branch")
    args = parser.parse_args()
    if args.latest:
        if any(v is not None for v in (args.version, args.sha256, args.timestamp)):
            parser.error("--latest cannot be combined with local release metadata")
        archive, version, digest, timestamp = latest_release()
    else:
        if not all((args.version, args.sha256, args.timestamp)):
            parser.error("--archive requires --version, --sha256 and --timestamp")
        require(args.archive.stat().st_size <= MAX_ARCHIVE, "Release ZIP is too large")
        archive, version, digest, timestamp = args.archive.read_bytes(), args.version, args.sha256, args.timestamp
    database = build_database(archive, version, digest, timestamp, args.revision)
    if args.payload_dir:
        require(not args.payload_dir.exists(), "Payload directory must not already exist")
        files = validate_archive(archive, version, digest, timestamp)
        for name, data in files.items():
            target = args.payload_dir / name
            target.parent.mkdir(parents=True, exist_ok=True)
            target.write_bytes(data)
    write_database(database, args.output)
    print(f'NDS4MiSTer {version}: {len(database["files"])} files → {args.output}')


if __name__ == "__main__":
    main()
