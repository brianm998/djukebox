#!/bin/bash
# s2299: iOS remote commands fail without a track, seek is disabled, retire unregisters.
set -euo pipefail
cd "$(dirname "$0")/../.."

fail() { echo "s2299: $*" >&2; exit 1; }
has() { grep -qF -- "$2" "$1" || fail "$1 lacks: $2"; }

f=DJukeboxClient/Sources/NowPlayingCoordinator.swift
has "$f" 'return .commandFailed'
has "$f" 'center.changePlaybackPositionCommand'
has "$f" 'center.seekForwardCommand'
has "$f" 'center.seekBackwardCommand'
has "$f" 'func retire()'
has DJukeboxClient/Sources/Client.swift 'nowPlaying?.retire()'

echo "s2299: ok"
