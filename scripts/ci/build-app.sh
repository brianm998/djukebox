#!/bin/bash
# The unsigned build of one app, as CI, the release check and MASON all do it,
# failing on a warning from this repository. Derived data is in the checkout's
# own .build (dd-ios, dd-mac), so builds in different checkouts on one machine
# do not share an Xcode build database. SYMROOT and OBJROOT keep it there even
# when Xcode is set to a custom build location.
#
# usage: scripts/ci/build-app.sh ios|mac
#        scripts/ci/build-app.sh --report ios|mac
#
# --report prints `test <app> app build ... ok|FAILED` for the last build, for
# the MASON suite, whose build phase does the work. With no passed build in this
# checkout it builds first: MASON's run of the command at the base commit skips
# the suite's build phase, in a fresh checkout.
source "$(dirname "$0")/lib.sh"

if [[ "${1:-}" == --report ]]; then
  app=${2:?usage: $0 --report ios|mac}
  if [[ ! -f "$root/.build/logs/app-$app.ok" ]]; then
    bash "$root/scripts/ci/build-app.sh" "$app" >&2 || true
  fi
  if [[ -f "$root/.build/logs/app-$app.ok" ]]; then
    echo "test $app app build ... ok"
    exit 0
  fi
  echo "test $app app build ... FAILED"
  exit 1
fi

case "${1:-}" in
  ios)
    dir=ios_client/DJukeboxiOS
    project=DJukeboxiOS.xcodeproj
    scheme=DJukeboxiOS
    destination='generic/platform=iOS Simulator'
    ;;
  mac)
    dir=mac_client/DJukeboxMac
    project=DJukeboxMac.xcodeproj
    scheme=DJukebox
    destination='platform=macOS'
    ;;
  *)
    echo "usage: $0 [--report] ios|mac" >&2
    exit 2
    ;;
esac
derived="$root/.build/dd-$1"
log="$root/.build/logs/app-$1.log"
mkdir -p "$root/.build/logs"

rm -f "$root/.build/logs/app-$1.ok"
forget_own_builds "$derived"
(cd "$dir" && xcodebuild build \
  -project "$project" \
  -scheme "$scheme" \
  -destination "$destination" \
  -derivedDataPath "$derived" \
  SYMROOT="$derived/Build/Products" \
  OBJROOT="$derived/Build/Intermediates.noindex" \
  CODE_SIGN_IDENTITY="" \
  CODE_SIGNING_REQUIRED=NO \
  CODE_SIGNING_ALLOWED=NO \
  -quiet) 2>&1 | tee "$log"
scripts/check-warnings.sh "$root" "$log"
touch "$root/.build/logs/app-$1.ok"
