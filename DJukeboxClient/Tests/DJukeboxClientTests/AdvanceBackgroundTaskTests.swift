import AVFoundation
import Foundation
import Testing
import DJukeboxCommon
@testable import DJukeboxClient

private struct FakeHistoryWriter: HistoryWriterType {
    func writePlay(of sha1: String, at date: Date) throws {}
    func writeSkip(of sha1: String, at date: Date) throws {}
}

@MainActor
private final class FakeBackgroundTasks: BackgroundTaskProviding {
    private(set) var begun: [BackgroundTaskToken] = []
    private(set) var ended: [BackgroundTaskToken] = []
    private var expiry: (@MainActor @Sendable () -> Void)?

    func begin(name: String,
               onExpire: @escaping @MainActor @Sendable () -> Void) -> BackgroundTaskToken? {
        let token = BackgroundTaskToken(rawValue: begun.count + 1)
        begun.append(token)
        expiry = onExpire
        return token
    }

    func end(_ token: BackgroundTaskToken) { ended.append(token) }

    func expire() { expiry?() }
}

// The background task a doghouse holds from one track's end to the next one
// playing, over real (silent, 2s) tracks.
@MainActor
struct AdvanceBackgroundTaskTests {
    private let tasks = FakeBackgroundTasks()

    private func makePlaying(_ names: [String]) throws -> (AVDoghouseAudioPlayer, URL) {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 8000, channels: 1))
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 16_000))
        buffer.frameLength = buffer.frameCapacity
        try #require(buffer.floatChannelData)[0].update(repeating: 0, count: Int(buffer.frameLength))
        var files: [String: URL] = [:]
        for name in names {
            let url = dir.appendingPathComponent("\(name).wav")
            try AVAudioFile(forWriting: url, settings: format.settings).write(from: buffer)
            files[name] = url
        }
        let catalog = TrackCatalog(serverURL: "", authHeaderValue: "local")
        catalog.setLocalTracks(FakeLocalTracks(files))
        let player = AVDoghouseAudioPlayer(trackFinder: catalog,
                                           historyWriter: FakeHistoryWriter(),
                                           backgroundTasks: tasks)
        for name in names { player.play(sha1Hash: name) }
        return (player, dir)
    }

    private func finishHead(of player: AVDoghouseAudioPlayer) {
        player.advance(after: player.player.items().first)
    }

    @Test func theTaskStaysOpenUntilTheNextTrackIsPlaying() async throws {
        let (player, dir) = try makePlaying(["a", "b"])
        defer { try? FileManager.default.removeItem(at: dir) }
        defer { player.clearQueue() }

        finishHead(of: player)

        #expect(player.playingTrack?.SHA1 == "b")
        #expect(tasks.begun.count == 1)
        #expect(tasks.ended.isEmpty)

        for _ in 0..<200 where tasks.ended.isEmpty {
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(tasks.ended == tasks.begun)
        #expect(player.player.timeControlStatus == .playing)
    }

    @Test func theTaskEndsWhenTheQueueIsEmpty() throws {
        let (player, dir) = try makePlaying(["a"])
        defer { try? FileManager.default.removeItem(at: dir) }

        finishHead(of: player)

        #expect(tasks.begun.count == 1)
        #expect(tasks.ended == tasks.begun)
    }

    @Test func theTaskEndsWhenTheNextItemFails() throws {
        let (player, dir) = try makePlaying(["a", "b"])
        defer { try? FileManager.default.removeItem(at: dir) }
        defer { player.clearQueue() }

        finishHead(of: player)
        #expect(tasks.ended.isEmpty)
        player.itemDidFail(try #require(player.player.items().first))

        #expect(tasks.ended == tasks.begun)
    }

    // a bad file with more behind it: the wait moves on to the replacement
    @Test func theTaskStaysOpenWhenAnotherTrackReplacesAFailedOne() throws {
        let (player, dir) = try makePlaying(["a", "b", "c"])
        defer { try? FileManager.default.removeItem(at: dir) }
        defer { player.clearQueue() }

        finishHead(of: player)
        player.itemDidFail(try #require(player.player.items().first))

        #expect(player.playingTrack?.SHA1 == "c")
        #expect(tasks.ended.isEmpty)
    }

    @Test(arguments: ["pause", "clear", "skip"])
    func theTaskEndsWhenNothingIsAboutToPlay(action: String) throws {
        let (player, dir) = try makePlaying(["a", "b"])
        defer { try? FileManager.default.removeItem(at: dir) }
        defer { player.clearQueue() }

        finishHead(of: player)
        switch action {
        case "pause": player.pause()
        case "clear": player.clearQueue()
        default: player.skip()
        }

        #expect(tasks.begun.count == 1)
        #expect(tasks.ended == tasks.begun)
    }

    @Test func anExpiredTaskIsEndedOnce() throws {
        let (player, dir) = try makePlaying(["a", "b"])
        defer { try? FileManager.default.removeItem(at: dir) }

        finishHead(of: player)
        tasks.expire()
        #expect(tasks.ended == tasks.begun)

        player.clearQueue()
        #expect(tasks.ended == tasks.begun)
    }

    @Test func aSecondFinishEndsTheFirstTask() throws {
        let (player, dir) = try makePlaying(["a", "b", "c"])
        defer { try? FileManager.default.removeItem(at: dir) }
        defer { player.clearQueue() }

        finishHead(of: player)
        finishHead(of: player)

        #expect(tasks.begun.count == 2)
        #expect(tasks.ended == [tasks.begun[0]])
    }
}
