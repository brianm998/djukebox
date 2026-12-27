import Foundation
import DJukeboxLiveActivityShared

// Pure mapping from playback state to the lock-screen live activity content.
// Platform neutral (and free of ActivityKit) so it is unit-testable.
public enum LiveActivityMapping {

    // The lock screen is in local mode whenever the queue shown is this
    // device's, online or not: the server then has nothing to say about it.
    static func mode(browser: PlaybackMode, shownQueue: PlayingQueueType?) -> PlaybackMode {
        shownQueue == .local ? .local : browser
    }

    public static func contentState(
        title: String?, artist: String?, album: String?,
        isPaused: Bool,
        position: TimeInterval?, duration: TimeInterval?,
        mode: PlaybackMode, availability: ServerAvailability,
        nextTitle: String? = nil, nextArtist: String? = nil, nextAlbum: String? = nil,
        nextDuration: TimeInterval? = nil,
        now: Date
    ) -> DJukeboxActivityContentState {
        let hasTrack = title != nil
        let playing = hasTrack && !isPaused
        var start: Date?
        var end: Date?
        if playing, let position, let duration,
           position.isFinite, duration.isFinite, duration > 0, position >= 0
        {
            start = now.addingTimeInterval(-position)
            end = now.addingTimeInterval(-position + duration)
        }
        let status: DJukeboxActivityServerStatus
        switch availability {
        case .unknown: status = .unknown
        case .searching: status = .searching
        case .available: status = .available
        case .unavailable: status = .unavailable
        }
        var next: DJukeboxActivityNextTrack?
        if playing, mode != .local, end != nil, let nextDuration,
           nextDuration.isFinite, nextDuration > 0
        {
            next = DJukeboxActivityNextTrack(
                title: nextTitle, artist: nextArtist, album: nextAlbum, duration: nextDuration)
        }
        return DJukeboxActivityContentState(
            title: title, artist: artist, album: album,
            isPlaying: playing, hasTrack: hasTrack,
            trackStart: start, trackEnd: end,
            mode: mode == .local ? .local : .server,
            server: status, next: next)
    }

    // Only a real change is worth an activity update. Hashable equality covers
    // everything; position drift alone changes trackStart/End by sub-second
    // amounts, which `shouldUpdate` ignores via a tolerance.
    public static func shouldUpdate(from old: DJukeboxActivityContentState?,
                                    to new: DJukeboxActivityContentState,
                                    tolerance: TimeInterval = 2) -> Bool {
        guard let old else { return true }
        if old == new { return false }
        var a = old, b = new
        if let s1 = a.trackStart, let s2 = b.trackStart, abs(s1.timeIntervalSince(s2)) < tolerance,
           let e1 = a.trackEnd, let e2 = b.trackEnd, abs(e1.timeIntervalSince(e2)) < tolerance {
            a.trackStart = b.trackStart
            a.trackEnd = b.trackEnd
        }
        return a != b
    }
}

#if os(iOS)
@MainActor
protocol LiveActivityObserver: AnyObject {
    func trackFetcherDidChange(_ fetcher: TrackFetcher)
}
#endif
