// SPDX-License-Identifier: MIT
import Foundation
import Testing
import DJukeboxCommon
@testable import DJukeboxClient

// Real audio files served by the real server (a separate process, started by
// scripts/test-real-data.sh). Everything waits on a condition with a generous
// timeout; nothing asserts on elapsed time.

struct SetupError: Error, CustomStringConvertible {
    let description: String
}

func env(_ key: String) throws -> String {
    guard let value = ProcessInfo.processInfo.environment[key], !value.isEmpty else {
        throw SetupError(description: "\(key) is not set; run scripts/test-real-data.sh")
    }
    return value
}

/// Polls `condition` until it holds or `timeout` seconds pass. Returns whether it held.
@MainActor @discardableResult
func wait(timeout: TimeInterval = 90, every interval: Duration = .milliseconds(100),
          _ condition: @MainActor () async throws -> Bool) async rethrows -> Bool {
    let deadline = Date(timeIntervalSinceNow: timeout)
    while Date() < deadline {
        if try await condition() { return true }
        try? await Task.sleep(for: interval)
    }
    return try await condition()
}

struct ServerQueue {
    let isPaused: Bool
    let hashes: [String]
    let duration: Double?
    let position: Double?
}

@MainActor
struct Server {
    let base: String

    func get(_ path: String) async throws -> (Data, Int) {
        let url = try #require(URL(string: "\(base)/\(path)"))
        var request = URLRequest(url: url)
        request.setValue("local", forHTTPHeaderField: "Authorization")
        let (data, response) = try await URLSession.shared.data(for: request)
        return (data, (response as? HTTPURLResponse)?.statusCode ?? 0)
    }

    func command(_ path: String) async throws {
        let (_, status) = try await get(path)
        #expect(status == 200, "GET /\(path) answered \(status)")
    }

    func post(_ path: String, _ json: String) async throws {
        let url = try #require(URL(string: "\(base)/\(path)"))
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("local", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "content-type")
        request.httpBody = Data(json.utf8)
        let (_, response) = try await URLSession.shared.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        #expect((200..<300).contains(status), "POST /\(path) answered \(status)")
    }

    func queue() async throws -> ServerQueue {
        let (data, status) = try await get("queue")
        #expect(status == 200)
        let object = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        let tracks = (object["tracks"] as? [[String: Any]]) ?? []
        return ServerQueue(isPaused: object["isPaused"] as? Bool ?? false,
                           hashes: tracks.compactMap { $0["SHA1"] as? String },
                           duration: object["playingTrackDuration"] as? Double,
                           position: object["playingTrackPosition"] as? Double)
    }

    func tracks() async throws -> [[String: Any]] {
        let (data, status) = try await get("tracks")
        #expect(status == 200)
        return try #require(try JSONSerialization.jsonObject(with: data) as? [[String: Any]])
    }

    /// Skips everything, leaving an empty queue.
    func drain() async throws {
        try await command("stop")
        for _ in 0..<10 {
            let q = try await queue()
            guard let head = q.hashes.first else { break }
            _ = try await get("stop/\(head)")
            try await wait(timeout: 10) { try await queue().hashes.first != head }
        }
        let emptied = try await wait { try await queue().hashes.isEmpty }
        #expect(emptied, "the server's queue did not empty")
        try await command("resume")
    }
}

// Serialized: the tests share one server and its queue.
@MainActor
@Suite(.serialized)
struct RealDataTests {
    let url = (try? env("RD_URL")) ?? ""
    let hashA = (try? env("RD_HASH_A")) ?? ""
    let hashB = (try? env("RD_HASH_B")) ?? ""
    let hashC = (try? env("RD_HASH_C")) ?? ""
    let hashBad = (try? env("RD_HASH_BAD")) ?? ""

    var server: Server { Server(base: url) }

    // MARK: server, real player

    @Test func serverListsTheFixtureTracks() async throws {
        _ = try env("RD_URL")
        let tracks = try await server.tracks()
        let byHash = Dictionary(uniqueKeysWithValues: tracks.compactMap { track in
            (track["SHA1"] as? String).map { ($0, track) }
        })
        for hash in [hashA, hashB, hashC, hashBad] {
            let track = try #require(byHash[hash], "\(hash) is not in /tracks")
            #expect(track["Duration"] is String)
        }
    }

    @Test func playingATrackReportsItsRealDurationAndAdvancesThePosition() async throws {
        _ = try env("RD_URL")
        try await server.drain()
        let expected = try #require(Double(try env("RD_DUR_A")))

        try await server.command("play/\(hashA)")
        let gotDuration = try await wait { try await server.queue().duration != nil }
        #expect(gotDuration, "no duration reported for the playing track")
        let duration = try await server.queue().duration ?? 0
        #expect(abs(duration - expected) < 0.5, "duration \(duration) vs file \(expected)")

        var first = 0.0
        let started = try await wait {
            first = try await server.queue().position ?? 0
            return first > 0.2
        }
        #expect(started, "the position never left zero")
        let advanced = try await wait { (try await server.queue().position ?? 0) > first }
        #expect(advanced, "the position stopped advancing")
        try await server.drain()
    }

    @Test func moveAndSkipReorderTheQueue() async throws {
        _ = try env("RD_URL")
        try await server.drain()
        for hash in [hashA, hashB, hashC] { try await server.command("play/\(hash)") }
        try await server.command("pause")
        let queued = try await wait { try await server.queue().hashes == [hashA, hashB, hashC] }
        #expect(queued, "queue is not A, B, C")

        // indexes count the waiting tracks, not the one playing
        try await server.command("move/\(hashC)/1/0")
        let moved = try await wait { try await server.queue().hashes == [hashA, hashC, hashB] }
        #expect(moved, "queue is not A, C, B after the move")

        try await server.command("stop/\(hashA)")
        let skipped = try await wait { try await server.queue().hashes == [hashC, hashB] }
        #expect(skipped, "queue is not C, B after skipping A")
        try await server.drain()
    }

    @Test func aCorruptTrackIsSkippedAndDoesNotWedgeTheQueue() async throws {
        _ = try env("RD_URL")
        try await server.drain()
        try await server.command("play/\(hashA)")
        try await server.command("play/\(hashBad)")
        try await server.command("play/\(hashC)")
        let queued = try await wait { try await server.queue().hashes == [hashA, hashBad, hashC] }
        #expect(queued, "queue is not A, bad, C")

        try await server.command("stop/\(hashA)")
        let reachedC = try await wait { try await server.queue().hashes == [hashC] }
        #expect(reachedC, "the queue stopped at the corrupt track")
        let playing = try await wait { (try await server.queue().position ?? -1) >= 0 }
        #expect(playing, "the track after the corrupt one never started")
        try await server.drain()
    }

    // MARK: client against the server

    private func makeFetcher() -> TrackFetcher {
        TrackFetcher(withServer: ServerConnection(toUrl: url, withToken: "local"))
    }

    @Test func clientFetchesTheCatalog() async throws {
        _ = try env("RD_URL")
        let fetcher = makeFetcher()
        fetcher.refreshTracks()
        let loaded = await wait {
            Set(fetcher.allTracks.map { $0.SHA1 }).isSuperset(of: [hashA, hashB, hashC])
        }
        #expect(loaded, "the client never saw the fixture tracks")
        let a = try #require(fetcher.trackMap[hashA])
        #expect(a.timeInterval != nil)
    }

    @Test func clientReceivesTheServersStreamUpdates() async throws {
        _ = try env("RD_URL")
        try await server.drain()
        let fetcher = makeFetcher()
        fetcher.refreshTracks()
        await wait { fetcher.allTracks.count >= 3 }

        let socket = try #require(ServerStreamSocket(baseURL: url, token: "local"))
        final class Seen { var positions = 0 }
        let seen = Seen()
        let reader = Task { @MainActor in
            for await frame in socket.frames {
                if let queue = frame.queue { fetcher.update(playingQueue: queue) }
                if let p = frame.position?.position, p > 0 { seen.positions += 1 }
            }
        }
        await socket.connect()

        try await server.command("play/\(hashA)")
        try await server.command("play/\(hashB)")
        let shown = await wait {
            fetcher.currentTrack?.SHA1 == hashA && fetcher.pendingTracks.map { $0.SHA1 } == [hashB]
        }
        #expect(shown, "the streamed queue never reached the client")
        let ticked = await wait { seen.positions > 0 }
        #expect(ticked, "no position frame arrived")

        reader.cancel()
        await socket.disconnect()
        try await server.drain()
    }

    @Test func localPlayerPlaysARealFileToTheEndAndAdvances() async throws {
        _ = try env("RD_URL")
        let connection = ServerConnection(toUrl: url, withToken: "local")
        let tracks = try await connection.listTracks()
        let catalog = TrackCatalog(serverURL: url, authHeaderValue: "local")
        catalog.update(trackMap: Dictionary(uniqueKeysWithValues: tracks.map { ($0.SHA1, $0) }))
        let player = AVDoghouseAudioPlayer(trackFinder: catalog, historyWriter: DiscardingHistory())
        player.player.volume = 0   // real decoding and playback, but quietly

        player.play(sha1Hash: hashA)
        player.play(sha1Hash: hashB)
        let first = await wait { player.playingTrack?.SHA1 == hashA }
        #expect(first, "the first track never became current")
        let advanced = await wait { player.playingTrack?.SHA1 == hashB }
        #expect(advanced, "the player did not advance to the next track")
        #expect(player.trackQueue.isEmpty)
        let finished = await wait { player.playingTrack == nil && player.player.items().isEmpty }
        #expect(finished, "the last track never finished")
    }
}

private struct DiscardingHistory: HistoryWriterType {
    func writePlay(of sha1: String, at date: Date) throws {}
    func writeSkip(of sha1: String, at date: Date) throws {}
}
