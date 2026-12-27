# Running the server as a launch agent

The server can run as a per-user launch agent (`com.brianm998.djukebox`) that
starts when you log in, instead of running `run_wifi_server.sh` by hand.

The installer builds the server once (release), copies the binary to
`~/Library/Application Support/DJukebox/bin`, signs it, writes
`~/Library/LaunchAgents/com.brianm998.djukebox.plist` and loads it. A branch
switch or `swift build` in a checkout does not change what the agent runs.

## Install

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

### With the Server Setup app

"DJukebox Server Setup" (`server_setup/`, in each release's
`DJukebox-Server-<version>.dmg`; `./release_darwin.sh --server` builds it) asks for the music folder and who may
connect, then runs the installer below from its own copy of the server. Open it
again to update an installed server, change those two settings or uninstall it.

### From a release tarball

No Xcode or checkout is needed:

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

Pull/update the checkout and run the installer again. It is safe to repeat; it
rebuilds, copies and signs the new version beside the old one, then unloads the
old agent, swaps the files and loads it again.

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
database is. Afterwards `run_wifi_server.sh` works as before. The Server Setup
app does the same from its first page.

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
