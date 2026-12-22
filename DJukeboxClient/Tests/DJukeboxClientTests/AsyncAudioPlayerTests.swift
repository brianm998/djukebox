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
}
