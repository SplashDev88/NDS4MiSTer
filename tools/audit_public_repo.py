#!/usr/bin/env python3
"""Fail closed when a public NDS4MiSTer commit contains private artifacts."""

from __future__ import annotations

import argparse
import hashlib
import re
import subprocess
import sys
from pathlib import PurePosixPath


MAX_TRACKED_BYTES = 5 * 1024 * 1024

FORBIDDEN_SUFFIXES = {
    ".3ds",
    ".7z",
    ".a",
    ".avi",
    ".bin",
    ".chd",
    ".cia",
    ".dll",
    ".dsv",
    ".duc",
    ".dylib",
    ".elf",
    ".exe",
    ".heic",
    ".img",
    ".iso",
    ".jks",
    ".kdbx",
    ".key",
    ".mkv",
    ".mobileprovision",
    ".mov",
    ".mp4",
    ".nds",
    ".nsp",
    ".o",
    ".p12",
    ".pem",
    ".pfx",
    ".pof",
    ".qdb",
    ".qws",
    ".rar",
    ".rbf",
    ".rom",
    ".sav",
    ".so",
    ".sof",
    ".srl",
    ".tar",
    ".tgz",
    ".wad",
    ".xci",
    ".zip",
}

FORBIDDEN_BASENAMES = {
    ".env",
    ".netrc",
    "credentials.json",
    "id_dsa",
    "id_ecdsa",
    "id_ed25519",
    "id_rsa",
}

FORBIDDEN_PARTS = {
    ".git-upstream",
    "artifacts",
    "db",
    "incremental_db",
    "output_files",
    "releases",
}

MEDIA_SUFFIXES = {".gif", ".ico", ".icns", ".jpeg", ".jpg", ".png", ".svg", ".webp"}
VENDORED_MEDIA_PREFIXES = (
    "third_party/melonds/res/",
    "third_party/melonds/src/frontend/qt_sdl/",
)
VENDORED_PCAP_PREFIX = "third_party/melonds/src/net/libslirp/fuzzing/"

ARCHIVE_OR_EXECUTABLE_MAGICS = (
    b"\x7fELF",
    b"MZ",
    b"PK\x03\x04",
    b"Rar!\x1a\x07",
    b"7z\xbc\xaf\x27\x1c",
    b"\x1f\x8b\x08",
    b"\xfe\xed\xfa\xce",
    b"\xfe\xed\xfa\xcf",
    b"\xce\xfa\xed\xfe",
    b"\xcf\xfa\xed\xfe",
)


def git(*args: str, check: bool = True) -> bytes:
    result = subprocess.run(
        ["git", *args],
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        check=False,
    )
    if check and result.returncode != 0:
        sys.stderr.write(result.stderr.decode("utf-8", "replace"))
        raise SystemExit(result.returncode)
    return result.stdout


def normalized(path: str) -> str:
    clean = path.replace("\\", "/")
    while clean.startswith("./"):
        clean = clean[2:]
    return clean


def path_problems(path: str, size: int | None = None) -> list[str]:
    clean = normalized(path)
    pure = PurePosixPath(clean)
    lower = clean.lower()
    suffix = pure.suffix.lower()
    problems: list[str] = []

    if not clean or clean.startswith("/") or ".." in pure.parts:
        problems.append("unsafe or non-relative path")
    if suffix in FORBIDDEN_SUFFIXES or lower.endswith(".tar.gz"):
        problems.append(f"forbidden public-source extension {suffix or lower}")
    if pure.name.lower() in FORBIDDEN_BASENAMES or pure.name.lower().startswith(".env."):
        problems.append("credential or environment filename")
    if any(part.lower() in FORBIDDEN_PARTS for part in pure.parts[:-1]):
        problems.append("generated/private directory")
    if suffix in MEDIA_SUFFIXES and not lower.startswith(VENDORED_MEDIA_PREFIXES):
        problems.append("image/media outside the audited vendored asset paths")
    if suffix == ".pcap" and not lower.startswith(VENDORED_PCAP_PREFIX.lower()):
        problems.append("packet capture outside the audited melonDS fixtures")
    if size is not None and size > MAX_TRACKED_BYTES:
        problems.append(f"file is larger than {MAX_TRACKED_BYTES // (1024 * 1024)} MiB")
    return problems


def secret_patterns() -> list[tuple[str, re.Pattern[bytes]]]:
    # Split sensitive signatures so this scanner does not flag its own source.
    private_key = b"-----BEGIN " + b"([A-Z]+ )?" + b"PRIVATE" + b" KEY-----"
    github_classic = b"gh" + b"[pousr]_[A-Za-z0-9]{20,}"
    github_fine = b"github" + b"_pat_[A-Za-z0-9_]{20,}"
    aws_access = b"AK" + b"IA[0-9A-Z]{16}"
    slack = b"xo" + b"x[baprs]-[A-Za-z0-9-]{10,}"
    return [
        ("private-key header", re.compile(private_key)),
        ("GitHub token", re.compile(github_classic)),
        ("GitHub fine-grained token", re.compile(github_fine)),
        ("AWS access key", re.compile(aws_access)),
        ("Slack token", re.compile(slack)),
    ]


def privacy_patterns() -> list[tuple[str, re.Pattern[bytes]]]:
    mac_home = b"/" + b"Users" + b"/[A-Za-z0-9._-]+/"
    linux_home = b"/" + b"home" + b"/[A-Za-z0-9._-]+/"
    windows_home = b"[A-Za-z]:" + b"\\\\Users\\\\[A-Za-z0-9._-]+\\\\"
    personal_email = (
        b"[A-Za-z0-9._%+-]+@"
        b"(gmail|yahoo|hotmail|outlook|icloud)\\.(com|net|org)"
    )
    return [
        ("absolute macOS home path", re.compile(mac_home)),
        ("absolute Linux home path", re.compile(linux_home)),
        ("absolute Windows home path", re.compile(windows_home, re.IGNORECASE)),
        ("personal email address", re.compile(personal_email, re.IGNORECASE)),
    ]


def content_problems(path: str, data: bytes) -> list[str]:
    problems: list[str] = []
    lower = normalized(path).lower()

    if any(data.startswith(magic) for magic in ARCHIVE_OR_EXECUTABLE_MAGICS):
        problems.append("archive or executable binary magic")

    for label, pattern in secret_patterns():
        if pattern.search(data):
            problems.append(label)

    # Vendored upstream sources legitimately retain contributor email addresses.
    if not lower.startswith("third_party/"):
        for label, pattern in privacy_patterns():
            if pattern.search(data):
                problems.append(label)
    return problems


def split_nul(data: bytes) -> list[str]:
    return [item.decode("utf-8", "surrogateescape") for item in data.split(b"\0") if item]


def audit_paths(paths: list[str], source: str) -> list[str]:
    failures: list[str] = []
    for path in sorted(set(paths)):
        if source == "staged":
            data = git("show", f":{path}", check=False)
        elif source == "tracked":
            data = git("show", f"HEAD:{path}", check=False)
        else:
            data = b""

        for problem in path_problems(path, len(data) if source != "history" else None):
            failures.append(f"{path}: {problem}")
        if source != "history":
            for problem in content_problems(path, data):
                failures.append(f"{path}: {problem}")
    return failures


def audit_staged() -> list[str]:
    paths = split_nul(git("diff", "--cached", "--name-only", "--diff-filter=ACMR", "-z"))
    return audit_paths(paths, "staged")


def audit_tracked() -> list[str]:
    if not git("rev-parse", "--verify", "HEAD", check=False):
        return []
    return audit_paths(split_nul(git("ls-tree", "-r", "--name-only", "-z", "HEAD")), "tracked")


# Only these reviewed build outputs belong on the isolated FPGA feed.
# New builds need a new set of digests. Retain the old ones for history.
FPGA_200 = {
    'files/FPGA-NOTICES.txt': 'd76f1d7355263ad39a69807fd8fa3c7eb717e5ebd52498e59bd2d356dea6ab02',
    'files/NDS.rbf': '4e3811cc7b1b9250af32af15da6b77ad7e85b348c118016ea0478f66345021d8',
    'files/boot0.rom': '7edf265704759aa42c7bb0ac44e69fd028a1621560bcfe3105eda854d03dc1e8',
    'files/boot1.rom': '78f9fd022b9ea0fa2f11d94d3772712dbc98b6ad48f3a25b269a729ed3cd6a1b',
    'files/boot1.vhd.example': '8568c13c09df09d6a292b529cf9eb3fd8d018f9a6058ebab37d08e210fdc122a',
    'files/boot2.rom': 'da6a5793f3dba805ba6b30f822cbc63b7ea4159b1718170386c5f2650f0a8ba7',
    'files/boot3.rom': '31e774104c8345628fa3e34fd7de88248553333c552ec16ec00bb48e9f7e0602',
}


FPGA_201 = {
    **FPGA_200,
    'files/FPGA-NOTICES.txt': '3b32803405bf2048116e64c81b6e15c29cd1606c3df8c2430cc146c3df970880',
    'files/NDS.rbf': '7b1a8c30208194b17d4532f20a36ae5fabc80db0262d01a95c49e0e80e7748a7',
}


def fpga_feed_problems(commit: str) -> list[str]:
    entries = split_nul(git("ls-tree", "-r", "-z", commit))
    files = {}
    for entry in entries:
        details, path = entry.split("\t", 1)
        if not details.startswith("100644 blob "):
            return [f"unexpected FPGA feed entry: {path}"]
        if path != "db.json" and path not in FPGA_200:
            return [f"unexpected FPGA feed path: {path}"]
        files[path] = git("cat-file", "blob", details.split()[2])
    if "db.json" not in files:
        return ["missing FPGA database"]
    db = files.pop("db.json")
    problems = path_problems("db.json", len(db)) + content_problems("db.json", db)
    # The initial metadata-only database has no files directory.
    digests = {p: hashlib.sha256(b).hexdigest() for p, b in files.items()}
    if files and digests not in (FPGA_200, FPGA_201):
        problems.append("unexpected FPGA distribution contents or digest")
    return problems


def valid_identity(name: str, email: str, *, committer: bool = False) -> bool:
    # GitHub uses this address when committing through the web interface.
    if email == "noreply@github.com":
        return committer and name == "GitHub"
    publisher = "321907889+SplashDev88@users.noreply.github.com"
    if name.casefold() == "splashdev88" or email.casefold() == publisher.casefold():
        return name == "SplashDev88" and email == publisher
    return bool(re.fullmatch(r"[0-9]+\+[^@]+@users\.noreply\.github\.com", email))


def audit_history() -> list[str]:
    failures: list[str] = []
    commits = git("rev-list", "--all").decode().split()
    historical_paths: list[str] = []
    # The orphan Downloader branch is a generated distribution, not source.
    # Only its exclusive commits may contain the explicitly allowed runtime paths.
    # HEAD ancestry always remains subject to the normal source restrictions.
    distribution_refs = [ref for ref in ("refs/heads/downloader", "refs/remotes/origin/downloader")
                         if git("rev-parse", "--verify", ref, check=False)]
    distribution_commits = set(git("rev-list", *distribution_refs, "--not", "HEAD").decode().split()) if distribution_refs else set()
    fpga_refs = [ref for ref in ("refs/heads/downloader-fpga", "refs/remotes/origin/downloader-fpga")
                 if git("rev-parse", "--verify", ref, check=False)]
    fpga_commits = set(git("rev-list", *fpga_refs, "--not", "HEAD", *distribution_refs).decode().split()) if fpga_refs else set()

    for commit in commits:
        if commit in fpga_commits:
            failures.extend(f"{commit[:12]}: {problem}" for problem in fpga_feed_problems(commit))
            continue
        if commit in distribution_commits:
            for path in split_nul(git("ls-tree", "-r", "--name-only", "-z", commit)):
                for problem in distribution_path_problems(path):
                    failures.append(f"{commit[:12]}:{path}: {problem}")
            continue
        historical_paths.extend(
            split_nul(git("diff-tree", "--root", "--no-commit-id", "--name-only", "-r", "-z", commit))
        )
    failures.extend(audit_paths(historical_paths, "history"))

    identities = git("log", "--all", "--format=%H%x09%an%x09%ae%x09%cn%x09%ce").decode(
        "utf-8", "replace"
    )
    for line in identities.splitlines():
        fields = line.split("\t")
        if len(fields) != 5:
            failures.append("could not parse commit identity metadata")
            continue
        commit, author, author_email, committer, committer_email = fields
        if not valid_identity(author, author_email):
            failures.append(f"{commit[:12]}: invalid GitHub noreply author identity")
        if not valid_identity(committer, committer_email, committer=True):
            failures.append(f"{commit[:12]}: invalid GitHub noreply committer identity")

    # Scan every reachable first-party revision so deleting a secret in a later
    # commit cannot make the earlier public object look safe.
    for offset in range(0, len(commits), 100):
        batch = commits[offset : offset + 100]
        for label, pattern in secret_patterns() + privacy_patterns():
            result = subprocess.run(
                [
                    "git",
                    "grep",
                    "-I",
                    "-n",
                    "-E",
                    "-e",
                    pattern.pattern.decode("ascii"),
                    *batch,
                    "--",
                    ".",
                    ":(exclude)third_party/**",
                ],
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                check=False,
            )
            if result.returncode == 0:
                first = result.stdout.decode("utf-8", "replace").splitlines()[0]
                failures.append(f"history contains {label}: {first[:240]}")
            elif result.returncode not in (1,):
                failures.append(f"history scan failed for {label}")
    return failures


def distribution_path_problems(path: str) -> list[str]:
    from build_downloader_database import managed_path
    if path == "db.json" or (path.startswith("files/") and managed_path(path[len("files/"):])):
        return []
    return ["unexpected path on generated Downloader branch"]


def self_test() -> list[str]:
    failures: list[str] = []
    if valid_identity("Publisher", "noreply@github.com") or valid_identity(
        "SplashDev88", "1+SplashDev88@users.noreply.github.com", committer=True
    ):
        failures.append("self-test accepted incorrect publication attribution")
    if not valid_identity("GitHub", "noreply@github.com", committer=True):
        failures.append("self-test rejected GitHub web commits")

    def require_problem(label: str, problems: list[str]) -> None:
        if not problems:
            failures.append(f"self-test did not reject {label}")

    if path_problems("src/safe_source.cpp", 20):
        failures.append("self-test rejected a safe source path")
    require_problem("commercial ROM", path_problems("games/example.nds", 1024))
    require_problem("FPGA binary in source", path_problems("files/NDS.rbf", 1024))
    require_problem("FPGA image in source", path_problems("files/boot0.rom", 4096))
    require_problem("FPGA image on hybrid feed", distribution_path_problems("files/boot0.rom"))
    require_problem("save file", path_problems("example.sav", 1024))
    require_problem("release archive", path_problems("release.zip", 1024))
    require_problem("distribution binary in source", path_problems("files/Scripts/.NDS/NDS_Standalone.rbf", 1024))
    require_problem("save on distribution branch", distribution_path_problems("files/saves/NDS/example.sav"))
    require_problem("settings on distribution branch", distribution_path_problems("files/Scripts/.NDS/NDS.cfg"))
    require_problem("extra source on distribution branch", distribution_path_problems("README.md"))
    if distribution_path_problems("files/Scripts/.NDS/NDS_Standalone.rbf"):
        failures.append("self-test rejected the distribution core path")
    require_problem("oversized file", path_problems("src/large.txt", MAX_TRACKED_BYTES + 1))
    require_problem("renamed executable", content_problems("src/data.txt", b"\x7fELFdata"))
    require_problem(
        "developer home path",
        content_problems("docs/note.txt", b"path=" + b"/" + b"Users" + b"/private/work"),
    )
    require_problem(
        "personal email",
        content_problems("docs/note.txt", b"person" + b"@gmail.com"),
    )
    require_problem(
        "private key",
        content_problems("src/test.txt", b"-----BEGIN " + b"PRIVATE" + b" KEY-----"),
    )
    return failures


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--staged", action="store_true", help="audit the exact staged blobs")
    parser.add_argument("--tracked", action="store_true", help="audit the current HEAD tree")
    parser.add_argument("--history", action="store_true", help="audit all reachable public history")
    parser.add_argument("--self-test", action="store_true", help="exercise the fail-closed checks")
    args = parser.parse_args()
    if not any((args.staged, args.tracked, args.history, args.self_test)):
        parser.error("select at least one audit mode")

    failures: list[str] = []
    if args.self_test:
        failures.extend(self_test())
    if args.staged:
        failures.extend(audit_staged())
    if args.tracked:
        failures.extend(audit_tracked())
    if args.history:
        failures.extend(audit_history())

    if failures:
        print("PUBLIC SAFETY AUDIT FAILED", file=sys.stderr)
        for failure in sorted(set(failures)):
            print(f"  - {failure}", file=sys.stderr)
        print("Nothing was pushed. Remove the private/forbidden material and recommit.", file=sys.stderr)
        return 1

    print("PASS: public repository safety audit")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
