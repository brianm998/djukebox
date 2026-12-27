import Foundation
import Testing
@testable import DJukeboxClient

@MainActor
struct AsyncAudioPlayerTests {
    // AsyncAudioPlayer and HistoryFetcher hold the fetcher weakly, so each test
    // has to keep it alive until it is done
    // Tracks are playable (resolve to a downloaded file) unless listed in `unplayable`.
    private func makePlayer(tracks: [AudioTrack],
                            unplayable: Set<String> = []) -> (AsyncAudioPlayer, FakeAudioPlayer, TrackFetcher) {
        let fetcher = makeFetcher(tracks: tracks)
        let files = tracks.filter { !unplayable.contains($0.SHA1) }.map {
            ($0.SHA1, URL(fileURLWithPath: "/tmp/\($0.SHA1).mp3"))
        }
        fetcher.catalog.setLocalTracks(FakeLocalTracks(Dictionary(uniqueKeysWithValues: files)))
        let fake = FakeAudioPlayer()
        fake.retainedFetcher = fetcher
        let history = HistoryFetcher(withServer: OfflineServer(), trackFetcher: fetcher)
        return (AsyncAudioPlayer(player: fake, fetcher: fetcher, history: history), fake, fetcher)
    }

    @Test func playTrackQueuesItAndResumes() async throws {
        let (player, fake, fetcher) = makePlayer(tracks: [makeTrack("a")])
        fake.isPaused = true

        let track = try await player.playTrack(withHash: "a")

        #expect(track.SHA1 == "a")
        #expect(fake.trackQueue == ["a"])
        #expect(!fake.isPaused)
        withExtendedLifetime(fetcher) {}
    }

    @Test func playTrackRejectsUnknownHash() async {
        let (player, fake, fetcher) = makePlayer(tracks: [makeTrack("a")])
        fake.isPaused = true

        await #expect(throws: AudioPlayerError.trackNotFound) {
            _ = try await player.playTrack(withHash: "nope")
        }
        #expect(fake.trackQueue.isEmpty)
        #expect(fake.isPaused)
        withExtendedLifetime(fetcher) {}
    }

    @Test func randomAndTimedPlaybackStartAPausedPlayer() async throws {
        let requests: [@MainActor (AsyncAudioPlayer, String) async throws -> Void] = [
            { player, _ in _ = try await player.playRandomTrack() },
            { player, artist in _ = try await player.playRandomTrack(forArtist: artist) },
            { player, _ in _ = try await player.playNewRandomTrack() },
            { player, artist in _ = try await player.playNewRandomTrack(forArtist: artist) },
            { player, _ in
                let queue = try await player.playUntil(date: Date(timeIntervalSinceNow: 1000))
                #expect(!queue.isPaused)
            },
        ]
        for request in requests {
            let track = makeTrack("a")
            let (player, fake, fetcher) = makePlayer(tracks: [track])
            fake.isPaused = true

            try await request(player, track.Artist)

            #expect(fake.trackQueue == ["a"])
            #expect(!fake.isPaused)
            withExtendedLifetime(fetcher) {}
        }
    }

    // "a" is playing and "b" queued, a minute each
    @Test(arguments: [30.0, 125.0])   // long enough already; nothing fits the gap
    func playUntilWithNothingToAddStillStartsTheQueue(seconds: TimeInterval) async throws {
        let tracks = ["a", "b", "c"].map { makeTrack($0) }
        let (player, fake, fetcher) = makePlayer(tracks: tracks)
        fake.playingTrack = tracks[0]
        fake.trackQueue = ["b"]
        fake.isPaused = true

        let queue = try await player.playUntil(date: Date(timeIntervalSinceNow: seconds))

        #expect(fake.trackQueue == ["b"])
        #expect(!fake.isPaused)
        #expect(!queue.isPaused)
        withExtendedLifetime(fetcher) {}
    }

    @Test func playUntilThePastLeavesAPausedPlayerPaused() async throws {
        let (player, fake, fetcher) = makePlayer(tracks: [makeTrack("a")])
        fake.trackQueue = ["a"]
        fake.isPaused = true

        let queue = try await player.playUntil(date: Date(timeIntervalSinceNow: -60))

        #expect(fake.trackQueue == ["a"])
        #expect(fake.isPaused)
        #expect(queue.isPaused)
        withExtendedLifetime(fetcher) {}
    }

    @Test func nothingToPickLeavesAPausedPlayerPaused() async throws {
        let track = makeTrack("a")
        let (player, fake, fetcher) = makePlayer(tracks: [track], unplayable: ["a"])
        fake.isPaused = true

        await #expect(throws: AudioPlayerError.noTrackAvailable) {
            _ = try await player.playRandomTrack()
        }
        await #expect(throws: AudioPlayerError.noTrackAvailable) {
            _ = try await player.playRandomTrack(forArtist: track.Artist)
        }
        await #expect(throws: AudioPlayerError.noTrackAvailable) {
            _ = try await player.playNewRandomTrack()
        }
        await #expect(throws: AudioPlayerError.noTrackAvailable) {
            _ = try await player.playNewRandomTrack(forArtist: track.Artist)
        }
        _ = try await player.playUntil(date: Date(timeIntervalSinceNow: 600))

        #expect(fake.trackQueue.isEmpty)
        #expect(fake.isPaused)
        withExtendedLifetime(fetcher) {}
    }

    @Test func randomPlaybackWhilePlayingAddsToTheQueue() async throws {
        let tracks = ["a", "b"].map { makeTrack($0) }
        let (player, fake, fetcher) = makePlayer(tracks: tracks, unplayable: ["a"])
        fake.playingTrack = tracks[0]

        _ = try await player.playRandomTrack()
        _ = try await player.playUntil(date: Date(timeIntervalSinceNow: 30))

        #expect(fake.playingTrack?.SHA1 == "a")
        #expect(fake.trackQueue == ["b"])
        #expect(!fake.isPaused)
        withExtendedLifetime(fetcher) {}
    }

    @Test func playingQueueIsPlayingTrackThenKnownQueuedTracks() async throws {
        let tracks = [makeTrack("a"), makeTrack("b"), makeTrack("c")]
        let (player, fake, fetcher) = makePlayer(tracks: tracks)
        fake.playingTrack = tracks[2]
        fake.playingTrackDuration = 60
        fake.playingTrackPosition = 10
        fake.trackQueue = ["b", "unknown", "a"]
        fake.isPaused = true

        let queue = try await player.listPlayingQueue()

        #expect(queue.tracks.map { $0.SHA1 } == ["c", "b", "a"])
        #expect(queue.isPaused)
        #expect(queue.playingTrackDuration == 60)
        #expect(queue.playingTrackPosition == 10)
        withExtendedLifetime(fetcher) {}
    }

    @Test func playUntilFillsTheRemainingTime() async throws {
        let playing = makeTrack("playing", duration: "0:01:40")
        let queued = makeTrack("queued")
        let fillers = ["x", "y", "z"].map { makeTrack($0) }
        let unusable = [makeTrack("long", duration: "1:00:00"),
                        makeTrack("empty", duration: "0:00:00"),
                        makeTrack("unknown", duration: nil)]
        let (player, fake, fetcher) = makePlayer(tracks: [playing, queued] + fillers + unusable)
        fake.playingTrack = playing
        fake.playingTrackDuration = 100
        fake.playingTrackPosition = 40
        fake.trackQueue = ["queued"]

        // 60s left of the playing track + 60s queued + room for two more
        // (150s, well clear of both the two and three track boundaries)
        let queue = try await player.playUntil(date: Date(timeIntervalSinceNow: 270))

        let added = fake.trackQueue.dropFirst()
        #expect(added.count == 2)
        #expect(Set(added).count == 2)
        #expect(Set(added).isSubset(of: ["x", "y", "z"]))
        #expect(queue.tracks.map { $0.SHA1 } == ["playing", "queued"] + added)
        withExtendedLifetime(fetcher) {}
    }

    @Test func playUntilSkipsTracksTheCatalogCannotResolve() async throws {
        let tracks = ["a", "b", "c"].map { makeTrack($0) }
        let (player, fake, fetcher) = makePlayer(tracks: tracks, unplayable: ["a", "c"])

        _ = try await player.playUntil(date: Date(timeIntervalSinceNow: 1000))

        #expect(fake.trackQueue == ["b"])
        withExtendedLifetime(fetcher) {}
    }

    @Test func randomTrackIsOnlyPickedFromPlayableTracks() async throws {
        let tracks = ["a", "b", "c"].map { makeTrack($0) }
        let (player, fake, fetcher) = makePlayer(tracks: tracks, unplayable: ["a", "c"])

        let track = try await player.playRandomTrack()

        #expect(track.SHA1 == "b")
        #expect(fake.trackQueue == ["b"])
        withExtendedLifetime(fetcher) {}
    }

    @Test func newRandomWithEverythingPlayedQueuesTheLeastRecentlyPlayed() async throws {
        let tracks = ["a", "b", "c", "d"].map { makeTrack($0) }
        let (player, fake, fetcher) = makePlayer(tracks: tracks, unplayable: ["d"])
        player.history.ingest(PlayingHistory(plays: ["a": [100, 400], "b": [200], "d": [1]],
                                             skips: ["c": [300]]))

        _ = try await player.playNewRandomTrack()   // b: d has no file
        _ = try await player.playNewRandomTrack()   // c: b is queued now
        _ = try await player.playNewRandomTrack(forArtist: tracks[0].Artist)

        #expect(fake.trackQueue == ["b", "c", "a"])
        withExtendedLifetime(fetcher) {}
    }

    @Test func localOnlyRejectsStreamURLsForRandomAndTimedPlayback() async throws {
        let (player, fake, fetcher) = makePlayer(tracks: [makeTrack("a")])
        fetcher.localTracks = FakeLocalTracks(["a": URL(string: "https://example.invalid/stream/a")!])
        fetcher.useLocalContentOnly = true
        await #expect(throws: AudioPlayerError.noTrackAvailable) {
            _ = try await player.playRandomTrack()
        }
        await #expect(throws: AudioPlayerError.noTrackAvailable) {
            _ = try await player.playNewRandomTrack()
        }
        _ = try await player.playUntil(date: Date(timeIntervalSinceNow: 600))
        #expect(fake.trackQueue.isEmpty)
    }

    @Test func playUntilThePastAddsNothing() async throws {
        let (player, fake, fetcher) = makePlayer(tracks: [makeTrack("a")])

        let queue = try await player.playUntil(date: Date(timeIntervalSinceNow: -60))

        #expect(queue.tracks.isEmpty)
        #expect(fake.trackQueue.isEmpty)
        withExtendedLifetime(fetcher) {}
    }

    @Test func pendingIndexesAreQueueIndexesWhileATrackIsPlaying() async throws {
        let tracks = [makeTrack("a"), makeTrack("b"), makeTrack("c")]
        let (player, fake, fetcher) = makePlayer(tracks: tracks)
        fake.playingTrack = tracks[0]
        fake.trackQueue = ["b", "c"]

        _ = try await player.movePlayingTrack(withHash: "c", fromIndex: 1, toIndex: 0)
        _ = try await player.stopPlayingTrack(withHash: "c", atIndex: 1)
        _ = try await player.stopPlayingTrack(withHash: "a", atIndex: -1)

        #expect(fake.moves == [[1, 0]])
        #expect(fake.stoppedIndexes == [1, -1])
        withExtendedLifetime(fetcher) {}
    }

    @Test func pendingIndexesSkipTheQueueHeadWhenNothingIsPlaying() async throws {
        let tracks = [makeTrack("a"), makeTrack("b"), makeTrack("c")]
        let (player, fake, fetcher) = makePlayer(tracks: tracks)
        fake.trackQueue = ["a", "b", "c"]

        _ = try await player.movePlayingTrack(withHash: "c", fromIndex: 1, toIndex: 0)
        _ = try await player.stopPlayingTrack(withHash: "c", atIndex: 1)
        _ = try await player.stopPlayingTrack(withHash: "a", atIndex: -1)

        #expect(fake.moves == [[2, 1]])
        #expect(fake.stoppedIndexes == [2, -1])
        withExtendedLifetime(fetcher) {}
    }

    @Test func negativePendingIndexIsNotMoved() async {
        let (player, fake, fetcher) = makePlayer(tracks: [makeTrack("a"), makeTrack("b")])
        fake.trackQueue = ["a", "b"]

        await #expect(throws: AudioPlayerError.moveFailed) {
            _ = try await player.movePlayingTrack(withHash: "a", fromIndex: -1, toIndex: 0)
        }
        #expect(fake.moves.isEmpty)
        withExtendedLifetime(fetcher) {}
    }

    // "a" (streamed) is playing, with "b" (streamed) and "c" (downloaded)
    // pending, when the client goes offline.
    private func makeOfflineQueue(server: SilentServer) throws -> (AVDoghouseAudioPlayer, TrackFetcher) {
        let tracks = ["a", "b", "c"].map { makeTrack($0) }
        let fetcher = TrackFetcher(withServer: OfflineServer(url: server.url))
        fetcher.trackMap = Dictionary(uniqueKeysWithValues: tracks.map { ($0.SHA1, $0) })
        fetcher.catalog.update(trackMap: fetcher.trackMap)
        fetcher.localTracks = FakeLocalTracks(["c": URL(fileURLWithPath: "/tmp/c.mp3")])
        let doghouse = AVDoghouseAudioPlayer(trackFinder: fetcher.catalog,
                                             historyWriter: DiscardingHistoryWriter())
        doghouse.isPaused = true
        for track in tracks { doghouse.play(sha1Hash: track.SHA1) }
        let history = HistoryFetcher(withServer: OfflineServer(), trackFetcher: fetcher)
        fetcher.add(queueType: .local,
                    withPlayer: AsyncAudioPlayer(player: doghouse, fetcher: fetcher, history: history))
        try fetcher.watch(queue: .local)
        fetcher.useLocalContentOnly = true
        #expect(fetcher.catalog.track(forHash: "a") == nil)
        return (doghouse, fetcher)
    }

    @Test func goingOfflineKeepsStreamedTracksInTheQueue() async throws {
        let server = try SilentServer()
        let (_, fetcher) = try makeOfflineQueue(server: server)
        let player = try #require(fetcher.audioPlayer.player)

        let queue = try await player.listPlayingQueue()

        #expect(queue.tracks.map { $0.SHA1 } == ["a", "b", "c"])
        withExtendedLifetime((server, fetcher)) {}
    }

    @Test func offlineStopAndMoveActOnTheIntendedTracks() async throws {
        let server = try SilentServer()
        let (doghouse, fetcher) = try makeOfflineQueue(server: server)
        let player = try #require(fetcher.audioPlayer.player)

        let queue = try await player.movePlayingTrack(withHash: "c", fromIndex: 1, toIndex: 0)
        #expect(queue.tracks.map { $0.SHA1 } == ["a", "c", "b"])

        _ = try await player.stopPlayingTrack(withHash: "a", atIndex: -1)
        #expect(doghouse.playingTrack?.SHA1 == "c")
        #expect(doghouse.trackQueue == ["b"])
        withExtendedLifetime((server, fetcher)) {}
    }

    @Test func offlineSkipPassesOverAStreamedTrackAndKeepsItQueued() async throws {
        let server = try SilentServer()
        let (doghouse, fetcher) = try makeOfflineQueue(server: server)

        doghouse.skip()   // from "a": "b" can't play, "c" can

        #expect(doghouse.playingTrack?.SHA1 == "c")
        #expect(doghouse.trackQueue == ["b"])
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        fetcher.persistRuntimeState(to: url)
        let saved = RuntimeState.saved(defaultPlayingQueue: .local, from: url)
        #expect(saved.playingTrack == "c")
        #expect(saved.pendingTracks == ["b"])
        withExtendedLifetime((server, fetcher)) {}
    }

    @Test func theSavedQueueKeepsStreamedTracksAfterGoingOffline() throws {
        let server = try SilentServer()
        let (_, fetcher) = try makeOfflineQueue(server: server)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }

        fetcher.persistRuntimeState(to: url)

        let saved = RuntimeState.saved(defaultPlayingQueue: .local, from: url)
        #expect(saved.playingTrack == "a")
        #expect(saved.pendingTracks == ["b", "c"])
        withExtendedLifetime((server, fetcher)) {}
    }
}

// Accepts connections (into its backlog) and never answers, so a stream from it
// stays loading instead of failing.
private final class SilentServer {
    private let socketFD: Int32
    let url: String

    init() throws {
        // a local: the closure below can't capture self before url is set
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        socketFD = fd
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let ok = withUnsafeMutablePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, length) == 0 && listen(fd, 16) == 0
                    && getsockname(fd, $0, &length) == 0
            }
        }
        try #require(ok)
        url = "http://127.0.0.1:\(UInt16(bigEndian: address.sin_port))"
    }

    deinit { close(socketFD) }
}
