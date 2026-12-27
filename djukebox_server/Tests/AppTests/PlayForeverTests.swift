@testable import App
import XCTVapor
import NIOCore
import NIOConcurrencyHelpers
import DJukeboxCommon
import DJukeboxLiveActivityShared

private final class CountingSender: LiveActivityPushSending {
    let sent = NIOLockedValueBox(0)
    func send(_ push: LiveActivityPush, to token: String) async -> LiveActivityPushOutcome {
        sent.withLockedValue { $0 += 1 }
        return .sent
    }
}

// In AppTests, which owns the server state: see the note on that class.
extension AppTests {
    private func setPlayForever(_ enabled: Bool, _ tester: any XCTApplicationTester,
                                token: String) async throws
    {
        let res = try await send(tester, .POST, "playforever", token: token,
                                 body: PlayForever(enabled: enabled))
        XCTAssertEqual(res.status, .ok)
    }

    private func queue(_ tester: any XCTApplicationTester, token: String) async throws -> PlayingQueue {
        let res = try await send(tester, .GET, "queue", token: token)
        XCTAssertEqual(res.status, .ok)
        return try res.content.decode(PlayingQueue.self)
    }

    func testPlayForeverNeedsAuth() async throws {
        try await withApp { tester, player in
            let res = try await self.send(tester, .POST, "playforever",
                                          body: PlayForever(enabled: true))
            XCTAssertEqual(res.status, .unauthorized)
            XCTAssertFalse(try jukeboxDatabase.playForever())
            XCTAssertEqual(player.resumeCount, 0)
        }
    }

    func testPlayForeverIsKeptAcrossARestartAndStartsNothingThen() async throws {
        try await withApp { tester, player in
            let token = try await self.pairedToken(tester)
            let before = try await self.queue(tester, token: token)
            XCTAssertFalse(before.playForever)
            XCTAssertNil(playForeverPick())

            player.isPaused = true
            try await self.setPlayForever(true, tester, token: token)
            // nothing was playing or queued
            XCTAssertEqual(player.resumeCount, 1)
            XCTAssertFalse(player.isPaused)
            let after = try await self.queue(tester, token: token)
            XCTAssertTrue(after.playForever)
            XCTAssertNotNil(playForeverPick())
        }
        playForeverSetting.withLock { $0 = false }
        try await withApp { tester, player in
            let token = try await self.pairedToken(tester)
            let restarted = try await self.queue(tester, token: token)
            XCTAssertTrue(restarted.playForever)
            XCTAssertEqual(player.resumeCount, 0)
            XCTAssertEqual(player.trackQueue, [])

            // with something queued, switching it on starts nothing
            player.trackQueue = [TestEnvironment.trackA]
            try await self.setPlayForever(true, tester, token: token)
            XCTAssertEqual(player.resumeCount, 0)

            try await self.setPlayForever(false, tester, token: token)
            XCTAssertFalse(try jukeboxDatabase.playForever())
            XCTAssertNil(playForeverPick())
        }
    }

    /// Real TCP from 127.0.0.1, so no token is needed.
    func testPlayForeverChangeAloneSendsAQueueFrameAndNoPush() async throws {
        let app = try await makeTestApp()
        // closed before shutdown, which would otherwise wait for it
        let socket = NIOLockedValueBox<WebSocket?>(nil)
        do {
            audioPlayer = FakeAudioPlayer()
            try configure(app)
            try await app.server.start(address: .hostname("127.0.0.1", port: 0))
            let port = try XCTUnwrap(app.http.server.shared.localAddress?.port)

            let database = try JukeboxDatabase(
                path: NSTemporaryDirectory() + "djukebox-pf-\(UUID().uuidString).sqlite")
            try database.upsertLiveActivityToken(deviceId: "d", activityId: "a", token: "t", at: 1)
            let sender = CountingSender()
            let pusher = LiveActivityPusher(sender: sender, database: database)
            await pusher.tick()   // baseline

            let (frames, continuation) = AsyncStream.makeStream(of: String.self)
            try await WebSocket.connect(to: "ws://127.0.0.1:\(port)/stream",
                                        on: app.eventLoopGroup) { ws in
                socket.withLockedValue { $0 = ws }
                ws.onText { _, text in continuation.yield(text) }
            }
            let timeout = Task {
                try await Task.sleep(for: .seconds(10))
                continuation.finish()
            }
            defer { timeout.cancel() }

            var seen: [Bool] = []
            for await text in frames {
                let frame = try JSONDecoder().decode(StreamFrame.self, from: Data(text.utf8))
                guard let queue = frame.queue else { continue }
                seen.append(queue.playForever)
                if seen.count == 2 { break }
                let res = try await app.client.post("http://127.0.0.1:\(port)/playforever") {
                    try $0.content.encode(PlayForever(enabled: true))
                }
                XCTAssertEqual(res.status, .ok)
            }
            XCTAssertEqual(seen, [false, true])

            await pusher.tick()
            XCTAssertEqual(sender.sent.withLockedValue { $0 }, 0)
            try savePlayForever(false)
            try await socket.withLockedValue { $0 }?.close().get()
        } catch {
            try? savePlayForever(false)
            try? await socket.withLockedValue { $0 }?.close().get()
            await app.server.shutdown()
            try? await app.asyncShutdown()
            throw error
        }
        await app.server.shutdown()
        try await app.asyncShutdown()
    }
}
