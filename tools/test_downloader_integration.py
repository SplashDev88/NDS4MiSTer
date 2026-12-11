#!/usr/bin/env python3
"""Run unmodified upstream Downloader in an isolated temporary SD-card tree."""
from __future__ import annotations

import argparse
import copy
import hashlib
import http.server
import io
import json
import os
import subprocess
import sys
import tempfile
import threading
import zipfile
from pathlib import Path

import build_downloader_database as feed


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("--downloader", type=Path, required=True)
    p.add_argument("--archive", type=Path, required=True)
    p.add_argument("--database", type=Path, required=True)
    p.add_argument("--update-all", type=Path, help="Also check Update All preserves the custom INI section")
    p.add_argument("--server-host", default="nds-feed.test",
                   help="Test-only hostname mapped to 127.0.0.1 (Downloader rejects literal loopback URLs)")
    args = p.parse_args()
    database = json.loads(args.database.read_text())
    if args.update_all:
        sys.path.insert(0, str(args.update_all.resolve() / "src"))
        from update_all.config import Config
        from update_all.downloader_ini_document import DownloaderIniDocument
        from update_all.ini_repository import IniRepository, candidate_databases
        snippet = (Path(__file__).resolve().parents[1] / "downloader/downloader.ini.example").read_text()
        document = DownloaderIniDocument("[MiSTer]\nfilter = !arcade\n\n" + snippet)
        config = Config()
        config.databases = {"distribution_mister", feed.DB_ID}
        repository = IniRepository(None, None, None, None)
        repository.initialize_downloader_ini_base_path("/unused-test-root")
        repository._edit_downloader_document(document, config, candidate_databases(config))
        parsed = document.parser()
        assert parsed["nds4mister"]["db_url"].endswith("/downloader/db.json")
        assert parsed["nds4mister"]["filter"] == "all"
        assert parsed["MiSTer"]["filter"] == "!arcade"
        print("PASS: Update All configuration rewrite preserves the NDS section", flush=True)
    archive = args.archive.read_bytes()
    with zipfile.ZipFile(io.BytesIO(archive)) as z:
        expected = {n: z.read(n) for n in z.namelist() if not n.endswith("/")}
    assert set(expected) == set(database["files"])
    for name, data in expected.items():
        assert hashlib.md5(data).hexdigest() == database["files"][name]["hash"]
    requests = []
    responses = {}

    class Handler(http.server.BaseHTTPRequestHandler):
        def do_GET(self):
            requests.append(self.path)
            data = responses.get(self.path)
            if data is None:
                self.send_error(404)
                return
            self.send_response(200)
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            self.wfile.write(data)

        def log_message(self, *_):
            pass

    server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    base_url = f"http://{args.server_host}:{server.server_port}"
    database["base_files_url"] = base_url + "/files/"

    def serve_files(files):
        for name, data in files.items():
            responses["/files/" + name] = data

    def serve(db):
        responses["/db.json"] = json.dumps(db).encode()

    with tempfile.TemporaryDirectory(prefix="nds-downloader-test-") as temp:
        root = Path(temp)
        sd = root / "sd"
        sd.mkdir()
        ini = sd / "downloader.ini"
        # A restrictive global filter must not split NDS's complete runtime.
        ini.write_text(f"[MiSTer]\nbase_path = {sd}\nbase_system_path = {sd}\n"
                       "filter = !all\nupdate_linux = false\n"
                       "downloader_retries = 0\n"
                       f"[nds4mister]\ndb_url = {base_url}/db.json\nfilter = all\n")
        user_files = {
            "saves/NDS/example.sav": b"save sentinel",
            "games/NDS/example.nds": b"synthetic ROM sentinel",
            "MiSTer.ini": b"[NDS]\nvideo_mode=8\n",
            "Scripts/.NDS/NDS.cfg": b"saved preferences",
            "Scripts/.NDS/NDS_speed.cfg": b"saved speed preferences",
            "Scripts/.NDS/inputs/example.map": b"button mapping",
            "Scripts/.NDS/install-migration.json": b"{}\n",
            "Scripts/.NDS/fmv/cache/keep.json": b"prepared cache sentinel",
            "Scripts/unrelated.sh": b"unrelated script",
            "downloader.ini": ini.read_bytes(),
        }
        for name, data in user_files.items():
            dest = sd / name
            dest.parent.mkdir(parents=True, exist_ok=True)
            dest.write_bytes(data)
        env = dict(os.environ, DOWNLOADER_INI_PATH=str(ini), FORCED_BASE_PATH=str(sd),
                   UPDATE_LINUX="false", ALLOW_REBOOT="0", DEBUG="true",
                   LOGFILE=str(root / "downloader.log"), FAIL_ON_FILE_ERROR="true",
                   SKIP_FREE_SPACE_CHECKS="true", PYTHONUTF8="1", CURL_SSL="")

        def run(label, fail=False):
            result = subprocess.run([sys.executable, str(args.downloader.resolve() / "src"),
                                     "--run-only", "nds4mister"], env=env, cwd=root,
                                    stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                                    text=True, timeout=120)
            if (result.returncode != 0) != fail:
                print(result.stdout)
                raise AssertionError(f"{label}: unexpected exit {result.returncode}")
            for name, data in user_files.items():
                assert (sd / name).read_bytes() == data, f"User file changed: {name}"
            print("PASS:", label, flush=True)

        def verify(files):
            for name, data in files.items():
                if not (sd / name).is_file() or (sd / name).read_bytes() != data:
                    print((root / "downloader.log").read_text())
                assert (sd / name).read_bytes() == data, f"Wrong installed content: {name}"

        # A previous tracked release includes changed bytes and an obsolete file.
        old_db = copy.deepcopy(database)
        old_files = dict(expected)
        old_files[feed.PREFIX + "nds_standalone_host"] = b"synthetic previous host"
        obsolete = feed.PREFIX + "support/obsolete-test.txt"
        old_files[obsolete] = b"obsolete package file"
        old_db["files"] = {
            n: {"hash": hashlib.md5(b).hexdigest(), "size": len(b), "tags": [feed.DB_ID]}
            for n, b in old_files.items()}
        old_db["timestamp"] -= 1
        serve_files(old_files)
        serve(old_db)
        run("fresh installation through standard file downloads")
        verify(old_files)

        # A corrupt replacement must not overwrite the existing good runtime file.
        # Downloader may already prune obsolete tracked paths during a failed run.
        serve(database)
        serve_files(expected)
        host = feed.PREFIX + "nds_standalone_host"
        responses["/files/" + host] = b"corrupt replacement"
        run("corrupt upgrade rejected and user files preserved", fail=True)
        verify({n: b for n, b in old_files.items() if n != obsolete})

        serve_files(expected)
        run("upgrade to published runtime after failed download")
        verify(expected)
        assert not (sd / obsolete).exists(), "Obsolete managed file was not removed"

        requests.clear()
        run("repeat update preserves complete runtime without redownloading files")
        verify(expected)
        assert not any(p.startswith("/files/") for p in requests), "Unchanged payload was downloaded again"

        # Adoption of a manually extracted installation, without Downloader state.
        other_sd = root / "manual-sd"
        other_sd.mkdir()
        for name, data in {**expected, **user_files}.items():
            dest = other_sd / name
            dest.parent.mkdir(parents=True, exist_ok=True)
            dest.write_bytes(data)
        (other_sd / feed.PREFIX / "nds_standalone_host").write_bytes(b"older manual install")
        env["FORCED_BASE_PATH"] = str(other_sd)
        run("upgrade an existing manual installation")
        for name, data in expected.items():
            assert (other_sd / name).read_bytes() == data, name
        for name, data in user_files.items():
            assert (other_sd / name).read_bytes() == data, name
        print(f"Verified {len(expected)} release files; {len(user_files)} user files preserved.")
    server.shutdown()


if __name__ == "__main__":
    main()
