import Foundation
import Testing
import DJukeboxCommon
@testable import DJukeboxClient

@MainActor
struct TrackFetcherTests {
    @Test func updateTotalsRemainingAndPendingTime() {
        let fetcher = makeFetcher()
        let tracks = [makeTrack("a", duration: "0:05:00"),
                      makeTrack("b", duration: "0:01:00"),
                      makeTrack("c", duration: "0:02:00 (approx)")]
        let before = Date()

        fetcher.update(playingQueue: PlayingQueue(isPaused: false,
                                                  tracks: tracks,
                                                  playingTrackDuration: 300,
                                                  playingTrackPosition: 100))

        #expect(fetcher.currentTrack?.SHA1 == "a")
        #expect(fetcher.pendingTracks.map { $0.SHA1 } == ["b", "c"])
        // 200s left of the first track, plus the full length of the other two
        #expect(fetcher.totalDuration == 380)
        #expect(fetcher.completionTime >= before.addingTimeInterval(380))
        #expect(fetcher.completionTime <= Date(timeIntervalSinceNow: 380))
        #expect(fetcher.progressBarLevel?.level == 100)
        #expect(fetcher.progressBarLevel?.max == 300)
    }

    @Test(arguments: [(300, Double.nan), (300, .infinity), (300, -.infinity),
                      (Double.nan, 100), (.infinity, 100), (0, 0)])
    func updateWithUnusableTimesKeepsTotalsFinite(duration: Double, position: Double) {
        let fetcher = makeFetcher()
        fetcher.update(playingQueue: PlayingQueue(isPaused: false,
                                                  tracks: [makeTrack("a"), makeTrack("b")],
                                                  playingTrackDuration: duration,
                                                  playingTrackPosition: position))

        // only the pending track can be counted
        #expect(fetcher.totalDuration == 60)
        #expect(fetcher.progressBarLevel == nil)
    }

    @Test(arguments: [Double.nan, .infinity, -.infinity])
    func updateProgressIgnoresNonFinitePosition(position: Double) {
        let fetcher = makeFetcher()
        fetcher.updateProgress(position: position, duration: 300)

        #expect(fetcher.progressBarLevel == nil)
    }

    @Test(arguments: [Double.nan, .infinity, -.infinity, .greatestFiniteMagnitude])
    func formatOfUnusableDurationIsEmpty(duration: Double) {
        #expect(format(duration: duration) == "")
    }

    @Test func formatPicksTheLargestUnit() {
        #expect(format(duration: 0) == "0 seconds")
        #expect(format(duration: 1) == "1 second")
        #expect(format(duration: 59.9) == "59 seconds")
        #expect(format(duration: 61) == "1 minute")
        #expect(format(duration: 119) == "1 minute")
        #expect(format(duration: 3600) == "1 hour")
        #expect(format(duration: 3661) == "1 hour")
        #expect(format(duration: 7300) == "2 hours")
    }

    @Test func updateWithEmptyQueueClearsTotals() {
        let fetcher = makeFetcher()
        fetcher.update(playingQueue: PlayingQueue(isPaused: false,
                                                  tracks: [makeTrack("a"), makeTrack("b")],
                                                  playingTrackDuration: 60,
                                                  playingTrackPosition: 0))

        fetcher.update(playingQueue: PlayingQueue(isPaused: false,
                                                  tracks: [],
                                                  playingTrackDuration: nil,
                                                  playingTrackPosition: nil))

        #expect(fetcher.currentTrack == nil)
        #expect(fetcher.pendingTracks.isEmpty)
        #expect(fetcher.totalDuration == 0)
        #expect(fetcher.progressBarLevel == nil)
    }

    // The wait is on an unstructured task: a continuation that is never resumed
    // can't be cancelled, so awaiting it directly could outlast the time limit.
    @Test(.timeLimit(.minutes(1)))
    func cachingWithoutALocalStoreCompletes() async throws {
        let fetcher = makeFetcher()
        var finished = false
        Task {
            await fetcher.cache(tracks: [makeTrack("a"), makeTrack("b")])?.value
            finished = true
        }

        let deadline = Date(timeIntervalSinceNow: 10)
        while !finished && Date() < deadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }

        #expect(finished)
    }

    @Test(.timeLimit(.minutes(1)))
    func settingTheCurrentModeAgainDoesNotReload() async {
        let server = CountingServer()
        let fetcher = TrackFetcher(withServer: server)
        fetcher.start()
        await waitFor { fetcher.loadState == .loaded }
        #expect(server.listCalls == 1)

        fetcher.useLocalContentOnly = false

        // a reload would say .loading at once
        #expect(fetcher.loadState == .loaded)
        try? await Task.sleep(for: .milliseconds(50))
        #expect(server.listCalls == 1)
    }

    @Test func initializeLeavesTheLoadToStart() {
        let fetcher = makeFetcher()
        fetcher.initialize(with: RuntimeState(isOffline: true, playingQueue: .local))
        #expect(fetcher.useLocalContentOnly)
        #expect(fetcher.loadState == .idle)
    }

    @Test func aQueueThatCannotBeRestoredIsReported() {
        let fetcher = makeFetcher()   // no local player is registered
        fetcher.initialize(with: RuntimeState(playingQueue: .local, playingTrack: "a"))
        #expect(fetcher.userError?.message.hasPrefix("Couldn't restore the queue") == true)
    }

    @Test func goingOfflineWithoutALocalStoreIsReported() {
        let fetcher = makeFetcher()
        fetcher.useLocalContentOnly = true
        #expect(fetcher.userError?.message == "There is no local storage on this device.")
        #expect(fetcher.loadState == .failed)
    }

    @Test func artistSearchMatchesArtistNamesOnly() {
        let fetcher = makeFetcher(tracks: [makeTrack("song")])
        fetcher.artists = [makeTrack("song")]   // artist "Artist", album "Album"
        #expect(fetcher.artists(matching: "aRTi").map(\.SHA1) == ["song"])
        #expect(fetcher.artists(matching: "album").isEmpty)
        #expect(fetcher.artists(matching: "song").isEmpty)
    }

    // The first action's read of the queue is answered only after the second's
    // has been shown.
    @Test(.timeLimit(.minutes(1)))
    func aLateReplyDoesNotReplaceANewerQueue() async {
        let fetcher = makeFetcher()
        let player = HeldQueuePlayer()
        fetcher.add(queueType: .remote, withPlayer: player)
        fetcher.audioPlayer.player = player

        fetcher.clearPlayingQueue()
        await waitFor { player.isHolding }
        fetcher.shuffleQueue()
        await waitFor { fetcher.currentTrack?.SHA1 == "new" }

        player.release()
        await waitFor { player.answeredHeldRead }
        try? await Task.sleep(for: .milliseconds(50))

        #expect(fetcher.currentTrack?.SHA1 == "new")
    }

    private func waitFor(_ condition: () -> Bool) async {
        for _ in 0..<500 where !condition() {
            try? await Task.sleep(for: .milliseconds(10))
        }
        #expect(condition())
    }
}

// Counts the requests for the track list.
private final class CountingServer: ServerType, @unchecked Sendable {
    private let lock = NSLock()
    private var calls = 0
    var listCalls: Int { lock.withLock { calls } }

    var authHeaderValue: String { "token" }
    var url: String { "http://example.invalid" }
    var hasServer: Bool { true }

    func listTracks() async throws -> [AudioTrack] {
        lock.withLock { calls += 1 }
        return [makeTrack("a")]
    }
    func listHistory() async throws -> PlayingHistory { PlayingHistory() }
    func listHistory(since: Int) async throws -> PlayingHistory { PlayingHistory() }
    func post(history: ServerHistoryEntry) async throws {}
    func setVolumeAdjustment(_ adjustment: VolumeAdjustment) async throws {}
    func savedGain(forHash hash: String) async throws -> Double? { nil }
    func masterGain() async throws -> Double? { nil }
    func setMasterGain(_ decibels: Double) async throws {}
    func serverVersion() async throws -> ServerVersionInfo { throw ServerConnectionError.notConnected }
}

// Holds its first queue read, which then answers "old"; later ones say "new".
@MainActor
private final class HeldQueuePlayer: AsyncAudioPlayerType {
    private var reads = 0
    private var held: CheckedContinuation<Void, Never>?
    private(set) var answeredHeldRead = false
    var isHolding: Bool { held != nil }

    func release() {
        held?.resume()
        held = nil
    }

    func listPlayingQueue() async throws -> PlayingQueue {
        reads += 1
        let first = reads == 1
        if first {
            await withCheckedContinuation { held = $0 }
            answeredHeldRead = true
        }
        return PlayingQueue(isPaused: false, tracks: [makeTrack(first ? "old" : "new")],
                            playingTrackDuration: nil, playingTrackPosition: nil)
    }

    var isPaused: Bool { false }
    var playingTrackPosition: TimeInterval { 0 }
    func playTrack(withHash hash: String) async throws -> AudioTrack { makeTrack(hash) }
    func playTracks(_ tracks: [AudioTrack]) async throws -> Bool { true }
    func stopPlayingTrack(withHash hash: String, atIndex index: Int) async throws -> Bool { true }
    func movePlayingTrack(withHash hash: String, fromIndex: Int,
                          toIndex: Int) async throws -> PlayingQueue { try await listPlayingQueue() }
    func update(with runtimeState: RuntimeState) {}
    func playRandomTrack() async throws -> AudioTrack { makeTrack("random") }
    func playRandomTrack(forArtist artist: String) async throws -> AudioTrack { makeTrack("random") }
    func playNewRandomTrack() async throws -> AudioTrack { makeTrack("random") }
    func playNewRandomTrack(forArtist artist: String) async throws -> AudioTrack { makeTrack("random") }
    func clearPlayingQueue() async throws -> Bool { true }
    func pausePlaying() async throws -> Bool { true }
    func resumePlaying() async throws -> Bool { true }
    func shuffleQueue() async throws {}
    func setPlayForever(_ enabled: Bool) async throws {}
    func playUntil(date: Date) async throws -> PlayingQueue { try await listPlayingQueue() }
    func setLivePlaybackGain(decibels: Double) {}
    func setMasterGain(decibels: Double, reapply: Bool) {}
    func noteQueue(_ queue: PlayingQueue) {}
    var playbackProblem: PlaybackProblem? { nil }
}
