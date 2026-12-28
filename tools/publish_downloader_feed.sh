#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-only
# Publish only prevalidated output from build_downloader_database.py.
set -euo pipefail
: "${NDS_FEED_STAGE:?Set NDS_FEED_STAGE to the validated staging directory}"
test -f "$NDS_FEED_STAGE/db.json"
test -d "$NDS_FEED_STAGE/files/Scripts/.NDS"
distribution_dir=$(mktemp -d)
trap 'git worktree remove --force "$distribution_dir" >/dev/null 2>&1 || true' EXIT

if [[ "${GITHUB_REPOSITORY:-}" == "SplashDev88/NDS4MiSTer" ]]; then
    export GIT_AUTHOR_NAME='SplashDev88'
    export GIT_AUTHOR_EMAIL='321907889+SplashDev88@users.noreply.github.com'
elif [[ -n "${GITHUB_REPOSITORY:-}" ]]; then
    # Keep fork workflows independent of the upstream maintainer.
    export GIT_AUTHOR_NAME='github-actions[bot]'
    export GIT_AUTHOR_EMAIL='41898282+github-actions[bot]@users.noreply.github.com'
else
    GIT_AUTHOR_NAME=$(git config user.name)
    GIT_AUTHOR_EMAIL=$(git config user.email)
    export GIT_AUTHOR_NAME GIT_AUTHOR_EMAIL
fi
export GIT_COMMITTER_NAME="$GIT_AUTHOR_NAME"
export GIT_COMMITTER_EMAIL="$GIT_AUTHOR_EMAIL"
if git ls-remote --exit-code --heads origin downloader > /dev/null; then
    git fetch origin downloader
    git worktree add --detach "$distribution_dir" FETCH_HEAD
else
    status=$?
    if [ "$status" -ne 2 ]; then exit "$status"; fi
    git worktree add --detach "$distribution_dir" HEAD
    git -C "$distribution_dir" switch --orphan "nds-downloader-bootstrap-$$"
fi

# This is an isolated generated worktree. Main and the release ZIPs stay unchanged.
rm -rf "$distribution_dir/files"
cp -R "$NDS_FEED_STAGE/files" "$distribution_dir/files"
git -C "$distribution_dir" add --all files
if ! git -C "$distribution_dir" diff --cached --quiet; then
    git -C "$distribution_dir" commit -m 'Stage verified NDS runtime for Downloader'
fi
payload_revision=$(git -C "$distribution_dir" rev-parse HEAD)

python3 - "$NDS_FEED_STAGE/db.json" "$distribution_dir/db.json" "$payload_revision" <<'PY'
import hashlib, json, pathlib, re, sys
source, target, revision = sys.argv[1:]
assert re.fullmatch(r'[0-9a-f]{40}', revision)
database = json.loads(pathlib.Path(source).read_text())
root = pathlib.Path(target).parent
payload = root / 'files'
assert database['db_id'] == 'nds4mister'
assert set(database['files']) == {p.relative_to(payload).as_posix() for p in payload.rglob('*') if p.is_file()}
for name, entry in database['files'].items():
    data = (payload / name).read_bytes()
    assert len(data) == entry['size'] and hashlib.md5(data).hexdigest() == entry['hash'], name
# Pin every URL to the already committed payload; the feed moves only after it exists.
database['base_files_url'] = f'https://raw.githubusercontent.com/SplashDev88/NDS4MiSTer/{revision}/files/'
# Re-running for the same release should not create commits just to change the pin.
old_path = pathlib.Path(target)
if old_path.exists():
    old = json.loads(old_path.read_text())
    if {k: v for k, v in old.items() if k != 'base_files_url'} == {k: v for k, v in database.items() if k != 'base_files_url'}:
        database['base_files_url'] = old['base_files_url']
old_path.write_text(json.dumps(database, indent=2, sort_keys=True) + '\n')
PY
git -C "$distribution_dir" add db.json
if ! git -C "$distribution_dir" diff --cached --quiet; then
    git -C "$distribution_dir" commit -m 'Update NDS Downloader database'
fi
# Fast-forward only. A concurrent external update must be reviewed/retried, never overwritten.
git -C "$distribution_dir" push origin HEAD:refs/heads/downloader
