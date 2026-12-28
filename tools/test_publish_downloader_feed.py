#!/usr/bin/env python3
"""Exercise the release publisher against a local bare remote; never GitHub."""
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

import build_downloader_database as feed
from test_build_downloader_database import package


class PublisherTests(unittest.TestCase):
    def test_bootstrap_repeat_and_new_payload_have_immutable_urls(self):
        with tempfile.TemporaryDirectory(prefix="nds-feed-publish-") as temp:
            root = Path(temp)
            remote, source, staging = root / "remote.git", root / "source", root / "stage"

            def git(*args, cwd=None):
                return subprocess.check_output(["git", *args], cwd=cwd, stderr=subprocess.STDOUT, text=True).strip()

            git("init", "--bare", str(remote))
            git("init", str(source))
            git("config", "user.name", "Feed test", cwd=source)
            git("config", "user.email", "1+feed-test@users.noreply.github.com", cwd=source)
            (source / "README.md").write_text("Source branch sentinel\n")
            git("add", "README.md", cwd=source)
            git("commit", "-m", "Source sentinel", cwd=source)
            source_head = git("rev-parse", "HEAD", cwd=source)
            git("remote", "add", "origin", str(remote), cwd=source)

            def stage(extra=None):
                data = package(extra=extra)
                files = feed.validate_archive(data, "v1.2.3", feed.sha256(data), 1234567890)
                for name, content in files.items():
                    dest = staging / "files" / name
                    dest.parent.mkdir(parents=True, exist_ok=True)
                    dest.write_bytes(content)
                db = feed.build_database(data, "v1.2.3", feed.sha256(data), 1234567890)
                feed.write_database(db, staging / "db.json")
                return files

            def publish():
                result = subprocess.run(["bash", str(Path(__file__).with_name("publish_downloader_feed.sh"))],
                                        cwd=source, env=dict(os.environ, NDS_FEED_STAGE=str(staging),
                                                             GITHUB_REPOSITORY="SplashDev88/NDS4MiSTer"),
                                        stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
                self.assertEqual(result.returncode, 0, result.stdout)
                return git("rev-parse", "refs/heads/downloader", cwd=remote)

            files = stage()
            first_head = publish()
            self.assertEqual(git("rev-parse", "HEAD", cwd=source), source_head)
            self.assertEqual(git("status", "--porcelain", cwd=source), "")
            self.assertEqual(git("config", "user.name", cwd=source), "Feed test")
            self.assertNotIn("README.md", git("ls-tree", "--name-only", first_head, cwd=remote))
            db = json.loads(git("show", first_head + ":db.json", cwd=remote))
            revision = db["base_files_url"].split("/")[-3]
            for name, content in files.items():
                installed = subprocess.check_output(["git", "show", revision + ":files/" + name], cwd=remote)
                self.assertEqual(installed, content)
            self.assertEqual(publish(), first_head, "Repeat publication should create no commits")
            stage({feed.PREFIX + "support/new-runtime.txt": b"new runtime support"})
            second_head = publish()
            self.assertNotEqual(second_head, first_head)
            identity = "SplashDev88 <321907889+SplashDev88@users.noreply.github.com>"
            metadata = git("log", "--format=%an <%ae>%n%cn <%ce>", second_head, cwd=remote)
            self.assertEqual(metadata.splitlines(), [identity] * 8)
            git("merge-base", "--is-ancestor", first_head, second_head, cwd=remote)
            next_db = json.loads(git("show", second_head + ":db.json", cwd=remote))
            self.assertNotEqual(next_db["base_files_url"], db["base_files_url"])
            # Full-history source auditing still works with generated release binaries.
            audit_script = Path(__file__).with_name("audit_public_repo.py")
            result = subprocess.run([sys.executable, str(audit_script), "--self-test", "--tracked", "--history"],
                                    cwd=source, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
            self.assertEqual(result.returncode, 0, result.stdout)
            # A binary accidentally committed on the source branch must still fail.
            (source / "bad.rbf").write_bytes(b"not allowed in source")
            git("add", "bad.rbf", cwd=source)
            git("commit", "-m", "Forbidden source artifact test", cwd=source)
            result = subprocess.run([sys.executable, str(audit_script), "--history"],
                                    cwd=source, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("bad.rbf", result.stdout)


if __name__ == "__main__":
    unittest.main()
