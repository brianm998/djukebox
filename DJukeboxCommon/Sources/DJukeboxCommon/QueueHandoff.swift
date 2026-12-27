import Foundation

// What one player holds, in the form another needs to carry on with it. Moving
// a queue this way is neither a play nor a skip.
public struct QueueHandoff: Codable, Sendable, Equatable {
    public var tracks: [String]          // hashes, the current one first
    public var position: TimeInterval    // in the first track
    public var isPaused: Bool

    public init(tracks: [String], position: TimeInterval, isPaused: Bool) {
        self.tracks = tracks
        self.position = position
        self.isPaused = isPaused
    }
}

public enum QueueHandoffError: Error, Equatable {
    case unsupported
    // the player no longer holds what the caller thought it did
    case queueChanged
    case unreadableTrack(String)
    case outputUnavailable
}
