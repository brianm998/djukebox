#!/bin/bash
# The gates CI and the MASON suites share (scripts/ci/), run in a throwaway
# repository with swift and xcodebuild stubbed: a warning fails a build and
# still fails the next one, a rewritten Package.resolved fails, and so does a
# MARKETING_VERSION that disagrees with the source.
set -uo pipefail
cd "$(dirname "$0")/../../.." || exit 2

out=""
fail() { echo "ci_scripts: $*" >&2; echo "$out" >&2; exit 1; }
run() { out=$(bash "$@" 2>&1); status=$?; }

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
repo=$(cd "$tmp" && pwd -P)/repo
mkdir -p "$repo/scripts" "$repo/pkg" "$repo/mac_client/DJukeboxMac/DJukeboxMac.xcodeproj" \
  "$repo/ios_client/DJukeboxiOS/DJukeboxiOS.xcodeproj" \
  "$repo/DJukeboxCommon/Sources/DJukeboxCommon" "$tmp/bin"
cp -R scripts/ci scripts/check-warnings.sh scripts/version.sh "$repo/scripts/"
echo '    public static let current = "1.2.3"' > "$repo/DJukeboxCommon/Sources/DJukeboxCommon/Version.swift"
touch "$repo/pkg/Package.swift"
echo pinned > "$repo/pkg/Package.resolved"
git -C "$repo" init -q && git -C "$repo" add pkg || fail "no throwaway repository"

# Like the compilers: warns only when it compiles, that is when the
# intermediates of the thing built are not there.
cat > "$tmp/bin/compile" <<'STUB'
#!/bin/bash
[ -d "$1" ] && exit 0
mkdir -p "$1"
[ -z "${STUB_WARNING:-}" ] || echo "$STUB_REPO/$STUB_WARNING"
STUB
cat > "$tmp/bin/swift" <<'STUB'
#!/bin/bash
[ "$1" = build ] || exit 0
[ -z "${STUB_RESOLVE:-}" ] || echo moved > Package.resolved
compile "$PWD/.build/out/Intermediates.noindex/pkg.build"
STUB
cat > "$tmp/bin/xcodebuild" <<'STUB'
#!/bin/bash
for a in "$@"; do case "$a" in OBJROOT=*) objroot=${a#OBJROOT=} ;; esac; done
compile "$objroot/DJukeboxMac.build"
STUB
chmod +x "$tmp/bin/"*
export PATH="$tmp/bin:$PATH" STUB_REPO="$repo"

export STUB_WARNING="pkg/A.swift:1:2: warning: unused"
for attempt in first warm; do
  run "$repo/scripts/ci/test-package.sh" --build pkg
  [ "$status" != 0 ] || fail "package, $attempt build: passed a warning"
  run "$repo/scripts/ci/build-app.sh" mac
  [ "$status" != 0 ] || fail "app, $attempt build: passed a warning"
  run "$repo/scripts/ci/build-app.sh" --report mac
  [ "$status" != 0 ] && grep -qx 'test mac app build ... FAILED' <<<"$out" || fail "app, $attempt: reported ok"
done

export STUB_WARNING=""
run "$repo/scripts/ci/test-package.sh" pkg
[ "$status" = 0 ] || fail "clean package: exit $status"
run "$repo/scripts/ci/build-app.sh" mac
[ "$status" = 0 ] || fail "clean app: exit $status"
run "$repo/scripts/ci/build-app.sh" --report mac
grep -qx 'test mac app build ... ok' <<<"$out" || fail "clean app: not reported ok"

STUB_RESOLVE=1 run "$repo/scripts/ci/test-package.sh" --build pkg
[ "$status" != 0 ] && grep -q 'changed Package.resolved' <<<"$out" || fail "passed a rewritten Package.resolved"

pbxproj() { echo "  MARKETING_VERSION = $2;" > "$repo/$1/project.pbxproj"; }
pbxproj ios_client/DJukeboxiOS/DJukeboxiOS.xcodeproj 1.2.3
pbxproj mac_client/DJukeboxMac/DJukeboxMac.xcodeproj 1.2.3
run "$repo/scripts/ci/check-version.sh"
[ "$status" = 0 ] || fail "matching versions: exit $status"
pbxproj mac_client/DJukeboxMac/DJukeboxMac.xcodeproj 1.2.4
run "$repo/scripts/ci/check-version.sh"
[ "$status" != 0 ] || fail "passed a MARKETING_VERSION mismatch"

exit 0
