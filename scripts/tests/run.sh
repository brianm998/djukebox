#!/bin/bash
# Tests of the release pipeline (release_darwin.sh, release.yml, version.sh and
# check-warnings.sh), of the build gates (scripts/ci/) and of the iOS preflight. Needs macOS; Apple's tools are stubbed, so no credentials,
# Xcode build, keychain change or upload.
# Prints `test <name> ... ok|FAILED` and exits non-zero on any failure.
cd "$(dirname "$0")" || exit 2
status=0
for t in release/test_*.sh preflight/test_*.sh ci/test_*.sh; do
    name=$(basename "$t" .sh)
    if bash "$t" 2>&1; then
        echo "test ${name#test_} ... ok"
    else
        echo "test ${name#test_} ... FAILED"
        status=1
    fi
done
exit "$status"
