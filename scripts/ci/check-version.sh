#!/bin/bash
# The Xcode projects' MARKETING_VERSION must agree with scripts/version.sh.
#
# usage: scripts/ci/check-version.sh
source "$(dirname "$0")/lib.sh"

V=$(scripts/version.sh)
status=0
for P in ios_client/DJukeboxiOS/DJukeboxiOS.xcodeproj/project.pbxproj \
         mac_client/DJukeboxMac/DJukeboxMac.xcodeproj/project.pbxproj; do
  FOUND=$(sed -n 's/^[[:space:]]*MARKETING_VERSION = "\{0,1\}\([^";]*\)"\{0,1\};.*/\1/p' "$P")
  if [[ -z "$FOUND" ]]; then
    echo "::error file=$P::MARKETING_VERSION is not set"
    status=1
  elif grep -qvxF "$V" <<<"$FOUND"; then
    echo "::error file=$P::MARKETING_VERSION ($(echo $FOUND)) differs from scripts/version.sh ($V)"
    status=1
  fi
done
[[ $status != 0 ]] || echo "MARKETING_VERSION is $V in both apps"
exit $status
