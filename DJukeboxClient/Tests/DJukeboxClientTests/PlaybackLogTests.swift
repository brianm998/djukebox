import AVFoundation
import Foundation
import Testing
import DJukeboxCommon
@testable import DJukeboxClient

@MainActor
struct PlaybackLogTests {
    private func makeDirectory() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func events(of log: PlaybackLog) -> [String] {
        // drop each line's timestamp
        log.contents().split(separator: "\n").map {
            String($0.drop { $0 != " " }.dropFirst())
        }
    }

    @Test func eventsAreWrittenInOrderAndReadBack() throws {
        let dir = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let log = PlaybackLog(fileURL: dir.appendingPathComponent("playback.log"))
        let written = (0..<50).map { "event \($0)" }
        for event in written { log.record(event) }

        #expect(events(of: log) == written)
        let stamp = try #require(log.contents().split(separator: " ").first)
        #expect(stamp.contains("T"))
        #expect(stamp.hasPrefix("20"))
    }

    @Test func nothingIsWrittenUntilEnabled() throws {
        let dir = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let log = PlaybackLog(fileURL: dir.appendingPathComponent("playback.log"),
                              isEnabled: false)
        log.record("before")
        log.enable()
        log.record("after")

        #expect(events(of: log) == ["after"])
    }

    @Test func theFileStaysUnderTheCapAndKeepsTheNewestEvents() throws {
        let dir = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("playback.log")
        let log = PlaybackLog(fileURL: url, maxBytes: 2000)
        for index in 0..<500 {
            log.record("event \(index)")
            _ = log.contents()   // wait for the write
            #expect(try Data(contentsOf: url).count <= 2000)
        }

        let kept = events(of: log)
        let first = 500 - kept.count
        #expect(kept.count > 10)
        #expect(kept == (first..<500).map { "event \($0)" })
    }

    @Test func anErrorIsLoggedWithoutItsURLOrToken() throws {
        let dir = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let log = PlaybackLog(fileURL: dir.appendingPathComponent("playback.log"))
        let hash = "0123456789abcdef"
        let catalog = TrackCatalog(serverURL: "http://127.0.0.1:1", authHeaderValue: "tok")
        catalog.update(trackMap: [hash: makeTrack(hash)])
        let player = AVDoghouseAudioPlayer(trackFinder: catalog,
                                           historyWriter: DiscardingHistoryWriter(),
                                           playbackLog: log)
        defer { player.clearQueue() }
        player.isPaused = true
        player.play(sha1Hash: hash)

        let address = "http://musicbox.local:8080/stream/x?token=s3cret"
        let underlying = NSError(domain: "CoreMediaErrorDomain", code: -12938,
                                 userInfo: [NSLocalizedDescriptionKey: address])
        let error = NSError(domain: NSURLErrorDomain, code: NSURLErrorCannotConnectToHost,
                            userInfo: [NSLocalizedDescriptionKey: "cannot reach \(address)",
                                       NSURLErrorFailingURLStringErrorKey: address,
                                       NSUnderlyingErrorKey: underlying])
        // by hand, before the real load can report anything
        player.itemDidFail(try #require(player.player.items().first), error: error)

        let text = log.contents()
        #expect(text.contains("track failed 01234567: NSURLErrorDomain -1004"
                              + " / CoreMediaErrorDomain -12938"))
        for secret in ["http", "musicbox", "8080", "s3cret", "127.0.0.1", hash] {
            #expect(!text.contains(secret), "\(secret) was logged")
        }
    }

    // loads real items: two silent two-second tracks
    @Test func playingAnOutsidePauseAndAnAdvanceAreLogged() async throws {
        let dir = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 8000, channels: 1))
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 16_000))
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
        let log = PlaybackLog(fileURL: dir.appendingPathComponent("playback.log"))
        let player = AVDoghouseAudioPlayer(trackFinder: catalog,
                                           historyWriter: DiscardingHistoryWriter(),
                                           stallGrace: .milliseconds(200),
                                           playbackLog: log)
        defer { player.clearQueue() }
        // `skipping` the entries that were there before the thing being tested
        func wait(for entry: String, skipping: Int = 0) async throws {
            func found() -> Bool {
                events(of: log).dropFirst(skipping).contains { $0.hasPrefix(entry) }
            }
            for _ in 0..<200 where !found() {
                try await Task.sleep(for: .milliseconds(50))
            }
            #expect(found(), "\(entry) not in:\n\(log.contents())")
        }

        player.play(sha1Hash: "a")
        player.play(sha1Hash: "b")
        try await wait(for: "track start a")
        try await wait(for: "status playing")

        let before = events(of: log).count
        player.player.pause()   // from outside: the app didn't ask
        try await wait(for: "status paused", skipping: before)
        try await wait(for: "rate 0.0 reason=AVPlayerRateDidChangeReasonSetRateCalled",
                       skipping: before)
        try await wait(for: "automatic retry 1", skipping: before)

        try await wait(for: "track end a")
        try await wait(for: "track start b")

        player.pause()
        try await wait(for: "pause requested")
        player.skip()
        try await wait(for: "skip b")
    }
}
