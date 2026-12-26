#!/bin/bash
# `build-app.sh --report` in a checkout where nothing was built yet, as MASON
# runs it at the base commit: it builds and reports that build's result.
# xcodebuild is stubbed, in a throwaway repository.
set -uo pipefail
cd "$(dirname "$0")/../../.." || exit 2

out=""
fail() { echo "app_report: $*" >&2; echo "$out" >&2; exit 1; }

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
repo=$(cd "$tmp" && pwd -P)/repo
mkdir -p "$repo/scripts" "$repo/ios_client/DJukeboxiOS" "$tmp/bin"
cp -R scripts/ci scripts/check-warnings.sh "$repo/scripts/"
printf '#!/bin/bash\nexit "${STUB_STATUS:-0}"\n' > "$tmp/bin/xcodebuild"
chmod +x "$tmp/bin/xcodebuild"
export PATH="$tmp/bin:$PATH"

out=$(STUB_STATUS=65 bash "$repo/scripts/ci/build-app.sh" --report ios 2>&1) && fail "failing build: exit 0"
grep -qx 'test ios app build ... FAILED' <<<"$out" || fail "failing build: not reported FAILED"

out=$(bash "$repo/scripts/ci/build-app.sh" --report ios 2>&1) || fail "nothing built yet: exit $?"
grep -qx 'test ios app build ... ok' <<<"$out" || fail "nothing built yet: not reported ok"

exit 0
