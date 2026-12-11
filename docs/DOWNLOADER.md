# Update All / MiSTer Downloader

Run **Scripts → update_all.sh** and press **Up** during the countdown. In
Settings, enable **Other Cores → Hybrid Cores → NDS4MiSTer**, then choose
**Save and Run**. Future runs pick up stable NDS4MiSTer releases automatically.

If you previously added `[nds4mister]` to `downloader.ini`, the menu already
shows NDS4MiSTer as enabled. Keep your existing entry, including `filter = all`.

For standalone MiSTer Downloader, use the following section in the SD card's
`/media/fat/downloader.ini`. Add it only if the section is missing.

```ini
[nds4mister]
db_url = https://raw.githubusercontent.com/SplashDev88/NDS4MiSTer/downloader/db.json
filter = all
```

Exit NDS with **System → Reboot**, then run **Scripts → update_all.sh**.
Keep MiSTer Downloader enabled in Update All. Running **Scripts → downloader.sh**
directly also works. Use the current updater; its launcher updates Downloader
automatically. If MiSTer or Linux was updated, reboot the MiSTer before running
**Scripts → NDS.sh**. A reboot also resolves “Cannot restore the running MiSTer
frontend” after the updater replaces the running menu executable.

This installs NDS on a new card or updates an existing installation. The feed
contains the complete stable runtime: launcher, FPGA core, host, renderer,
kernel support, movie support and licenses. The core stays in `Scripts/.NDS/`,
not `_Console`. No extra NDS updater script or BIOS is needed. Put your own
uncompressed games in `games/NDS/` as usual.

`filter = all` applies only to this section. If you enabled NDS through the
menu and use a global filter such as `filter = arcade`, it can exclude the
entire NDS package. Add `filter = all` under the existing `[nds4mister]`
section and run the updater again. The feed manages only `Scripts/NDS.sh` and
shipped files inside `Scripts/.NDS/`. It does not include ROMs, saves, button
mappings, saved preferences, `MiSTer.ini`, or RetroTINK profiles. The shipped
`defaults/NDS_speed.cfg` can update; user preferences still override it.

Back up saves and settings before updating. Do not launch NDS during an update.
If downloading is interrupted or Downloader reports an error, rerun the updater
before launching NDS. Files are checked against the feed's hashes, but replacing
the entire multi-file runtime is not one atomic operation. An unchanged release
does not need to be downloaded again.

## Maintaining the feed

The permanent database ID is `nds4mister`. Do not rename it: Downloader uses it
to track installed files. The generated `downloader` branch contains `db.json`
and the verified runtime under `files/`. Every download URL is pinned to a
payload commit. Source and workflows stay on `main`; no binaries are committed
there. The feed uses standard individual downloads and MD5 hashes as required
by Downloader's format. Only changed files need to be downloaded.

The source safety audit allows the generator's runtime paths only in commits
exclusive to the orphan `downloader` branch. Source history still rejects
binaries. Identity, secret and privacy scans continue across all branches.

The **Update NDS Downloader feed** workflow runs after publication of a stable
GitHub release. It resolves GitHub's latest stable release, verifies the runtime
asset's GitHub SHA256 digest and size, checks the package manifest and complete
support-file SHA256 inventory, rejects private paths and credentials in manifest
metadata (including nested fields), and publishes the `downloader` branch.
Drafts and prereleases do not advance the feed. Failed validation leaves the
previous feed intact. The workflow needs permission to push to `downloader`.
It commits the verified payload first, then pins the database to that commit,
and pushes both commits together without force. Monitor the workflow after
publishing a release.

For the initial feed, retries, or a release asset uploaded after publication,
run the workflow manually, or generate locally:

```sh
python3 -m unittest discover -s tools -p 'test_*downloader*.py'
python3 tools/build_downloader_database.py --latest \
  --payload-dir /tmp/nds-feed/files --output /tmp/nds-feed/db.json
NDS_FEED_STAGE=/tmp/nds-feed bash tools/publish_downloader_feed.sh
```

The generator also accepts `--archive`, `--version`, `--sha256` and `--timestamp`
for an independently verified local release ZIP. `--timestamp` is the release's
publication time in Unix seconds. Output is deterministic for a given release
and payload revision. `--revision` accepts the full payload commit ID. The
publisher replaces the staging branch URL with that immutable commit before
publishing. Use a new staging directory on every run.
Only stable `vMAJOR.MINOR.PATCH` tags and the standard standalone asset name are
accepted. A new install layout or new top-level runtime files require updating
the generator's path policy and tests before publication.

To exercise an actual Downloader checkout against an isolated SD-card tree:

```sh
python3 tools/test_downloader_integration.py \
  --downloader /path/to/Downloader_MiSTer \
  --update-all /path/to/Update_All_MiSTer \
  --archive /path/to/NDS4MiSTer_v1.0.6_Standalone.zip \
  --database /tmp/nds-feed/db.json
```

The integration test requires Linux, Python 3.12 or newer, and a test-only
`nds-feed.test` hostname mapped to `127.0.0.1` (for Docker, add
`--add-host nds-feed.test:127.0.0.1`). It uses temporary files and a local
HTTP server, disables Linux updates and reboots, and exercises installation,
upgrades, repeat runs, corrupt downloads and preservation of user files.

Archive summaries are intentionally unused. During validation against Downloader
2.4, a failed archive transfer could record new summary hashes without installing
the new files; a normal retry then skipped those files. Standard file downloads
passed the same failure-and-retry test.

Format references: [custom databases](https://github.com/MiSTer-devel/Downloader_MiSTer/blob/main/docs/custom-databases.md),
and [Update All](https://github.com/theypsilon/Update_All_MiSTer).
