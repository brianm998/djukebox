import AVFoundation
import Foundation
import Testing
import DJukeboxCommon
@testable import DJukeboxClient

private struct NullHistoryWriter: HistoryWriterType {
    func writePlay(of sha1: String, at date: Date) throws {}
    func writeSkip(of sha1: String, at date: Date) throws {}
}

@MainActor
struct OfflineAdvanceTests {
    private func writeSilence(to url: URL) throws {
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 8000, channels: 1))
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 80_000))
        buffer.frameLength = buffer.frameCapacity
        try #require(buffer.floatChannelData)[0].update(repeating: 0, count: Int(buffer.frameLength))
        let file = try AVAudioFile(forWriting: url, settings: format.settings)
        try file.write(from: buffer)
    }

    private func makePlayer(_ names: [String]) throws -> (AVDoghouseAudioPlayer, URL) {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var files: [String: URL] = [:]
        for n in names {
            let u = dir.appendingPathComponent("\(n).wav")
            try writeSilence(to: u)
            files[n] = u
        }
        let catalog = TrackCatalog(serverURL: "", authHeaderValue: "tok")
        catalog.setLocalTracks(FakeLocalTracks(files))
        return (AVDoghouseAudioPlayer(trackFinder: catalog, historyWriter: NullHistoryWriter()), dir)
    }

    private func waitFor(_ cond: () -> Bool) async throws {
        for _ in 0..<100 where !cond() {
            try await Task.sleep(for: .milliseconds(50))
        }
    }

    private func finish(_ item: AVPlayerItem?) {
        NotificationCenter.default.post(name: .AVPlayerItemDidPlayToEndTime, object: item)
    }

    @Test func restoredQueueAdvancesThroughEveryTrack() async throws {
        let (player, dir) = try makePlayer(["a", "b", "c"])
        defer { try? FileManager.default.removeItem(at: dir) }

        // restore: a playing, b and c pending
        player.isPaused = false
        player.play(sha1Hash: "a")
        player.play(sha1Hash: "b")
        player.play(sha1Hash: "c")
        #expect(player.player.items().count == 1)
        #expect(player.trackQueue == ["b", "c"])

        finish(player.player.items().first)
        try await waitFor { player.playingTrack?.SHA1 == "b" }
        #expect(player.playingTrack?.SHA1 == "b")
        #expect(player.player.items().count == 1)
        #expect(!player.isPaused)

        finish(player.player.items().first)
        try await waitFor { player.playingTrack?.SHA1 == "c" }
        #expect(player.playingTrack?.SHA1 == "c")
        #expect(!player.isPaused)
    }

    @Test func restoredPausedQueueAdvancesAfterPlay() async throws {
        let (player, dir) = try makePlayer(["a", "b"])
        defer { try? FileManager.default.removeItem(at: dir) }
        player.isPaused = true
        player.play(sha1Hash: "a")
        player.play(sha1Hash: "b")
        #expect(player.isPaused)

        player.resume()
        finish(player.player.items().first)
        try await waitFor { player.playingTrack?.SHA1 == "b" }
        #expect(player.playingTrack?.SHA1 == "b")
    }

    @Test func playRestartsAWedgedQueue() async throws {
        let (player, dir) = try makePlayer(["a", "b"])
        defer { try? FileManager.default.removeItem(at: dir) }
        player.isPaused = true
        player.trackQueue = ["a", "b"]   // nothing loaded, tracks queued
        #expect(player.player.items().isEmpty)

        player.pause()   // paused -> Play
        #expect(player.playingTrack?.SHA1 == "a")
        #expect(!player.isPaused)
    }
}
