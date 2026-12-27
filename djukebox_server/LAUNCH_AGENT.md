# Installing the DJukebox server

The server holds your music library and plays it. It runs on a Mac (macOS 13 or
later) as a per-user launch agent (`com.brianm998.djukebox`), so it starts each
time you log in. The disk image below is the normal way to install it; no
Terminal, Xcode or checkout is needed. For command-line use see
[release tarball](#install-from-a-release-tarball) and
[checkout](#install-from-a-checkout).

## Install from the disk image

1. Download `DJukebox-Server-<version>.dmg` from the release page and open it.
2. Open **DJukebox Server Setup**. You may want to drag it to Applications
   first: you use it again to update, change settings or uninstall.
3. **Where is your music?** Press **Choose Folder…** and pick the folder that
   holds it. The app counts the songs it finds. Press **Continue**.
4. **Who can connect?**
   - **Only this Mac**: nothing else on your network can reach the server.
   - **Other devices on my network**: phones, tablets and other computers can
     use it, each one paired first.
5. Check the summary and press **Install**. macOS may ask for permission to
   reach your music folder or your network; choose **Allow**. The app waits for
   the server for up to five minutes, so there is time to answer.
6. **Your server is running** means it is done. If it says something else, it
   also says what to do, and **Copy Output** copies the details.

To play music, open the DJukebox app (`DJukebox-<version>.dmg`, from the same
release) on this Mac. It connects without pairing.

## Pair a phone or another computer

This needs **Other devices on my network**, and a device on the same network.

1. Keep the DJukebox app open on the server's Mac.
2. Open DJukebox on the new device. It finds the server and asks to pair.
3. On the Mac, "… wants to pair" appears. Press **Allow**.
4. Type the 6-digit code the Mac shows into the new device and press **Pair**.

A request lasts five minutes. A device that is already paired can approve new
ones too. **Devices**, beside the version number in the app, lists paired
devices and removes them.

## Your music

Point the server at a folder of audio files. No `.json` files are needed. It
reads `.mp3`, `.m4a`, `.aac`, `.flac`, `.wav`, `.aif` and `.aiff` files, in
subfolders too. Hidden files and copy-protected files are skipped.

Titles, artists and albums come from each file's tags. Where a tag is missing,
they are taken from the file name (`Artist=Album=Track=Title` or
`Artist=Title`) or from `Artist/Album/` folders.

The first scan reads every file, so a large library takes a while, especially on
a slow disk. The server runs during the scan and songs appear in batches: choose
**Refresh Tracks** in the app to see the latest. The folder is scanned when the
server starts, so after adding music, log out and in (or press **Update** in
Server Setup).

## Update, change settings, uninstall

Open DJukebox Server Setup again. With a server installed, its first page shows
the music folder, who can connect, the installed version and whether the server
is running.

- **Update**: download the newer `DJukebox-Server-<version>.dmg`, open the app in
  it, press **Update**, check the summary and press **Update** again. Play
  history and paired devices are kept. It asks before installing an older server
  over a newer one. **Updating the Mac or iOS app does not update the server.**
- **Change Settings…**: choose the music folder and who can connect again, then
  press **Update**. This also installs the server inside the app you opened.
- **Uninstall…**: removes the server so that it no longer starts at login. The
  database (play history and paired devices), the logs and your music are kept.

The database is `~/Library/Application Support/DJukebox/db.sqlite` on a Mac
first installed this way.

## Install from a release tarball

For command-line use. No Xcode or checkout is needed:

```
tar -xzf djukebox-server-macos-<version>.tar.gz
djukebox-server-macos-<version>/scripts/install_launch_agent.sh \
    --music-dir /path/to/music --new-db
```

A first install from a tarball needs `--music-dir`, and has no old play history
unless `--history-dir` names one.

The installer sees `bin/Run` beside `scripts/`, skips the build and keeps the
release signatures. A first install's default database is
`~/Library/Application Support/DJukebox/db.sqlite`; leave `--new-db` off once it
exists, and pass `--db` to use a database from a checkout. To try the
server without installing it, run
`djukebox-server-macos-<version>/bin/Run serve -H 0.0.0.0 -p 8080` with
`DJUKEBOX_MUSIC_DIR` and `DJUKEBOX_DB_PATH` set.

## Install from a checkout

The installer builds the server once (release), copies the binary to
`~/Library/Application Support/DJukebox/bin`, signs it, writes
`~/Library/LaunchAgents/com.brianm998.djukebox.plist` and loads it. A branch
switch or `swift build` in a checkout does not change what the agent runs.

1. **Stop the hand-started server first.** While the agent is installed,
   `run_wifi_server.sh` cannot also use port 8080. The installer refuses to
   continue (and does not kill anything) if something listens on the port.
2. **Run the installer from the main checkout**, the one holding the real
   `djukebox_server/db.sqlite`:

   ```
   djukebox_server/scripts/install_launch_agent.sh
   ```

   The database stays where it is (it is not copied), so that checkout must
   not be moved or deleted. A missing database is an error unless you pass
   `--new-db`.

## Installer options

Options: `--db`, `--music-dir` (a first source install defaults to `/qp/mp3/`),
`--history-dir` (a first source install defaults to `/qp/mp3/playing_history`;
`""` means none), `--port` (8080), `--network lan|local` (`lan`, the default,
binds `0.0.0.0`; `local` binds `127.0.0.1`, this Mac only), `--start-timeout`
(seconds to wait for the server to listen, default 60), `--sign-identity`
(default for a source install `-`, ad hoc; a tarball install does not re-sign
unless this is given), `--prebuilt DIR` (install `DIR/bin` without building),
`--new-db`, `--dry-run DIR` (only writes the plist into
`DIR`; no build, no launchctl). The defaults apply to a first install; after
that see [Upgrade](#upgrade).

Exit status: 0 installed, 3 the port is in use, 4 the database is missing, 5 the
server did not start listening in time, 1 any other failure.

A first install that fails after loading the agent stays installed, and launchd
keeps trying. If its database was never created, running the installer again may
still create it, with or without `--new-db`.

The agent sets `DJUKEBOX_REQUIRE_MUSIC_DIR=1`: if the music directory is
missing or empty (for example the USB volume is not mounted yet at login) the
server logs the path and exits non-zero, and launchd retries every 10 seconds.

## Bonjour and legacy history

A server bound to this Mac only (`serve -H 127.0.0.1`, or `::1`) does not
advertise itself over Bonjour, since no other machine could reach it. The agent
(unless installed with `--network local`) and `run_wifi_server.sh` bind
`0.0.0.0` and are advertised.

`DJUKEBOX_HISTORY_DIR` names the old `.txt` play history, imported once
(default `/qp/mp3/playing_history`). For a server started by hand, set it to an
empty string (`DJUKEBOX_HISTORY_DIR=`) if there is none. A folder named at a
later start is still imported.

## Upgrade

This and the sections on restarting and uninstalling below are the command-line
way; with the disk image, see
[Update, change settings, uninstall](#update-change-settings-uninstall).

Pull/update the checkout (or extract a newer tarball) and run the installer
again. It is safe to repeat; it prepares the new version beside the old one (from
a checkout it first rebuilds and signs it), then unloads the old agent, swaps the
files and loads it again.

The music folder, history folder, database, port and network choice are taken
from the installed plist, as are the `DJUKEBOX_APNS_*` values and
`DJUKEBOX_ALLOWED_HOSTS`. Pass an option only to change that setting. If the
installed database is missing (say its disk is not mounted) the installer stops,
even with `--new-db`; pass `--db` to choose another.

If anything fails, the previous version is left (or put back) and reloaded,
including when the new one does not listen on its port within 60 seconds (or
`--start-timeout`; answering a macOS permission prompt can use up that time).

**Updating the app does not update the server.** Installing a new Mac or iOS app
leaves the server that is already installed running, with its old bugs. Update
the server on its own Mac as above (or install a newer release tarball).

To check which build is running:

```
curl http://localhost:8080/version
```

`commit` and `date` (UTC) say which source it was built from, `build` is the
release's build number (source installs have none), and the server logs the same
on its startup line. They come from `bin/build-info.json`, written when the server
is installed or packaged. An answer without them is from a server older than this
feature or one run straight from a checkout; a 404 is a much older server. A
released app also shows a notice beside its version when the server is older.

## Status, restart, logs

```
launchctl print gui/$(id -u)/com.brianm998.djukebox
launchctl kickstart -k gui/$(id -u)/com.brianm998.djukebox
tail -f ~/Library/Logs/djukebox/server.log
```

The log is **not rotated**; trim or delete it occasionally.

## Uninstall / going back to running by hand

```
djukebox_server/scripts/uninstall_launch_agent.sh
```

This boots out the agent and removes the plist and the installed `bin`
directory. The database and logs are kept, and the script prints where the
database is. Afterwards `run_wifi_server.sh` works as before. From a tarball,
run its `scripts/uninstall_launch_agent.sh`.

## Live Activity push (APNs)

With the iOS app in server mode the app is suspended in the background, so the
server updates the lock-screen Live Activity itself: it sends an APNs push on
every track change, pause or queue edit. It needs an APNs auth key (.p8) for the
Apple developer team. One key works for every app on the team, in sandbox and
production. Set these in the installed plist,
`~/Library/LaunchAgents/com.brianm998.djukebox.plist` (commented-out examples are
in `launchd/com.brianm998.djukebox.plist.template`; running the installer again
keeps the values), or in the environment of a server started by hand:

| Variable | Meaning |
| --- | --- |
| `DJUKEBOX_APNS_KEY_FILE` | path to the `.p8` file |
| `DJUKEBOX_APNS_KEY_ID` | the key's id |
| `DJUKEBOX_APNS_TEAM_ID` | the Apple developer team id |
| `DJUKEBOX_APNS_ENV` | `sandbox` (default) or `production` |
| `DJUKEBOX_APNS_BUNDLE_ID` | the app's bundle id, default `com.brianm998.djukebox.mac`; the push topic is `<bundle>.push-type.liveactivity` |

If the first three are not all set the server logs once that Live Activity push
is off and carries on. Never commit the `.p8`; its path comes only from the
environment. Use `sandbox` for development builds of the app and `production` for
TestFlight / App Store builds.

**A server that pushes to TestFlight or App Store builds needs
`DJUKEBOX_APNS_ENV=production`.** Those builds are signed with the production
push entitlement, so APNs refuses their tokens at the default sandbox.

## Host names the server answers to

To keep web pages off the server, a request is refused (403) unless its `Host`
is an IP address, this machine's host name, a name with no dot, or a name ending
`.local`, `.lan`, `.home.arpa` or `.internal`. If clients connect by another name
(a VPN's DNS name, say), list it in `DJUKEBOX_ALLOWED_HOSTS` (comma-separated),
set the same way as the variables above; running the installer again keeps it.

## macOS notes

- The first run may show prompts for **Local Network** access (Bonjour
  advertising) and for the **external volume**. A server started from Terminal
  did not need its own grants. With ad hoc signing the prompts can come back
  after a rebuild; install with `--sign-identity "<development certificate>"`
  to keep them.
- Launch agents start at **login**, not at boot.
