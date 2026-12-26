#!/bin/bash
# Run before the swift-app-ios suite builds anything: can the selected Xcode
# build for the iOS Simulator? If not, print a `swift-app-ios-MISSING` line and
# exit 69, so the red is read as the node's problem and not the change's.
set -u
cd "$(dirname "$0")/.." || exit 2

node=$(hostname -s)
xcode=$(xcodebuild -version 2>/dev/null | head -n 1)
xcode="${xcode:-unknown Xcode} ($(xcode-select -p 2>/dev/null))"

missing() {
    echo "swift-app-ios-MISSING: iOS Simulator platform not usable on node $node with $xcode: $1;" \
        "install it in Xcode > Settings > Components or select an Xcode that has it"
    exit 69
}

sdk=$(xcrun --sdk iphonesimulator --show-sdk-version 2>/dev/null) || sdk=""
[ -n "$sdk" ] || missing "no iphonesimulator SDK"

# The SDK ships with Xcode even when the platform was never downloaded; only
# the destination list says so. Any other failure here is left to the build.
destinations=$(xcodebuild -showdestinations \
    -project ios_client/DJukeboxiOS/DJukeboxiOS.xcodeproj -scheme DJukeboxiOS \
    -derivedDataPath .build/dd-ios 2>&1)
error=$(grep -o 'iOS [0-9.]* is not installed' <<<"$destinations" | head -n 1)
[ -z "$error" ] || missing "$error"

echo "preflight ok: iOS Simulator $sdk on $node with $xcode"
