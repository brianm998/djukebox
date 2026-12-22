#!/bin/bash
# s1269: scripts/version.sh agrees with both Xcode projects and Info.plists, and
# fails when the Swift constant is missing or malformed.
set -euo pipefail
cd "$(dirname "$0")/../.."

fail() { echo "s1269: $*" >&2; exit 1; }

version=$(scripts/version.sh)

# pbxproj, then the number of target configurations in it: Debug and Release of
# the app, and on iOS of the Live Activity extension too
check_project() {
    local pbxproj=$1 configs=$2
    [[ $(grep -c "MARKETING_VERSION = " "$pbxproj") -eq $configs ]] || fail "$pbxproj: MARKETING_VERSION count"
    [[ $(grep -c "MARKETING_VERSION = $version;" "$pbxproj") -eq $configs ]] || fail "$pbxproj: MARKETING_VERSION"
    [[ $(grep -c "CURRENT_PROJECT_VERSION = " "$pbxproj") -eq $configs ]] || fail "$pbxproj: CURRENT_PROJECT_VERSION"
}
check_project ios_client/DJukeboxiOS/DJukeboxiOS.xcodeproj/project.pbxproj 4
check_project mac_client/DJukeboxMac/DJukeboxMac.xcodeproj/project.pbxproj 2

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

echo "s1269: ok ($version)"
