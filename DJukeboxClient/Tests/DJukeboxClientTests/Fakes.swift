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

    func stopPlaying(sha1Hash: String, atIndex index: Int) -> Bool {
        stoppedIndexes.append(index)
        return true
    }
    func skip() {}
    func skip(sha1Hash: String) -> Bool { true }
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
    fetcher.catalog.update(trackMap: fetcher.trackMap)   // as a real load does
    return fetcher
}

// All test environments live under one directory, removed when the run ends.
private let testRoot: URL = {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("DJukeboxClientTests-\(UUID().uuidString)", isDirectory: true)
    atexit { try? FileManager.default.removeItem(at: testRoot) }
    return root
}()

// A ClientEnvironment of its own, so a test never touches this machine's
// library, state files or preferences.
func makeEnvironment() -> ClientEnvironment {
    let root = testRoot.appendingPathComponent(UUID().uuidString, isDirectory: true)
    try! FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    return ClientEnvironment(libraryDirectory: root.appendingPathComponent("Library", isDirectory: true),
                             stateDirectory: root.appendingPathComponent("State", isDirectory: true),
                             // a path as the suite name keeps the plist out of ~/Library/Preferences
                             defaults: UserDefaults(suiteName: defaultsName(in: root))!,
                             session: URLSession(configuration: .ephemeral),
                             downloads: TrackDownloads(),
                             tokenStorage: MemoryTokenStorage())
}

// Stands in for the Keychain, which tests must not touch.
final class MemoryTokenStorage: TokenStorage, @unchecked Sendable {
    private let lock = NSLock()
    private var tokens: [String: String] = [:]
    // makes setToken fail, like a Keychain that can't be written
    var refusesWrites = false

    func token(account: String) -> String? { lock.withLock { tokens[account] } }

    @discardableResult
    func setToken(_ token: String, account: String) -> Bool {
        lock.withLock {
            if refusesWrites { return false }
            tokens[account] = token
            return true
        }
    }

    func removeToken(account: String) { lock.withLock { tokens[account] = nil } }
}

private func defaultsName(in root: URL) -> String {
    root.appendingPathComponent("Preferences").path
}

extension ClientEnvironment {
    // Removes the defaults domain and the files of a makeEnvironment() one.
    func remove() {
        guard let root = libraryDirectory?.deletingLastPathComponent() else { return }
        defaults.removePersistentDomain(forName: defaultsName(in: root))
        try? FileManager.default.removeItem(at: root)
    }
}
