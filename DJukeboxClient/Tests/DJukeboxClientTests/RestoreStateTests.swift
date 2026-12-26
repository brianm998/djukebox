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

        #expect(fake.trackQueue == ["a", "b"])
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
