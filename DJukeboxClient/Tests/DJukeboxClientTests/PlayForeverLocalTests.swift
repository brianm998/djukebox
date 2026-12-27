import AVFoundation
import Foundation
import os
import Testing
import DJukeboxCommon
@testable import DJukeboxClient

private final class RecordingHistoryWriter: HistoryWriterType {
    private let recorded = OSAllocatedUnfairLock(initialState: [String]())
    var plays: [String] { recorded.withLock { $0 } }
    func writePlay(of sha1: String, at date: Date) throws { recorded.withLock { $0.append(sha1) } }
    func writeSkip(of sha1: String, at date: Date) throws {}
}

// Play Forever on a real doghouse player, over silent ten second files.
@MainActor
struct PlayForeverLocalTests {
    @MainActor
    private struct Rig {
        let player: AVDoghouseAudioPlayer
        let queue: AsyncAudioPlayer
        let fetcher: TrackFetcher
        let dir: URL
        let history: RecordingHistoryWriter

        var playing: String? { player.playingTrack?.SHA1 }

        func finishHead() { player.advance(after: player.player.items().first) }

        func tearDown() {
            player.clearQueue()
            try? FileManager.default.removeItem(at: dir)
        }
    }

    // `downloaded` have files; `streamed` only resolve when there is a server URL.
    private func makeRig(downloaded: [String] = [],
                         streamed: [String] = [],
                         serverURL: String = "",
                         offline: Bool = false) throws -> Rig
    {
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

        let fetcher = TrackFetcher(withServer: OfflineServer(url: serverURL))
        // before the tracks: switching reloads the track list
        fetcher.useLocalContentOnly = offline
        let tracks = (downloaded + streamed).map { makeTrack($0) }
        fetcher.allTracks = tracks
        fetcher.trackMap = Dictionary(uniqueKeysWithValues: tracks.map { ($0.SHA1, $0) })
        fetcher.catalog.update(trackMap: fetcher.trackMap)
        fetcher.catalog.setLocalTracks(FakeLocalTracks(files))

        let history = RecordingHistoryWriter()
        let player = AVDoghouseAudioPlayer(trackFinder: fetcher.catalog,
                                           historyWriter: history)
        let historyFetcher = HistoryFetcher(withServer: OfflineServer(), trackFetcher: fetcher)
        let queue = AsyncAudioPlayer(player: player, fetcher: fetcher, history: historyFetcher)
        fetcher.add(queueType: .local, withPlayer: queue)
        return Rig(player: player, queue: queue, fetcher: fetcher, dir: dir, history: history)
    }

    @Test func theLastTrackEndingStartsAPickWithoutEmptyingThePlayer() throws {
        let rig = try makeRig(downloaded: ["a", "b"])
        defer { rig.tearDown() }
        rig.player.play(sha1Hash: "a")
        rig.queue.playForever = true
        #expect(rig.playing == "a")   // something is loaded already

        let changes = OSAllocatedUnfairLock(initialState: [Bool]())
        let observation = rig.player.player.observe(\.currentItem) { inner, _ in
            let empty = inner.currentItem == nil
            changes.withLock { $0.append(empty) }
        }
        defer { observation.invalidate() }
        rig.finishHead()

        #expect(rig.playing == "b")
        #expect(rig.player.player.items().count == 1)
        #expect(!changes.withLock { $0 }.contains(true))
        #expect(rig.history.plays == ["a"])
        #expect(rig.player.trackQueue.isEmpty)
        #expect(!rig.player.isPaused)
    }

    @Test(arguments: [false, true])
    func skippingTheLastTrackStartsAPick(paused: Bool) throws {
        let rig = try makeRig(downloaded: ["a", "b"])
        defer { rig.tearDown() }
        rig.player.isPaused = paused
        rig.player.play(sha1Hash: "a")
        rig.queue.playForever = true

        #expect(rig.player.skip(sha1Hash: "a"))

        #expect(rig.playing == "b")
        #expect(rig.player.player.items().count == 1)
        #expect(rig.player.isPaused == paused)
        #expect(rig.player.trackQueue.isEmpty)
    }

    @Test func queuedTracksAllPlayBeforeAPick() throws {
        let rig = try makeRig(downloaded: ["a", "b", "c", "d"])
        defer { rig.tearDown() }
        for hash in ["a", "b", "c"] { rig.player.play(sha1Hash: hash) }
        rig.queue.playForever = true

        #expect(rig.playing == "a")
        rig.finishHead()
        #expect(rig.playing == "b")
        rig.finishHead()
        #expect(rig.playing == "c")
        rig.finishHead()
        // "c" is excluded as the finishing track; "a", "b" and "d" are fair
        #expect(["a", "b", "d"].contains(rig.playing))
        #expect(rig.history.plays == ["a", "b", "c"])
    }

    @Test func offlineAPickPlaysAndUnplayableStreamsStayQueued() throws {
        let rig = try makeRig(downloaded: ["c"], streamed: ["a", "b"], offline: true)
        defer { rig.tearDown() }
        rig.player.restore(sha1Hash: "a")
        rig.player.restore(sha1Hash: "b")

        rig.queue.playForever = true

        #expect(rig.playing == "c")
        #expect(rig.player.trackQueue == ["a", "b"])
    }

    @Test func downloadedTracksArePreferred() throws {
        let rig = try makeRig(downloaded: ["local"], streamed: (0..<20).map { "s\($0)" },
                              serverURL: "http://127.0.0.1:1")
        defer { rig.tearDown() }
        rig.player.isPaused = true

        rig.queue.playForever = true

        #expect(rig.playing == "local")
    }

    @Test func streamsArePickedOnlyWithNothingDownloadedAndOnline() throws {
        let online = try makeRig(streamed: ["s"], serverURL: "http://127.0.0.1:1")
        defer { online.tearDown() }
        online.player.isPaused = true
        online.queue.playForever = true
        #expect(online.playing == "s")

        let offline = try makeRig(streamed: ["s"], serverURL: "http://127.0.0.1:1", offline: true)
        defer { offline.tearDown() }
        offline.queue.playForever = true
        #expect(offline.player.hasNothingLoaded)
    }

    @Test func aBadLastTrackIsFollowedByAPickAndBadPicksStopAtTheLimit() throws {
        let rig = try makeRig(downloaded: ["a", "b", "c", "d", "e"])
        defer { rig.tearDown() }
        rig.player.isPaused = true
        rig.player.play(sha1Hash: "a")
        rig.queue.playForever = true
        var failed: [String] = []

        // synchronously, before the real loads can report anything
        for _ in 0..<AVDoghouseAudioPlayer.maxFailuresInARow {
            failed.append(try #require(rig.playing))
            rig.player.itemDidFail(try #require(rig.player.player.items().first))
        }

        #expect(Set(failed).count == failed.count)   // a bad track isn't picked again
        #expect(rig.player.playbackProblem == .repeatedFailures)
        #expect(rig.player.hasNothingLoaded)
    }

    @Test(arguments: ["switch on", "resume", "resume after clear", "pause button"])
    func playAndSwitchingOnStartASongWhenTheQueueIsEmpty(action: String) throws {
        let rig = try makeRig(downloaded: ["a"])
        defer { rig.tearDown() }
        if action != "switch on" {
            rig.player.play(sha1Hash: "a")
            rig.queue.playForever = true
            rig.player.clearQueue()
            #expect(rig.player.hasNothingLoaded)   // clearing picks nothing
            #expect(rig.queue.playForever)
        }

        switch action {
        case "switch on": rig.queue.playForever = true
        case "resume": rig.player.isPaused = true; rig.player.resume()
        case "resume after clear": rig.player.resume()
        default: rig.player.isPaused = true; rig.player.pause()
        }

        #expect(rig.playing == "a")
        #expect(!rig.player.isPaused)
    }

    @Test(arguments: [PlayingQueueType.local, .remote])
    func theSettingSurvivesARelaunchWithoutStartingPlayback(startingOn: PlayingQueueType) async throws {
        let environment = makeEnvironment()
        defer { environment.remove() }
        func launch(_ queue: PlayingQueueType) throws -> (Client, AsyncAudioPlayer) {
            let client = Client(serverURL: "http://127.0.0.1:1", token: "tok",
                                initialQueueType: queue,
                                restoring: RuntimeState(isPaused: false, isOffline: false,
                                                        playingQueue: queue),
                                environment: environment, onUnauthorized: nil,
                                makeLocalTracks: nil)
            client.trackFetcher.persistsOnQueueChange = false
            let local = try #require(client.trackFetcher.queues[.local] as? AsyncAudioPlayer)
            return (client, local)
        }
        let (first, firstQueue) = try launch(.local)
        #expect(!firstQueue.playForever)
        firstQueue.playForever = true
        first.shutdown()

        let (second, secondQueue) = try launch(startingOn)
        defer { second.shutdown() }

        #expect(secondQueue.playForever)
        #expect((secondQueue.player as? AVDoghouseAudioPlayer)?.hasNothingLoaded == true)
    }

    @Test func offTheQueueRunsOut() throws {
        let rig = try makeRig(downloaded: ["a", "b"])
        defer { rig.tearDown() }
        rig.player.play(sha1Hash: "a")

        rig.finishHead()
        #expect(rig.player.hasNothingLoaded)
        rig.player.resume()
        #expect(rig.player.hasNothingLoaded)
        rig.player.play(sha1Hash: "a")
        rig.player.skip()
        #expect(rig.player.hasNothingLoaded)
    }
}
