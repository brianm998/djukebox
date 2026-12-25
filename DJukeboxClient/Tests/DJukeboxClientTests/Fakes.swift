import Foundation
import DJukeboxCommon
@testable import DJukeboxClient

func makeTrack(_ hash: String, duration: String? = "0:01:00") -> AudioTrack {
    AudioTrack(Credit: "Credit", Artist: "Artist", Album: "Album", Conductor: nil,
               Title: hash, Filename: "\(hash).mp3", SHA1: hash, Duration: duration,
               AudioBitrate: nil, SampleRate: nil, TrackNumber: nil,
               Genre: nil, Year: nil, OriginalDate: nil)
}

// A client with no server, like the offline / local-only one.
struct OfflineServer: ServerType {
    var authHeaderValue: String { "local" }
    var url = ""   // set for stream URLs that resolve
    var hasServer: Bool { false }

    func listTracks() async throws -> [AudioTrack] { throw ServerConnectionError.notConnected }
    func listHistory() async throws -> PlayingHistory { throw ServerConnectionError.notConnected }
    func listHistory(since: Int) async throws -> PlayingHistory { throw ServerConnectionError.notConnected }
    func post(history: ServerHistoryEntry) async throws { throw ServerConnectionError.notConnected }
    func setVolumeAdjustment(_ adjustment: VolumeAdjustment) async throws { throw ServerConnectionError.notConnected }
    func savedGain(forHash hash: String) async throws -> Double? { throw ServerConnectionError.notConnected }
    func masterGain() async throws -> Double? { throw ServerConnectionError.notConnected }
    func setMasterGain(_ decibels: Double) async throws { throw ServerConnectionError.notConnected }
    func serverVersion() async throws -> ServerVersionInfo { throw ServerConnectionError.notConnected }
}

// Records what it is asked to do; plays no audio. `play` only appends to the
// queue, so a test decides what is "playing" by setting playingTrack.
final class FakeAudioPlayer: AudioPlayerType {
    var isPaused = false
    var trackQueue: [String] = []
    var playingTrack: AudioTrackType?
    var playingTrackDuration: TimeInterval?
    var playingTrackPosition: TimeInterval?
    // AsyncAudioPlayer holds its fetcher weakly, and holds this fake strongly, so
    // this keeps the fetcher alive for as long as the player (test-only).
    var retainedFetcher: TrackFetcher?

    func play(sha1Hash: String) { trackQueue.append(sha1Hash) }
    var liveGains: [Double] = []
    var masterGains: [Double] = []
    var reapplies = 0
    func setLivePlaybackGain(decibels: Double) { liveGains.append(decibels) }
    func setMasterGain(decibels: Double, reapply: Bool) {
        masterGains.append(decibels)
        if reapply { reapplies += 1 }
    }
    var stoppedIndexes: [Int] = []
    var moves: [[Int]] = []   // [fromIndex, toIndex]

    func stopPlaying(sha1Hash: String, atIndex index: Int) { stoppedIndexes.append(index) }
    func skip() {}
    func pause() { isPaused = true }
    func resume() { isPaused = false }
    func clearQueue() { trackQueue = [] }
    func move(track: AudioTrackType, fromIndex: Int, toIndex: Int) -> Bool {
        moves.append([fromIndex, toIndex])
        return true
    }
    func shuffleQueue() {}
}

@MainActor
func makeFetcher(tracks: [AudioTrack] = []) -> TrackFetcher {
    let fetcher = TrackFetcher(withServer: OfflineServer())
    fetcher.allTracks = tracks
    fetcher.trackMap = Dictionary(uniqueKeysWithValues: tracks.map { ($0.SHA1, $0) })
    return fetcher
}
