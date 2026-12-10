#!/bin/bash
# s2298: offline auto-advance recovers from unloadable tracks.
set -euo pipefail
cd "$(dirname "$0")/../.."

fail() { echo "s2298: $*" >&2; exit 1; }
has() { grep -qF -- "$2" "$1" || fail "$1 lacks: $2"; }

P=DJukeboxClient/Sources/AVDoghouseAudioPlayer.swift
has $P 'private func enqueue(sha1Hash: String, alwaysAdd: Bool) -> Bool'
has $P 'if enqueue(sha1Hash: nextTrack, alwaysAdd: true) { return }'
has $P 'Log.w("skipping queued track'
has $P '.AVPlayerItemFailedToPlayToEndTime'
has $P 'private func itemDidFail(_ item: AVPlayerItem)'
has $P 'private func loadStrandedQueue()'

C=DJukeboxClient/Sources/TrackCatalog.swift
has $C '!serverURL.isEmpty,'

A=DJukeboxClient/Sources/AsyncAudioPlayer.swift
has $A 'fileprivate func isPlayable(_ track: AudioTrack) -> Bool'
[ "$(grep -c 'isPlayable' $A)" -ge 6 ] || fail "$A: not every pick checks isPlayable"

echo "s2298: ok"
