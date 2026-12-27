@testable import App
import XCTVapor
import NIOConcurrencyHelpers
import DJukeboxCommon

// POST /queue/take and /queue/replace. An extension, because every test that
// touches server state belongs to AppTests.
extension AppTests {

    private func take(_ tester: any XCTApplicationTester, token: String?,
                      id: String = UUID().uuidString,
                      head: String? = nil) async throws -> XCTHTTPResponse
    {
        try await send(tester, .POST, "queue/take", token: token,
                       body: QueueTakeRequest(transferId: id, expectedHead: head))
    }

    private func replace(_ tester: any XCTApplicationTester, token: String?,
                         id: String = UUID().uuidString,
                         tracks: [String], position: Double = 0, isPaused: Bool = false,
                         expecting: [String] = []) async throws -> XCTHTTPResponse
    {
        try await send(tester, .POST, "queue/replace", token: token,
                       body: QueueReplaceRequest(transferId: id, tracks: tracks,
                                                 position: position, isPaused: isPaused,
                                                 expectedQueue: expecting))
    }

    /// A fake player in the middle of A, with B pending.
    private func startPlaying(_ player: FakeAudioPlayer) {
        player.playingTrack = trackFinder.audioTrack(forHash: trackA)
        player.playingTrackPosition = 42.5
        player.trackQueue = [trackB]
        player.isPaused = true
    }

    func testQueueTransferTakeAnswersTheQueueAndEmptiesIt() async throws {
        try await withApp { tester, player in
            let token = try await self.pairedToken(tester)
            self.startPlaying(player)
            let version = App.history.version
            let id = UUID().uuidString

            let res = try await self.take(tester, token: token, id: id, head: self.trackA)
            XCTAssertEqual(res.status, .ok)
            let taken = try res.content.decode(QueueTakeResponse.self)
            XCTAssertEqual(taken.tracks.map(\.SHA1), [self.trackA, self.trackB])
            XCTAssertEqual(taken.position, 42.5)
            XCTAssertTrue(taken.isPaused)

            let queue = try await self.send(tester, .GET, "queue", token: token)
            XCTAssertEqual(try queue.content.decode(PlayingQueue.self).tracks.count, 0)

            // a repeat gets the same answer and leaves the player alone
            let again = try await self.take(tester, token: token, id: id, head: self.trackA)
            XCTAssertEqual(again.status, .ok)
            let repeated = try again.content.decode(QueueTakeResponse.self)
            XCTAssertEqual(repeated.tracks.map(\.SHA1), [self.trackA, self.trackB])
            XCTAssertEqual(repeated.position, 42.5)
            XCTAssertEqual(player.takeCount, 1)
            XCTAssertEqual(App.history.version, version)
        }
    }

    func testQueueTransferTakeOfAChangedQueueIsAConflict() async throws {
        try await withApp { tester, player in
            let token = try await self.pairedToken(tester)
            self.startPlaying(player)
            let id = UUID().uuidString

            let res = try await self.take(tester, token: token, id: id, head: self.trackC)
            XCTAssertEqual(res.status, .conflict)
            XCTAssertEqual(player.playingTrack?.SHA1, self.trackA)
            XCTAssertEqual(player.trackQueue, [self.trackB])

            // a failure is not remembered
            let retry = try await self.take(tester, token: token, id: id, head: self.trackA)
            XCTAssertEqual(retry.status, .ok)
        }
    }

    func testQueueTransferReplaceStartsTheQueueOnce() async throws {
        try await withApp { tester, player in
            let token = try await self.pairedToken(tester)
            self.startPlaying(player)
            let version = App.history.version
            let id = UUID().uuidString
            let unknown = String(repeating: "0", count: 40)

            func request() async throws -> QueueReplaceResponse {
                let res = try await self.replace(tester, token: token, id: id,
                                                 tracks: [self.trackC, unknown, self.trackB],
                                                 position: 7,
                                                 expecting: [self.trackA, self.trackB])
                XCTAssertEqual(res.status, .ok)
                return try res.content.decode(QueueReplaceResponse.self)
            }
            for answer in [try await request(), try await request()] {
                XCTAssertEqual(answer.queue.tracks.map(\.SHA1), [self.trackC, self.trackB])
                XCTAssertEqual(answer.queue.playingTrackPosition, 7)
                XCTAssertFalse(answer.queue.isPaused)
                XCTAssertEqual(answer.dropped, [unknown])
            }
            XCTAssertEqual(player.replaced,
                           [QueueHandoff(tracks: [self.trackC, self.trackB],
                                         position: 7, isPaused: false)])
            XCTAssertEqual(App.history.version, version)
        }
    }

    func testQueueTransferReplaceWithADroppedFirstTrackStartsTheNextAtZero() async throws {
        try await withApp { tester, player in
            let token = try await self.pairedToken(tester)
            let unknown = String(repeating: "0", count: 40)
            let res = try await self.replace(tester, token: token,
                                             tracks: [unknown, self.trackB],
                                             position: 30, isPaused: true)
            XCTAssertEqual(res.status, .ok)
            XCTAssertEqual(try res.content.decode(QueueReplaceResponse.self).dropped, [unknown])
            XCTAssertEqual(player.replaced,
                           [QueueHandoff(tracks: [self.trackB], position: 0, isPaused: true)])
        }
    }

    func testQueueTransferReplaceFailuresChangeNothing() async throws {
        try await withApp { tester, player in
            let token = try await self.pairedToken(tester)
            self.startPlaying(player)
            let held = [self.trackA, self.trackB]
            let unknown = String(repeating: "0", count: 40)
            func status(tracks: [String], position: Double = 0,
                        expecting: [String] = held) async throws -> HTTPStatus
            {
                try await self.replace(tester, token: token, tracks: tracks,
                                       position: position, expecting: expecting).status
            }

            let changed = try await status(tracks: [self.trackC], expecting: [self.trackC])
            XCTAssertEqual(changed, .conflict)
            let allUnknown = try await status(tracks: [unknown])
            XCTAssertEqual(allUnknown, .unprocessableEntity)
            let empty = try await status(tracks: [])
            XCTAssertEqual(empty, .unprocessableEntity)
            let negative = try await status(tracks: [self.trackC], position: -1)
            XCTAssertEqual(negative, .badRequest)

            // JSON has no infinity; a number too big for a Double is the nearest
            let huge = #"{"transferId":"x","tracks":["\#(self.trackC)"],"position":1e999,"#
              + #""isPaused":false,"expectedQueue":[]}"#
            try await tester.test(.POST, "queue/replace",
                                  headers: ["Authorization": token,
                                            "Content-Type": "application/json"],
                                  body: ByteBuffer(string: huge)) { res async in
                XCTAssertEqual(res.status, .badRequest)
            }

            player.handoffError = .unreadableTrack(self.trackC)
            let unreadable = try await status(tracks: [self.trackC])
            XCTAssertEqual(unreadable, .unprocessableEntity)
            player.handoffError = .outputUnavailable
            let noOutput = try await status(tracks: [self.trackC])
            XCTAssertEqual(noOutput, .serviceUnavailable)

            XCTAssertEqual(player.replaced, [])
            XCTAssertEqual(player.playingTrack?.SHA1, self.trackA)
            XCTAssertEqual(player.trackQueue, [self.trackB])
        }
    }

    // over a real connection, where the body size limit applies
    func testQueueTransferAcceptsAThousandTracks() async throws {
        try await withApp(loopback: true) { tester, player in
            let many = Array(repeating: self.trackA, count: 1000)
            let res = try await self.replace(tester, token: nil, tracks: many, expecting: many)
            XCTAssertEqual(res.status, .ok)
            XCTAssertEqual(player.replaced.first?.tracks.count, 1000)
        }
    }

    func testQueueTransferNeedsAuth() async throws {
        try await withApp { tester, player in
            self.startPlaying(player)
            let taken = try await self.take(tester, token: nil)
            XCTAssertEqual(taken.status, .unauthorized)
            let replaced = try await self.replace(tester, token: nil, tracks: [self.trackC],
                                                  expecting: [self.trackA, self.trackB])
            XCTAssertEqual(replaced.status, .unauthorized)
            XCTAssertEqual(player.takeCount, 0)
            XCTAssertEqual(player.replaced, [])
        }
    }

    func testQueueTransferTakeSendsStreamClientsTheEmptyQueue() async throws {
        let app = try await makeTestApp()
        // closed before shutdown, which would otherwise wait for it
        let socket = NIOLockedValueBox<WebSocket?>(nil)
        do {
            let player = FakeAudioPlayer()
            audioPlayer = player
            try configure(app)
            await waitForLibraryScan()
            startPlaying(player)
            try await app.server.start(address: .hostname("127.0.0.1", port: 0))
            let port = try XCTUnwrap(app.http.server.shared.localAddress?.port)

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

            var counts: [Int] = []
            for await text in frames {
                let frame = try JSONDecoder().decode(StreamFrame.self, from: Data(text.utf8))
                guard let queue = frame.queue else { continue }
                counts.append(queue.tracks.count)
                if queue.tracks.isEmpty { break }
                let res = try await app.client.post("http://127.0.0.1:\(port)/queue/take") {
                    try $0.content.encode(QueueTakeRequest(transferId: UUID().uuidString,
                                                           expectedHead: nil))
                }
                XCTAssertEqual(res.status, .ok)
            }
            XCTAssertEqual(counts, [2, 0])
            try await socket.withLockedValue { $0 }?.close().get()
        } catch {
            try? await socket.withLockedValue { $0 }?.close().get()
            await app.server.shutdown()
            try? await app.asyncShutdown()
            throw error
        }
        await app.server.shutdown()
        try await app.asyncShutdown()
    }

    func testQueueTransferSimultaneousRepeatsActOnce() throws {
        let transfers = LastTransfer<Int>()
        let acted = NIOLockedValueBox(0)
        let answers = NIOLockedValueBox<[Int]>([])
        DispatchQueue.concurrentPerform(iterations: 8) { _ in
            let answer = try? transfers.answer(for: "one") {
                // long enough for the others to arrive meanwhile
                Thread.sleep(forTimeInterval: 0.05)
                return acted.withLockedValue { $0 += 1; return $0 }
            }
            if let answer { answers.withLockedValue { $0.append(answer) } }
        }
        XCTAssertEqual(acted.withLockedValue { $0 }, 1)
        XCTAssertEqual(answers.withLockedValue { $0 }, Array(repeating: 1, count: 8))
    }

    func testQueueTransferAnswerIsForgottenAfterTenMinutes() throws {
        let start = ContinuousClock.now
        let clock = NIOLockedValueBox(start)
        let transfers = LastTransfer<Int>(now: { clock.withLockedValue { $0 } })
        XCTAssertEqual(try transfers.answer(for: "one") { 1 }, 1)
        clock.withLockedValue { $0 = start.advanced(by: .seconds(599)) }
        XCTAssertEqual(try transfers.answer(for: "one") { 2 }, 1)
        clock.withLockedValue { $0 = start.advanced(by: .seconds(600)) }
        XCTAssertEqual(try transfers.answer(for: "one") { 3 }, 3)
    }
}
