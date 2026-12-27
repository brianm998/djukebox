import AVFoundation
import Foundation
import os
import Testing
import DJukeboxCommon
@testable import DJukeboxClient

private final class RecordingHistory: HistoryWriterType {
    private let entries = OSAllocatedUnfairLock(initialState: [String]())
    var written: [String] { entries.withLock { $0 } }

    func writePlay(of sha1: String, at date: Date) throws { entries.withLock { $0.append("play \(sha1)") } }
    func writeSkip(of sha1: String, at date: Date) throws { entries.withLock { $0.append("skip \(sha1)") } }
}

// A media services reset, over real (silent, 10s) tracks "a" and "b".
@MainActor
struct MediaServicesResetTests {
    private let history = RecordingHistory()
    // held here: PlaybackInterruptions only keeps a weak reference
    private let fetcher = makeFetcher(tracks: ["a", "b"].map { makeTrack($0) })

    private func make() throws -> (AVDoghouseAudioPlayer, PlaybackInterruptions, URL) {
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
        catalog.update(trackMap: fetcher.trackMap)
        catalog.setLocalTracks(FakeLocalTracks(files))
        let player = AVDoghouseAudioPlayer(trackFinder: catalog, historyWriter: history)
        let historyFetcher = HistoryFetcher(withServer: OfflineServer(), trackFetcher: fetcher)
        fetcher.add(queueType: .local,
                    withPlayer: AsyncAudioPlayer(player: player, fetcher: fetcher,
                                                 history: historyFetcher))
        return (player, PlaybackInterruptions(trackFetcher: fetcher), dir)
    }

    private func wait(until done: () -> Bool) async throws {
        for _ in 0..<200 where !done() {
            try await Task.sleep(for: .milliseconds(50))
        }
    }

    private func isPlaying(_ player: AVDoghouseAudioPlayer) -> Bool {
        player.player.timeControlStatus == .playing
    }

    private func startPlaying(_ player: AVDoghouseAudioPlayer, at position: TimeInterval) async throws {
        player.play(sha1Hash: "a")
        player.play(sha1Hash: "b")
        try await wait { isPlaying(player) }
        player.playingTrackPosition = position
        try await wait { player.seekTime == nil }
    }

    @Test func aRebuildWhilePlayingCarriesOn() async throws {
        let (player, interruptions, dir) = try make()
        defer { try? FileManager.default.removeItem(at: dir) }
        defer { player.clearQueue() }
        try await startPlaying(player, at: 5)
        let old = player.player

        interruptions.mediaServicesReset()

        #expect(player.player !== old)
        #expect(old.items().isEmpty)
        #expect(player.playingTrack?.SHA1 == "a")
        #expect(player.trackQueue == ["b"])
        #expect(try #require(player.playingTrackPosition) >= 4.9)
        try await wait { isPlaying(player) && player.seekTime == nil }
        #expect(isPlaying(player))
        #expect(!player.isPaused)
        #expect(try #require(player.playingTrackPosition) >= 4.9)
        #expect(history.written.isEmpty)
    }

    @Test func aRebuildWhilePausedResumesFromTheSamePosition() async throws {
        let (player, interruptions, dir) = try make()
        defer { try? FileManager.default.removeItem(at: dir) }
        defer { player.clearQueue() }
        try await startPlaying(player, at: 5)
        player.pause()
        let position = try #require(player.playingTrackPosition)

        let old = player.player
        interruptions.mediaServicesReset()
        #expect(player.player !== old)
        try await Task.sleep(for: .milliseconds(500))

        #expect(player.isPaused)
        #expect(player.player.timeControlStatus == .paused)
        #expect(player.playingTrack?.SHA1 == "a")
        #expect(player.trackQueue == ["b"])
        #expect(abs(try #require(player.playingTrackPosition) - position) < 0.01)

        player.resume()
        try await wait { isPlaying(player) && player.seekTime == nil }

        #expect(isPlaying(player))
        #expect(try #require(player.playingTrackPosition) >= position - 0.1)
        #expect(history.written.isEmpty)
    }

    @Test func aRebuildDuringAnInterruptionDoesNotPlay() async throws {
        let (player, interruptions, dir) = try make()
        defer { try? FileManager.default.removeItem(at: dir) }
        defer { player.clearQueue() }
        try await startPlaying(player, at: 5)

        player.interruptionBegan()   // reported, but the queue wasn't paused
        let old = player.player
        interruptions.mediaServicesReset()
        #expect(player.player !== old)
        try await Task.sleep(for: .milliseconds(500))

        #expect(player.isPaused)
        #expect(player.player.timeControlStatus == .paused)
        #expect(player.playingTrack?.SHA1 == "a")
    }

    @Test func aRebuildWithNothingLoadedChangesNothing() throws {
        let (player, interruptions, dir) = try make()
        defer { try? FileManager.default.removeItem(at: dir) }

        let old = player.player
        interruptions.mediaServicesReset()
        #expect(player.player !== old)

        #expect(player.playingTrack == nil)
        #expect(player.player.items().isEmpty)
        #expect(player.trackQueue.isEmpty)
        #expect(!player.isPaused)
        #expect(history.written.isEmpty)
    }

    @Test func aRebuildLeavesAHeldTrackHeld() throws {
        let (player, interruptions, dir) = try make()
        defer { try? FileManager.default.removeItem(at: dir) }
        defer { player.clearQueue() }
        player.isPaused = true
        for hash in ["a", "b", "a", "b"] { player.play(sha1Hash: hash) }
        for _ in 0..<AVDoghouseAudioPlayer.maxFailuresInARow {
            if let item = player.player.items().first { player.itemDidFail(item) }
        }
        #expect(player.playbackProblem == .repeatedFailures)
        let queue = player.trackQueue

        let old = player.player
        interruptions.mediaServicesReset()
        #expect(player.player !== old)

        #expect(player.playbackProblem == .repeatedFailures)
        #expect(player.trackQueue == queue)
        #expect(player.player.items().isEmpty)
        #expect(player.isPaused)
        #expect(history.written.isEmpty)
    }

    // the dead items may report failure before the reset is heard of
    @Test func aFailureFromTheResetKeepsTheTrack() throws {
        let (player, _, dir) = try make()
        defer { try? FileManager.default.removeItem(at: dir) }
        defer { player.clearQueue() }
        player.isPaused = true
        player.play(sha1Hash: "a")
        player.play(sha1Hash: "b")

        player.itemDidFail(try #require(player.player.items().first),
                           error: NSError(domain: AVFoundationErrorDomain,
                                          code: PlaybackFailure.mediaServicesWereResetCode))

        #expect(player.playingTrack?.SHA1 == "a")
        #expect(player.trackQueue == ["b"])
    }
}
