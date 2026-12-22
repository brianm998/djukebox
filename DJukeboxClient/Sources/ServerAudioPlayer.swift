import Foundation
import DJukeboxCommon

// AsyncAudioPlayerType is @MainActor (F30), so this is too; `isPaused`/
// `playingTrackPosition` are only touched from URLSession callbacks and the main
// thread anyway, so this wasn't a behavior change.
//
// ServerConnection's request/post/requestJson helpers are async throws (F07), so
// every method here just calls them directly with try await -- no continuation
// bridging needed.
public class ServerAudioPlayer: ServerConnection, AsyncAudioPlayerType, @unchecked Sendable {


    public var playingTrackPosition: TimeInterval = 0 // XXX

    public func update(with runtimeState: RuntimeState) {
        Log.w("unimplementd, should not be called")
    }


    // XXX should query server on startup, in case it's already paused (need new api for that)
    public var isPaused = false

    public func playTrack(withHash hash: String) async throws -> AudioTrack {
        try await self.requestJson(atPath: "play/\(hash)")
    }

    public func playTracks(_ tracks: [AudioTrack]) async throws -> Bool {
        guard tracks.count > 0 else { return false }
        // call the server's play/{hash} endpoint for every track, concurrently
        try await withThrowingTaskGroup(of: Void.self) { group in
            for track in tracks {
                group.addTask {
                    _ = try await self.playTrack(withHash: track.SHA1)
                }
            }
            try await group.waitForAll()
        }
        return true
    }

    public func stopPlayingTrack(withHash hash: String,
                          atIndex index: Int) async throws -> Bool
    {
        try await self.request(path: "stop/\(hash)/\(index)")
        return true
    }

    public func movePlayingTrack(withHash hash: String,
                          fromIndex: Int,
                          toIndex: Int) async throws -> PlayingQueue
    {
        try await self.requestJson(atPath: "move/\(hash)/\(fromIndex)/\(toIndex)")
    }

    public func listPlayingQueue() async throws -> PlayingQueue {
        try await self.requestJson(atPath: "queue")
    }

    public func playRandomTrack() async throws -> AudioTrack {
        try await self.requestJson(atPath: "rand")
    }

    public func playRandomTrack(forArtist artist: String) async throws -> AudioTrack {
        try await self.requestJson(atPath: "rand/\(Self.pathComponent(artist))")
    }

    public func playNewRandomTrack() async throws -> AudioTrack {
        try await self.requestJson(atPath: "newrand")
    }

    public func playNewRandomTrack(forArtist artist: String) async throws -> AudioTrack {
        try await self.requestJson(atPath: "newrand/\(Self.pathComponent(artist))")
    }

    public func clearPlayingQueue() async throws -> Bool {
        try await self.request(path: "stop")
        return true
    }

    public func pausePlaying() async throws -> Bool {
        try await self.request(path: "pause")
        self.isPaused = true
        return true
    }

    public func resumePlaying() async throws -> Bool {
        try await self.request(path: "resume")
        self.isPaused = false
        return true
    }

    public func shuffleQueue() {
        Task {
            do {
                try await self.request(path: "shuffle")
                Log.i("shuffled")
                // XXX refresh queue?
            } catch {
                Log.w("could not shuffle queue: \(error)")
            }
        }
    }

    public func playUntil(date: Date) async throws -> PlayingQueue {
        let timestamp = Int(date.timeIntervalSince1970)
        return try await self.requestJson(atPath: "playuntil/\(timestamp)")
    }

    // remote queue: audition the gain on the server's currently-playing track
    // A drag calls this once per step; only the latest value is worth sending,
    // and one request at a time keeps an older one from landing last.
    public func setLivePlaybackGain(decibels: Double) {
        liveGainSender.submit(decibels)
    }

    // made on first use (a lazy var can't take a main-actor closure)
    @MainActor private var madeLiveGainSender: LatestValueSender<Double>?

    @MainActor
    private var liveGainSender: LatestValueSender<Double> {
        if let sender = madeLiveGainSender { return sender }
        let sender = LatestValueSender<Double> { [weak self] decibels in
            do {
                try await self?.request(path: "volume/live/\(decibels)")
            } catch {
                Log.w("could not set live playback gain: \(error)")
            }
        }
        madeLiveGainSender = sender
        return sender
    }
}
