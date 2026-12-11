import Foundation
#if canImport(ActivityKit)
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

    public init(
        title: String? = nil, artist: String? = nil, album: String? = nil,
        isPlaying: Bool = false, hasTrack: Bool = false,
        trackStart: Date? = nil, trackEnd: Date? = nil,
        mode: DJukeboxActivityMode = .server,
        server: DJukeboxActivityServerStatus = .unknown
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
    }
}

#if canImport(ActivityKit)
public struct DJukeboxActivityAttributes: ActivityAttributes {
    public typealias ContentState = DJukeboxActivityContentState
    public init() {}
}
#endif
