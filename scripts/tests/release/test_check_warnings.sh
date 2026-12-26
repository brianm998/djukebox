#!/bin/bash
# CI's warning gate (scripts/check-warnings.sh): fails on a warning from this
# repository, passes on a dependency's.
set -euo pipefail
cd "$(dirname "$0")/../../.."

T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT
check() { bash scripts/check-warnings.sh /ws "$T/log" >/dev/null 2>&1; }
fail() { echo "check_warnings: $1" >&2; exit 1; }

printf '%s\n' \
  '/ws/DJukeboxClient/.build/checkouts/x/A.swift:1:2: warning: theirs' \
  '/ws/.build/dd-ios/SourcePackages/checkouts/x/A.swift:1:2: warning: theirs' \
  '/elsewhere/B.swift:1:2: warning: theirs' \
  "warning: 'vapor': theirs" \
  '2026-01-01 appintentsmetadataprocessor[1:2] warning: Metadata extraction skipped' \
  >"$T/log"
check || fail "a dependency's warning failed the gate"

for line in \
  '/ws/DJukeboxClient/Sources/A.swift:1:2: warning: ours' \
  '/ws/ios_client/P.xcodeproj: warning: ours' \
  "warning: 'djukebox_server': ours" \
  "warning: 'realdata': ours"; do
  echo "$line" >"$T/log"
  if check; then fail "passed: $line"; fi
done

printf '/ws/djukebox_server/A.swift:1:2: \033[0;1;33mwarning: \033[1;39mours\033[0m\n' >"$T/log"
if check; then fail "passed a coloured warning"; fi
