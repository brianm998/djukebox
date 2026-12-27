#!/bin/bash
# The server payload installs from an extracted tarball without building, the
# release's dmg holds the same server, and a failed universal build fails the
# release. Dry runs: nothing is built or signed (a dmg of stubs is made).
set -euo pipefail
cd "$(dirname "$0")/../../.."

fail() { echo "payload_install: $*" >&2; exit 1; }

server=djukebox_server
payload=$server/scripts/server_payload.sh
installer=$server/scripts/install_launch_agent.sh

for f in release_darwin.sh "$installer" "$server/scripts/uninstall_launch_agent.sh" "$payload"; do
    /bin/bash -n "$f" || fail "$f: syntax"
done
[[ -x release_darwin.sh ]] || fail "release_darwin.sh is not executable"
plutil -lint "$server/launchd/com.brianm998.djukebox.plist.template" >/dev/null || fail "plist template"

# an extracted tarball installs without building (stub binary, dry run only)
tmp=$(mktemp -d)
trap 'hdiutil detach "$tmp/mnt" -force >/dev/null 2>&1 || true; rm -rf "$tmp"' EXIT
root="$tmp/payload"
products="$tmp/products"
mkdir -p "$root/scripts" "$root/launchd" "$products/stub.bundle" "$tmp/out"
printf '#!/bin/sh\n' > "$products/Run"
chmod +x "$products/Run"
touch "$products/libswiftCompatibilitySpan.dylib"
echo '{"commit":"abc1234","date":"2026-12-21T10:00:00Z"}' > "$products/build-info.json"
(
    . "$payload"
    server_payload_stage "$products" "$root/bin" prebuilt
    cp "$server/$SERVER_PAYLOAD_TEMPLATE" "$root/$SERVER_PAYLOAD_TEMPLATE"
    for f in $SERVER_PAYLOAD_SCRIPTS; do cp "$server/$f" "$root/$f"; done
)
for f in bin/Run bin/stub.bundle bin/libswiftCompatibilitySpan.dylib; do
    [[ -e "$root/$f" ]] || fail "payload lacks $f"
done
cmp -s "$products/build-info.json" "$root/bin/build-info.json" || fail "payload lost its build-info.json"
# a home with no installed agent, whatever this Mac has
mkdir "$tmp/home"
dry_run() { local script=$1; shift; HOME="$tmp/home" "$script" --new-db "$@" --dry-run "$tmp/out"; }
tarball="$root/scripts/install_launch_agent.sh"
out=$(dry_run "$tarball" 2>&1) && fail "first tarball install passed without --music-dir"
[[ "$out" == *"needs --music-dir"* ]] || fail "missing --music-dir message: $out"
out=$(dry_run "$tarball" --music-dir "$tmp") || fail "tarball dry run failed"
[[ "$out" == *"network: lan"* ]] || fail "tarball network default: $out"
[[ "$out" == *"(no build)"* ]] || fail "tarball install would build: $out"
[[ "$out" == *"keep the signatures"* ]] || fail "tarball install would re-sign: $out"
[[ "$out" == *"Application Support/DJukebox/db.sqlite"* ]] || fail "tarball database default: $out"
out=$(dry_run "$tarball" --music-dir "$tmp" --sign-identity X)
[[ "$out" == *"(identity: X)"* ]] || fail "--sign-identity ignored: $out"
out=$(dry_run "$installer")
[[ "$out" == *"swift build"* && "$out" == *"(identity: -)"* ]] || fail "source install changed: $out"

# the release tarball carries a build-info file for this commit (stubbed build)
mkdir "$tmp/ok" "$tmp/built"
printf '#!/bin/sh\n' > "$tmp/built/Run"
chmod +x "$tmp/built/Run"
printf '#!/bin/sh\ncase "$*" in *--show-bin-path*) echo "%s";; esac\n' "$tmp/built" > "$tmp/ok/swift"
echo app > "$tmp/built/DJukeboxServerSetup"
chmod +x "$tmp/built/DJukeboxServerSetup"
# lipo -archs is the one xcrun answer the release scripts read
printf '#!/bin/sh\necho x86_64 arm64\n' > "$tmp/ok/xcrun"
printf '#!/bin/sh\nexit 0\n' > "$tmp/ok/codesign"
chmod +x "$tmp/ok/swift" "$tmp/ok/xcrun" "$tmp/ok/codesign"
PATH="$tmp/ok:$PATH" VERSION=9.8.7 BUILD_NUMBER=42 \
    ./release_darwin.sh --server --unsigned --dist "$tmp/release" >/dev/null 2>&1 \
    || fail "stubbed server release failed"
if commit=$(git rev-parse --short HEAD 2>/dev/null); then
    name=djukebox-server-macos-9.8.7
    info=$(tar -xzOf "$tmp/release/$name.tar.gz" "$name/bin/build-info.json") \
        || fail "tarball lacks build-info.json"
    [[ "$info" == '{"build":"42","commit":"'"$commit"'","date":"'????-??-??T??:??:??Z'"}' ]] \
        || fail "tarball build-info.json: $info"
fi

# the dmg holds the setup app, with the very server the tarball has
dmg="$tmp/release/DJukebox-Server-9.8.7.dmg"
[[ -f "$dmg" ]] || fail "no server dmg"
mkdir "$tmp/mnt" "$tmp/untar"
hdiutil attach "$dmg" -nobrowse -readonly -mountpoint "$tmp/mnt" >/dev/null || fail "the dmg does not mount"
app="$tmp/mnt/DJukebox Server Setup.app"
[[ -x "$app/Contents/MacOS/DJukeboxServerSetup" ]] || fail "the dmg lacks the setup app"
tar -xzf "$tmp/release/djukebox-server-macos-9.8.7.tar.gz" -C "$tmp/untar"
diff -r "$tmp/untar/djukebox-server-macos-9.8.7" "$app/Contents/Resources/server" \
    || fail "the app's server differs from the tarball's"
hdiutil detach "$tmp/mnt" >/dev/null || fail "cannot detach the dmg"

# a failed universal build fails the release, unless --allow-arm64-only
mkdir "$tmp/stub"
cat > "$tmp/stub/swift" <<'STUB'
#!/bin/sh
echo "$*" >> "$SWIFT_CALLS"
exit 1
STUB
chmod +x "$tmp/stub/swift"
# the options to add; leaves the output in $out and the swift calls in $tmp/calls
failed_build() {
    rm -f "$tmp/calls"
    out=$(PATH="$tmp/stub:$PATH" SWIFT_CALLS="$tmp/calls" \
        ./release_darwin.sh --server --unsigned --dist "$tmp/dist" "$@" 2>&1) \
        && fail "release_darwin.sh $*: passed with a failing build"
    return 0
}
failed_build
[[ "$out" == *"universal server build failed"* ]] || fail "universal failure: $out"
[[ $(wc -l < "$tmp/calls") -eq 1 ]] || fail "built again after the universal build failed"
failed_build --allow-arm64-only
[[ $(wc -l < "$tmp/calls") -eq 2 ]] || fail "--allow-arm64-only did not retry"
sed -n 2p "$tmp/calls" | grep -q x86_64 && fail "--allow-arm64-only retried with x86_64"

exit 0
