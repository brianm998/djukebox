import Combine
import Foundation
import Testing
import DJukeboxCommon
@testable import DJukeboxClient

// What a refresh publishes (each publish redraws every observing view), the
// indexed browsing and search, and how often the position is saved.
@MainActor
struct RedrawTests {
    private final class Publishes {
        var fetcher = 0
        var progress = 0
        private var subscriptions: Set<AnyCancellable> = []

        @MainActor
        init(_ trackFetcher: TrackFetcher) {
            trackFetcher.objectWillChange
                .sink { [unowned self] _ in self.fetcher += 1 }
                .store(in: &subscriptions)
            trackFetcher.progress.objectWillChange
                .sink { [unowned self] _ in self.progress += 1 }
                .store(in: &subscriptions)
        }
    }

    // new objects each time, as a decoded server answer is
    private func queue(position: Double, paused: Bool = false,
                       hashes: [String] = ["a", "b"]) -> PlayingQueue {
        PlayingQueue(isPaused: paused,
                     tracks: hashes.map { makeTrack($0) },
                     playingTrackDuration: 60,
                     playingTrackPosition: position)
    }

    @Test(arguments: [false, true])
    func anIdenticalRefreshPublishesNothing(paused: Bool) {
        let fetcher = makeFetcher()
        fetcher.update(playingQueue: queue(position: 10, paused: paused))
        let publishes = Publishes(fetcher)

        fetcher.update(playingQueue: queue(position: 10, paused: paused))
        fetcher.updateProgress(position: 10, duration: 60)

        #expect(publishes.fetcher == 0)
        #expect(publishes.progress == 0)
    }

    @Test func aProgressTickOnlyPublishesProgress() {
        let fetcher = makeFetcher()
        fetcher.update(playingQueue: queue(position: 10))
        let publishes = Publishes(fetcher)

        fetcher.update(playingQueue: queue(position: 11))
        fetcher.updateProgress(position: 12, duration: 60)

        #expect(publishes.fetcher == 0)
        #expect(publishes.progress > 0)
        #expect(fetcher.progressBarLevel?.level == 12)
        #expect(fetcher.playingQueue?.playingTrackPosition == 11)
    }

    @Test func pauseAndQueueChangesArePublished() {
        let fetcher = makeFetcher()
        fetcher.update(playingQueue: queue(position: 10))
        let publishes = Publishes(fetcher)

        fetcher.update(playingQueue: queue(position: 10, paused: true))
        #expect(fetcher.isPaused)
        #expect(publishes.fetcher == 1)

        fetcher.update(playingQueue: queue(position: 10, paused: true, hashes: ["a", "c"]))
        #expect(fetcher.pendingTracks.map(\.SHA1) == ["c"])
        #expect(publishes.fetcher == 2)
    }

    @Test func searchAndBrowsingFollowTheCatalog() {
        let fetcher = makeFetcher(tracks: [makeTrack("first song")])
        #expect(fetcher.search(for: "SONG").map(\.SHA1) == ["first song"])
        #expect(fetcher.search(for: "artist").count == 1)
        #expect(fetcher.tracks(forArtist: "Artist", album: "Album").count == 1)

        fetcher.allTracks = [makeTrack("first song"), makeTrack("second song")]

        #expect(fetcher.search(for: "SONG").count == 2)
        #expect(fetcher.tracks(forArtist: "Artist", album: "Album").count == 2)
        #expect(fetcher.tracks(forArtist: "Artist").count == 2)
        #expect(fetcher.tracks(forArtist: "Artist", album: nil).isEmpty)
        #expect(fetcher.albums(forArtist: "Nobody").isEmpty)
    }

    // a fetcher playing "a" on device, saving to a temporary file
    private func playing() throws -> (TrackFetcher, FakeAudioPlayer, URL) {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("RuntimeState.json")

        let fetcher = makeFetcher(tracks: [makeTrack("a"), makeTrack("b")])
        let fake = FakeAudioPlayer()
        let history = HistoryFetcher(withServer: OfflineServer(), trackFetcher: fetcher)
        for type in [PlayingQueueType.local, .remote] {
            fetcher.add(queueType: type,
                        withPlayer: AsyncAudioPlayer(player: fake, fetcher: fetcher, history: history))
        }
        try fetcher.watch(queue: .local)
        fetcher.stateFileURL = url
        fetcher.persistsOnQueueChange = true
        fake.playingTrackPosition = 1
        fetcher.update(playingQueue: queue(position: 1))
        return (fetcher, fake, url)
    }

    private func savedPosition(_ url: URL) -> Double? {
        RuntimeState.saved(defaultPlayingQueue: .local, from: url).playingTrackPosition
    }

    @Test func thePositionIsSavedOnlyNowAndThen() throws {
        let (fetcher, fake, url) = try playing()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        #expect(savedPosition(url) == 1)   // the new queue was saved at once
        // the refresh loop looks every second, so this bounds what a kill loses
        #expect(TrackFetcher.positionSaveInterval <= .seconds(14))

        let saved = ContinuousClock.now
        fake.playingTrackPosition = 5
        fetcher.update(playingQueue: queue(position: 5))
        fetcher.persistRuntimeStateIfDue(now: saved + .seconds(5))
        #expect(savedPosition(url) == 1)

        fetcher.persistRuntimeStateIfDue(now: saved + TrackFetcher.positionSaveInterval)
        #expect(savedPosition(url) == 5)
    }

    @Test func pausingSavesAtOnce() throws {
        let (fetcher, fake, url) = try playing()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }

        fake.playingTrackPosition = 7
        fake.isPaused = true
        fetcher.update(playingQueue: queue(position: 7, paused: true))

        #expect(savedPosition(url) == 7)
    }

    @Test func switchingToTheServerQueueSavesTheLocalOne() throws {
        let (fetcher, fake, url) = try playing()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }

        fake.playingTrackPosition = 8
        try fetcher.watch(queue: .remote)

        #expect(savedPosition(url) == 8)
    }
}
