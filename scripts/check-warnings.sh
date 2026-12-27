#!/bin/bash
# Fails when a build log holds a compiler or build warning from this repository.
# Dependencies' warnings are not ours: their sources sit under .build or
# SourcePackages, or outside the checkout.
#
# usage: scripts/check-warnings.sh <repository root> <build log>...
set -euo pipefail

if [[ $# -lt 2 ]]; then
  echo "usage: $0 <repository root> <build log>..." >&2
  exit 2
fi
ROOT=${1%/}
shift

# Strip the colour codes and links the compiler puts around its messages, then keep
#  - "<root>/path[:line:column]: warning: ..." (sources and project files)
#  - "warning: '<our package>': ..." (package manifests)
ESC=$(printf '\033')
BEL=$(printf '\007')
FOUND=$(cat "$@" \
  | sed -E "s/${ESC}\\][^${BEL}${ESC}]*(${BEL}|${ESC}\\\\)//g; s/${ESC}\\[[0-9;]*m//g" \
  | ROOT="$ROOT" awk '
      index($0, ENVIRON["ROOT"] "/") == 1 {
        rest = substr($0, length(ENVIRON["ROOT"]) + 2)
        if (rest ~ /^[^:]*(:[0-9]+)*: warning: / && rest !~ /(^|\/)(\.build|SourcePackages)\//)
          print rest
        next
      }
      /^warning: .(djukeboxcommon|djukebox_server|djukeboxclient|server_setup|realdata).: / { print }
    ' \
  | sort -u)

if [[ -z "$FOUND" ]]; then
  echo "no warnings from this repository"
  exit 0
fi

while IFS= read -r line; do
  echo "::error::$line"
done <<<"$FOUND"
echo "fix the warnings above: this repository builds without any" >&2
exit 1
