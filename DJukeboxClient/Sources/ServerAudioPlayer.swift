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


    // The server's pause state as last seen: from each queue it sends (another
    // device may have paused it), or from a pause/resume made here.
    public var isPaused = false

    public func noteQueue(_ queue: PlayingQueue) {
        isPaused = queue.isPaused
    }

    public func playTrack(withHash hash: String) async throws -> AudioTrack {
        try await self.requestJson(atPath: "play/\(hash)")
    }

    // One request for the whole list, so the server queues it in order, or none of it.
    public func playTracks(_ tracks: [AudioTrack]) async throws -> Bool {
        guard tracks.count > 0 else { return false }
        let body = try JSONEncoder().encode(tracks.map { $0.SHA1 })
        do {
            try await self.post(body: body, toPath: "play")
        } catch ServerConnectionError.badStatus(404, _) {
            // a server too old for POST /play: one at a time, to keep the order
            for track in tracks {
                _ = try await self.playTrack(withHash: track.SHA1)
            }
        }
        return true
    }

    public func stopPlayingTrack(withHash hash: String,
                          atIndex index: Int) async throws -> Bool
    {
        do {
            try await self.request(path: "stop/\(hash)/\(index)")
        } catch ServerConnectionError.badStatus(let status, _) where status == 404 || status == 400 {
            // the server's queue moved on first: the track is already gone
            return false
        }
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

    public func setPlayForever(_ enabled: Bool) async throws {
        let body = try JSONEncoder().encode(["enabled": enabled])
        try await self.post(body: body, toPath: "playforever")
    }

    public func shuffleQueue() async throws {
        try await self.request(path: "shuffle")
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

    // set by the track fetcher, to tell the user
    @MainActor var onLiveGainFailure: (@MainActor (Error) -> Void)?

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
                self?.onLiveGainFailure?(error)
            }
        }
        madeLiveGainSender = sender
        return sender
    }
}
