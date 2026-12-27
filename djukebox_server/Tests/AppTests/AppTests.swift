@testable import App
import CSQLite
import XCTVapor
import Logging
import NIOCore
import NIOPosix
import NIOConcurrencyHelpers
import DJukeboxCommon

// Keep every test that touches server state in this one class: its class-level
// setUp redirects the server's paths, and its tearDown deletes them.
final class AppTests: XCTestCase {
    override class func setUp() {
        super.setUp()
        TestEnvironment.activate()
    }

    override class func tearDown() {
        TestEnvironment.remove()
        super.tearDown()
    }

    private let trackA = TestEnvironment.trackA
    private let trackB = TestEnvironment.trackB
    private let trackC = TestEnvironment.trackC

    // MARK: - helpers

    /// Runs `body` against a configured app whose audio player is a fake.
    /// In-memory requests have no remote address, so they are never trusted as
    /// loopback; `.loopback` makes a real TCP connection from 127.0.0.1.
    private func withApp(loopback: Bool = false,
                         log: LogCapture? = nil,
                         _ body: (any XCTApplicationTester, FakeAudioPlayer) async throws -> Void)
      async throws
    {
        let app = try await makeTestApp()
        do {
            let player = FakeAudioPlayer()
            audioPlayer = player
            if let log { app.logger = log.logger } // captures every level
            try configure(app)
            await waitForLibraryScan()
            // the tests share one pairing service, and its requests are limited
            await pairingService.removeAllRequests()
            let tester = try app.testable(method: loopback
                                            ? .running(hostname: "127.0.0.1", port: 0)
                                            : .inMemory)
            try await body(tester, player)
        } catch {
            try? await app.asyncShutdown()
            throw error
        }
        try await app.asyncShutdown()
    }

    private func send(_ tester: any XCTApplicationTester,
                      _ method: HTTPMethod,
                      _ path: String,
                      token: String? = nil,
                      body: (any Content)? = nil) async throws -> XCTHTTPResponse
    {
        var headers = HTTPHeaders()
        if let token { headers.add(name: "Authorization", value: token) }
        var response: XCTHTTPResponse?
        try await tester.test(method, path, headers: headers, beforeRequest: { req in
            if let body { try req.content.encode(body) }
        }, afterResponse: { res async throws in
            response = res
        })
        return try XCTUnwrap(response)
    }

    private func requestPairing(_ tester: any XCTApplicationTester,
                                name: String = "Test Device") async throws -> String
    {
        let res = try await send(tester, .POST, "pair/request", body: PairRequestBody(name: name))
        XCTAssertEqual(res.status, .ok)
        return try res.content.decode(PairRequestResponse.self).requestId
    }

    private func claim(_ tester: any XCTApplicationTester,
                       _ requestId: String, code: String) async throws -> PairClaimResponse
    {
        let res = try await send(tester, .POST, "pair/claim",
                                 body: PairClaimBody(requestId: requestId, code: code))
        XCTAssertEqual(res.status, .ok)
        return try res.content.decode(PairClaimResponse.self)
    }

    /// A token for a freshly paired device. Approval goes straight to the
    /// service, standing in for an already-trusted client.
    private func pairedToken(_ tester: any XCTApplicationTester) async throws -> String {
        let requestId = try await requestPairing(tester)
        let approved = await pairingService.approve(id: requestId)
        let code = try XCTUnwrap(approved)
        let response = try await claim(tester, requestId, code: code)
        return try XCTUnwrap(response.token)
    }

    private func queuedHashes(_ response: XCTHTTPResponse) throws -> [String] {
        XCTAssertEqual(response.status, .ok)
        return try response.content.decode(PlayingQueue.self).tracks.map(\.SHA1)
    }

    /// Runs `body` with a paired token and with A, B and C queued in that order.
    private func withQueue(
      _ body: (any XCTApplicationTester, FakeAudioPlayer, String) async throws -> Void)
      async throws
    {
        try await withApp { tester, player in
            let token = try await self.pairedToken(tester)
            for hash in [self.trackA, self.trackB, self.trackC] {
                let res = try await self.send(tester, .GET, "play/\(hash)", token: token)
                XCTAssertEqual(res.status, .ok)
            }
            try await body(tester, player, token)
        }
    }

    private func history(_ tester: any XCTApplicationTester,
                         _ path: String, token: String) async throws -> PlayingHistory
    {
        let res = try await send(tester, .GET, path, token: token)
        XCTAssertEqual(res.status, .ok)
        return try res.content.decode(PlayingHistory.self)
    }

    private func decibels(_ tester: any XCTApplicationTester,
                          _ path: String, token: String) async throws -> Double
    {
        let res = try await send(tester, .GET, path, token: token)
        XCTAssertEqual(res.status, .ok)
        return try res.content.decode(MasterVolume.self).decibels
    }

    /// Writes a sidecar and audio file for a new track into a fresh directory
    /// of the music directory. A scan started after this would find them.
    private func makeTrackDirectory(_ hashes: [String], duration: String? = nil) throws -> URL {
        let dir = URL(fileURLWithPath: musicDir, isDirectory: true)
          .appendingPathComponent("djukebox-discover-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        for hash in hashes {
            var sidecar = ["Artist": "Queen", "Band": "Queen", "Title": hash,
                           "Filename": "\(hash).mp3", "SHA1": hash]
            sidecar["Duration"] = duration
            try JSONEncoder().encode(sidecar).write(to: dir.appendingPathComponent("\(hash).json"))
            try Data().write(to: dir.appendingPathComponent("\(hash).mp3"))
        }
        return dir
    }

    private func discover(_ tester: any XCTApplicationTester,
                          _ dir: URL, token: String) async throws
    {
        var headers = HTTPHeaders()
        headers.add(name: "Authorization", value: token)
        headers.add(name: "Path", value: dir.path)
        try await tester.test(.GET, "discover", headers: headers) { res async throws in
            XCTAssertEqual(res.status, .ok)
        }
    }

    // MARK: - catalog

    func testTracksAreEncodedOnceAndMatchingETagIs304() async throws {
        try await withApp { tester, _ in
            let token = try await self.pairedToken(tester)
            let first = try await self.send(tester, .GET, "tracks", token: token)
            XCTAssertEqual(first.status, .ok)
            let etag = try XCTUnwrap(first.headers.first(name: .eTag))
            let encodes = catalogCache.encodeCount

            let second = try await self.send(tester, .GET, "tracks", token: token)
            XCTAssertEqual(second.status, .ok)
            XCTAssertEqual(second.body.string, first.body.string)
            XCTAssertEqual(catalogCache.encodeCount, encodes)

            for value in [etag, "W/\(etag)", "\"other\", \(etag)"] {
                var headers = HTTPHeaders()
                headers.add(name: "Authorization", value: token)
                headers.add(name: .ifNoneMatch, value: value)
                try await tester.test(.GET, "tracks", headers: headers) { res async throws in
                    XCTAssertEqual(res.status, .notModified)
                    XCTAssertEqual(res.body.readableBytes, 0)
                }
            }
            XCTAssertEqual(catalogCache.encodeCount, encodes)
        }
    }

    func testNewTrackAppearsAfterRescan() async throws {
        let added = String(repeating: "d", count: 40)

        try await withApp { tester, _ in
            let token = try await self.pairedToken(tester)
            let before = try await self.send(tester, .GET, "tracks", token: token)
            let etag = try XCTUnwrap(before.headers.first(name: .eTag))
            XCTAssertFalse(try before.content.decode([AudioTrack].self).contains { $0.SHA1 == added })

            let dir = try self.makeTrackDirectory([added])
            defer { try? FileManager.default.removeItem(at: dir) }
            try await self.discover(tester, dir, token: token)

            var headers = HTTPHeaders()
            headers.add(name: "Authorization", value: token)
            headers.add(name: .ifNoneMatch, value: etag)
            try await tester.test(.GET, "tracks", headers: headers) { res async throws in
                XCTAssertEqual(res.status, .ok)
                XCTAssertNotEqual(res.headers.first(name: .eTag), etag)
                XCTAssertTrue(try res.content.decode([AudioTrack].self).contains { $0.SHA1 == added })
            }
        }
    }

    func testServerAnswersBeforeTheScanFinishes() async throws {
        // make sure the fixtures are stored
        try await withApp { _, _ in }

        let added = String(repeating: "9", count: 40)
        let music = URL(fileURLWithPath: musicDir, isDirectory: true)
        let sidecar = ["Artist": "Queen", "Band": "Queen", "Title": "late",
                       "Filename": "late.mp3", "SHA1": added]
        let files = [music.appendingPathComponent("late.json"),
                     music.appendingPathComponent("late.mp3")]
        try JSONEncoder().encode(sidecar).write(to: files[0])
        try Data().write(to: files[1])
        defer { for file in files { try? FileManager.default.removeItem(at: file) } }
        trackFinder.tracks = [:]

        let app = try await makeTestApp()
        libraryScanQueue.suspend()
        var held = true
        do {
            audioPlayer = FakeAudioPlayer()
            try configure(app)
            let tester = try app.testable()
            let token = try await self.pairedToken(tester)
            var res = try await self.send(tester, .GET, "tracks", token: token)
            var hashes = try res.content.decode([AudioTrack].self).map(\.SHA1)
            XCTAssertTrue(hashes.contains(self.trackA))
            XCTAssertFalse(hashes.contains(added))

            libraryScanQueue.resume()
            held = false
            await waitForLibraryScan()
            res = try await self.send(tester, .GET, "tracks", token: token)
            hashes = try res.content.decode([AudioTrack].self).map(\.SHA1)
            XCTAssertTrue(hashes.contains(added))
        } catch {
            if held { libraryScanQueue.resume() }
            try? await app.asyncShutdown()
            throw error
        }
        try await app.asyncShutdown()
    }

    func testFailedIngestReturnsAnErrorStatus() async throws {
        let dir = try makeTrackDirectory([])
        defer { try? FileManager.default.removeItem(at: dir) }
        try Data("not json".utf8).write(to: dir.appendingPathComponent("bad.json"))

        try await withApp { tester, _ in
            let token = try await self.pairedToken(tester)
            func ingest(_ path: String) async throws -> XCTHTTPResponse {
                var headers = HTTPHeaders()
                headers.add(name: "Authorization", value: token)
                headers.add(name: "Path", value: path)
                var response: XCTHTTPResponse?
                try await tester.test(.GET, "discover", headers: headers) { res async in
                    response = res
                }
                return try XCTUnwrap(response)
            }

            let missing = try await ingest(dir.path + "/nowhere")
            XCTAssertEqual(missing.status, .notFound)

            let allBad = try await ingest(dir.path)
            XCTAssertEqual(allBad.status, .unprocessableEntity)
            XCTAssertEqual(try allBad.content.decode(IngestReport.self).failures.count, 1)

            let good = String(repeating: "8", count: 40)
            let sidecar = ["Artist": "Queen", "Band": "Queen", "Title": "good",
                           "Filename": "good.mp3", "SHA1": good]
            try JSONEncoder().encode(sidecar).write(to: dir.appendingPathComponent("good.json"))
            try Data().write(to: dir.appendingPathComponent("good.mp3"))
            let partly = try await ingest(dir.path)
            XCTAssertEqual(partly.status, .ok)
            let report = try partly.content.decode(IngestReport.self)
            XCTAssertEqual(report.ingested, 1)
            XCTAssertEqual(report.failures.count, 1)
            XCTAssertNotNil(trackFinder.audioTrack(forHash: good))
        }
    }

    func testDiscoverOutsideTheMusicDirectoryIsForbidden() async throws {
        let fm = FileManager.default
        let music = URL(fileURLWithPath: musicDir, isDirectory: true)
        let added = String(repeating: "7", count: 40)
        // a sibling whose name starts with the music directory's
        let outside = URL(fileURLWithPath: musicDir + "-outside", isDirectory: true)
        let link = music.appendingPathComponent("djukebox-link-\(UUID().uuidString)")
        defer { for url in [link, outside] { try? fm.removeItem(at: url) } }
        try fm.createDirectory(at: outside, withIntermediateDirectories: true)
        let sidecar = ["Artist": "Queen", "Band": "Queen", "Title": "out",
                       "Filename": "out.mp3", "SHA1": added]
        try JSONEncoder().encode(sidecar).write(to: outside.appendingPathComponent("out.json"))
        try Data().write(to: outside.appendingPathComponent("out.mp3"))

        try await withApp { tester, _ in
            let token = try await self.pairedToken(tester)
            try fm.createSymbolicLink(at: link, withDestinationURL: outside)
            for path in [outside.path, link.path,
                         musicDir + "/../" + outside.lastPathComponent, musicDir + "/.."] {
                var headers = HTTPHeaders()
                headers.add(name: "Authorization", value: token)
                headers.add(name: "Path", value: path)
                try await tester.test(.GET, "discover", headers: headers) { res async in
                    XCTAssertEqual(res.status, .forbidden, path)
                }
            }
            XCTAssertNil(trackFinder.audioTrack(forHash: added))
        }
    }

    func testDiscoverReadsALowerCasePathHeader() async throws {
        let added = String(repeating: "6", count: 40)
        try await withApp { tester, _ in
            let token = try await self.pairedToken(tester)
            let dir = try self.makeTrackDirectory([added])
            defer { try? FileManager.default.removeItem(at: dir) }
            let headers = HTTPHeaders([("Authorization", token), ("path", dir.path)])
            try await tester.test(.GET, "discover", headers: headers) { res async in
                XCTAssertEqual(res.status, .ok)
            }
            XCTAssertNotNil(trackFinder.audioTrack(forHash: added))
        }
    }

    // MARK: - playuntil

    func testPlayUntilNonFiniteTimeIsBadRequest() async throws {
        try await withApp { tester, player in
            let token = try await self.pairedToken(tester)
            for time in ["inf", "-inf", "nan", "soon"] {
                let res = try await self.send(tester, .GET, "playuntil/\(time)", token: token)
                XCTAssertEqual(res.status, .badRequest, time)
            }
            XCTAssertEqual(player.trackQueue, [])
        }
    }

    // two 13 hour tracks, so only one fits inside the 24 hour horizon
    func testPlayUntilDistantTimeIsCapped() async throws {
        let long = [String(repeating: "e", count: 40), String(repeating: "f", count: 40)]
        try await withApp { tester, player in
            let token = try await self.pairedToken(tester)
            let dir = try self.makeTrackDirectory(long, duration: "13:00:00 (approx)")
            defer { try? FileManager.default.removeItem(at: dir) }
            try await self.discover(tester, dir, token: token)
            let res = try await self.send(tester, .GET, "playuntil/1e300", token: token)
            XCTAssertEqual(res.status, .ok)
            XCTAssertEqual(player.trackQueue.count, 1)

            // what is already queued counts, and is not queued twice
            _ = try await self.send(tester, .GET, "playuntil/1e300", token: token)
            XCTAssertEqual(player.trackQueue.count, 1)
        }
    }

    // MARK: - loopback

    // Real routes, exercised over a real loopback TCP connection so
    // AuthController's isLoopback() check (which reads req.remoteAddress) sees
    // a genuine peer address rather than the nil address in-memory testing uses.
    func testQueueOverLoopback() async throws {
        try await withApp(loopback: true) { tester, _ in
            let res = try await self.send(tester, .GET, "queue")
            XCTAssertEqual(res.status, .ok)
            XCTAssertNoThrow(try res.content.decode(PlayingQueue.self))
        }
    }

    // Each case registers /version with what that build-info file yields.
    func testVersionReportsTheBuildInfoFile() async throws {
        let dir = FileManager.default.temporaryDirectory
          .appendingPathComponent("djukebox-build-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent(DJukeboxBuildInfo.fileName)

        let cases: [(String?, DJukeboxBuildInfo)] = [
            (#"{"build":"42","commit":"abc1234","date":"2026-12-21T10:00:00Z"}"#,
             .init(build: "42", commit: "abc1234", date: "2026-12-21T10:00:00Z")),
            (#"{"commit":"abc1234","date":"2026-12-21T10:00:00Z"}"#,
             .init(commit: "abc1234", date: "2026-12-21T10:00:00Z")),
            ("not json", .init()),
            (nil, .init()),
        ]
        for (contents, expected) in cases {
            try? FileManager.default.removeItem(at: file)
            try contents?.write(to: file, atomically: true, encoding: .utf8)
            let app = try await makeTestApp()
            try versionRoutes(app, build: DJukeboxBuildInfo.load(from: file))

            try await app.testable().test(.GET, "version") { res async throws in
                XCTAssertEqual(res.status, .ok)
                let info = try res.content.decode(VersionInfo.self)
                XCTAssertEqual(info.name, "DJukebox")
                XCTAssertEqual(info.version, DJukeboxVersion.current)
                XCTAssertEqual(info.build, expected.build, contents ?? "no file")
                XCTAssertEqual(info.commit, expected.commit, contents ?? "no file")
                XCTAssertEqual(info.date, expected.date, contents ?? "no file")
            }
            try await app.asyncShutdown()
        }
    }

    func testVersionInfoWithoutBuildFieldsStillDecodes() throws {
        let old = #"{"name":"DJukebox","version":"0.1.0"}"#
        let info = try JSONDecoder().decode(VersionInfo.self, from: Data(old.utf8))
        XCTAssertEqual(info.version, "0.1.0")
        XCTAssertNil(info.date)
    }

    // In-memory testing has no remote address, so the request is not trusted as
    // loopback and carries no token: it only succeeds if /version needs no auth.
    func testVersionEndpoint() async throws {
        let app = try await makeTestApp()
        try configure(app)

        try await app.testable().test(.GET, "version") { res async throws in
            XCTAssertEqual(res.status, .ok)
            let info = try res.content.decode(VersionInfo.self)
            XCTAssertEqual(info.name, "DJukebox")
            XCTAssertEqual(info.version, DJukeboxVersion.current)
        }
        // the control for the above: a protected route refuses the same caller
        try await app.testable().test(.GET, "queue") { res async in
            XCTAssertEqual(res.status, .unauthorized)
        }

        try await app.asyncShutdown()
    }

    func testPairingRoundTrip() async throws {
        try await withApp(loopback: true) { tester, _ in
            let requestId = try await self.requestPairing(tester)

            // approve requires auth; this connects over real loopback, so it's trusted.
            let res = try await self.send(tester, .POST, "pair/approve",
                                          body: PairIdBody(requestId: requestId))
            XCTAssertEqual(res.status, .ok)
            let code = try res.content.decode(PairApproveResponse.self).code
            XCTAssertFalse(code.isEmpty)

            let claim = try await self.claim(tester, requestId, code: code)
            XCTAssertEqual(claim.outcome, "paired")
            XCTAssertNotNil(claim.token)
        }
    }

    // MARK: - /stream

    // A raw TCP client upgrades to a WebSocket and then never says another
    // word, like a phone that left the WiFi: the server must hang up on it.
    func testStreamClosesAPeerThatStopsAnswering() async throws {
        let interval = streamPingInterval
        streamPingInterval = .milliseconds(200)
        defer { streamPingInterval = interval }

        let app = try await makeTestApp()
        do {
            audioPlayer = FakeAudioPlayer()
            try configure(app)
            // not app.startup(), which parses the test runner's arguments
            try await app.asyncBoot()
            try await app.server.start(address: .hostname("127.0.0.1", port: 0))
            let port = try XCTUnwrap(app.http.server.shared.localAddress?.port)

            let peer = try await ClientBootstrap(group: MultiThreadedEventLoopGroup.singleton)
              .connect(host: "127.0.0.1", port: port).get()
            let upgrade = [
                "GET /stream HTTP/1.1", "Host: 127.0.0.1",
                "Connection: Upgrade", "Upgrade: websocket",
                "Sec-WebSocket-Version: 13",
                "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==", "", "",
            ].joined(separator: "\r\n")
            try await peer.writeAndFlush(ByteBuffer(string: upgrade)).get()

            let closed = XCTestExpectation(description: "server closed the silent peer")
            peer.closeFuture.whenComplete { _ in closed.fulfill() }
            let result = await XCTWaiter().fulfillment(of: [closed], timeout: 5)
            XCTAssertEqual(result, .completed)
            try? await peer.close().get()
        } catch {
            await app.server.shutdown()
            try? await app.asyncShutdown()
            throw error
        }
        await app.server.shutdown()
        try await app.asyncShutdown()
    }

    // While a meter frame is unsent (a slow reader), later ones are dropped.
    func testOnlyOneMeterFrameIsEverUnsent() throws {
        let loop = MultiThreadedEventLoopGroup.singleton.any()
        let gate = UnsentFrameGate()
        var writes: [EventLoopPromise<Void>] = []

        XCTAssertTrue(gate.send(on: loop) { writes.append($0) })
        XCTAssertFalse(gate.send(on: loop) { writes.append($0) })
        XCTAssertEqual(writes.count, 1)

        writes[0].succeed(())
        try writes[0].futureResult.wait()
        XCTAssertTrue(gate.send(on: loop) { writes.append($0) })

        // a failed write (socket gone) frees the gate too
        writes[1].fail(ChannelError.ioOnClosedChannel)
        XCTAssertThrowsError(try writes[1].futureResult.wait())
        XCTAssertTrue(gate.send(on: loop) { writes.append($0) })
        writes[2].succeed(())
    }

    // MARK: - startup

    func testMusicDirCheck() throws {
        let tmp = NSTemporaryDirectory() + "mdcheck-\(UUID().uuidString)"
        let fm = FileManager.default
        try fm.createDirectory(atPath: tmp, withIntermediateDirectories: true)
        defer { try? fm.removeItem(atPath: tmp) }

        XCTAssertThrowsError(try checkMusicDirectory(tmp + "/missing"))

        let file = tmp + "/file"
        fm.createFile(atPath: file, contents: Data())
        XCTAssertThrowsError(try checkMusicDirectory(file))

        let empty = tmp + "/empty"
        try fm.createDirectory(atPath: empty, withIntermediateDirectories: true)
        XCTAssertThrowsError(try checkMusicDirectory(empty))

        XCTAssertNoThrow(try checkMusicDirectory(tmp))
    }

    // MARK: - announcement

    // `serve -p` is applied after configure() has run, so the announced port has
    // to come from the bound server. Port 0 makes the system pick one.
    func testAnnouncesThePortFromTheServeOptions() async throws {
        try await assertAnnouncement(boundTo: "0.0.0.0", reachedAt: "127.0.0.1", announces: true)
    }

    // nothing but this Mac could reach the server, so it is not advertised
    func testDoesNotAnnounceWhenBoundToLoopback() async throws {
        try await assertAnnouncement(boundTo: "127.0.0.1", reachedAt: "127.0.0.1", announces: false)
        try await assertAnnouncement(boundTo: "::1", reachedAt: "[::1]", announces: false)
    }

    func testLoopbackOnlyAddresses() throws {
        for (ip, expected) in [("127.0.0.1", true), ("127.1.2.3", true), ("::1", true),
                               ("0.0.0.0", false), ("::", false), ("192.168.1.127", false),
                               ("fe80::1", false)]
        {
            let address = try SocketAddress(ipAddress: ip, port: 8080)
            XCTAssertEqual(isLoopbackOnly(address), expected, ip)
        }
    }

    /// Starts a real server on `hostname`, checks what it announced, and that a
    /// request over loopback needs no token.
    private func assertAnnouncement(boundTo hostname: String,
                                    reachedAt host: String,
                                    announces: Bool) async throws
    {
        let environment = Environment(name: "testing",
                                      arguments: ["Run", "serve", "-H", hostname, "-p", "0"])
        let app = try await makeTestApp(environment)
        let announced = NIOLockedValueBox<[Int]>([])
        do {
            audioPlayer = FakeAudioPlayer()
            try configure(app)
            announceAfterBinding(app) { port in announced.withLockedValue { $0.append(port) } }
            XCTAssertEqual(announced.withLockedValue { $0 }, [], "announced before binding")

            try await app.startup()

            let bound = try XCTUnwrap(app.http.server.shared.localAddress?.port)
            XCTAssertEqual(announced.withLockedValue { $0 }, announces ? [bound] : [], hostname)
            let res = try await app.client.get("http://\(host):\(bound)/queue")
            XCTAssertEqual(res.status, .ok, hostname)
        } catch {
            try? await app.asyncShutdown()
            throw error
        }
        try await app.asyncShutdown()
    }

    // MARK: - auth

    func testRequestWithoutTokenIsRejected() async throws {
        try await withApp { tester, player in
            for path in ["queue", "tracks", "history", "volume", "pair/pending",
                         "play/\(self.trackA)"]
            {
                let res = try await self.send(tester, .GET, path)
                XCTAssertEqual(res.status, .unauthorized, path)
            }
            XCTAssertEqual(player.trackQueue, [])
        }
    }

    func testBogusTokenIsRejected() async throws {
        try await withApp { tester, _ in
            let res = try await self.send(tester, .GET, "queue", token: "bogus")
            XCTAssertEqual(res.status, .unauthorized)
        }
    }

    func testPairedTokenIsAccepted() async throws {
        try await withApp { tester, _ in
            let token = try await self.pairedToken(tester)
            let res = try await self.send(tester, .GET, "queue", token: token)
            XCTAssertEqual(res.status, .ok)
        }
    }

    func testApproveWithoutTokenIsRejected() async throws {
        try await withApp { tester, _ in
            let requestId = try await self.requestPairing(tester)
            let res = try await self.send(tester, .POST, "pair/approve",
                                          body: PairIdBody(requestId: requestId))
            XCTAssertEqual(res.status, .unauthorized)
            let state = await pairingService.status(id: requestId)
            XCTAssertEqual(state, .requested)
        }
    }

    func testStreamPathTokenIsChecked() async throws {
        try await withApp { tester, _ in
            let rejected = try await self.send(tester, .GET, "stream/bogus/\(self.trackA)")
            XCTAssertEqual(rejected.status, .unauthorized)

            // an unknown track gives 404 only once the path token has got past auth
            let token = try await self.pairedToken(tester)
            let accepted = try await self.send(tester, .GET, "stream/\(token)/unknown")
            XCTAssertEqual(accepted.status, .notFound)
        }
    }

    func testPairingRequestAndStatusNeedNoToken() async throws {
        try await withApp { tester, _ in
            let requestId = try await self.requestPairing(tester)
            let res = try await self.send(tester, .GET, "pair/status/\(requestId)")
            XCTAssertEqual(res.status, .ok)
            XCTAssertEqual(try res.content.decode(PairStatusResponse.self).state, "requested")
        }
    }

    // MARK: - queue

    func testPlayAddsToQueueInOrder() async throws {
        try await withQueue { tester, _, token in
            let res = try await self.send(tester, .GET, "queue", token: token)
            XCTAssertEqual(try self.queuedHashes(res), [self.trackA, self.trackB, self.trackC])
        }
    }

    func testPlayUnknownTrackIsNotFound() async throws {
        try await withApp { tester, player in
            let token = try await self.pairedToken(tester)
            let res = try await self.send(tester, .GET, "play/unknown", token: token)
            XCTAssertEqual(res.status, .notFound)
            XCTAssertEqual(player.trackQueue, [])
        }
    }

    func testStopAtIndexRemovesThatTrack() async throws {
        try await withQueue { tester, player, token in
            let stop = try await self.send(tester, .GET, "stop/\(self.trackB)/1", token: token)
            XCTAssertEqual(stop.status, .ok)
            let res = try await self.send(tester, .GET, "queue", token: token)
            XCTAssertEqual(try self.queuedHashes(res), [self.trackA, self.trackC])
            XCTAssertEqual(player.skipCount, 0)
        }
    }

    func testStopAtIndexMinusOneSkips() async throws {
        try await withQueue { tester, player, token in
            player.playingTrack = trackFinder.audioTrack(forHash: self.trackA)
            player.trackQueue = [self.trackB, self.trackC]
            let stop = try await self.send(tester, .GET, "stop/\(self.trackA)/-1", token: token)
            XCTAssertEqual(stop.status, .ok)
            XCTAssertEqual(player.skipCount, 1)
            let res = try await self.send(tester, .GET, "queue", token: token)
            XCTAssertEqual(try self.queuedHashes(res), [self.trackA, self.trackB, self.trackC])
        }
    }

    func testStopNamingATrackThatIsNotPlayingIsNotFound() async throws {
        try await withQueue { tester, player, token in
            player.playingTrack = trackFinder.audioTrack(forHash: self.trackA)
            for path in ["stop/\(self.trackB)/-1", "stop/\(self.trackB)"] {
                let res = try await self.send(tester, .GET, path, token: token)
                XCTAssertEqual(res.status, .notFound, path)
            }
            XCTAssertEqual(player.skipCount, 0)
            XCTAssertEqual(player.playingTrack?.SHA1, self.trackA)
        }
    }

    func testStopAtStaleIndexIsBadRequestAndLeavesQueue() async throws {
        try await withQueue { tester, player, token in
            for index in ["0", "3", "-2"] {
                let res = try await self.send(tester, .GET, "stop/\(self.trackB)/\(index)", token: token)
                XCTAssertEqual(res.status, .badRequest, index)
            }
            XCTAssertEqual(player.trackQueue, [self.trackA, self.trackB, self.trackC])
            XCTAssertEqual(player.skipCount, 0)
        }
    }

    func testStopWithNonNumericIndexIsBadRequest() async throws {
        try await withQueue { tester, player, token in
            let res = try await self.send(tester, .GET, "stop/\(self.trackA)/x", token: token)
            XCTAssertEqual(res.status, .badRequest)
            XCTAssertEqual(player.trackQueue, [self.trackA, self.trackB, self.trackC])
        }
    }

    func testMoveReordersQueue() async throws {
        try await withQueue { tester, _, token in
            let expected = [self.trackB, self.trackC, self.trackA]
            let moved = try await self.send(tester, .GET, "move/\(self.trackA)/0/2", token: token)
            XCTAssertEqual(try self.queuedHashes(moved), expected)
            let res = try await self.send(tester, .GET, "queue", token: token)
            XCTAssertEqual(try self.queuedHashes(res), expected)
        }
    }

    func testOutOfRangeMoveIsBadRequestAndLeavesQueue() async throws {
        try await withQueue { tester, player, token in
            for indexes in ["-1/0", "3/0", "0/-1", "0/3", "1/2"] {
                let res = try await self.send(tester, .GET, "move/\(self.trackA)/\(indexes)", token: token)
                XCTAssertEqual(res.status, .badRequest, indexes)
            }
            XCTAssertEqual(player.trackQueue, [self.trackA, self.trackB, self.trackC])
        }
    }

    func testStopClearsQueue() async throws {
        try await withQueue { tester, _, token in
            let stop = try await self.send(tester, .GET, "stop", token: token)
            XCTAssertEqual(stop.status, .ok)
            let res = try await self.send(tester, .GET, "queue", token: token)
            XCTAssertEqual(try self.queuedHashes(res), [])
        }
    }

    func testShuffleReachesPlayer() async throws {
        try await withQueue { tester, player, token in
            let res = try await self.send(tester, .GET, "shuffle", token: token)
            XCTAssertEqual(res.status, .ok)
            XCTAssertEqual(player.shuffleCount, 1)
        }
    }

    // MARK: - random picks

    private func catalogTrack(_ hash: String, credit: String, artist: String) -> AudioTrack {
        AudioTrack(Credit: credit, Artist: artist, Album: nil, Conductor: nil,
                   Title: hash, Filename: "\(hash).mp3", SHA1: hash, Duration: nil,
                   AudioBitrate: nil, SampleRate: nil, TrackNumber: nil, Genre: nil,
                   Year: nil, OriginalDate: nil)
    }

    /// Replaces the catalog for the rest of the current app; the next
    /// `configure` rebuilds it from the fixtures.
    private func setCatalog(_ tracks: [AudioTrack]) {
        trackFinder.tracks = Dictionary(uniqueKeysWithValues: tracks.map {
            ($0.SHA1, ($0 as AudioTrackType, [URL(fileURLWithPath: "/dev/null")]))
        })
    }

    func testRandomPicksFromEmptyCatalogAreNotFound() async throws {
        try await withApp(loopback: true) { tester, player in
            self.setCatalog([])
            for path in ["rand", "rand/Queen", "newrand", "newrand/Queen"] {
                let res = try await self.send(tester, .GET, path)
                XCTAssertEqual(res.status, .notFound, path)
            }
            XCTAssertEqual(player.trackQueue, [])
        }
    }

    func testRandomPicksForUnknownArtistAreNotFound() async throws {
        try await withApp(loopback: true) { tester, player in
            for path in ["rand/Nobody", "newrand/Nobody"] {
                let res = try await self.send(tester, .GET, path)
                XCTAssertEqual(res.status, .notFound, path)
            }
            XCTAssertEqual(player.trackQueue, [])
        }
    }

    func testRandomPicksMatchArtistThenCredit() async throws {
        try await withApp(loopback: true) { tester, player in
            // unplayed hashes of their own, since the history is shared
            let byArtist = UUID().uuidString
            let byCredit = UUID().uuidString
            self.setCatalog([
                self.catalogTrack(byArtist, credit: "Singer", artist: "Band"),
                self.catalogTrack(byCredit, credit: "Band", artist: "Other"),
            ])
            // the Artist match wins over another track's Credit; "Singer" is only a Credit
            for (path, hash) in [("rand/Band", byArtist), ("newrand/Band", byArtist),
                                 ("rand/Singer", byArtist), ("newrand/Singer", byArtist)]
            {
                player.clearQueue()
                let res = try await self.send(tester, .GET, path)
                XCTAssertEqual(res.status, .ok, path)
                XCTAssertEqual(try res.content.decode(AudioTrack.self).SHA1, hash, path)
                XCTAssertEqual(player.trackQueue, [hash], path)
            }
        }
    }

    // the body is what the client sends; see ServerQueueStateTests
    func testPlayListQueuesInOrderOrNotAtAll() async throws {
        try await withApp(loopback: true) { tester, player in
            let hashes = (0..<20).map { _ in UUID().uuidString }
            self.setCatalog(hashes.map { self.catalogTrack($0, credit: "C", artist: "A") })

            let unknown = try await self.send(tester, .POST, "play",
                                              body: hashes + ["no-such-track"])
            XCTAssertEqual(unknown.status, .unprocessableEntity)
            XCTAssertEqual(player.trackQueue, [])

            let res = try await self.send(tester, .POST, "play", body: hashes)
            XCTAssertEqual(res.status, .ok)
            XCTAssertEqual(player.trackQueue, hashes)
        }
    }

    // the path is what the client sends; see ServerAudioPlayerPathTests
    func testRandomPicksFindArtistWithEscapedName() async throws {
        try await withApp(loopback: true) { tester, _ in
            for (name, escaped) in [("AC/DC", "AC%2FDC"), ("Who? #1", "Who%3F%20%231")] {
                let hash = UUID().uuidString
                self.setCatalog([self.catalogTrack(hash, credit: name, artist: name)])
                for path in ["rand/\(escaped)", "newrand/\(escaped)"] {
                    audioPlayer.clearQueue()
                    let res = try await self.send(tester, .GET, path)
                    XCTAssertEqual(res.status, .ok, path)
                    XCTAssertEqual(try res.content.decode(AudioTrack.self).SHA1, hash, path)
                }
            }
        }
    }

    // MARK: - history

    // The in-RAM history is shared by all tests, so each one uses its own hash.

    func testPostedPlayIsListedStrictlyAfterSince() async throws {
        try await withApp { tester, _ in
            let token = try await self.pairedToken(tester)
            let hash = UUID().uuidString
            let time = 1_700_000_000
            let post = try await self.send(tester, .POST, "history", token: token,
                                           body: HistoryEntry(hash: hash, time: time,
                                                              fullyPlayed: true))
            XCTAssertEqual(post.status, .ok)

            let all = try await self.history(tester, "history", token: token)
            XCTAssertEqual(all.plays[hash], [Double(time)])
            XCTAssertNil(all.skips[hash])

            let before = try await self.history(tester, "history/\(time - 1)", token: token)
            XCTAssertEqual(before.plays[hash], [Double(time)])

            let at = try await self.history(tester, "history/\(time)", token: token)
            XCTAssertNil(at.plays[hash])

            XCTAssertEqual(try jukeboxDatabase.loadHistory().plays[hash], [Double(time)])
        }
    }

    // The only test that gives A, B and C a history.
    func testNewRandomWithEverythingPlayedQueuesTheLeastRecentlyPlayed() async throws {
        try await withApp { tester, player in
            let token = try await self.pairedToken(tester)
            App.history.recordPlay(of: self.trackA, at: 300.0)
            App.history.recordSkip(of: self.trackB, at: 100.0)
            App.history.recordPlay(of: self.trackC, at: 200.0)

            for path in ["newrand", "newrand/Queen", "newrand"] {
                let res = try await self.send(tester, .GET, path, token: token)
                XCTAssertEqual(res.status, .ok)
            }
            XCTAssertEqual(player.trackQueue, [self.trackB, self.trackC, self.trackA])

            let none = try await self.send(tester, .GET, "newrand", token: token)
            XCTAssertEqual(none.status, .notFound)
        }
    }

    func testPostedSkipIsRecordedAsSkip() async throws {
        try await withApp { tester, _ in
            let token = try await self.pairedToken(tester)
            let hash = UUID().uuidString
            let time = 1_700_000_100
            let post = try await self.send(tester, .POST, "history", token: token,
                                           body: HistoryEntry(hash: hash, time: time,
                                                              fullyPlayed: false))
            XCTAssertEqual(post.status, .ok)

            let since = try await self.history(tester, "history/\(time - 1)", token: token)
            XCTAssertEqual(since.skips[hash], [Double(time)])
            XCTAssertNil(since.plays[hash])
            XCTAssertEqual(try jukeboxDatabase.loadHistory().skips[hash], [Double(time)])
        }
    }

    func testRepeatedPostCountsOnce() async throws {
        try await withApp { tester, _ in
            let token = try await self.pairedToken(tester)
            let hash = UUID().uuidString
            let time = 1_700_000_200
            let version = App.history.version
            for fullyPlayed in [true, true, false, false] {
                let post = try await self.send(tester, .POST, "history", token: token,
                                               body: HistoryEntry(hash: hash, time: time,
                                                                  fullyPlayed: fullyPlayed))
                XCTAssertEqual(post.status, .ok)
            }

            let all = try await self.history(tester, "history", token: token)
            XCTAssertEqual(all.plays[hash], [Double(time)])
            XCTAssertEqual(all.skips[hash], [Double(time)])
            XCTAssertEqual(App.history.version, version + 2)
        }
    }

    /// One client listens on /stream while another uploads a play made hours ago.
    /// Real TCP from 127.0.0.1, so neither needs a token.
    func testOldUploadedPlayIsPushedToStream() async throws {
        let app = try await makeTestApp()
        // closed before shutdown, which would otherwise wait for it
        let socket = NIOLockedValueBox<WebSocket?>(nil)
        do {
            audioPlayer = FakeAudioPlayer()
            try configure(app)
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

            let hash = UUID().uuidString
            let time = Int(Date().timeIntervalSince1970) - 2 * 3600
            var pushed: [Double]?
            var posted = false
            for await text in frames {
                let frame = try JSONDecoder().decode(StreamFrame.self, from: Data(text.utf8))
                guard let update = frame.history else { continue }
                if !posted {
                    // the seed frame: the session is now listening
                    posted = true
                    let res = try await app.client.post("http://127.0.0.1:\(port)/history") {
                        try $0.content.encode(HistoryEntry(hash: hash, time: time,
                                                           fullyPlayed: true))
                    }
                    XCTAssertEqual(res.status, .ok)
                } else if let times = update.plays[hash] {
                    pushed = times
                    break
                }
            }
            XCTAssertEqual(pushed, [Double(time)])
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

    func testServerShutdownClosesOpenStreamSockets() async throws {
        let app = try await makeTestApp()
        do {
            audioPlayer = FakeAudioPlayer()
            try configure(app)
            try await app.server.start(address: .hostname("127.0.0.1", port: 0))
            let port = try XCTUnwrap(app.http.server.shared.localAddress?.port)

            let connected = XCTestExpectation(description: "the session is pushing")
            connected.assertForOverFulfill = false
            let closed = XCTestExpectation(description: "server closed the socket")
            try await WebSocket.connect(to: "ws://127.0.0.1:\(port)/stream",
                                        on: app.eventLoopGroup) { ws in
                ws.onText { _, _ in connected.fulfill() }
                ws.onClose.whenComplete { _ in closed.fulfill() }
            }
            let seeded = await XCTWaiter().fulfillment(of: [connected], timeout: 5)
            XCTAssertEqual(seeded, .completed)

            let start = ContinuousClock.now
            await app.server.shutdown()
            XCTAssertLessThan(ContinuousClock.now - start, .seconds(5))
            let result = await XCTWaiter().fulfillment(of: [closed], timeout: 5)
            XCTAssertEqual(result, .completed)
        } catch {
            await app.server.shutdown()
            try? await app.asyncShutdown()
            throw error
        }
        try await app.asyncShutdown()
    }

    func testHistorySinceNonNumberIsNotFound() async throws {
        try await withApp { tester, _ in
            let token = try await self.pairedToken(tester)
            let res = try await self.send(tester, .GET, "history/abc", token: token)
            XCTAssertEqual(res.status, .notFound)
        }
    }

    // MARK: - pairing

    func testPendingListsNewRequest() async throws {
        try await withApp { tester, _ in
            let token = try await self.pairedToken(tester)
            let requestId = try await self.requestPairing(tester, name: "Kitchen iPad")
            let res = try await self.send(tester, .GET, "pair/pending", token: token)
            XCTAssertEqual(res.status, .ok)
            let pending = try res.content.decode([PairingService.PendingInfo].self)
            XCTAssertEqual(pending.first { $0.requestId == requestId }?.name, "Kitchen iPad")
        }
    }

    func testPairedDeviceCanApproveAnother() async throws {
        try await withApp { tester, _ in
            let trusted = try await self.pairedToken(tester)
            let requestId = try await self.requestPairing(tester)
            let res = try await self.send(tester, .POST, "pair/approve", token: trusted,
                                          body: PairIdBody(requestId: requestId))
            XCTAssertEqual(res.status, .ok)
            let code = try res.content.decode(PairApproveResponse.self).code

            let response = try await self.claim(tester, requestId, code: code)
            let token = try XCTUnwrap(response.token)
            XCTAssertNotEqual(token, trusted)
            let queue = try await self.send(tester, .GET, "queue", token: token)
            XCTAssertEqual(queue.status, .ok)
        }
    }

    func testDeniedRequestCannotBeClaimed() async throws {
        try await withApp { tester, _ in
            let token = try await self.pairedToken(tester)
            let requestId = try await self.requestPairing(tester)
            let deny = try await self.send(tester, .POST, "pair/deny", token: token,
                                           body: PairIdBody(requestId: requestId))
            XCTAssertEqual(deny.status, .ok)
            let claim = try await self.claim(tester, requestId, code: "000000")
            XCTAssertEqual(claim.outcome, "denied")
            XCTAssertNil(claim.token)
        }
    }

    func testClaimBeforeApprovalIsNotApproved() async throws {
        try await withApp { tester, _ in
            let requestId = try await self.requestPairing(tester)
            let claim = try await self.claim(tester, requestId, code: "000000")
            XCTAssertEqual(claim.outcome, "notApproved")
            XCTAssertNil(claim.token)
        }
    }

    func testFiveWrongCodesBurnRequest() async throws {
        try await withApp { tester, _ in
            let requestId = try await self.requestPairing(tester)
            let approved = await pairingService.approve(id: requestId)
            let code = try XCTUnwrap(approved)
            let wrong = code == "000000" ? "000001" : "000000"

            for attempt in 1...5 {
                let claim = try await self.claim(tester, requestId, code: wrong)
                XCTAssertEqual(claim.outcome, "wrongCode", "attempt \(attempt)")
                XCTAssertNil(claim.token)
            }
            let claim = try await self.claim(tester, requestId, code: code)
            XCTAssertEqual(claim.outcome, "unknown")
            XCTAssertNil(claim.token)
        }
    }

    func testPairedTokenSurvivesReload() async throws {
        try await withApp { tester, _ in
            let token = try await self.pairedToken(tester)
            let reloaded = PairingService(database: jukeboxDatabase,
                                          tokenHashes: try jukeboxDatabase.loadPairedTokenHashes())
            XCTAssertTrue(reloaded.accepts(token: token))
            XCTAssertFalse(reloaded.accepts(token: "bogus"))
        }
    }

    /// multipart-kit before 4.7.2 crashed the whole server on this body, and
    /// /pair/request needs no token.
    func testMultipartNonASCIIHeaderNameIsAnErrorAndServerStaysUp() async throws {
        try await withApp(loopback: true) { tester, _ in
            let boundary = "djukebox-boundary"
            let body = "--\(boundary)\r\n"
                + "Content-Disposition: form-data; name=\"name\"\r\n"
                + "X-\u{00D1}ame: 1\r\n"
                + "\r\n"
                + "Intruder\r\n"
                + "--\(boundary)--\r\n"
            var headers = HTTPHeaders()
            headers.add(name: "Content-Type", value: "multipart/form-data; boundary=\(boundary)")
            var status: HTTPStatus?
            try await tester.test(.POST, "pair/request", headers: headers, beforeRequest: { req in
                req.body = ByteBuffer(string: body)
            }, afterResponse: { res async throws in
                status = res.status
            })
            let code = try XCTUnwrap(status).code
            XCTAssertTrue((400..<600).contains(code), "expected an error status, got \(code)")

            // still serving
            _ = try await requestPairing(tester)
        }
    }

    // MARK: - other web pages and devices

    func testForeignOriginOrHostIsRefused() async throws {
        // loopback, so only the new check stands between these and the route
        try await withApp(loopback: true) { tester, _ in
            func status(_ headers: [(String, String)]) async throws -> HTTPStatus {
                var result: HTTPStatus?
                try await tester.test(.GET, "stop", headers: HTTPHeaders(headers),
                                      afterResponse: { res async in result = res.status })
                return try XCTUnwrap(result)
            }
            let plain = try await status([])
            XCTAssertEqual(plain, .ok)
            for headers in [[("Origin", "http://evil.example")],
                            [("Origin", "null")],
                            [("Sec-Fetch-Site", "cross-site")],
                            [("Sec-Fetch-Site", "same-site")]] {
                let refused = try await status(headers)
                XCTAssertEqual(refused, .forbidden, "\(headers)")
            }
        }
    }

    func testForeignRequestRules() {
        let check = ForeignRequestMiddleware(
          environment: ["DJUKEBOX_ALLOWED_HOSTS": "mac.tail.ts.net, other.example"],
          machineName: "Studio.example.org")
        for host in ["127.0.0.1:8080", "192.168.1.5", "[::1]:8080", "localhost:8080",
                     "studio:8080", "Studio.local.:8080", "studio.example.org",
                     "mac.tail.ts.net:8080", "other.example"] {
            XCTAssertNil(check.refusal(of: ["Host": host]), host)
            XCTAssertNil(check.refusal(of: ["Host": host, "Origin": "http://\(host)"]), host)
        }
        for host in ["evil.example", "evil.example:8080", "127.0.0.1.evil.example",
                     "0.0.0.0:8080", "[::]:8080", ""] {
            XCTAssertNotNil(check.refusal(of: ["Host": host]), host)
        }
        XCTAssertNotNil(check.refusal(of: ["Host": "127.0.0.1:8080", "Origin": "http://127.0.0.1:3000"]))
        XCTAssertNil(check.refusal(of: ["Host": "localhost", "Sec-Fetch-Site": "none"]))
    }

    func testRequestsFromOneAddressDoNotRemoveAnothers() async throws {
        try await withApp { _, _ in
            let service = PairingService(database: jukeboxDatabase, tokenHashes: [])
            let other = await service.createRequest(name: "mine", from: "192.168.1.2")
            let mine = try XCTUnwrap(other)
            var accepted = 0
            for _ in 0..<20 {
                if await service.createRequest(name: "flood", from: "192.168.1.3") != nil {
                    accepted += 1
                }
            }
            XCTAssertEqual(accepted, PairingService.maxPendingPerAddress)

            // fill the table from further addresses; then new ones are refused
            for i in 0..<20 {
                _ = await service.createRequest(name: "flood", from: "10.0.0.\(i)")
            }
            let late = await service.createRequest(name: "late", from: "192.168.1.4")
            XCTAssertNil(late)
            let pending = await service.pending()
            XCTAssertEqual(pending.count, PairingService.maxPendingRequests)
            let state = await service.status(id: mine)
            XCTAssertEqual(state, .requested)
        }
    }

    func testTooManyPairingRequestsAreRefused() async throws {
        try await withApp(loopback: true) { tester, _ in
            for _ in 0..<PairingService.maxPendingPerAddress {
                _ = try await requestPairing(tester)
            }
            let res = try await send(tester, .POST, "pair/request",
                                     body: PairRequestBody(name: "one more"))
            XCTAssertEqual(res.status, .tooManyRequests)
        }
    }

    // MARK: - volume

    func testMasterVolumeRoundTripAndClamp() async throws {
        try await withApp { tester, _ in
            let token = try await self.pairedToken(tester)
            for (requested, stored) in [(-6.0, -6.0), (-50.0, -30.0), (5.0, 0.0)] {
                let post = try await self.send(tester, .POST, "volume/master", token: token,
                                               body: MasterVolume(decibels: requested))
                XCTAssertEqual(post.status, .ok)
                let saved = try await self.decibels(tester, "volume/master", token: token)
                XCTAssertEqual(saved, stored, "requested \(requested)")
            }
        }
    }

    func testTrackVolumeSetListAndClear() async throws {
        try await withApp { tester, _ in
            let token = try await self.pairedToken(tester)
            let adjustment = VolumeAdjustment(scope: "track", sha1: self.trackA,
                                              artist: nil, album: nil, decibels: 6)
            let post = try await self.send(tester, .POST, "volume", token: token,
                                           body: adjustment)
            XCTAssertEqual(post.status, .ok)

            let path = "volume/for/\(self.trackA)"
            let saved = try await self.decibels(tester, path, token: token)
            XCTAssertEqual(saved, 6)

            let list = try await self.send(tester, .GET, "volume", token: token)
            XCTAssertEqual(list.status, .ok)
            let listed = try list.content.decode([VolumeAdjustment].self)
            XCTAssertEqual(listed.first { $0.sha1 == self.trackA }?.decibels, 6)

            let clear = try await self.send(tester, .POST, "volume/clear", token: token,
                                            body: adjustment)
            XCTAssertEqual(clear.status, .ok)
            let cleared = try await self.decibels(tester, path, token: token)
            XCTAssertEqual(cleared, 0)
        }
    }

    func testNonFiniteLiveVolumeIsBadRequest() async throws {
        try await withApp { tester, player in
            let token = try await self.pairedToken(tester)
            for level in ["nan", "inf", "-inf", "loud"] {
                let res = try await self.send(tester, .GET, "volume/live/\(level)", token: token)
                XCTAssertEqual(res.status, .badRequest, level)
            }
            XCTAssertEqual(player.liveGains, [])

            let res = try await self.send(tester, .GET, "volume/live/6.5", token: token)
            XCTAssertEqual(res.status, .ok)
            XCTAssertEqual(player.liveGains, [6.5])
        }
    }

    func testBadVolumeScopeIsBadRequest() async throws {
        try await withApp { tester, _ in
            let token = try await self.pairedToken(tester)
            let bad = [
                VolumeAdjustment(scope: "song", sha1: self.trackA,
                                 artist: nil, album: nil, decibels: 3),
                VolumeAdjustment(scope: "album", sha1: nil,
                                 artist: "Queen", album: nil, decibels: 3),
                VolumeAdjustment(scope: "track", sha1: nil,
                                 artist: nil, album: nil, decibels: 3),
                VolumeAdjustment(scope: "artist", sha1: nil,
                                 artist: "", album: nil, decibels: 3)
            ]
            for adjustment in bad {
                for path in ["volume", "volume/clear"] {
                    let res = try await self.send(tester, .POST, path, token: token,
                                                  body: adjustment)
                    XCTAssertEqual(res.status, .badRequest, "\(path) \(adjustment)")
                }
            }
        }
    }

    func testVolumeReadFailureIsServerError() async throws {
        try await withApp { tester, _ in
            let token = try await self.pairedToken(tester)
            for (path, table) in [("volume", "volume_adjustment"), ("volume/master", "meta")] {
                // make the read fail by hiding its table from the server
                try self.runSQL("ALTER TABLE \(table) RENAME TO hidden;")
                defer { XCTAssertNoThrow(try self.runSQL("ALTER TABLE hidden RENAME TO \(table);")) }
                let res = try await self.send(tester, .GET, path, token: token)
                XCTAssertEqual(res.status, .internalServerError, path)
                // playback carries on with what can still be read
                XCTAssertEqual(volumeAdjustments.gainDecibels(forHash: self.trackC), 0)
            }
        }
    }

    /// Runs SQL against the server's database over a second connection.
    private func runSQL(_ sql: String) throws {
        var db: OpaquePointer?
        defer { sqlite3_close(db) }
        XCTAssertEqual(sqlite3_open(databasePath, &db), SQLITE_OK)
        sqlite3_busy_timeout(db, 5000)
        let status = sqlite3_exec(db, sql, nil, nil, nil)
        struct SQLFailure: Error { let message: String }
        guard status == SQLITE_OK else {
            throw SQLFailure(message: String(cString: sqlite3_errmsg(db)))
        }
    }

    // MARK: - live activity tokens

    func testLiveActivityTokenRoutesRequireAuthAndUpsert() async throws {
        try await withApp { tester, _ in
            let body = LiveActivityTokenBody(activityId: "act-1", token: "aabb")
            let denied = try await self.send(tester, .POST, "liveactivity/token", body: body)
            XCTAssertEqual(denied.status, .unauthorized)
            let deniedDelete = try await self.send(tester, .DELETE, "liveactivity/token/act-1")
            XCTAssertEqual(deniedDelete.status, .unauthorized)

            let token = try await self.pairedToken(tester)
            let first = try await self.send(tester, .POST, "liveactivity/token", token: token, body: body)
            XCTAssertEqual(first.status, .ok)
            let again = LiveActivityTokenBody(activityId: "act-1", token: "ccdd")
            let second = try await self.send(tester, .POST, "liveactivity/token", token: token, body: again)
            XCTAssertEqual(second.status, .ok)
            let rows = try jukeboxDatabase.liveActivityTokens().filter { $0.activityId == "act-1" }
            XCTAssertEqual(rows.map(\.token), ["ccdd"])

            let gone = try await self.send(tester, .DELETE, "liveactivity/token/act-1", token: token)
            XCTAssertEqual(gone.status, .ok)
            XCTAssertTrue(try jukeboxDatabase.liveActivityTokens().filter { $0.activityId == "act-1" }.isEmpty)
        }
    }

    // MARK: - tokens in the log

    func testStreamingLogsNoToken() async throws {
        let log = LogCapture()
        try await withApp(log: log) { tester, _ in
            let token = try await self.pairedToken(tester)
            let header = try await self.send(tester, .GET, "audio/\(self.trackA)", token: token)
            XCTAssertEqual(header.status, .ok)
            // the old form still works, including when it ends in an error
            let old = try await self.send(tester, .GET, "stream/\(token)/\(self.trackA)")
            XCTAssertEqual(old.status, .ok)
            _ = try await self.send(tester, .GET, "stream/\(token)/unknown")
            _ = try await self.send(tester, .GET, "stream/\(token)")
            _ = try await self.send(tester, .GET, "STREAM//\(token)/a/b")

            XCTAssertTrue(log.text.contains("/stream/redacted/\(self.trackA)"), log.text)
            XCTAssertFalse(log.text.contains(token), log.text)
        }
    }

    func testRedactedPath() {
        XCTAssertEqual(redactedPath("/stream/secret/abc"), "/stream/redacted/abc")
        XCTAssertEqual(redactedPath("/stream"), "/stream")
        XCTAssertEqual(redactedPath("/audio/abc"), "/audio/abc")
    }

    // MARK: - paired devices

    private func devices(_ tester: any XCTApplicationTester,
                         token: String) async throws -> [PairingService.DeviceInfo]
    {
        let res = try await send(tester, .GET, "pair/devices", token: token)
        XCTAssertEqual(res.status, .ok)
        return try res.content.decode([PairingService.DeviceInfo].self)
    }

    func testRevokedDeviceIsRejectedAtOnce() async throws {
        try await withApp { tester, _ in
            let keeper = try await self.pairedToken(tester)
            let removed = try await self.pairedToken(tester)
            let before = try await self.send(tester, .GET, "queue", token: removed)
            XCTAssertEqual(before.status, .ok)
            let push = try await self.send(tester, .POST, "liveactivity/token", token: removed,
                                           body: LiveActivityTokenBody(activityId: "gone", token: "ab"))
            XCTAssertEqual(push.status, .ok)

            let mine = try await self.devices(tester, token: removed)
            let id = try XCTUnwrap(mine.first(where: \.isCurrent)).id
            let res = try await self.send(tester, .DELETE, "pair/devices/\(id)", token: keeper)
            XCTAssertEqual(res.status, .ok)

            for path in ["queue", "audio/\(self.trackA)", "stream/\(removed)/\(self.trackA)"] {
                let after = try await self.send(tester, .GET, path, token: removed)
                XCTAssertEqual(after.status, .unauthorized, path)
            }
            let other = try await self.send(tester, .GET, "queue", token: keeper)
            XCTAssertEqual(other.status, .ok)
            let left = try await self.devices(tester, token: keeper)
            XCTAssertFalse(left.contains { $0.id == id })
            XCTAssertFalse(try jukeboxDatabase.liveActivityTokens().contains { $0.activityId == "gone" })

            let again = try await self.send(tester, .DELETE, "pair/devices/\(id)", token: keeper)
            XCTAssertEqual(again.status, .notFound)
        }
    }

    func testDevicesNeedAToken() async throws {
        try await withApp { tester, _ in
            let list = try await self.send(tester, .GET, "pair/devices")
            XCTAssertEqual(list.status, .unauthorized)
            let delete = try await self.send(tester, .DELETE, "pair/devices/1")
            XCTAssertEqual(delete.status, .unauthorized)
        }
    }

    func testRequestUpdatesLastSeen() async throws {
        try await withApp { tester, _ in
            let token = try await self.pairedToken(tester)
            try await Task.sleep(for: .milliseconds(20))
            _ = try await self.send(tester, .GET, "queue", token: token)

            let listed = try await self.devices(tester, token: token)
            let device = try XCTUnwrap(listed.first(where: \.isCurrent))
            XCTAssertGreaterThan(device.lastSeen, device.createdAt)
            let stored = try XCTUnwrap(try jukeboxDatabase.pairedClients().first { $0.id == device.id })
            XCTAssertGreaterThan(stored.lastSeen, stored.createdAt)
        }
    }
}

// Collects everything the app's logger (and so each request's logger) writes.
private final class LogCapture: @unchecked Sendable {
    private let lock = NSLock()
    private var lines: [String] = []

    func append(_ line: String) {
        lock.lock(); defer { lock.unlock() }
        lines.append(line)
    }

    var text: String {
        lock.lock(); defer { lock.unlock() }
        return lines.joined(separator: "\n")
    }

    var logger: Logger {
        Logger(label: "test") { _ in Handler(capture: self) }
    }

    private struct Handler: Logging.LogHandler {
        let capture: LogCapture
        var metadata: Logger.Metadata = [:]
        var logLevel: Logger.Level = .trace

        subscript(metadataKey key: String) -> Logger.Metadata.Value? {
            get { metadata[key] }
            set { metadata[key] = newValue }
        }

        func log(event: LogEvent) {
            let all = metadata.merging(event.metadata ?? [:]) { _, new in new }
            capture.append("\(event.message) \(all)")
        }
    }
}

