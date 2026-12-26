import Foundation
import Observation
import Testing
import DJukeboxCommon
@testable import DJukeboxClient

// What a refresh changes (a view is redrawn when something it read changes), the
// indexed browsing and search, and how often the position is saved.
@MainActor
struct RedrawTests {
    // Whether anything `read` read has since changed, as SwiftUI would see it
    // for a view whose body reads that.
    private final class Redraw: @unchecked Sendable {
        private(set) var needed = false

        @MainActor
        init(_ read: () -> Void) {
            withObservationTracking(read) { [weak self] in self?.needed = true }
        }
    }

    // what the artist, album and song lists read
    private func browseLists(_ fetcher: TrackFetcher) -> Redraw {
        Redraw {
            _ = fetcher.artists(matching: "")
            _ = (fetcher.albums, fetcher.tracks, fetcher.albumTitle, fetcher.trackTitle)
            _ = fetcher.albums(forArtist: "Artist")
            _ = fetcher.tracks(forArtist: "Artist", album: "Album")
            _ = (fetcher.artistCacheStatus, fetcher.albumCacheStatus, fetcher.cachedTrackSHA1s)
            _ = (fetcher.allTracks.count, fetcher.loadState, fetcher.useLocalContentOnly)
            _ = (fetcher.queueType, fetcher.catalogRevision, fetcher.userError)
        }
    }

    // what the playing and queue views read, apart from the progress
    private func queueViews(_ fetcher: TrackFetcher) -> Redraw {
        Redraw {
            _ = (fetcher.currentTrack, fetcher.pendingTracks, fetcher.isPaused)
            _ = (fetcher.playbackProblem, fetcher.savedGain, fetcher.currentTrackGainDB)
        }
    }

    private func progressViews(_ fetcher: TrackFetcher) -> Redraw {
        Redraw {
            _ = (fetcher.progressBarLevel?.level, fetcher.totalDuration, fetcher.completionTime)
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
    func anIdenticalRefreshChangesNothing(paused: Bool) {
        let fetcher = makeFetcher()
        fetcher.update(playingQueue: queue(position: 10, paused: paused))
        let queued = queueViews(fetcher)
        let progress = progressViews(fetcher)

        fetcher.update(playingQueue: queue(position: 10, paused: paused))
        fetcher.updateProgress(position: 10, duration: 60)

        #expect(!queued.needed)
        #expect(!progress.needed)
    }

    @Test func playbackProgressDoesNotRedrawTheBrowseLists() {
        let fetcher = makeFetcher(tracks: [makeTrack("a"), makeTrack("b")])
        fetcher.update(playingQueue: queue(position: 10))
        let window = TrackFetcher(browsing: fetcher)
        let lists = browseLists(fetcher)
        let windowLists = browseLists(window)
        let queued = queueViews(fetcher)
        let progress = progressViews(fetcher)

        fetcher.update(playingQueue: queue(position: 11))
        fetcher.updateProgress(position: 12, duration: 60)

        #expect(progress.needed)
        #expect(!lists.needed)
        #expect(!windowLists.needed)
        #expect(!queued.needed)
        #expect(fetcher.progressBarLevel?.level == 12)
        #expect(fetcher.playingQueue?.playingTrackPosition == 11)
    }

    @Test func pauseAndQueueChangesRedrawTheQueueViewsOnly() {
        let fetcher = makeFetcher()
        fetcher.update(playingQueue: queue(position: 10))
        let lists = browseLists(fetcher)

        var queued = queueViews(fetcher)
        fetcher.update(playingQueue: queue(position: 10, paused: true))
        #expect(fetcher.isPaused)
        #expect(queued.needed)

        queued = queueViews(fetcher)
        fetcher.update(playingQueue: queue(position: 10, paused: true, hashes: ["a", "c"]))
        #expect(fetcher.pendingTracks.map(\.SHA1) == ["c"])
        #expect(queued.needed)
        #expect(!lists.needed)
    }

    // a list that only asks for one artist's albums, as the iPhone's does
    @Test func aCatalogChangeRedrawsAListThatOnlyLooksUpAlbums() {
        let fetcher = makeFetcher(tracks: [makeTrack("a")])
        _ = fetcher.albums(forArtist: "Artist")   // the index is already built
        let albums = Redraw { _ = fetcher.albums(forArtist: "Artist") }

        fetcher.allTracks = [makeTrack("a"), makeTrack("b")]

        #expect(albums.needed)
    }

    @Test func aWindowsListsFollowTheSharedState() {
        let fetcher = makeFetcher(tracks: [makeTrack("a")])
        let window = TrackFetcher(browsing: fetcher)
        let tint = Redraw { _ = window.cachedTrackSHA1s }
        let offline = Redraw { _ = window.useLocalContentOnly }

        fetcher.cachedTrackSHA1s = ["a"]
        #expect(tint.needed)
        #expect(window.cachedTrackSHA1s == ["a"])

        fetcher.useLocalContentOnly = true
        #expect(offline.needed)
        #expect(window.useLocalContentOnly)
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

    @Test func searchFindsShortQueries() {
        let fetcher = makeFetcher(tracks: [makeTrack("U2 song"), makeTrack("Yes song")])
        #expect(fetcher.search(for: "u2").map(\.SHA1) == ["U2 song"])
        #expect(fetcher.search(for: "yes").map(\.SHA1) == ["Yes song"])
        #expect(fetcher.search(for: " u2 ").map(\.SHA1) == ["U2 song"])
        for query in ["", "u", " u ", "   "] {
            #expect(fetcher.search(for: query).isEmpty)
        }
    }

    @Test func anEmptySearchListSaysWhy() {
        #expect(SearchMessage(query: "", hasResults: false) == .tooShort)
        #expect(SearchMessage(query: " u ", hasResults: false) == .tooShort)
        #expect(SearchMessage(query: " zz ", hasResults: false) == .noMatches("zz"))
        #expect(SearchMessage(query: "u2", hasResults: true) == nil)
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
