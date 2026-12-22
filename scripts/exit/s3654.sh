#!/bin/bash
# The player's state can be read while tracks change. The test only proves that
# under Thread Sanitizer, which the swift-common suite does not turn on.
set -euo pipefail
cd "$(dirname "$0")/../.."

log=$(mktemp)
trap 'rm -f "$log"' EXIT
# its own scratch path: instrumented objects must not mix with the ordinary build
TSAN_OPTIONS=halt_on_error=1 swift test --package-path DJukeboxCommon \
    --scratch-path DJukeboxCommon/.build/tsan --sanitize=thread \
    --filter MacAudioPlayerConcurrencyTests 2>&1 | tee "$log"
# a filter that matches nothing also exits 0
grep -q 'concurrentReadsWhileTracksAdvance() passed' "$log"
echo "s3654: ok"
