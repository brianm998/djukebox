#!/bin/bash
# The swift-client suite command, as .mason/mason.toml has it, run with swift,
# xcodebuild and xcrun stubbed: it builds when the iOS Simulator platform is
# there, and stops at a swift-client-MISSING line when it is not.
set -uo pipefail
cd "$(dirname "$0")/../../.." || exit 2

fail() { echo "ios_simulator: $*" >&2; echo "$out" >&2; exit 1; }

command=$(sed -n "/^\[suite\.swift-client\]/,/^parser/s/^command = '''\(.*\)'''$/\1/p" .mason/mason.toml)
out=""
[ -n "$command" ] || fail "no swift-client command in .mason/mason.toml"

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
export STUB_LOG="$tmp/calls"
export PATH="$PWD/scripts/tests/preflight/stubs:$PATH"

run() { : > "$STUB_LOG"; out=$(bash -c "$command" 2>&1); status=$?; }

# present
STUB_SDK_VERSION=26.1 run
[ "$status" = 0 ] || fail "present: exit $status"
grep -q -- '-MISSING' <<<"$out" && fail "present: reported missing"
grep -qF "on $(hostname -s) with Xcode 26.1.1" <<<"$out" || fail "present: node not named"
grep -q '^xcodebuild build .*iOS Simulator' "$STUB_LOG" || fail "present: iOS app not built"

# platform not downloaded, then no SDK at all
for case in "26.1 1" " "; do
    read -r sdk platform_missing <<<"$case"
    STUB_SDK_VERSION="$sdk" STUB_PLATFORM_MISSING="$platform_missing" run
    [ "$status" = 69 ] || fail "missing '$case': exit $status"
    [ "$(grep -c '^swift-client-MISSING: ' <<<"$out")" = 1 ] || fail "missing '$case': no single MISSING line"
    grep -qF "iOS Simulator platform not usable on node $(hostname -s) with Xcode 26.1.1" <<<"$out" \
        || fail "missing '$case': node, platform or Xcode not named"
    grep -qE '^(swift |xcodebuild build)' "$STUB_LOG" && fail "missing '$case': built anyway"
done

exit 0
