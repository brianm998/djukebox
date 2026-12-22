@testable import App
import XCTest
import DJukeboxCommon
import DJukeboxLiveActivityShared
import APNSCore
import Vapor
import VaporAPNS

private struct StubTrack: AudioTrackType {
    let Credit = "Credit"
    let Title: String
    let SHA1: String
    let timeInterval: Double?
}

private final class FakeSender: LiveActivityPushSending, @unchecked Sendable {
    private let lock = NSLock()
    private var _sent: [(push: LiveActivityPush, token: String)] = []
    var invalidTokens: Set<String> = []
    /// How many of the next sends to a token fail.
    var failures: [String: Int] = [:]

    var sent: [(push: LiveActivityPush, token: String)] {
        lock.withLock { _sent }
    }

    func send(_ push: LiveActivityPush, to token: String) async -> LiveActivityPushOutcome {
        lock.withLock { () -> LiveActivityPushOutcome in
            _sent.append((push, token))
            if let left = failures[token], left > 0 {
                failures[token] = left - 1
                return .failed("network down")
            }
            return invalidTokens.contains(token) ? .tokenInvalid : .sent
        }
    }
}

private final class FakeClock: @unchecked Sendable {
    private let lock = NSLock()
    private var time = ContinuousClock.now
    var now: ContinuousClock.Instant { lock.withLock { time } }
    func advance(_ by: Duration) { lock.withLock { time = time.advanced(by: by) } }
}

final class LiveActivityPushTests: XCTestCase {

    private func makeDatabase() throws -> JukeboxDatabase {
        let path = NSTemporaryDirectory() + "djukebox-la-\(UUID().uuidString).sqlite"
        return try JukeboxDatabase(path: path)
    }

    func testContentStateRoundTripsThroughPlainDecoder() throws {
        let player = FakeAudioPlayer()
        player.playingTrack = StubTrack(Title: "Now", SHA1: "a", timeInterval: 200)
        player.playingTrackPosition = 30
        player.playingTrackDuration = 200
        player.trackQueue = ["b"]
        let now = Date(timeIntervalSinceReferenceDate: 700_000_000)
        let state = liveActivityContentState(
            player: player,
            lookup: { _ in StubTrack(Title: "Next", SHA1: "b", timeInterval: 120) },
            now: now)

        XCTAssertTrue(state.hasTrack)
        XCTAssertTrue(state.isPlaying)
        XCTAssertEqual(state.mode, .server)
        XCTAssertEqual(state.server, .available)
        XCTAssertEqual(state.next?.title, "Next")
        XCTAssertEqual(state.trackEnd, now.addingTimeInterval(170))

        let data = try makeLiveActivityEncoder().encode(state)
        let decoded = try JSONDecoder().decode(DJukeboxActivityContentState.self, from: data)
        XCTAssertEqual(decoded, state)

        // dates are seconds since 2001, ActivityKit's default
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let end = try XCTUnwrap(json["trackEnd"] as? Double)
        XCTAssertEqual(end, state.trackEnd?.timeIntervalSinceReferenceDate)
    }

    func testEmptyQueueIsNoTrack() {
        let state = liveActivityContentState(player: FakeAudioPlayer(), lookup: { _ in nil })
        XCTAssertFalse(state.hasTrack)
        XCTAssertFalse(state.isPlaying)
        XCTAssertNil(state.staleDate)
    }

    func testStaleDateIsTrackEndPlusFiveWithoutNext() {
        let player = FakeAudioPlayer()
        player.playingTrack = StubTrack(Title: "Now", SHA1: "a", timeInterval: 100)
        player.playingTrackPosition = 0
        player.playingTrackDuration = 100
        let now = Date(timeIntervalSinceReferenceDate: 1000)
        let state = liveActivityContentState(player: player, lookup: { _ in nil }, now: now)
        XCTAssertEqual(state.staleDate, now.addingTimeInterval(105))
    }

    func testOnePushPerChangeWithPriorityAndDeadTokenRemoval() async throws {
        let database = try makeDatabase()
        for (id, token) in [("act-1", "t1"), ("act-2", "t2")] {
            try database.upsertLiveActivityToken(deviceId: "d", activityId: id, token: token, at: 1)
        }
        let player = FakeAudioPlayer()
        player.playingTrack = StubTrack(Title: "A", SHA1: "a", timeInterval: 100)
        player.trackQueue = ["b"]
        let sender = FakeSender()
        sender.invalidTokens = ["t2"]
        let pusher = LiveActivityPusher(
            sender: sender, database: database,
            signature: { PlaybackSignature(player: player) },
            content: { liveActivityContentState(player: player, lookup: { _ in nil }) })

        await pusher.tick()                       // baseline
        await pusher.tick()                       // unchanged
        XCTAssertEqual(sender.sent.count, 0)

        player.trackQueue = ["b", "c"]            // queue-only change
        await pusher.tick()
        await pusher.tick()
        XCTAssertEqual(sender.sent.count, 2)      // both tokens, once
        XCTAssertEqual(Set(sender.sent.map(\.token)), ["t1", "t2"])
        XCTAssertEqual(sender.sent.map(\.push.priority), [5, 5])
        // t2 answered 410: removed
        XCTAssertEqual(try database.liveActivityTokens().map(\.token), ["t1"])

        player.isPaused = true                    // pause change
        await pusher.tick()
        XCTAssertEqual(sender.sent.count, 3)
        XCTAssertEqual(sender.sent.last?.push.priority, 10)

        player.playingTrack = StubTrack(Title: "B", SHA1: "b", timeInterval: 100)  // track change
        await pusher.tick()
        XCTAssertEqual(sender.sent.count, 4)
        XCTAssertEqual(sender.sent.last?.push.priority, 10)

        player.playingTrack = nil                 // stopped: hasTrack false, still pushed
        await pusher.tick()
        XCTAssertEqual(sender.sent.count, 5)
        XCTAssertFalse(try XCTUnwrap(sender.sent.last).push.state.hasTrack)
    }

    private func makeRetryFixture() throws
        -> (JukeboxDatabase, FakeAudioPlayer, FakeSender, FakeClock, LiveActivityPusher)
    {
        let database = try makeDatabase()
        for (id, token) in [("act-1", "t1"), ("act-2", "t2")] {
            try database.upsertLiveActivityToken(deviceId: "d", activityId: id, token: token, at: 1)
        }
        let player = FakeAudioPlayer()
        player.playingTrack = StubTrack(Title: "A", SHA1: "a", timeInterval: 100)
        let sender = FakeSender()
        let clock = FakeClock()
        let pusher = LiveActivityPusher(
            sender: sender, database: database,
            signature: { PlaybackSignature(player: player) },
            content: { liveActivityContentState(player: player, lookup: { _ in nil }) },
            clock: { clock.now })
        return (database, player, sender, clock, pusher)
    }

    func testFailedPushIsDeliveredOnALaterTick() async throws {
        let (database, player, sender, clock, pusher) = try makeRetryFixture()
        await pusher.tick()                       // baseline
        sender.failures = ["t1": 1]
        player.isPaused = true
        await pusher.tick()
        XCTAssertEqual(sender.sent.count, 2)
        await pusher.tick()                       // not due yet
        XCTAssertEqual(sender.sent.count, 2)

        // the token rotates while the retry is waiting
        try database.upsertLiveActivityToken(deviceId: "d", activityId: "act-1", token: "t3", at: 2)
        clock.advance(.seconds(1))
        await pusher.tick()
        XCTAssertEqual(sender.sent.map(\.token).suffix(1), ["t3"])
        XCTAssertEqual(sender.sent.count, 3)      // only the failed one
        XCTAssertEqual(sender.sent.last?.push.priority, 10)
        XCTAssertEqual(sender.sent.last?.push.state.isPlaying, false)

        clock.advance(.seconds(100))
        await pusher.tick()                       // delivered: nothing left
        XCTAssertEqual(sender.sent.count, 3)
    }

    func testRetriesAreLimitedAndAChangeStartsOver() async throws {
        let (_, player, sender, clock, pusher) = try makeRetryFixture()
        await pusher.tick()
        sender.failures = ["t1": 1000]
        player.isPaused = true
        await pusher.tick()
        for _ in 0..<20 {
            clock.advance(.seconds(60))
            await pusher.tick()
        }
        let limit = 1 + LiveActivityPusher.retryDelays.count
        XCTAssertEqual(sender.sent.filter { $0.token == "t1" }.count, limit)

        player.trackQueue = ["b"]
        await pusher.tick()
        clock.advance(.seconds(1))
        await pusher.tick()
        XCTAssertEqual(sender.sent.filter { $0.token == "t1" }.count, limit + 2)
    }

    func testUnknownAPNsEnvironmentMeansSandbox() {
        let base = ["DJUKEBOX_APNS_KEY_FILE": "/k.p8",
                    "DJUKEBOX_APNS_KEY_ID": "K",
                    "DJUKEBOX_APNS_TEAM_ID": "T"]
        for (name, expected) in [("prod", APNSSettings.Environment.sandbox),
                                 ("Production", .production)] {
            let env = base.merging(["DJUKEBOX_APNS_ENV": name]) { _, new in new }
            XCTAssertEqual(APNSSettings(environment: env)?.environment, expected)
        }
    }

    func testTokenStoreUpsertAndDelete() throws {
        let database = try makeDatabase()
        try database.upsertLiveActivityToken(deviceId: "d", activityId: "x", token: "t1", at: 1)
        try database.upsertLiveActivityToken(deviceId: "d", activityId: "x", token: "t2", at: 2)
        XCTAssertEqual(try database.liveActivityTokens().map(\.token), ["t2"])
        try database.deleteLiveActivityTokens(token: "t2")
        XCTAssertTrue(try database.liveActivityTokens().isEmpty)
        try database.upsertLiveActivityToken(deviceId: "d", activityId: "y", token: "t3", at: 3)
        try database.deleteLiveActivityToken(activityId: "y")
        XCTAssertTrue(try database.liveActivityTokens().isEmpty)
    }

    func testApnsPriorityValues() {
        XCTAssertEqual(apnsPriority(10), .immediately)
        XCTAssertEqual(apnsPriority(5), .consideringDevicePower)
    }

    func testInstallRegistersTheAPNsClient() async throws {
        let keyFile = NSTemporaryDirectory() + "djukebox-apns-\(UUID().uuidString).p8"
        try P256.Signing.PrivateKey().pemRepresentation
            .write(toFile: keyFile, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(atPath: keyFile) }
        let settings = try XCTUnwrap(APNSSettings(environment: [
            "DJUKEBOX_APNS_KEY_FILE": keyFile,
            "DJUKEBOX_APNS_KEY_ID": "K",
            "DJUKEBOX_APNS_TEAM_ID": "T"]))
        let app = try await Application.make(.testing)
        do {
            let sender = try APNSLiveActivitySender.install(on: app, settings: settings)
            await sender.registration.value
            _ = await app.apns.client   // traps if nothing is registered
        } catch {
            try? await app.asyncShutdown()
            throw error
        }
        try await app.asyncShutdown()
    }

    func testSettingsNeedKeyIdAndTeam() {
        XCTAssertNil(APNSSettings(environment: [:]))
        XCTAssertNil(APNSSettings(environment: ["DJUKEBOX_APNS_KEY_FILE": "/k.p8",
                                                "DJUKEBOX_APNS_KEY_ID": "K"]))
        let s = APNSSettings(environment: ["DJUKEBOX_APNS_KEY_FILE": "/k.p8",
                                           "DJUKEBOX_APNS_KEY_ID": "K",
                                           "DJUKEBOX_APNS_TEAM_ID": "T"])
        XCTAssertEqual(s?.environment, .sandbox)
        XCTAssertEqual(s?.topic, "com.brianm998.djukebox.mac.push-type.liveactivity")
    }
}
