#!/bin/bash
# The release script refuses an App Store archive that does not declare
# ITSAppUsesNonExemptEncryption = false. No credentials, Xcode build or upload.
# The iOS archive needs signing stubs: s3639.sh checks its refusal.
set -euo pipefail
cd "$(dirname "$0")/../.."

fail() { echo "s3617: $*" >&2; exit 1; }

for plist in ios_client/DJukeboxiOS/DJukeboxiOS/Info.plist mac_client/DJukeboxMac/DJukeboxMac/Info.plist; do
  value="$(plutil -extract ITSAppUsesNonExemptEncryption xml1 -o - "$plist")" || fail "$plist: no key"
  case "$value" in *"<false/>"*) ;; *) fail "$plist: not the boolean false";; esac
done

dir="$(mktemp -d "${TMPDIR:-/tmp}/s3617.XXXXXX")"
trap 'rm -rf "$dir"' EXIT

# archives an app whose Info.plist holds $PLIST_ENTRY, and records each call
cat > "$dir/xcodebuild" <<'STUB'
#!/bin/bash
echo "$1" >> "$XCODE_CALLS"
[ "$1" = archive ] || exit 0
contents=""
archive=""
while [ $# -gt 0 ]; do
  case "$1" in
    -archivePath) archive="$2"; shift;;
    generic/platform=macOS) contents=Contents;;
  esac
  shift
done
app="$archive/Products/Applications/Stub.app/$contents"
mkdir -p "$app"
echo "<plist version=\"1.0\"><dict>$PLIST_ENTRY</dict></plist>" > "$app/Info.plist"
STUB
chmod +x "$dir/xcodebuild"
echo stub-key > "$dir/key.p8"

key="<key>ITSAppUsesNonExemptEncryption</key>"

release() { # target dry_run plist_entry
  : > "$dir/calls"
  env PATH="$dir:$PATH" XCODE_CALLS="$dir/calls" PLIST_ENTRY="$3" DRY_RUN="$2" \
    APPLE_API_KEY_ID=test-key APPLE_API_ISSUER_ID=test-issuer APPLE_API_KEY_PATH="$dir/key.p8" \
    APPLE_TEAM_ID=G3L75S65V9 VERSION=9.8.7 BUILD_NUMBER=42 \
    ./release_darwin.sh "$1" --dist "$dir/dist" > "$dir/output" 2>&1
}

for target in --mac-appstore; do
  for dry_run in true false; do
    for entry in "" "$key<true/>" "$key<string>false</string>"; do
      if release "$target" "$dry_run" "$entry"; then
        fail "$target DRY_RUN=$dry_run accepted '$entry'"
      fi
      grep -q "ITSAppUsesNonExemptEncryption must be the boolean false" "$dir/output" \
        || fail "$target DRY_RUN=$dry_run '$entry' failed for another reason: $(cat "$dir/output")"
      [ "$(cat "$dir/calls")" = archive ] || fail "$target '$entry' went on to export"
    done
    release "$target" "$dry_run" "$key<false/>" \
      || fail "$target DRY_RUN=$dry_run refused false: $(cat "$dir/output")"
  done
done

echo "s3617: ok"
