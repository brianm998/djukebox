import Foundation
import DJukeboxCommon

// this class takes an AudioPlayerType and makes it async so the UI can use it
// a lot of this logic mirrors that in routes.swift on the server,
// so that clients can have their own local playing queue
//
// ---------------------------------------------------------------------------
// Client concurrency model (Swift 6):
// The client's playback/catalog/networking core is one callback graph bridged by
// non-isolated DJukeboxCommon protocols (AudioPlayerType, TrackFinderType,
// HistoryWriterType) that the server also implements — so those types can't be
// @MainActor; they stay `@unchecked Sendable`, serialized by the underlying
// AVFoundation/AVQueuePlayer. AsyncAudioPlayerType, however, is a CLIENT-ONLY
// protocol (not shared with the server), so it and this class are @MainActor
// (F30) — it wraps a non-isolated `player` but reads TrackFetcher (also
// @MainActor, F30) directly. The genuinely standalone UI state machines
// (ServerBrowser, PairingClient, PairingMonitor) are @MainActor too.
// ---------------------------------------------------------------------------
public class AsyncAudioPlayer: AsyncAudioPlayerType {
    var player: AudioPlayerType
    // weak: TrackFetcher.queues owns this player, so a strong reference back would
    // keep both (and the underlying AVQueuePlayer) alive forever
    weak var fetcher: TrackFetcher?
    let history: HistoryFetcher

    public init(player: AudioPlayerType, fetcher: TrackFetcher, history: HistoryFetcher) {
        self.player = player
        self.fetcher = fetcher
        self.history = history
    }

    public var isPaused: Bool { return player.isPaused }

    public var playbackProblem: PlaybackProblem? {
        return (player as? AVDoghouseAudioPlayer)?.playbackProblem
    }

    public var playingTrackPosition: TimeInterval {
        return player.playingTrackPosition ?? 0
    }

    public func playTrack(withHash hash: String) async throws -> AudioTrack {
        guard let track = fetcher?.trackMap[hash] else {
            throw AudioPlayerError.trackNotFound
        }
        player.play(sha1Hash: hash)
        // tapping a track is an explicit request to hear it: make sure playback
        // starts even if the player was restored in a paused state (otherwise the
        // track just sits in the queue with no sound / no progress).
        player.resume()
        return track
    }

    public func playTracks(_ tracks: [AudioTrack]) async throws -> Bool {
        for track in tracks {
            player.play(sha1Hash: track.SHA1)
        }
        player.resume()   // explicit play request: start even if restored paused
        return true
    }

    public func stopPlayingTrack(withHash hash: String,
                          atIndex index: Int) async throws -> Bool {
        // a negative index means the playing track, not a pending one
        return player.stopPlaying(sha1Hash: hash,
                                  atIndex: index < 0 ? index : index + pendingTracksOffset)
    }

    // The UI's pending tracks are playingQueue.tracks minus the first. With no
    // playing track (an empty AVQueuePlayer) that first one is the head of
    // trackQueue, so pending index i is trackQueue index i + 1.
    private var pendingTracksOffset: Int {
        return player.playingTrack is AudioTrack ? 0 : 1
    }

    // The playing track, if any, then the pending ones: what gets saved. Taken
    // from the player, so a track that can't be shown is still kept.
    var queuedHashes: [String] {
        (player.playingTrack.map { [$0.SHA1] } ?? []) + player.trackQueue
    }

    fileprivate var playingQueue: PlayingQueue {
        var trackQueue: [AudioTrack] = []
        if let playingTrack = player.playingTrack as? AudioTrack {
            trackQueue.append(playingTrack)
        }
        for queueHash in player.trackQueue {
            // not trackMap: a queued stream is still queued while offline
            if let queueTrack = fetcher?.catalog.audioTrack(forHash: queueHash) as? AudioTrack {
                trackQueue.append(queueTrack)
            } else {
                Log.w("no metadata for queued track \(queueHash); not showing it")
            }
        }
        return PlayingQueue(isPaused: player.isPaused,
                            tracks: trackQueue,
                            playingTrackDuration: player.playingTrackDuration,
                            playingTrackPosition: player.playingTrackPosition)
    }

    public func movePlayingTrack(withHash hash: String,
                                 fromIndex: Int,
                                 toIndex: Int) async throws -> PlayingQueue {
        let offset = pendingTracksOffset
        guard fromIndex >= 0,
              toIndex >= 0,
              let track = fetcher?.catalog.audioTrack(forHash: hash),
              player.move(track: track,
                          fromIndex: fromIndex + offset,
                          toIndex: toIndex + offset)
        else {
            throw AudioPlayerError.moveFailed
        }
        return self.playingQueue
    }

    public func listPlayingQueue() async throws -> PlayingQueue {
        return self.playingQueue
    }

    public func update(with runtimeState: RuntimeState) {
        player.isPaused = runtimeState.isPaused
        Log.i("runtimeState.playingTrackPosition \(String(describing: runtimeState.playingTrackPosition))")
        player.playingTrackPosition = runtimeState.playingTrackPosition

        if let playingHash = runtimeState.playingTrack {
            restore(playingHash)
        }
        for hash in runtimeState.pendingTracks {
            restore(hash)
        }
    }

    // the doghouse keeps a saved hash it can't play yet; play() would drop it
    private func restore(_ hash: String) {
        if let doghouse = player as? AVDoghouseAudioPlayer {
            doghouse.restore(sha1Hash: hash)
        } else {
            player.play(sha1Hash: hash)
        }
    }

    public func playRandomTrack() async throws -> AudioTrack {
        let allTracks = fetcher?.allTracks ?? []
        guard let track = allTracks.shuffled().first(where: { isPlayable($0) }) else {
            throw AudioPlayerError.noTrackAvailable
        }
        player.play(sha1Hash: track.SHA1)
        return track
    }

    public func playRandomTrack(forArtist artist: String) async throws -> AudioTrack {
        let tracks = fetcher?.tracks(forArtist: artist) ?? []
        guard let track = tracks.shuffled().first(where: { isPlayable($0) }) else {
            throw AudioPlayerError.noTrackAvailable
        }
        player.play(sha1Hash: track.SHA1)
        return track
    }

    public func playNewRandomTrack() async throws -> AudioTrack {
        try playNewRandom(from: fetcher?.allTracks ?? [])
    }

    // Same rule as the server's /newrand (see NewRandomPick)
    private func playNewRandom(from tracks: [AudioTrack]) throws -> AudioTrack {
        let lastHeard = history.lastHeard()
        guard let track = NewRandomPick.pick(from: tracks,
                                             lastHeard: { lastHeard[$0.SHA1] },
                                             isUsable: { !isInQueue($0.SHA1) && isPlayable($0) })
        else {
            throw AudioPlayerError.noTrackAvailable
        }
        player.play(sha1Hash: track.SHA1)
        return track
    }

    // Whether the catalog can resolve this track to a URL. Offline, a catalog row
    // can outlive its file (reconcile drops evicted/junk downloads in the
    // background), and queueing such a hash leaves nothing to play when it comes
    // up. Checked per candidate, not over the whole library: a local lookup
    // sniffs the file's first bytes.
    fileprivate func isPlayable(_ track: AudioTrack) -> Bool {
        guard let fetcher, let (_, url) = fetcher.catalog.track(forHash: track.SHA1) else { return false }
        // A paired client's catalog can fall back to a stream even in offline mode.
        return !fetcher.useLocalContentOnly || url.isFileURL
    }

    fileprivate func isInQueue(_ hash: String) -> Bool {
        if let playingTrack = player.playingTrack,
           playingTrack.SHA1 == hash
        {
            return true
        }

        for queueHash in player.trackQueue {
            if queueHash == hash { return true }
        }

        return false
    }

    public func playNewRandomTrack(forArtist artist: String) async throws -> AudioTrack {
        try playNewRandom(from: fetcher?.tracks(forArtist: artist) ?? [])
    }

    public func clearPlayingQueue() async throws -> Bool {
        player.clearQueue()
        return true
    }

    public func pausePlaying() async throws -> Bool {
        player.pause()
        return true
    }

    public func resumePlaying() async throws -> Bool {
        player.resume()
        return true
    }

    // silence the local player for good; used when its client is replaced
    func stopLocalPlayback() {
        player.isPaused = true   // not pause(), which toggles
        player.clearQueue()
    }

    public func shuffleQueue() async throws {
        player.shuffleQueue()
    }

    // local queue: audition the gain on the underlying local player's tap
    public func setLivePlaybackGain(decibels: Double) {
        player.setLivePlaybackGain(decibels: decibels)
    }

    public func setMasterGain(decibels: Double, reapply: Bool) {
        player.setMasterGain(decibels: decibels, reapply: reapply)
    }

    public func playUntil(date: Date) async throws -> PlayingQueue {
        let now = Date()
        guard date > now else {
            return self.playingQueue
        }

        let secondsUntilTarget = date.timeIntervalSince(now)

        var queuedDuration: TimeInterval = 0
        if let playingTrack = player.playingTrack {
            let trackDuration = player.playingTrackDuration ?? playingTrack.timeInterval ?? 0
            let position = player.playingTrackPosition ?? 0
            queuedDuration += max(0, trackDuration - position)
        }
        for hash in player.trackQueue {
            if let track = fetcher?.trackMap[hash] {
                queuedDuration += track.timeInterval ?? 0
            }
        }

        var timeToFill = secondsUntilTarget - queuedDuration
        guard timeToFill > 0 else {
            return self.playingQueue
        }

        let candidates = (fetcher?.allTracks ?? []).shuffled()
        for track in candidates {
            guard timeToFill > 0 else { break }
            if let duration = track.timeInterval,
               duration > 0,
               duration <= timeToFill,
               !isInQueue(track.SHA1),
               isPlayable(track)
            {
                player.play(sha1Hash: track.SHA1)
                timeToFill -= duration
            }
        }

        return self.playingQueue
    }
}
