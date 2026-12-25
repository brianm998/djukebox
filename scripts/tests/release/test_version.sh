#!/bin/bash
# scripts/version.sh agrees with both Xcode projects and Info.plists, and
# fails when the Swift constant is missing or malformed.
set -euo pipefail
cd "$(dirname "$0")/../../.."

fail() { echo "version: $*" >&2; exit 1; }

version=$(scripts/version.sh)

# every configuration of every target carries the source version
for pbxproj in ios_client/DJukeboxiOS/DJukeboxiOS.xcodeproj/project.pbxproj \
               mac_client/DJukeboxMac/DJukeboxMac.xcodeproj/project.pbxproj; do
    found=$(grep "MARKETING_VERSION = " "$pbxproj") || fail "$pbxproj: no MARKETING_VERSION"
    grep -qvF "MARKETING_VERSION = $version;" <<<"$found" && fail "$pbxproj: MARKETING_VERSION differs"
    grep -q "CURRENT_PROJECT_VERSION = " "$pbxproj" || fail "$pbxproj: no CURRENT_PROJECT_VERSION"
done

for plist in ios_client/DJukeboxiOS/DJukeboxiOS/Info.plist \
             ios_client/DJukeboxiOS/DJukeboxLiveActivity/Info.plist \
             mac_client/DJukeboxMac/DJukeboxMac/Info.plist; do
    grep -qF '<string>$(MARKETING_VERSION)</string>' "$plist" || fail "$plist: short version"
    grep -qF '<string>$(CURRENT_PROJECT_VERSION)</string>' "$plist" || fail "$plist: build number"
done

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
dir="$tmp/DJukeboxCommon/Sources/DJukeboxCommon"
mkdir -p "$tmp/scripts" "$dir"
cp scripts/version.sh "$tmp/scripts/"
"$tmp/scripts/version.sh" >/dev/null 2>&1 && fail "accepted a missing Version.swift"
for bad in '' 'public static let current = "one"'; do
    echo "$bad" > "$dir/Version.swift"
    "$tmp/scripts/version.sh" >/dev/null 2>&1 && fail "accepted: '$bad'"
done


exit 0
