#!/bin/bash
# A build that has to re-resolve rewrites the lockfile, so what was built is not
# what is committed. A package with no tracked Package.resolved passes.
#
# usage: scripts/ci/check-resolved.sh <package dir>
source "$(dirname "$0")/lib.sh"

file="${1:?usage: $0 <package dir>}/Package.resolved"
git ls-files --error-unmatch -- "$file" >/dev/null 2>&1 || exit 0
git diff --exit-code -- "$file" || {
  echo "::error file=$file::the build changed Package.resolved; commit the resolved file"
  exit 1
}
