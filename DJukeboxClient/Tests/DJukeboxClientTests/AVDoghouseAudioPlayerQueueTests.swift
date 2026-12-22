import AVFoundation
import Foundation
import Testing
import DJukeboxCommon
@testable import DJukeboxClient

private struct FakeHistoryWriter: HistoryWriterType {
    func writePlay(of sha1: String, at date: Date) throws {}
    func writeSkip(of sha1: String, at date: Date) throws {}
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

        player.stopPlaying(sha1Hash: "a", atIndex: 2)

        #expect(player.trackQueue == ["a", "b"])
    }

    @Test(arguments: [0, 7])
    func stopFindsATrackWhoseIndexIsStale(index: Int) {
        let player = makeDoghouse(queue: ["a", "b", "c"])

        player.stopPlaying(sha1Hash: "b", atIndex: index)

        #expect(player.trackQueue == ["a", "c"])
    }

    @Test(arguments: [("gone", 0), ("a", -2)])
    func stopLeavesTheQueueAlone(hash: String, index: Int) {
        let player = makeDoghouse(queue: ["a", "b"])

        player.stopPlaying(sha1Hash: hash, atIndex: index)

        #expect(player.trackQueue == ["a", "b"])
    }

    // With nothing loaded, the shown track is the queue head: Stop drops it and
    // loads the next playable track, skipping ones that don't resolve.
    @Test func stopWithNothingLoadedAdvances() {
        let catalog = TrackCatalog(serverURL: "", authHeaderValue: "local")
        catalog.setLocalTracks(FakeLocalTracks(["c": URL(fileURLWithPath: "/tmp/c.mp3")]))
        let player = AVDoghouseAudioPlayer(trackFinder: catalog,
                                           historyWriter: FakeHistoryWriter())
        player.isPaused = true
        player.trackQueue = ["a", "b", "c", "d"]

        player.stopPlaying(sha1Hash: "a", atIndex: -1)

        #expect(player.trackQueue == ["d"])
        #expect(player.player.items().count == 1)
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
}
