import Foundation
import Testing
import DJukeboxCommon
@testable import DJukeboxClient

// A window's browse fetcher (TrackFetcher(browsing:)) follows the app's one.
@MainActor
struct BrowseFetcherTests {
    private func makeLocalTracks(_ hashes: [String]) -> FakeLocalTracks {
        FakeLocalTracks(Dictionary(uniqueKeysWithValues: hashes.map {
            ($0, URL(fileURLWithPath: "/nonexistent/\($0).mp3"))
        }))
    }

    private func addPlayer(_ queue: PlayingQueueType, to fetcher: TrackFetcher) -> FakeAudioPlayer {
        let fake = FakeAudioPlayer()
        let history = HistoryFetcher(withServer: OfflineServer(), trackFetcher: fetcher)
        fetcher.add(queueType: queue,
                    withPlayer: AsyncAudioPlayer(player: fake, fetcher: fetcher, history: history))
        return fake
    }

    // AudioPlayerType isn't class-bound, so cast to the fake before comparing
    private func underlyingPlayer(of fetcher: TrackFetcher) -> FakeAudioPlayer? {
        (fetcher.audioPlayer.player as? AsyncAudioPlayer)?.player as? FakeAudioPlayer
    }

    @Test func offlineBrowseListsTheDownloadedTracks() {
        let shared = makeFetcher()
        shared.localTracks = makeLocalTracks(["a", "b"])
        shared.useLocalContentOnly = true

        // a window opened while already offline
        let browse = TrackFetcher(browsing: shared)

        #expect(browse.useLocalContentOnly)
        #expect(browse.loadState == .loaded)
        #expect(browse.artists.map(\.Artist) == ["Artist"])
        #expect(browse.albums(forArtist: "Artist").count == 1)
        #expect(browse.tracks(forArtist: "Artist").map(\.SHA1).sorted() == ["a", "b"])
        #expect(browse.cachedTrackSHA1s == ["a", "b"])
        #expect(browse.downloadedTracks.count == 2)   // what Cache All works with
    }

    @Test func catalogChangesReachOpenWindows() {
        let shared = makeFetcher()
        let first = TrackFetcher(browsing: shared)
        let second = TrackFetcher(browsing: shared)
        first.showAlbums(forArtist: "Artist")
        first.showTracks(for: makeTrack("a"))
        #expect(first.tracks.isEmpty)
        #expect(first.loadState == .idle)

        shared.localTracks = makeLocalTracks(["a", "b"])
        shared.useLocalContentOnly = true

        #expect(first.tracks.map(\.SHA1).sorted() == ["a", "b"])
        #expect(first.albums.count == 1)
        #expect(first.loadState == .loaded)
        #expect(first.artistCacheStatus["Artist"] == .full)
        #expect(second.allTracks.count == 2)
        #expect(second.artists.count == 1)
        #expect(second.tracks.isEmpty)   // the selection stays per window

        // Refresh Tracks, after the local cache grew
        shared.localTracks = makeLocalTracks(["a", "b", "c"])
        shared.refreshTracks()

        #expect(first.tracks.count == 3)
        #expect(second.allTracks.count == 3)
    }

    @Test func playsOnTheCurrentQueueAfterASwitch() throws {
        let shared = makeFetcher()
        let local = addPlayer(.local, to: shared)
        let remote = addPlayer(.remote, to: shared)
        try shared.watch(queue: .local)
        let browse = TrackFetcher(browsing: shared)
        #expect(underlyingPlayer(of: browse) === local)

        try shared.watch(queue: .remote)

        #expect(browse.queueType == .remote)
        #expect(underlyingPlayer(of: browse) === remote)
    }
}
