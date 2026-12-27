import AVFoundation
import Foundation
import os
import Testing
import DJukeboxCommon
@testable import DJukeboxClient

private struct FakeHistoryWriter: HistoryWriterType {
    func writePlay(of sha1: String, at date: Date) throws {}
    func writeSkip(of sha1: String, at date: Date) throws {}
}

// Stands in for whatever stops playback from outside: play() can be made to
// do nothing.
private final class StubbornPlayer: AVQueuePlayer {
    nonisolated(unsafe) var refusesToPlay = false
    override func play() {
        if !refusesToPlay { super.play() }
    }
}

// Queue edits on a real doghouse player. Setting trackQueue directly leaves its
// AVQueuePlayer empty, as after a failed item.
@MainActor
struct AVDoghouseAudioPlayerQueueTests {
    private func makeDoghouse(queue: [String]) -> AVDoghouseAudioPlayer {
        let catalog = TrackCatalog(serverURL: "", authHeaderValue: "local")
        let player = AVDoghouseAudioPlayer(trackFinder: catalog,
                                           historyWriter: FakeHistoryWriter())
        player.trackQueue = queue
        return player
    }

    @Test(arguments: [(-1, 0), (3, 0), (0, -1), (0, 3)])
    func moveRejectsOutOfRangeIndexes(from: Int, to: Int) {
        let player = makeDoghouse(queue: ["a", "b", "c"])

        #expect(!player.move(track: makeTrack("a"), fromIndex: from, toIndex: to))
        #expect(player.trackQueue == ["a", "b", "c"])
    }

    @Test func moveOnAnEmptyQueueFails() {
        let player = makeDoghouse(queue: [])

        #expect(!player.move(track: makeTrack("a"), fromIndex: 0, toIndex: 0))
        #expect(player.trackQueue.isEmpty)
    }

    @Test func moveRejectsATrackThatIsNotQueued() {
        let player = makeDoghouse(queue: ["a", "b", "c"])

        #expect(!player.move(track: makeTrack("gone"), fromIndex: 0, toIndex: 2))
        #expect(player.trackQueue == ["a", "b", "c"])
    }

    @Test func moveReorders() {
        let player = makeDoghouse(queue: ["a", "b", "c"])

        #expect(player.move(track: makeTrack("a"), fromIndex: 0, toIndex: 2))
        #expect(player.trackQueue == ["b", "c", "a"])
        #expect(player.move(track: makeTrack("a"), fromIndex: 2, toIndex: 0))
        #expect(player.trackQueue == ["a", "b", "c"])
    }

    @Test func moveFindsATrackWhoseIndexIsStale() {
        let player = makeDoghouse(queue: ["a", "b", "c"])

        #expect(player.move(track: makeTrack("b"), fromIndex: 2, toIndex: 0))
        #expect(player.trackQueue == ["b", "a", "c"])
    }

    @Test func stopRemovesTheEntryAtTheIndex() {
        let player = makeDoghouse(queue: ["a", "b", "a"])

        #expect(player.stopPlaying(sha1Hash: "a", atIndex: 2))

        #expect(player.trackQueue == ["a", "b"])
    }

    @Test(arguments: [0, 7])
    func stopFindsATrackWhoseIndexIsStale(index: Int) {
        let player = makeDoghouse(queue: ["a", "b", "c"])

        #expect(player.stopPlaying(sha1Hash: "b", atIndex: index))

        #expect(player.trackQueue == ["a", "c"])
    }

    @Test(arguments: [("gone", 0), ("a", -2)])
    func stopLeavesTheQueueAlone(hash: String, index: Int) {
        let player = makeDoghouse(queue: ["a", "b"])

        #expect(!player.stopPlaying(sha1Hash: hash, atIndex: index))

        #expect(player.trackQueue == ["a", "b"])
    }

    // With nothing loaded, the shown track is the queue head: Stop drops it and
    // loads the next playable track, passing over ones that don't resolve.
    @Test func stopWithNothingLoadedAdvances() {
        let catalog = TrackCatalog(serverURL: "", authHeaderValue: "local")
        catalog.setLocalTracks(FakeLocalTracks(["c": URL(fileURLWithPath: "/tmp/c.mp3")]))
        let player = AVDoghouseAudioPlayer(trackFinder: catalog,
                                           historyWriter: FakeHistoryWriter())
        player.isPaused = true
        player.trackQueue = ["a", "b", "c", "d"]

        #expect(player.stopPlaying(sha1Hash: "a", atIndex: -1))

        #expect(player.trackQueue == ["b", "d"])
        #expect(player.player.items().count == 1)
    }

    // After a cold offline relaunch a streamed head has no metadata, so it is
    // hidden and the next entry is the one shown.
    @Test func stopWithNothingLoadedDropsTheShownTrackBehindAHiddenOne() {
        let catalog = TrackCatalog(serverURL: "", authHeaderValue: "local")
        catalog.setLocalTracks(FakeLocalTracks(["b": URL(fileURLWithPath: "/tmp/b.mp3")]))
        let player = AVDoghouseAudioPlayer(trackFinder: catalog,
                                           historyWriter: FakeHistoryWriter())
        player.isPaused = true
        player.trackQueue = ["hidden", "b"]

        #expect(player.stopPlaying(sha1Hash: "b", atIndex: -1))

        #expect(player.trackQueue == ["hidden"])
    }

    // Two real (silent, 10s) tracks, restored the way AsyncAudioPlayer.update
    // does it: paused, position first, then the playing and pending tracks.
    private func makeRestored(at position: TimeInterval) throws -> (AVDoghouseAudioPlayer, URL) {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 8000, channels: 1))
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 80_000))
        buffer.frameLength = buffer.frameCapacity
        try #require(buffer.floatChannelData)[0].update(repeating: 0, count: Int(buffer.frameLength))
        var files: [String: URL] = [:]
        for name in ["a", "b"] {
            let url = dir.appendingPathComponent("\(name).wav")
            try AVAudioFile(forWriting: url, settings: format.settings).write(from: buffer)
            files[name] = url
        }
        let catalog = TrackCatalog(serverURL: "", authHeaderValue: "local")
        catalog.setLocalTracks(FakeLocalTracks(files))
        let player = AVDoghouseAudioPlayer(trackFinder: catalog,
                                           historyWriter: FakeHistoryWriter())
        player.isPaused = true
        player.playingTrackPosition = position
        player.play(sha1Hash: "a")
        player.play(sha1Hash: "b")
        return (player, dir)
    }

    private func waitFor(_ condition: () -> Bool) async throws {
        for _ in 0..<100 where !condition() {
            try await Task.sleep(for: .milliseconds(50))
        }
    }

    @Test func skipDropsTheRestoredPosition() throws {
        let (player, dir) = try makeRestored(at: 5)
        defer { try? FileManager.default.removeItem(at: dir) }

        player.skip()

        #expect(player.playingTrack?.SHA1 == "b")
        #expect(player.seekTime == nil)
    }

    @Test func clearDropsTheRestoredPosition() throws {
        let (player, dir) = try makeRestored(at: 5)
        defer { try? FileManager.default.removeItem(at: dir) }

        player.clearQueue()
        player.play(sha1Hash: "b")

        #expect(player.playingTrack?.SHA1 == "b")
        #expect(player.seekTime == nil)
    }

    @Test func playResumesAtTheRestoredPosition() async throws {
        let (player, dir) = try makeRestored(at: 5)
        defer { try? FileManager.default.removeItem(at: dir) }
        defer { player.clearQueue() }

        player.resume()
        try await waitFor { player.seekTime == nil }

        #expect(player.playingTrack?.SHA1 == "a")
        #expect(try #require(player.playingTrackPosition) >= 4.9)
    }

    // the seek for "a" may still be retrying when "b" takes its place
    @Test func skipWhileTheSeekIsPendingStartsTheNextTrackAtTheBeginning() async throws {
        let (player, dir) = try makeRestored(at: 8)
        defer { try? FileManager.default.removeItem(at: dir) }
        defer { player.clearQueue() }

        player.resume()
        await withCheckedContinuation { done in
            DispatchQueue.main.async { done.resume() }   // after startPlayer's block
        }
        player.skip()
        try await Task.sleep(for: .seconds(1))

        #expect(player.playingTrack?.SHA1 == "b")
        #expect(try #require(player.playingTrackPosition) < 4)
    }

    @Test func moveAndStopWithAnEmptyAVQueuePlayerActOnTheShownTrack() async throws {
        let fetcher = makeFetcher(tracks: ["a", "b", "c", "d"].map { makeTrack($0) })
        let history = HistoryFetcher(withServer: OfflineServer(), trackFetcher: fetcher)
        let doghouse = makeDoghouse(queue: ["a", "b", "c", "d"])
        let player = AsyncAudioPlayer(player: doghouse, fetcher: fetcher, history: history)

        // "a" is shown as current, so pending is b, c, d
        let queue = try await player.movePlayingTrack(withHash: "d", fromIndex: 2, toIndex: 0)
        #expect(queue.tracks.map { $0.SHA1 } == ["a", "d", "b", "c"])

        _ = try await player.stopPlayingTrack(withHash: "b", atIndex: 1)
        #expect(doghouse.trackQueue == ["a", "d", "c"])
    }

    @Test func anotherPlayersFinishedItemLeavesTheQueueAlone() async throws {
        let catalog = TrackCatalog(serverURL: "", authHeaderValue: "local")
        catalog.setLocalTracks(FakeLocalTracks(["a": URL(fileURLWithPath: "/tmp/a.mp3")]))
        let player = AVDoghouseAudioPlayer(trackFinder: catalog,
                                           historyWriter: FakeHistoryWriter())
        player.isPaused = true
        player.trackQueue = ["a"]

        NotificationCenter.default.post(
            name: .AVPlayerItemDidPlayToEndTime,
            object: AVPlayerItem(url: URL(fileURLWithPath: "/tmp/other.mp3")))
        try await Task.sleep(for: .milliseconds(200))

        #expect(player.trackQueue == ["a"])
        #expect(player.player.items().isEmpty)
        #expect(player.isPaused)
    }

    // nothing listens on port 1, so every stream is refused
    private func makeRefused(_ hashes: [String],
                             serverIsReachable: (@Sendable () async -> Bool)? = nil)
        -> (AVDoghouseAudioPlayer, TrackFetcher)
    {
        let tracks = hashes.map { makeTrack($0) }
        let catalog = TrackCatalog(serverURL: "http://127.0.0.1:1", authHeaderValue: "tok")
        catalog.update(trackMap: Dictionary(uniqueKeysWithValues: tracks.map { ($0.SHA1, $0) }))
        let player = AVDoghouseAudioPlayer(trackFinder: catalog,
                                           historyWriter: FakeHistoryWriter(),
                                           serverIsReachable: serverIsReachable,
                                           retryDelay: .milliseconds(10))
        let fetcher = makeFetcher(tracks: tracks)
        let history = HistoryFetcher(withServer: OfflineServer(), trackFetcher: fetcher)
        fetcher.add(queueType: .local,
                    withPlayer: AsyncAudioPlayer(player: player, fetcher: fetcher, history: history))
        return (player, fetcher)
    }

    private func wait(until done: () -> Bool) async throws {
        for _ in 0..<200 where !done() {
            try await Task.sleep(for: .milliseconds(50))
        }
    }

    // paused, so nothing is heard; the items still load, and fail
    @Test func aRefusedConnectionKeepsAndSavesTheWholeQueue() async throws {
        let hashes = (0..<50).map { "track\($0)" }
        let (player, fetcher) = makeRefused(hashes)
        player.isPaused = true
        try fetcher.watch(queue: .local)
        for hash in hashes { player.play(sha1Hash: hash) }

        try await wait { player.playbackProblem != nil }

        #expect(player.playbackProblem == .serverUnreachable)
        #expect(player.isPaused)
        #expect(player.player.items().isEmpty)
        #expect(player.trackQueue == hashes)

        // a track queued meanwhile goes to the back
        player.play(sha1Hash: "track0")
        #expect(player.trackQueue == hashes + ["track0"])

        fetcher.refreshQueue()
        try await wait { fetcher.playbackProblem != nil }
        #expect(fetcher.playbackProblem == .serverUnreachable)

        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        fetcher.persistRuntimeState(to: url)
        let saved = RuntimeState.saved(defaultPlayingQueue: .local, from: url)
        #expect(saved.playingTrack == "track0")
        #expect(saved.pendingTracks == Array(hashes.dropFirst()) + ["track0"])

        _ = try await fetcher.audioPlayer.player?.clearPlayingQueue()
        #expect(player.playbackProblem == nil)
    }

    @Test func aHeldTrackIsRetriedOnceTheServerAnswers() async throws {
        let probes = OSAllocatedUnfairLock(initialState: 0)
        let (player, _) = makeRefused(["a", "b"], serverIsReachable: {
            probes.withLock { $0 += 1; return $0 > 2 }
        })
        player.isPaused = true
        player.play(sha1Hash: "a")
        player.play(sha1Hash: "b")

        // the stream still refuses, so each retry is held again, and they stop
        let expected = 2 + AVDoghouseAudioPlayer.maxAutomaticRetries
        try await wait { probes.withLock { $0 } >= expected && player.playbackProblem != nil }
        try await Task.sleep(for: .milliseconds(500))

        #expect(probes.withLock { $0 } == expected)
        #expect(player.trackQueue == ["a", "b"])
        #expect(player.isPaused)
    }

    @Test func interruptionsAndUnpluggingControlTheHeldTracksResume() async throws {
        let (player, fetcher) = makeRefused(["a"])
        player.play(sha1Hash: "a")   // nothing to hear: the stream is refused
        try await wait { player.playbackProblem != nil }
        let interruptions = PlaybackInterruptions(trackFetcher: fetcher)

        await interruptions.began()
        #expect(!player.suspendAutomaticResume())   // already suspended
        await interruptions.ended(shouldResume: true)
        #expect(player.suspendAutomaticResume())    // due again

        _ = player.restoreAutomaticResume()
        await interruptions.outputDeviceRemoved()
        #expect(!player.suspendAutomaticResume())
        #expect(player.trackQueue == ["a"])
    }

    @Test func aFewBadTracksInARowStopTheQueue() {
        let catalog = TrackCatalog(serverURL: "", authHeaderValue: "local")
        let files = Dictionary(uniqueKeysWithValues: ["a", "b", "c", "d"].map {
            ($0, URL(fileURLWithPath: "/tmp/\($0).mp3"))
        })
        catalog.setLocalTracks(FakeLocalTracks(files))
        let player = AVDoghouseAudioPlayer(trackFinder: catalog,
                                           historyWriter: FakeHistoryWriter())
        player.isPaused = true
        for hash in ["a", "b", "c", "d"] { player.play(sha1Hash: hash) }

        // synchronously, before the real loads can report anything
        for _ in 0..<AVDoghouseAudioPlayer.maxFailuresInARow {
            if let item = player.player.items().first { player.itemDidFail(item) }
        }

        #expect(player.playbackProblem == .repeatedFailures)
        #expect(player.trackQueue == ["c", "d"])
        #expect(player.player.items().isEmpty)
    }

    // Two real (silent, 2s unless told otherwise) tracks, "a" playing and "b" queued.
    private func makePlaying(seconds: Int = 2,
                             stallGrace: Duration = .milliseconds(200),
                             player inner: AVQueuePlayer = AVQueuePlayer()) async throws
        -> (AVDoghouseAudioPlayer, TrackFetcher, URL)
    {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 8000, channels: 1))
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format,
                                                   frameCapacity: AVAudioFrameCount(8000 * seconds)))
        buffer.frameLength = buffer.frameCapacity
        try #require(buffer.floatChannelData)[0].update(repeating: 0, count: Int(buffer.frameLength))
        var files: [String: URL] = [:]
        for name in ["a", "b"] {
            let url = dir.appendingPathComponent("\(name).wav")
            try AVAudioFile(forWriting: url, settings: format.settings).write(from: buffer)
            files[name] = url
        }
        let tracks = ["a", "b"].map { makeTrack($0) }
        let fetcher = makeFetcher(tracks: tracks)
        let catalog = TrackCatalog(serverURL: "", authHeaderValue: "local")
        catalog.update(trackMap: fetcher.trackMap)
        catalog.setLocalTracks(FakeLocalTracks(files))
        let player = AVDoghouseAudioPlayer(trackFinder: catalog,
                                           historyWriter: FakeHistoryWriter(),
                                           stallGrace: stallGrace,
                                           player: inner)
        let history = HistoryFetcher(withServer: OfflineServer(), trackFetcher: fetcher)
        fetcher.add(queueType: .local,
                    withPlayer: AsyncAudioPlayer(player: player, fetcher: fetcher, history: history))
        player.play(sha1Hash: "a")
        player.play(sha1Hash: "b")
        try await wait { player.player.timeControlStatus == .playing }
        #expect(player.player.timeControlStatus == .playing)
        return (player, fetcher, dir)
    }

    @Test func anOutsidePauseIsRecoveredFromAndTheQueueGoesOn() async throws {
        // long tracks: a pause in the last 0.25s of one counts as its end and is
        // not retried, and a loaded runner can be seconds late to pause
        let (player, _, dir) = try await makePlaying(seconds: 10)
        defer { try? FileManager.default.removeItem(at: dir) }
        defer { player.clearQueue() }

        player.player.pause()
        // the status alone may not show the pause yet
        try await wait { player.stallRetries > 0 && player.player.timeControlStatus == .playing }

        #expect(player.playingTrack?.SHA1 == "a")
        #expect(player.player.timeControlStatus == .playing)
        #expect(!player.isPaused)
        // timing decides how many retries it takes: a slow player gets another
        #expect((1...AVDoghouseAudioPlayer.maxStallRetries).contains(player.stallRetries))

        _ = await player.player.seek(to: CMTime(seconds: 9, preferredTimescale: 600))
        try await wait { player.playingTrack?.SHA1 == "b" && player.player.timeControlStatus == .playing }

        #expect(player.playingTrack?.SHA1 == "b")
        #expect(player.player.timeControlStatus == .playing)
        #expect(!player.isPaused)
    }

    @Test func whenRetriesDoNotTakeItShowsPausedAndOneResumePlays() async throws {
        let inner = StubbornPlayer()
        let (player, _, dir) = try await makePlaying(player: inner)
        defer { try? FileManager.default.removeItem(at: dir) }
        defer { player.clearQueue() }

        inner.refusesToPlay = true
        inner.pause()
        #expect(!player.isPaused)
        try await wait { player.isPaused }

        #expect(player.isPaused)
        #expect(player.stallRetries == AVDoghouseAudioPlayer.maxStallRetries)

        inner.refusesToPlay = false
        player.resume()
        try await wait { inner.timeControlStatus == .playing }
        #expect(inner.timeControlStatus == .playing)
        #expect(!player.isPaused)
    }

    @Test func resumeStartsAPlayerStoppedFromOutside() async throws {
        let (player, _, dir) = try await makePlaying(stallGrace: .seconds(60))
        defer { try? FileManager.default.removeItem(at: dir) }
        defer { player.clearQueue() }

        player.player.pause()
        #expect(!player.isPaused)
        player.resume()
        try await wait { player.player.timeControlStatus == .playing }

        #expect(player.player.timeControlStatus == .playing)
        #expect(!player.isPaused)
        #expect(player.stallRetries == 0)
    }

    // the system stops the player itself, and the app hears why a moment later
    @Test(arguments: ["user pause", "interruption", "unplugged"])
    func theRetryDoesNotOverrideADeliberatePause(cause: String) async throws {
        let (player, fetcher, dir) = try await makePlaying()
        defer { try? FileManager.default.removeItem(at: dir) }
        defer { player.clearQueue() }
        let interruptions = PlaybackInterruptions(trackFetcher: fetcher)

        if cause != "user pause" { player.player.pause() }
        switch cause {
        case "interruption": await interruptions.began()
        case "unplugged": await interruptions.outputDeviceRemoved()
        default: player.pause()
        }
        try await Task.sleep(for: .seconds(1))

        #expect(player.isPaused)
        #expect(player.player.timeControlStatus == .paused)
        #expect(player.stallRetries == 0)

        if cause == "interruption" {
            await interruptions.ended(shouldResume: true)
            try await wait { player.player.timeControlStatus == .playing }
            #expect(player.player.timeControlStatus == .playing)
            #expect(!player.isPaused)
        }
    }

    // the pause can follow the notification, or find nothing to pause
    @Test(arguments: [true, false])
    func noRestartWhileInterruptedOrWithoutAnOutput(interrupted: Bool) async throws {
        let (player, _, dir) = try await makePlaying()
        defer { try? FileManager.default.removeItem(at: dir) }
        defer { player.clearQueue() }

        if interrupted { player.interruptionBegan() } else { player.outputRouteLost() }
        player.player.pause()
        try await wait { player.isPaused }

        #expect(player.isPaused)
        #expect(player.player.timeControlStatus == .paused)
        #expect(player.stallRetries == 0)
    }

    @Test func aNaturalTrackEndIsNotRetried() async throws {
        let (player, _, dir) = try await makePlaying(stallGrace: .milliseconds(20))
        defer { try? FileManager.default.removeItem(at: dir) }
        defer { player.clearQueue() }

        try await wait { player.player.items().isEmpty && player.trackQueue.isEmpty }
        try await Task.sleep(for: .milliseconds(200))

        #expect(player.player.items().isEmpty)
        #expect(player.stallRetries == 0)
    }

    private func seekNearTheEnd(_ player: AVDoghouseAudioPlayer) async {
        _ = await player.player.seek(to: CMTime(seconds: 1.8, preferredTimescale: 600),
                                     toleranceBefore: .zero, toleranceAfter: .zero)
    }

    // No end notification comes for this. Pausing first is sure to stop short
    // of the end; seeking first is how a pause in the last 0.25 s arrives.
    @Test(arguments: [true, false])
    func anOutsidePauseAtTheEndGoesOnToTheNextTrack(pauseFirst: Bool) async throws {
        let (player, _, dir) = try await makePlaying(stallGrace: .seconds(1))
        defer { try? FileManager.default.removeItem(at: dir) }
        defer { player.clearQueue() }

        if pauseFirst { player.player.pause() }
        await seekNearTheEnd(player)
        if !pauseFirst { player.player.pause() }
        try await wait { player.playingTrack?.SHA1 == "b" && player.player.timeControlStatus == .playing }

        #expect(player.playingTrack?.SHA1 == "b")
        #expect(player.player.timeControlStatus == .playing)
        #expect(!player.isPaused)
        #expect(player.stallRetries == 0)
    }

    @Test func anInterruptedTrackAtItsEndDoesNotAdvance() async throws {
        let (player, _, dir) = try await makePlaying(stallGrace: .seconds(1))
        defer { try? FileManager.default.removeItem(at: dir) }
        defer { player.clearQueue() }

        player.interruptionBegan()
        player.player.pause()
        await seekNearTheEnd(player)
        try await wait { player.isPaused }

        #expect(player.isPaused)
        #expect(player.playingTrack?.SHA1 == "a")
        #expect(player.trackQueue == ["b"])
    }

    @Test(arguments: [(NSURLErrorDomain, NSURLErrorCannotConnectToHost, false),
                      (NSURLErrorDomain, NSURLErrorNetworkConnectionLost, false),
                      (NSURLErrorDomain, NSURLErrorFileDoesNotExist, true),
                      (AVFoundationErrorDomain, AVError.Code.fileFormatNotRecognized.rawValue, true),
                      (AVFoundationErrorDomain, AVError.Code.unknown.rawValue, false),
                      ("CoreMediaErrorDomain", -12938, true)])
    func onlyDecodeAndNotFoundErrorsCondemnATrack(domain: String, code: Int, bad: Bool) {
        let error = NSError(domain: domain, code: code)
        #expect(PlaybackFailure.isBadTrack(error) == bad)
        let wrapped = NSError(domain: "wrapper", code: 1, userInfo: [NSUnderlyingErrorKey: error])
        #expect(PlaybackFailure.isBadTrack(wrapped) == bad)
    }
}
