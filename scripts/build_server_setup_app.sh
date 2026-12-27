#!/bin/bash
# Builds "DJukebox Server Setup.app" (universal) from server_setup/ and a server
# payload: a directory with the release tarball's layout (bin, scripts, launchd).
# The bundle is ad hoc signed; packaging signs it for release.
#
# usage: scripts/build_server_setup_app.sh --payload DIR --version X.Y.Z --build N [--out DIR]
#                                          [--allow-arm64-only]
#   The app is written to DIR/DJukebox Server Setup.app (default dist/).
#   --allow-arm64-only: if the universal build fails, build for Apple silicon alone.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd -P)"
NAME="DJukebox Server Setup"
PRODUCT=DJukeboxServerSetup
BUNDLE_ID=com.brianm998.djukebox.server-setup

die() { echo "error: $*" >&2; exit 1; }
usage() { echo "usage: $0 --payload DIR --version X.Y.Z --build N [--out DIR] [--allow-arm64-only]"; }

PAYLOAD=""
VERSION=""
BUILD=""
OUT="$ROOT/dist"
ALLOW_ARM64_ONLY=0
while [ $# -gt 0 ]; do
  case "$1" in
    --payload) [ $# -ge 2 ] || die "--payload needs a directory"; PAYLOAD="$2"; shift 2;;
    --version) [ $# -ge 2 ] || die "--version needs a value"; VERSION="$2"; shift 2;;
    --build) [ $# -ge 2 ] || die "--build needs a value"; BUILD="$2"; shift 2;;
    --out) [ $# -ge 2 ] || die "--out needs a directory"; OUT="$2"; shift 2;;
    --allow-arm64-only) ALLOW_ARM64_ONLY=1; shift;;
    -h|--help) usage; exit 0;;
    *) usage >&2; die "unknown option: $1";;
  esac
done
[ -n "$PAYLOAD" ] && [ -n "$VERSION" ] && [ -n "$BUILD" ] || { usage >&2; die "--payload, --version and --build are required"; }
[[ "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "--version must be X.Y.Z"
[[ "$BUILD" =~ ^[0-9]+(\.[0-9]+)*$ ]] || die "--build must be a number"

# the payload must be complete before anything is built
. "$ROOT/djukebox_server/scripts/server_payload.sh"
[ -x "$PAYLOAD/bin/Run" ] || die "the payload has no bin/Run: $PAYLOAD"
for f in $SERVER_PAYLOAD_SCRIPTS "$SERVER_PAYLOAD_TEMPLATE"; do
  [ -f "$PAYLOAD/$f" ] || die "the payload lacks $f: $PAYLOAD"
done

WORK="$(mktemp -d "${TMPDIR:-/tmp}/djukebox-setup.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT
APP="$WORK/$NAME.app"
RESOURCES="$APP/Contents/Resources"
mkdir -p "$APP/Contents/MacOS" "$RESOURCES/server/scripts" "$RESOURCES/server/launchd"

flags=(-c release --package-path "$ROOT/server_setup" --product "$PRODUCT")
arches="arm64 x86_64"
if ! swift build "${flags[@]}" --arch arm64 --arch x86_64; then
  [ "$ALLOW_ARM64_ONLY" -eq 1 ] \
    || die "the universal setup app build failed (--allow-arm64-only builds for Apple silicon alone)"
  echo "WARNING: the universal build failed; BUILDING ARM64 ONLY." >&2
  echo "WARNING: this setup app will not run on an Intel Mac." >&2
  arches=arm64
  swift build "${flags[@]}" --arch arm64
fi
for arch in $arches; do flags+=(--arch "$arch"); done
products="$(swift build "${flags[@]}" --show-bin-path)"
cp "$products/$PRODUCT" "$APP/Contents/MacOS/$PRODUCT"
archs="$(xcrun lipo -archs "$APP/Contents/MacOS/$PRODUCT")"
for arch in $arches; do
  case " $archs " in *" $arch "*) ;; *) die "the app was not built for $arch (got: $archs)";; esac
done

cp -R "$PAYLOAD/bin" "$RESOURCES/server/bin"
for f in $SERVER_PAYLOAD_SCRIPTS "$SERVER_PAYLOAD_TEMPLATE"; do
  cp -p "$PAYLOAD/$f" "$RESOURCES/server/$f"
done

iconset="$WORK/AppIcon.iconset"
mkdir "$iconset"
for size in 16 32 128 256 512; do
  sips -z "$size" "$size" "$ROOT/app_icon.png" --out "$iconset/icon_${size}x${size}.png" >/dev/null
  sips -z $((size * 2)) $((size * 2)) "$ROOT/app_icon.png" --out "$iconset/icon_${size}x${size}@2x.png" >/dev/null
done
iconutil -c icns -o "$RESOURCES/AppIcon.icns" "$iconset"

# the folder descriptions are for counting songs; NSAllowsLocalNetworking is for
# the GET /version that confirms the install
cat > "$APP/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key><string>en</string>
    <key>CFBundleExecutable</key><string>$PRODUCT</string>
    <key>CFBundleIconFile</key><string>AppIcon</string>
    <key>CFBundleIdentifier</key><string>$BUNDLE_ID</string>
    <key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
    <key>CFBundleName</key><string>$NAME</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>$VERSION</string>
    <key>CFBundleVersion</key><string>$BUILD</string>
    <key>LSMinimumSystemVersion</key><string>13.0</string>
    <key>NSHighResolutionCapable</key><true/>
    <key>NSPrincipalClass</key><string>NSApplication</string>
    <key>NSDesktopFolderUsageDescription</key><string>Setup counts the songs in the folder you choose.</string>
    <key>NSDocumentsFolderUsageDescription</key><string>Setup counts the songs in the folder you choose.</string>
    <key>NSDownloadsFolderUsageDescription</key><string>Setup counts the songs in the folder you choose.</string>
    <key>NSNetworkVolumesUsageDescription</key><string>Setup counts the songs in the folder you choose.</string>
    <key>NSRemovableVolumesUsageDescription</key><string>Setup counts the songs in the folder you choose.</string>
    <key>NSAppTransportSecurity</key>
    <dict><key>NSAllowsLocalNetworking</key><true/></dict>
</dict>
</plist>
EOF
plutil -lint "$APP/Contents/Info.plist" >/dev/null || die "Info.plist is invalid"

codesign --force --sign - "$APP" || die "cannot sign $NAME.app"

mkdir -p "$OUT"
rm -rf "$OUT/$NAME.app"
mv "$APP" "$OUT/$NAME.app"
echo "wrote $OUT/$NAME.app ($archs)"
