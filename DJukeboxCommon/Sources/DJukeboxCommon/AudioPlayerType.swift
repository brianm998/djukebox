import Foundation

// A copy of what a player is doing at one moment.
public struct PlaybackState: Sendable {
    public let isPaused: Bool
    public let playingTrack: AudioTrackType?
    public let playingTrackDuration: TimeInterval?
    public let trackQueue: [String]   // pending, not including the playing track

    public init(isPaused: Bool, playingTrack: AudioTrackType?,
                playingTrackDuration: TimeInterval?, trackQueue: [String]) {
        self.isPaused = isPaused
        self.playingTrack = playingTrack
        self.playingTrackDuration = playingTrackDuration
        self.trackQueue = trackQueue
    }
}

public protocol AudioPlayerType {
    var isPaused: Bool { get set }
    var trackQueue: [String] { get } // rename to pendingTracks
    var playingTrack: AudioTrackType? { get }

    // The total duration, in seconds, of the sound associated with the audio player.
    var playingTrackDuration: TimeInterval? { get }

    // The playback point, in seconds, within the timeline of the sound associated with the audio player.
    var playingTrackPosition: TimeInterval? { get set }

    // The values above read together. A player that is read from several threads
    // must take them in one step; the default below reads them one at a time.
    var playbackState: PlaybackState { get }

    func play(sha1Hash: String)
    // Queue several tracks, in order. A player that is used from several threads
    // must add them in one step; the default below adds them one at a time.
    func play(sha1Hashes: [String])
    // Stop, or remove, the track at `index` (-1: the playing one), only if it is
    // still `sha1Hash`. False if nothing was done.
    @discardableResult
    func stopPlaying(sha1Hash: String, atIndex index: Int) -> Bool
    func skip()
    // Skip the playing track only if it is `sha1Hash`, so a caller that is
    // behind can't skip the track that followed. False if nothing was done.
    @discardableResult
    func skip(sha1Hash: String) -> Bool
    func pause()
    func resume()
    func clearQueue()
    func move(track: AudioTrackType, fromIndex: Int, toIndex: Int) -> Bool
    func shuffleQueue()

    // Stop, empty the player and return what it held. With `ifHead`, throws
    // `queueChanged`, changing nothing, unless that is still the current track.
    func takeQueue(ifHead: String?) throws -> QueueHandoff
    // Discard the queue and carry on with `handoff`. Throws `queueChanged`,
    // changing nothing, unless the player holds `expecting` or a suffix of it
    // (songs may have finished since). Any other failure changes nothing either.
    func replaceQueue(with handoff: QueueHandoff, expecting: [String]) throws

    // Immediately set the playback gain (in dB) of the currently-playing track so
    // a volume adjustment can be auditioned live before it is saved. Best-effort:
    // only the AVAudioEngine-based MacAudioPlayer can change gain mid-track; the
    // AVQueuePlayer (client-local) players use the no-op default below.
    func setLivePlaybackGain(decibels: Double)

    // Tell a player that applies the master gain itself what it now is. With
    // `reapply`, also recompute the gain of the tracks it already holds. No-op
    // default: the server folds its own master into its playback.
    func setMasterGain(decibels: Double, reapply: Bool)

    // The player's current per-channel output loudness (0...1), for the clients'
    // vacuum-tube VU meter. Best-effort: only the AVAudioEngine-based MacAudioPlayer
    // can tap and measure its own output. Others report `.unavailable` via the
    // default below; the client-local players meter their playback tap directly
    // instead of going through this property.
    var outputLevels: AudioLevels { get }
}

public extension AudioPlayerType {
    func play(sha1Hashes: [String]) {
        for hash in sha1Hashes { play(sha1Hash: hash) }
    }
    func takeQueue(ifHead: String?) throws -> QueueHandoff { throw QueueHandoffError.unsupported }
    func replaceQueue(with handoff: QueueHandoff, expecting: [String]) throws {
        throw QueueHandoffError.unsupported
    }
    func setLivePlaybackGain(decibels: Double) { }
    func setMasterGain(decibels: Double, reapply: Bool) { }
    var outputLevels: AudioLevels { .unavailable }
    var playbackState: PlaybackState {
        PlaybackState(isPaused: isPaused, playingTrack: playingTrack,
                      playingTrackDuration: playingTrackDuration, trackQueue: trackQueue)
    }
}

