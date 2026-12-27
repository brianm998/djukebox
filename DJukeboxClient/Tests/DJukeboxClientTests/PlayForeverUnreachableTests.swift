import AVFoundation
import Foundation
import os
import Testing
import DJukeboxCommon
@testable import DJukeboxClient

private final class RecordingHistoryWriter: HistoryWriterType {
    private let recorded = OSAllocatedUnfairLock(initialState: [String]())
    var entries: [String] { recorded.withLock { $0 } }
    func writePlay(of sha1: String, at date: Date) throws { recorded.withLock { $0.append(sha1) } }
    func writeSkip(of sha1: String, at date: Date) throws { recorded.withLock { $0.append(sha1) } }
}

private final class FakeServerProbe: Sendable {
    private let state = OSAllocatedUnfairLock(initialState: (answers: false, probes: 0))
    var answers: Bool {
        get { state.withLock { $0.answers } }
        set { state.withLock { $0.answers = newValue } }
    }
    var probes: Int { state.withLock { $0.probes } }
    func ask() -> Bool { state.withLock { $0.probes += 1; return $0.answers } }
}

// Play Forever while streams fail. Downloads are silent ten second files; the
// streams' failures are reported by hand, before the real loads can report any.
@MainActor
struct PlayForeverUnreachableTests {
    @MainActor
    private struct Rig {
        let player: AVDoghouseAudioPlayer
        let queue: AsyncAudioPlayer
        let fetcher: TrackFetcher   // the queue only holds it weakly
        let dir: URL
        let history: RecordingHistoryWriter
        let server: FakeServerProbe

        var playing: String? { player.playingTrack?.SHA1 }

        func finishHead() { player.advance(after: player.player.items().first) }

        func failHead() throws {
            player.itemDidFail(try #require(player.player.items().first),
                               error: NSError(domain: NSURLErrorDomain,
                                              code: NSURLErrorCannotConnectToHost))
        }

        func waitForTheServer() async throws {
            for _ in 0..<200 where player.isServerUnreachable {
                try await Task.sleep(for: .milliseconds(20))
            }
            #expect(!player.isServerUnreachable)
        }

        func tearDown() {
            player.clearQueue()
            try? FileManager.default.removeItem(at: dir)
        }
    }

    private func makeRig(downloaded: [String], streamed: [String]) throws -> Rig {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 8000, channels: 1))
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 80_000))
        buffer.frameLength = buffer.frameCapacity
        try #require(buffer.floatChannelData)[0].update(repeating: 0, count: Int(buffer.frameLength))
        var files: [String: URL] = [:]
        for name in downloaded {
            let url = dir.appendingPathComponent("\(name).wav")
            try AVAudioFile(forWriting: url, settings: format.settings).write(from: buffer)
            files[name] = url
        }

        // nothing listens on port 1
        let fetcher = TrackFetcher(withServer: OfflineServer(url: "http://127.0.0.1:1"))
        let tracks = (downloaded + streamed).map { makeTrack($0) }
        fetcher.allTracks = tracks
        fetcher.trackMap = Dictionary(uniqueKeysWithValues: tracks.map { ($0.SHA1, $0) })
        fetcher.catalog.update(trackMap: fetcher.trackMap)
        fetcher.catalog.setLocalTracks(FakeLocalTracks(files))

        let history = RecordingHistoryWriter()
        let server = FakeServerProbe()
        let player = AVDoghouseAudioPlayer(trackFinder: fetcher.catalog,
                                           historyWriter: history,
                                           serverIsReachable: { server.ask() },
                                           retryDelay: .milliseconds(10))
        let historyFetcher = HistoryFetcher(withServer: OfflineServer(), trackFetcher: fetcher)
        let queue = AsyncAudioPlayer(player: player, fetcher: fetcher, history: historyFetcher)
        fetcher.add(queueType: .local, withPlayer: queue)
        return Rig(player: player, queue: queue, fetcher: fetcher, dir: dir,
                   history: history, server: server)
    }

    @Test(arguments: [true, false])
    func aQueuedDownloadElseAPickFollowsWithoutPausing(downloadQueued: Bool) throws {
        let rig = try makeRig(downloaded: ["d", "e"], streamed: ["s", "t"])
        defer { rig.tearDown() }
        let queued = downloadQueued ? ["s", "t", "d"] : ["s", "t"]
        for hash in queued { rig.player.play(sha1Hash: hash) }
        rig.queue.playForever = true

        try rig.failHead()

        if downloadQueued {
            #expect(rig.playing == "d")
        } else {
            #expect(["d", "e"].contains(rig.playing))
        }
        #expect(!rig.player.isPaused)
        #expect(rig.player.playbackProblem == nil)
        #expect(rig.player.trackQueue == ["s", "t"])
        #expect(rig.history.entries.isEmpty)
    }

    @Test func aPausedPlayerStaysPaused() throws {
        let rig = try makeRig(downloaded: ["d"], streamed: ["s"])
        defer { rig.tearDown() }
        rig.player.isPaused = true
        rig.player.play(sha1Hash: "s")
        rig.queue.playForever = true

        try rig.failHead()

        #expect(rig.playing == "d")
        #expect(rig.player.isPaused)
    }

    @Test func trackChangesLeaveStreamsAloneUntilTheServerAnswers() async throws {
        let rig = try makeRig(downloaded: ["d", "e", "f"], streamed: ["s", "t"])
        defer { rig.tearDown() }
        for hash in ["s", "d", "t"] { rig.player.play(sha1Hash: hash) }
        rig.queue.playForever = true
        try rig.failHead()
        #expect(rig.playing == "d")

        rig.finishHead()
        #expect(["e", "f"].contains(rig.playing))
        rig.player.skip()
        #expect(["d", "e", "f"].contains(rig.playing))
        #expect(rig.player.trackQueue == ["s", "t"])
        #expect(!rig.history.entries.contains("s"))

        let current = rig.playing
        rig.server.answers = true
        try await rig.waitForTheServer()

        #expect(rig.playing == current)   // it plays to its end
        #expect(rig.player.trackQueue == ["s", "t"])
        rig.finishHead()
        #expect(rig.playing == "s")
        #expect(rig.player.trackQueue == ["t"])
        #expect(!rig.player.isPaused)
    }

    @Test(arguments: [(false, ["d"]), (true, [])])
    func offOrWithNothingDownloadedTheStreamIsHeld(on: Bool, downloaded: [String]) throws {
        let rig = try makeRig(downloaded: downloaded, streamed: ["s", "t"])
        defer { rig.tearDown() }
        rig.player.play(sha1Hash: "s")
        rig.player.play(sha1Hash: "t")
        rig.queue.playForever = on

        try rig.failHead()

        #expect(rig.player.playbackProblem == .serverUnreachable)
        #expect(rig.player.isPaused)
        #expect(rig.player.hasNothingLoaded)
        #expect(rig.player.trackQueue == ["s", "t"])
        #expect(!rig.player.isServerUnreachable)
    }

    @Test(arguments: [true, false])
    func switchingOnWhileHeldStartsADownload(wasPlaying: Bool) throws {
        let rig = try makeRig(downloaded: ["d"], streamed: ["s"])
        defer { rig.tearDown() }
        rig.player.isPaused = !wasPlaying
        rig.player.play(sha1Hash: "s")
        try rig.failHead()
        try #require(rig.player.playbackProblem == .serverUnreachable)

        rig.queue.playForever = true

        #expect(rig.playing == "d")
        #expect(rig.player.isPaused != wasPlaying)
        #expect(rig.player.playbackProblem == nil)
        #expect(rig.player.trackQueue == ["s"])
    }

    @Test func withNoOtherDownloadLeftTheStreamIsHeld() throws {
        let rig = try makeRig(downloaded: ["d"], streamed: ["s"])
        defer { rig.tearDown() }
        rig.player.play(sha1Hash: "s")
        rig.queue.playForever = true
        try rig.failHead()

        rig.finishHead()   // "d" can't be picked again as it ends

        #expect(rig.player.playbackProblem == .serverUnreachable)
        #expect(rig.player.isPaused)
        #expect(rig.player.hasNothingLoaded)
        #expect(rig.player.trackQueue == ["s"])
    }

    @Test(arguments: ["play", "clear", "off"])
    func playClearingAndSwitchingOffForgetTheServerWasUnreachable(action: String) throws {
        let rig = try makeRig(downloaded: ["d", "e"], streamed: ["s"])
        defer { rig.tearDown() }
        rig.player.play(sha1Hash: "s")
        rig.queue.playForever = true
        try rig.failHead()
        try #require(rig.player.isServerUnreachable)

        switch action {
        case "play": rig.player.resume()
        case "clear": rig.player.clearQueue()
        default: rig.queue.playForever = false
        }

        #expect(!rig.player.isServerUnreachable)
    }

    @Test func aServerThatAnswersButCannotStreamIsNotTriedForever() async throws {
        let rig = try makeRig(downloaded: ["d", "e"], streamed: ["s"])
        defer { rig.tearDown() }
        rig.server.answers = true
        rig.player.play(sha1Hash: "s")
        rig.queue.playForever = true

        for _ in 0..<AVDoghouseAudioPlayer.maxAutomaticRetries {
            try rig.failHead()
            try await rig.waitForTheServer()
            rig.finishHead()
            try #require(rig.playing == "s")
        }
        try rig.failHead()
        try await Task.sleep(for: .milliseconds(600))

        #expect(rig.player.isServerUnreachable)
        #expect(rig.server.probes == AVDoghouseAudioPlayer.maxAutomaticRetries)
        rig.finishHead()
        #expect(["d", "e"].contains(rig.playing))
        #expect(rig.player.trackQueue == ["s"])
        #expect(!rig.player.isPaused)
    }
}
