import Foundation
import DJukeboxCommon
import DJukeboxLiveActivityShared

// What a remote display cares about in the player: pause state, the current
// track and the pending order. Position is deliberately excluded (that is the
// position frames' job) so it doesn't force a resend every tick. Shared by the
// WebSocket StreamSession and the Live Activity push.
struct PlaybackSignature: Equatable, Sendable {
    let isPaused: Bool
    let current: String?
    let pending: [String]

    init(isPaused: Bool, current: String?, pending: [String]) {
        self.isPaused = isPaused
        self.current = current
        self.pending = pending
    }

    init(player: any AudioPlayerType) {
        let state = player.playbackState
        self.init(isPaused: state.isPaused,
                  current: state.playingTrack?.SHA1,
                  pending: state.trackQueue)
    }

    /// True when the current track or the pause state differs; false when only
    /// the rest of the queue changed.
    func playbackChanged(from other: PlaybackSignature) -> Bool {
        isPaused != other.isPaused || current != other.current
    }

    var string: String {
        "\(isPaused)|\(current ?? "-")|\(pending.joined(separator: ","))"
    }
}

/// The signature of the live audio player, as the string StreamSession compares.
/// It also has the Play Forever setting, which is no part of PlaybackSignature:
/// a change of it alone is no Live Activity push.
func queueSignature() -> String {
    PlaybackSignature(player: audioPlayer).string + "|\(playForeverSetting.withLock { $0 })"
}

/// The lock-screen content for the live audio player: always server mode with
/// the server available (the server is answering, by definition).
func liveActivityContentState(
    player: any AudioPlayerType = audioPlayer,
    lookup: (String) -> AudioTrackType? = { trackFinder.track(forHash: $0)?.0 },
    now: Date = Date()
) -> DJukeboxActivityContentState {
    let state = player.playbackState
    let current = state.playingTrack
    let hasTrack = current != nil
    let playing = hasTrack && !state.isPaused
    let currentTrack = current as? AudioTrack

    var start: Date?
    var end: Date?
    if playing, let position = player.playingTrackPosition,
       let duration = state.playingTrackDuration ?? current?.timeInterval,
       position.isFinite, duration.isFinite, duration > 0, position >= 0
    {
        start = now.addingTimeInterval(-position)
        end = now.addingTimeInterval(-position + duration)
    }

    var next: DJukeboxActivityNextTrack?
    if playing, end != nil, let nextHash = state.trackQueue.first,
       let nextTrack = lookup(nextHash), let nextDuration = nextTrack.timeInterval,
       nextDuration.isFinite, nextDuration > 0
    {
        let detail = nextTrack as? AudioTrack
        next = DJukeboxActivityNextTrack(
            title: nextTrack.Title, artist: detail?.Artist, album: detail?.Album,
            duration: nextDuration)
    }

    return DJukeboxActivityContentState(
        title: current?.Title, artist: currentTrack?.Artist, album: currentTrack?.Album,
        isPlaying: playing, hasTrack: hasTrack,
        trackStart: start, trackEnd: end,
        mode: .server, server: .available, next: next)
}
