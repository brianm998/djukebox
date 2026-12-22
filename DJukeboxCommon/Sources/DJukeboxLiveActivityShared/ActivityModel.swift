import Foundation
#if os(iOS)
import ActivityKit
#endif

/// Playback mode shown in the live activity.
public enum DJukeboxActivityMode: String, Codable, Hashable, Sendable {
    case server
    case local
}

/// Server reachability shown as a status dot.
public enum DJukeboxActivityServerStatus: String, Codable, Hashable, Sendable {
    case available
    case searching
    case unavailable
    case unknown
}

/// The track that follows the current one, carried so the system's stale
/// redraw can show it without the app running.
public struct DJukeboxActivityNextTrack: Codable, Hashable, Sendable {
    public var title: String?
    public var artist: String?
    public var album: String?
    public var duration: TimeInterval

    public init(title: String? = nil, artist: String? = nil, album: String? = nil,
                duration: TimeInterval) {
        self.title = title
        self.artist = artist
        self.album = album
        self.duration = duration
    }
}

/// What a view should draw for a given staleness.
public struct DJukeboxActivityDisplay: Hashable, Sendable {
    public var title: String?
    public var artist: String?
    public var album: String?
    public var progress: ClosedRange<Date>?
    /// True when the activity should be dimmed with the refresh hint.
    public var showStale: Bool
}

/// Plain-value snapshot of what the lock screen shows. Kept free of any
/// client types so the widget extension stays small.
public struct DJukeboxActivityContentState: Codable, Hashable, Sendable {
    public var title: String?
    public var artist: String?
    public var album: String?
    public var isPlaying: Bool
    public var hasTrack: Bool
    /// Wall-clock start/end of the current track, for timer-driven progress.
    public var trackStart: Date?
    public var trackEnd: Date?
    public var mode: DJukeboxActivityMode
    public var server: DJukeboxActivityServerStatus
    /// Following server track; nil when unknown or not applicable.
    public var next: DJukeboxActivityNextTrack?

    public init(
        title: String? = nil, artist: String? = nil, album: String? = nil,
        isPlaying: Bool = false, hasTrack: Bool = false,
        trackStart: Date? = nil, trackEnd: Date? = nil,
        mode: DJukeboxActivityMode = .server,
        server: DJukeboxActivityServerStatus = .unknown,
        next: DJukeboxActivityNextTrack? = nil
    ) {
        self.title = title
        self.artist = artist
        self.album = album
        self.isPlaying = isPlaying
        self.hasTrack = hasTrack
        self.trackStart = trackStart
        self.trackEnd = trackEnd
        self.mode = mode
        self.server = server
        self.next = next
    }

    /// When the system should treat this state as stale. In server mode the app
    /// is suspended and cannot update, so the activity goes stale shortly after
    /// the track should have ended (at once, when the next track is carried so
    /// the stale redraw can show it). Used by both the app and the server's push.
    public var staleDate: Date? {
        guard mode == .server, isPlaying, let end = trackEnd else { return nil }
        return next != nil ? end : end.addingTimeInterval(5)
    }

    /// Picks the track to draw. Once stale with a look-ahead track, show it
    /// (progress from the old trackEnd) and do not dim.
    public func displayed(isStale: Bool) -> DJukeboxActivityDisplay {
        if isStale, let next, let end = trackEnd, next.duration.isFinite, next.duration > 0 {
            return DJukeboxActivityDisplay(
                title: next.title, artist: next.artist, album: next.album,
                progress: end...end.addingTimeInterval(next.duration), showStale: false)
        }
        var range: ClosedRange<Date>?
        if isPlaying, let s = trackStart, let e = trackEnd, e > s { range = s...e }
        return DJukeboxActivityDisplay(
            title: title, artist: artist, album: album, progress: range, showStale: isStale)
    }
}

#if os(iOS)
public struct DJukeboxActivityAttributes: ActivityAttributes {
    public typealias ContentState = DJukeboxActivityContentState
    public init() {}
}
#endif
