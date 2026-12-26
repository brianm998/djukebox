import AVFoundation
import Foundation
import Testing
import DJukeboxCommon
@testable import DJukeboxClient

struct DiscardingHistoryWriter: HistoryWriterType {
    func writePlay(of sha1: String, at date: Date) throws {}
    func writeSkip(of sha1: String, at date: Date) throws {}
}

// These load real AVPlayerItems. The player stays paused, so no audio is played.
@MainActor
struct AVDoghouseFailureTests {
    // ten seconds of silence
    private func writeSilence(to url: URL) throws {
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 8000, channels: 1))
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 80_000))
        buffer.frameLength = buffer.frameCapacity
        try #require(buffer.floatChannelData)[0].update(repeating: 0, count: Int(buffer.frameLength))
        let file = try AVAudioFile(forWriting: url, settings: format.settings)
        try file.write(from: buffer)
    }

    @Test func unloadableAndUnknownTracksAreSkipped() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let bad = dir.appendingPathComponent("bad.mp3")
        try Data("this is not audio".utf8).write(to: bad)
        let good = dir.appendingPathComponent("good.wav")
        try writeSilence(to: good)

        let catalog = TrackCatalog(serverURL: "", authHeaderValue: "tok")
        catalog.setLocalTracks(FakeLocalTracks(["bad": bad, "good": good]))
        let player = AVDoghouseAudioPlayer(trackFinder: catalog,
                                           historyWriter: DiscardingHistoryWriter())
        player.isPaused = true

        player.play(sha1Hash: "bad")
        player.trackQueue = ["unknown", "good"]

        for _ in 0..<200 where player.playingTrack?.SHA1 != "good" {
            try await Task.sleep(for: .milliseconds(50))
        }

        #expect(player.playingTrack?.SHA1 == "good")
        #expect(player.trackQueue == ["unknown"])   // passed over, still queued
        #expect(player.player.items().count == 1)
    }

    // the failure is reported by hand, before the real load can report anything
    @Test func shufflingAHeldQueueKeepsTheHeldTrackAndItsPosition() throws {
        let hashes = (0..<20).map { "track\($0)" }
        let catalog = TrackCatalog(serverURL: "http://127.0.0.1:1", authHeaderValue: "tok")
        catalog.update(trackMap: Dictionary(uniqueKeysWithValues: hashes.map { ($0, makeTrack($0)) }))
        let player = AVDoghouseAudioPlayer(trackFinder: catalog,
                                           historyWriter: DiscardingHistoryWriter())
        player.isPaused = true
        for hash in hashes { player.play(sha1Hash: hash) }
        let item = try #require(player.player.items().first)
        player.itemDidFail(item, error: NSError(domain: NSURLErrorDomain,
                                                code: NSURLErrorCannotConnectToHost))
        try #require(player.playbackProblem == .serverUnreachable)
        player.playingTrackPosition = 90

        player.shuffleQueue()

        #expect(player.trackQueue.first == "track0")
        #expect(player.trackQueue.sorted() == hashes.sorted())
        #expect(player.trackQueue != hashes)
        #expect(player.playingTrackPosition == 90)
    }

    @Test func pausingBeforePlaybackStartsLeavesOneSeekForResume() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let good = dir.appendingPathComponent("good.wav")
        try writeSilence(to: good)

        let catalog = TrackCatalog(serverURL: "", authHeaderValue: "tok")
        catalog.setLocalTracks(FakeLocalTracks(["good": good]))
        let player = AVDoghouseAudioPlayer(trackFinder: catalog,
                                           historyWriter: DiscardingHistoryWriter())
        defer { player.clearQueue() }
        player.isPaused = true
        player.playingTrackPosition = 5
        player.play(sha1Hash: "good")

        player.resume()
        player.pause()
        let item = try #require(player.player.items().first)
        for _ in 0..<200 where item.status != .readyToPlay {
            try await Task.sleep(for: .milliseconds(50))
        }
        try await Task.sleep(for: .milliseconds(500))

        #expect(item.status == .readyToPlay)
        #expect(player.player.timeControlStatus == .paused)
        #expect(player.seeksIssued == 0)
        #expect(player.seekTime != nil)

        player.resume()
        for _ in 0..<200 where player.seekTime != nil {
            try await Task.sleep(for: .milliseconds(50))
        }
        try await Task.sleep(for: .milliseconds(500))

        #expect(player.seekTime == nil)
        #expect(player.seeksIssued == 1)
        #expect(try #require(player.playingTrackPosition) >= 4.9)
    }
}
