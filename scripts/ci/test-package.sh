#!/bin/bash
# Builds and tests one Swift package, as CI, the release check and the MASON
# suites all do. The build fails on a warning from this repository and on a
# rewritten Package.resolved. Logs go to <package>/.build/logs/.
#
# usage: scripts/ci/test-package.sh [--build|--test] <package dir> [swift build/test options]...
#
# With neither flag it builds, then tests. MASON runs the two as separate phases.
source "$(dirname "$0")/lib.sh"

build=1
test=1
case "${1:-}" in
  --build) test=0; shift ;;
  --test) build=0; shift ;;
esac
if [[ $# -lt 1 || ! -f "$1/Package.swift" ]]; then
  echo "usage: $0 [--build|--test] <package dir> [swift options]..." >&2
  exit 2
fi
dir=${1%/}
shift
logs="$root/$dir/.build/logs"
mkdir -p "$logs"

if [[ $build == 1 ]]; then
  forget_own_builds "$root/$dir/.build"
  (cd "$dir" && swift build --build-tests "$@") 2>&1 | tee "$logs/build.log"
  scripts/check-warnings.sh "$root" "$logs/build.log"
  scripts/ci/check-resolved.sh "$dir"
fi

if [[ $test == 1 ]]; then
  # After our own build there is nothing left to compile. On its own, --test
  # lets swift build what is stale rather than test old binaries.
  skip=()
  [[ $build == 0 ]] || skip=(--skip-build)
  (cd "$dir" && swift test ${skip[@]+"${skip[@]}"} "$@") 2>&1 | tee "$logs/test.log"
fi
