# 3931: The server also ships as a disk image with the setup app

## Decision
- Every release has `DJukebox-Server-<version>.dmg`, holding "DJukebox Server
  Setup.app", beside the tarball. The tarball stays for command-line installs.
- `release_darwin.sh --server` makes both from one signed payload, so they hold
  the same server. The app is signed with the Developer ID and hardened runtime;
  that signature seals the server's files and keeps their own signatures.
- The app and the image are each notarized and stapled, with the same code as
  the Mac app's image. `--unsigned` makes an ad hoc one that is not for release.
- The app is universal like the server; `--allow-arm64-only` covers both.
