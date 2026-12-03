#!/usr/bin/env python3
"""Reject unsafe/inconsistent release packages before updating the public feed."""
import io
import json
import stat
import unittest
import zipfile
from unittest.mock import patch

import build_downloader_database as feed


def package(extra=None, manifest_change=None, symlink=None, duplicate=None):
    files = {feed.PREFIX + name: (name + "\n").encode() for name in (
        "NDS_Standalone.rbf", "nds_standalone_host", "supervisor.py",
        "support/nds_hybrid_3d_service", "defaults/NDS_speed.cfg")}
    files[feed.LAUNCHER] = b"#!/bin/sh\n"
    m = {"version": "v1.2.3", "remote_kit": "/media/fat/Scripts/.NDS",
         "launcher_sha256": feed.sha256(files[feed.LAUNCHER]),
         "automatic_movie_files": {"defaults/NDS_speed.cfg": feed.sha256(files[feed.PREFIX + "defaults/NDS_speed.cfg"])}}
    for name, key in (("NDS_Standalone.rbf", "core_sha256"),
                      ("nds_standalone_host", "host_sha256"),
                      ("supervisor.py", "supervisor_sha256"),
                      ("support/nds_hybrid_3d_service", "helper_sha256")):
        m[key] = feed.sha256(files[feed.PREFIX + name])
    m.update(manifest_change or {})
    files[feed.PREFIX + "manifest.json"] = json.dumps(m).encode()
    files.update(extra or {})
    files[feed.PREFIX + "SHA256SUMS"] = "".join(
        feed.sha256(b) + "  " + n[len(feed.PREFIX):] + "\n"
        for n, b in sorted(files.items()) if n.startswith(feed.PREFIX)).encode()
    out = io.BytesIO()
    with zipfile.ZipFile(out, "w", zipfile.ZIP_DEFLATED) as z:
        for name, data in files.items():
            if name == symlink:
                info = zipfile.ZipInfo(name)
                info.external_attr = (stat.S_IFLNK | 0o777) << 16
                z.writestr(info, data)
            else:
                z.writestr(name, data)
        if duplicate:
            z.writestr(duplicate, b"duplicate")
    return out.getvalue()


class DatabaseTests(unittest.TestCase):
    def build(self, data, **kw):
        args = dict(version="v1.2.3", expected_sha256=feed.sha256(data), timestamp=1234567890)
        args.update(kw)
        return feed.build_database(data, **args)

    def test_complete_package_deterministic_and_no_external_paths(self):
        data = package()
        db = self.build(data)
        self.assertEqual(db, self.build(data))
        self.assertEqual(db["db_id"], "nds4mister")
        self.assertNotIn("archives", db)
        with zipfile.ZipFile(io.BytesIO(data)) as z:
            self.assertEqual(set(db["files"]), set(z.namelist()))
        for name, entry in db["files"].items():
            self.assertNotIn("path", entry)
        pinned = self.build(data, revision="a" * 40)
        self.assertIn("/" + "a" * 40 + "/files/", pinned["base_files_url"])
        with self.assertRaisesRegex(ValueError, "commit ID"):
            self.build(data, revision="main")

    def test_reject_user_state_and_other_core_paths(self):
        for name in ("MiSTer.ini", "downloader.ini", "_Console/NDS.rbf", "saves/NDS/game.sav",
                     "games/NDS/game.nds", "Scripts/.NDS/NDS.cfg", "Scripts/.NDS/inputs/pad.map",
                     "Scripts/.NDS/install-migration.json", "Scripts/.NDS/fmv/cache/a.json",
                     "Scripts/.NDS/support/user.ini"):
            with self.subTest(name=name), self.assertRaisesRegex(ValueError, "Unmanaged"):
                self.build(package({name: b"user data"}))

    def test_release106_support_files_without_admitting_user_state(self):
        shipped = {feed.PREFIX + "packet_memory.py": b"# owned packet driver lifecycle\n",
                   feed.PREFIX + "RELEASE_NOTES.txt": b"NDS4MiSTer v1.0.6\n"}
        db = self.build(package(shipped))
        self.assertTrue(set(shipped).issubset(db["files"]))
        for name in ("packet_memory.json", "PERF8_CHANGELOG.txt", "personal_notes.txt"):
            with self.subTest(name=name), self.assertRaisesRegex(ValueError, "Unmanaged"):
                self.build(package({feed.PREFIX + name: b"not a shipped release file"}))

    def test_reject_unsafe_paths_and_case_collisions(self):
        for name in ("/absolute", "../escape", "Scripts/.NDS/../escape", "Scripts//bad",
                     "Scripts/.NDS/support/bad\\name", "Scripts/.NDS/support/a:b"):
            with self.subTest(name=name), self.assertRaisesRegex(ValueError, "Unsafe"):
                self.build(package({name: b"bad"}))
        with self.assertRaisesRegex(ValueError, "Duplicate"):
            self.build(package(duplicate="scripts/nds.sh"))

    def test_reject_symlink(self):
        with self.assertRaisesRegex(ValueError, "Nonregular"):
            self.build(package(symlink=feed.LAUNCHER))

    def test_reject_changed_outer_digest(self):
        with self.assertRaisesRegex(ValueError, "ZIP SHA256"):
            self.build(package(), expected_sha256="0" * 64)

    def test_reject_mixed_components(self):
        with self.assertRaisesRegex(ValueError, "Component mismatch"):
            self.build(package(manifest_change={"host_sha256": "0" * 64}))

    def test_reject_wrong_release_and_prerelease(self):
        with self.assertRaisesRegex(ValueError, "Manifest version"):
            self.build(package(), version="v1.2.4")
        with self.assertRaisesRegex(ValueError, "Only stable"):
            self.build(package(), version="v1.2.3-rc1")

    def test_reject_incomplete_inventory(self):
        data = package()
        out = io.BytesIO()
        with zipfile.ZipFile(io.BytesIO(data)) as src, zipfile.ZipFile(out, "w") as dst:
            for name in src.namelist():
                dst.writestr(name, b"" if name.endswith("/SHA256SUMS") else src.read(name))
        with self.assertRaisesRegex(ValueError, "SHA256SUMS"):
            self.build(out.getvalue())

    def test_latest_requires_uploaded_asset_digest_and_stable_release(self):
        asset = {"browser_download_url": feed.asset_url("v1.2.3"), "state": "uploaded",
                 "size": 100, "digest": None}
        release = {"tag_name": "v1.2.3", "draft": False, "prerelease": False,
                   "published_at": "2026-01-01T00:00:00Z", "assets": [asset]}
        with patch.object(feed, "fetch", return_value=json.dumps(release).encode()):
            with self.assertRaisesRegex(ValueError, "SHA256 is missing"):
                feed.latest_release()
        release["prerelease"] = True
        with patch.object(feed, "fetch", return_value=json.dumps(release).encode()):
            with self.assertRaisesRegex(ValueError, "Not a published"):
                feed.latest_release()


if __name__ == "__main__":
    unittest.main()
