import Foundation
import Testing
import DJukeboxCommon
@testable import DJukeboxClient

// A local cache holding a fixed set of tracks; touches no disk.
private final class StubLocalTracks: LocalTrackType {
    let downloadedTracks: [AudioTrack]
    let downloadedTrackMap: [String: AudioTrack]

    init(_ tracks: [AudioTrack]) {
        downloadedTracks = tracks
        downloadedTrackMap = Dictionary(uniqueKeysWithValues: tracks.map { ($0.SHA1, $0) })
    }

    func track(forHash sha1Hash: String) -> (AudioTrackType, URL)? {
        downloadedTrackMap[sha1Hash].map { ($0, URL(fileURLWithPath: "/nonexistent/\(sha1Hash).mp3")) }
    }
    func audioTrack(forHash sha1Hash: String) -> AudioTrackType? { downloadedTrackMap[sha1Hash] }
    func keepLocal(sha1Hash: String, closure: @escaping @Sendable (Bool) -> Void) { closure(false) }
    func keepLocal(sha1Hashes: [String]) -> Task<Void, Never> { Task {} }
    func clearLocalStore() {}
}

private struct SilentHistoryWriter: HistoryWriterType {
    func writePlay(of sha1: String, at date: Date) throws {}
    func writeSkip(of sha1: String, at date: Date) throws {}
}

// A reachable server that only lists its tracks.
private struct CatalogServer: ServerType {
    let tracks: [AudioTrack]
    var authHeaderValue: String { "local" }
    var url: String { "http://127.0.0.1:1" }
    var hasServer: Bool { true }

    func listTracks() async throws -> [AudioTrack] { tracks }
    func listHistory() async throws -> PlayingHistory { throw ServerConnectionError.notConnected }
    func listHistory(since: Int) async throws -> PlayingHistory { throw ServerConnectionError.notConnected }
    func post(history: ServerHistoryEntry) async throws { throw ServerConnectionError.notConnected }
    func setVolumeAdjustment(_ adjustment: VolumeAdjustment) async throws { throw ServerConnectionError.notConnected }
    func savedGain(forHash hash: String) async throws -> Double? { throw ServerConnectionError.notConnected }
    func masterGain() async throws -> Double? { throw ServerConnectionError.notConnected }
    func setMasterGain(_ decibels: Double) async throws { throw ServerConnectionError.notConnected }
    func serverVersion() async throws -> ServerVersionInfo { throw ServerConnectionError.notConnected }
}

@MainActor
struct RestoreStateTests {
    private let cached = [makeTrack("a"), makeTrack("b"), makeTrack("c")]

    private func makeOfflineFetcher() -> (TrackFetcher, FakeAudioPlayer) {
        let fetcher = makeFetcher()
        let fake = FakeAudioPlayer()
        let history = HistoryFetcher(withServer: OfflineServer(), trackFetcher: fetcher)
        fetcher.add(queueType: .local,
                    withPlayer: AsyncAudioPlayer(player: fake, fetcher: fetcher, history: history))
        fetcher.localTracks = StubLocalTracks(cached)
        return (fetcher, fake)
    }

    @Test func offlineRelaunchRestoresTheLocalQueue() {
        let (fetcher, fake) = makeOfflineFetcher()

        fetcher.initialize(with: RuntimeState(isPaused: true,
                                              isOffline: true,
                                              playingQueue: .local,
                                              playingTrack: "a",
                                              playingTrackPosition: 12,
                                              pendingTracks: ["b", "missing-hash"]))
        fetcher.start()

        // offline, a hash the catalog doesn't know may only be a stream: kept
        #expect(fake.trackQueue == ["a", "b", "missing-hash"])
        #expect(fake.isPaused)
        #expect(fake.playingTrackPosition == 12)
        #expect(fetcher.queueType == .local)
        #expect(fetcher.useLocalContentOnly)
    }

    @Test func missingPlayingTrackDropsItsSavedPosition() {
        let (fetcher, fake) = makeOfflineFetcher()

        fetcher.initialize(with: RuntimeState(isOffline: true,
                                              playingQueue: .local,
                                              playingTrack: "missing-hash",
                                              playingTrackPosition: 12,
                                              pendingTracks: ["b"]))
        fetcher.start()

        #expect(fake.trackQueue == ["missing-hash", "b"])
        #expect(fake.playingTrackPosition == nil)
    }

    // A real doghouse, offline: a streamed hash has no URL and no metadata.
    @Test func offlineRelaunchKeepsAStreamedTrackAndSavesIt() {
        let fetcher = makeFetcher()
        let doghouse = AVDoghouseAudioPlayer(trackFinder: fetcher.catalog,
                                             historyWriter: SilentHistoryWriter())
        defer { doghouse.clearQueue() }
        let history = HistoryFetcher(withServer: OfflineServer(), trackFetcher: fetcher)
        fetcher.add(queueType: .local,
                    withPlayer: AsyncAudioPlayer(player: doghouse, fetcher: fetcher, history: history))
        fetcher.localTracks = StubLocalTracks(cached)

        fetcher.initialize(with: RuntimeState(isPaused: true,
                                              isOffline: true,
                                              playingQueue: .local,
                                              playingTrack: "stream",
                                              playingTrackPosition: 120,
                                              pendingTracks: ["a", "stream2", "b"]))
        fetcher.start()

        #expect(doghouse.playingTrack?.SHA1 == "a")
        #expect(doghouse.seekTime == nil)
        #expect(doghouse.trackQueue == ["stream", "stream2", "b"])

        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        fetcher.persistRuntimeState(to: url)
        let saved = RuntimeState.saved(defaultPlayingQueue: .local, from: url)
        #expect(saved.playingTrack == "a")
        #expect(saved.pendingTracks == ["stream", "stream2", "b"])
    }

    // Reachable server: its catalog is complete, so an unknown hash is gone.
    @Test func onlineRestoreDropsAHashTheCatalogDoesNotKnow() async throws {
        let fetcher = TrackFetcher(withServer: CatalogServer(tracks: cached))
        let fake = FakeAudioPlayer()
        let history = HistoryFetcher(withServer: OfflineServer(), trackFetcher: fetcher)
        fetcher.add(queueType: .local,
                    withPlayer: AsyncAudioPlayer(player: fake, fetcher: fetcher, history: history))

        fetcher.initialize(with: RuntimeState(playingQueue: .local,
                                              playingTrack: "gone",
                                              playingTrackPosition: 12,
                                              pendingTracks: ["b", "removed"]))
        fetcher.start()
        for _ in 0..<200 where fetcher.isAwaitingSavedState {
            try await Task.sleep(for: .milliseconds(10))
        }

        #expect(fake.trackQueue == ["b"])
        #expect(fake.playingTrackPosition == nil)
    }

    @Test func loadedCatalogSkipsMissingPendingTracks() {
        let (fetcher, _) = makeOfflineFetcher()
        fetcher.trackMap = fetcher.localTracks?.downloadedTrackMap ?? [:]

        fetcher.initialize(with: RuntimeState(isOffline: true,
                                              playingQueue: .local,
                                              playingTrack: "a",
                                              pendingTracks: ["missing-hash", "c"]))
        fetcher.start()

        #expect(fetcher.currentTrack?.SHA1 == "a")
        #expect(fetcher.pendingTracks.map { $0.SHA1 } == ["c"])
    }

    // A real doghouse: it loads the restored track, which has not played yet.
    // Nothing here suspends, so the missing file is never reported as a failure.
    @Test func aPausedRestoreKeepsItsSavedPosition() {
        let fetcher = makeFetcher()
        let doghouse = AVDoghouseAudioPlayer(trackFinder: fetcher.catalog,
                                             historyWriter: SilentHistoryWriter())
        defer { doghouse.clearQueue() }
        let history = HistoryFetcher(withServer: OfflineServer(), trackFetcher: fetcher)
        fetcher.add(queueType: .local,
                    withPlayer: AsyncAudioPlayer(player: doghouse, fetcher: fetcher, history: history))
        fetcher.localTracks = StubLocalTracks(cached)

        fetcher.initialize(with: RuntimeState(isPaused: true,
                                              isOffline: true,
                                              playingQueue: .local,
                                              playingTrack: "a",
                                              playingTrackPosition: 120,
                                              pendingTracks: ["b"]))
        fetcher.start()

        #expect(doghouse.playingTrack?.SHA1 == "a")
        #expect(doghouse.playingTrackPosition == 120)

        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        fetcher.persistRuntimeState(to: url)
        #expect(RuntimeState.saved(defaultPlayingQueue: .local, from: url).playingTrackPosition == 120)

        doghouse.skip()
        #expect(doghouse.playingTrack?.SHA1 == "b")
        #expect(doghouse.seekTime == nil)
        #expect(doghouse.playingTrackPosition != 120)

        doghouse.clearQueue()
        #expect(doghouse.seekTime == nil)
        #expect(doghouse.playingTrackPosition != 120)
    }
}
