#!/bin/bash
# build_server_setup_app.sh bundles the whole server payload and asks for a
# universal app. swift, lipo (through xcrun) and codesign are stubbed.
set -euo pipefail
cd "$(dirname "$0")/../../.."

fail() { echo "server_setup_app: $*" >&2; exit 1; }

build=scripts/build_server_setup_app.sh
server=djukebox_server
/bin/bash -n "$build" || fail "syntax"
[[ -x "$build" ]] || fail "$build is not executable"

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
payload="$tmp/pay load"
mkdir -p "$payload/scripts" "$payload/launchd" "$payload/bin/stub.bundle" "$tmp/bin" "$tmp/built"
printf '#!/bin/sh\n' > "$payload/bin/Run"
chmod +x "$payload/bin/Run"
. "$server/scripts/server_payload.sh"
touch "$payload/bin/$SERVER_PAYLOAD_DYLIB"
for f in $SERVER_PAYLOAD_SCRIPTS "$SERVER_PAYLOAD_TEMPLATE"; do cp -p "$server/$f" "$payload/$f"; done

echo app > "$tmp/built/DJukeboxServerSetup"
cat > "$tmp/bin/swift" <<'STUB'
#!/bin/sh
echo "$*" >> "$STUB_CALLS"
[ -z "${STUB_NO_UNIVERSAL:-}" ] || case "$*" in *x86_64*) exit 1;; esac
case "$*" in *--show-bin-path*) echo "$STUB_BUILT";; esac
STUB
cat > "$tmp/bin/xcrun" <<'STUB'
#!/bin/sh
echo "${STUB_ARCHS:-x86_64 arm64}"
STUB
printf '#!/bin/sh\nexit 0\n' > "$tmp/bin/codesign"
chmod +x "$tmp/bin/"*
export PATH="$tmp/bin:$PATH" STUB_CALLS="$tmp/calls" STUB_BUILT="$tmp/built"

run() { out=$("$build" "$@" 2>&1); }
run --payload "$payload" --version 9.8.7 --build 42.1 --out "$tmp/out dir" || fail "build failed: $out"
app="$tmp/out dir/DJukebox Server Setup.app"
[[ $(head -1 "$tmp/calls") == *"--arch arm64 --arch x86_64"* ]] || fail "not universal: $(cat "$tmp/calls")"
for f in Contents/MacOS/DJukeboxServerSetup Contents/Resources/AppIcon.icns \
         Contents/Resources/server/bin/stub.bundle "Contents/Resources/server/bin/$SERVER_PAYLOAD_DYLIB"; do
    [[ -e "$app/$f" ]] || fail "the app lacks $f"
done
for f in bin/Run $SERVER_PAYLOAD_SCRIPTS "$SERVER_PAYLOAD_TEMPLATE"; do
    cmp -s "$payload/$f" "$app/Contents/Resources/server/$f" || fail "payload file missing or changed: $f"
done
[[ -x "$app/Contents/Resources/server/bin/Run" ]] || fail "Run lost its executable bit"
value() { plutil -extract "$1" raw -o - "$app/Contents/Info.plist"; }
[[ $(value CFBundleIdentifier) == com.brianm998.djukebox.server-setup ]] || fail "bundle id"
[[ $(value CFBundleShortVersionString) == 9.8.7 && $(value CFBundleVersion) == 42.1 ]] || fail "version"
[[ $(value CFBundleExecutable) == DJukeboxServerSetup ]] || fail "executable name"
! grep -q app-sandbox "$app/Contents/Info.plist" || fail "sandboxed"

STUB_ARCHS=arm64 run --payload "$payload" --version 1.0.0 --build 1 --out "$tmp/thin" \
    && fail "an arm64-only app passed"
[[ "$out" == *"not built for x86_64"* && ! -e "$tmp/thin/DJukebox Server Setup.app" ]] || fail "thin app: $out"
STUB_NO_UNIVERSAL=1 STUB_ARCHS=arm64 run --payload "$payload" --version 1.0.0 --build 1 --out "$tmp/fail" \
    && fail "a failed universal build passed"
[[ "$out" == *"universal setup app build failed"* ]] || fail "universal failure: $out"
STUB_NO_UNIVERSAL=1 STUB_ARCHS=arm64 run --payload "$payload" --version 1.0.0 --build 1 --out "$tmp/arm" \
    --allow-arm64-only || fail "--allow-arm64-only: $out"
[[ "$out" == *"BUILDING ARM64 ONLY"* && -d "$tmp/arm/DJukebox Server Setup.app" ]] || fail "arm64 fallback: $out"
run --payload "$payload" --version 1.0 --build 1 && fail "bad version accepted"
run --payload "$payload" --build 1 && fail "missing version accepted"
for f in bin/Run $SERVER_PAYLOAD_SCRIPTS "$SERVER_PAYLOAD_TEMPLATE"; do
    mv "$payload/$f" "$tmp/aside"
    run --payload "$payload" --version 1.0.0 --build 1 --out "$tmp/partial" && fail "payload without $f passed"
    [[ "$out" == *"$f"* ]] || fail "missing $f not named: $out"
    mv "$tmp/aside" "$payload/$f"
done
exit 0
