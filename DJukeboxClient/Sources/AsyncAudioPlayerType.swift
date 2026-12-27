import Foundation

// Errors thrown by AsyncAudioPlayerType conformers when a playback command can't
// be carried out locally (no such track, no track available to pick, etc). The
// remote implementation (ServerAudioPlayer) surfaces the server's own errors
// instead of these.
public enum AudioPlayerError: Error {
    case trackNotFound
    case noTrackAvailable
    case moveFailed
}

// Client-only protocol (not shared with the server, unlike AudioPlayerType /
// TrackFinderType), and every call site is already on the main actor: SwiftUI
// view Task {} blocks and TrackFetcher (@MainActor, F30). Marking it @MainActor
// lets AsyncAudioPlayer (the local-queue conformer) read TrackFetcher's
// @MainActor state directly instead of needing an actor hop per call.
@MainActor
public protocol AsyncAudioPlayerType {
    var isPaused: Bool { get }

    var playingTrackPosition: TimeInterval { get }

    func playTrack(withHash hash: String) async throws -> AudioTrack
    func playTracks(_ tracks: [AudioTrack]) async throws -> Bool
    func stopPlayingTrack(withHash hash: String,
                          atIndex index: Int/*? = nil*/) async throws -> Bool
    func movePlayingTrack(withHash hash: String,
                          fromIndex: Int,
                          toIndex: Int) async throws -> PlayingQueue
    func listPlayingQueue() async throws -> PlayingQueue
    func update(with runtimeState: RuntimeState)
    func playRandomTrack() async throws -> AudioTrack
    func playRandomTrack(forArtist artist: String) async throws -> AudioTrack
    func playNewRandomTrack() async throws -> AudioTrack
    func playNewRandomTrack(forArtist artist: String) async throws -> AudioTrack
    func clearPlayingQueue() async throws -> Bool
    func pausePlaying() async throws -> Bool
    func resumePlaying() async throws -> Bool
    func shuffleQueue() async throws
    func playUntil(date: Date) async throws -> PlayingQueue
    // The picks above, from downloaded songs only if asked and there are any:
    // for CarPlay, as a stream stops once the car leaves the WiFi. Only the
    // on-device player knows what is downloaded.
    func playRandomTrack(fromDownloads: Bool) async throws -> AudioTrack
    func playNewRandomTrack(fromDownloads: Bool) async throws -> AudioTrack
    func playUntil(date: Date, fromDownloads: Bool) async throws -> PlayingQueue
    // switch this queue's Play Forever on or off
    func setPlayForever(_ enabled: Bool) async throws

    // Immediately set the currently-playing track's playback gain (dB) for live
    // auditioning of a volume adjustment. Routes to the server (remote queue) or
    // the local playback tap (local queue). No-op default for players that can't.
    func setLivePlaybackGain(decibels: Double)

    // The master level changed. Only the local player needs telling; see
    // AudioPlayerType.setMasterGain(decibels:reapply:).
    func setMasterGain(decibels: Double, reapply: Bool)

    // Called with every queue shown for this player, pushed or fetched. Only the
    // server's player needs it: its state can be changed from elsewhere.
    func noteQueue(_ queue: PlayingQueue)

    // Why the queue has stopped by itself, to show the user; nil if it hasn't.
    var playbackProblem: PlaybackProblem? { get }
}

public extension AsyncAudioPlayerType {
    var playbackProblem: PlaybackProblem? { nil }
    func playRandomTrack(fromDownloads: Bool) async throws -> AudioTrack {
        try await playRandomTrack()
    }
    func playNewRandomTrack(fromDownloads: Bool) async throws -> AudioTrack {
        try await playNewRandomTrack()
    }
    func playUntil(date: Date, fromDownloads: Bool) async throws -> PlayingQueue {
        try await playUntil(date: date)
    }
    func noteQueue(_ queue: PlayingQueue) { }
    func setLivePlaybackGain(decibels: Double) { }
    func setMasterGain(decibels: Double, reapply: Bool) { }
}
