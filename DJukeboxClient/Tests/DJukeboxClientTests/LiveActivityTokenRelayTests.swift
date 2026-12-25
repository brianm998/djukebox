import Foundation
import Testing
@testable import DJukeboxClient

private final class FakeTokenServer: LiveActivityTokenServing, @unchecked Sendable {
    private let lock = NSLock()
    private var _calls: [String] = []
    private var _failures = 0
    private var _deleteFailures = 0
    private var _duringDelete: (@Sendable () async -> Void)?
    var calls: [String] { lock.withLock { _calls } }
    /// How many of the next registrations fail.
    var failures: Int {
        get { lock.withLock { _failures } }
        set { lock.withLock { _failures = newValue } }
    }
    /// How many of the next removals fail.
    var deleteFailures: Int {
        get { lock.withLock { _deleteFailures } }
        set { lock.withLock { _deleteFailures = newValue } }
    }
    /// Runs once, while the next removal is in flight.
    var duringDelete: (@Sendable () async -> Void)? {
        get { lock.withLock { _duringDelete } }
        set { lock.withLock { _duringDelete = newValue } }
    }
    func registerLiveActivityToken(activityId: String, token: String) async throws {
        let fail = lock.withLock { () -> Bool in
            _calls.append("POST \(activityId) \(token)")
            guard _failures > 0 else { return false }
            _failures -= 1
            return true
        }
        if fail { throw URLError(.notConnectedToInternet) }
    }
    func deleteLiveActivityToken(activityId: String) async throws {
        let (fail, hook) = lock.withLock { () -> (Bool, (@Sendable () async -> Void)?) in
            _calls.append("DELETE \(activityId)")
            let hook = _duringDelete
            _duringDelete = nil
            guard _deleteFailures > 0 else { return (false, hook) }
            _deleteFailures -= 1
            return (true, hook)
        }
        await hook?()
        if fail { throw URLError(.notConnectedToInternet) }
    }
}

private final class Delays: @unchecked Sendable {
    private let lock = NSLock()
    private var _all: [Duration] = []
    var all: [Duration] { lock.withLock { _all } }
    func record(_ d: Duration) { lock.withLock { _all.append(d) } }
}

@MainActor
struct LiveActivityTokenRelayTests {
    @Test func failedRegistrationIsRetriedWithBackoff() async {
        let server = FakeTokenServer()
        server.failures = 8
        let delays = Delays()
        let relay = LiveActivityTokenRelay(sleep: { delays.record($0) })
        await relay.serverChanged(server)
        await relay.tokenUpdated(activityId: "a", token: "ab12")
        await relay.waitForRetries()
        #expect(server.calls == Array(repeating: "POST a ab12", count: 9))
        #expect(delays.all == [1, 2, 4, 8, 16, 32, 60, 60].map { .seconds($0) })
    }

    @Test func endingTheActivityStopsTheRetry() async {
        let server = FakeTokenServer()
        server.failures = 1000
        // never elapses; only cancellation ends it
        let relay = LiveActivityTokenRelay(sleep: { _ in try await Task.sleep(for: .seconds(3600)) })
        await relay.serverChanged(server)
        await relay.tokenUpdated(activityId: "a", token: "ab12")
        await relay.activityEnded(activityId: "a")
        await relay.waitForRetries()
        #expect(server.calls == ["POST a ab12", "DELETE a"])
    }

    @Test func tokenIsSentToTheConnectedServer() async {
        let server = FakeTokenServer()
        let relay = LiveActivityTokenRelay()
        await relay.serverChanged(server)
        await relay.tokenUpdated(activityId: "a", token: "ab12")
        #expect(server.calls == ["POST a ab12"])
    }

    @Test func tokenIsSentAgainWhenAServerConnects() async {
        let relay = LiveActivityTokenRelay()
        await relay.tokenUpdated(activityId: "a", token: "ab12")   // no server yet
        let server = FakeTokenServer()
        await relay.serverChanged(server)
        #expect(server.calls == ["POST a ab12"])
    }

    @Test func switchingToLocalDeletesTheToken() async {
        let server = FakeTokenServer()
        let relay = LiveActivityTokenRelay()
        await relay.serverChanged(server)
        await relay.tokenUpdated(activityId: "a", token: "ab12")
        await relay.modeChanged(local: true)
        await relay.modeChanged(local: true)   // repeat is ignored
        #expect(server.calls == ["POST a ab12", "DELETE a"])
        // a token that arrives while local stays off the server
        await relay.tokenUpdated(activityId: "a", token: "cd34")
        #expect(server.calls.count == 2)
        await relay.modeChanged(local: false)
        #expect(server.calls.last == "POST a cd34")
    }

    @Test func endingTheActivityDeletesTheToken() async {
        let server = FakeTokenServer()
        let relay = LiveActivityTokenRelay()
        await relay.serverChanged(server)
        await relay.tokenUpdated(activityId: "a", token: "ab12")
        await relay.activityEnded(activityId: "a")
        #expect(server.calls == ["POST a ab12", "DELETE a"])
        #expect(relay.knownActivityIDs.isEmpty)
    }

    // never elapses; only cancellation ends it
    private static let never: @Sendable (Duration) async throws -> Void = { _ in
        try await Task.sleep(for: .seconds(3600))
    }

    @Test func endingTheActivityRetriesTheDelete() async {
        let server = FakeTokenServer()
        let delays = Delays()
        let relay = LiveActivityTokenRelay(sleep: { delays.record($0) })
        await relay.serverChanged(server)
        await relay.tokenUpdated(activityId: "a", token: "ab12")
        server.deleteFailures = 2
        await relay.activityEnded(activityId: "a")
        await relay.waitForRetries()
        #expect(server.calls == ["POST a ab12", "DELETE a", "DELETE a", "DELETE a"])
        #expect(delays.all == [.seconds(1), .seconds(2)])
    }

    @Test func switchingToLocalRetriesFailedDelete() async {
        let server = FakeTokenServer()
        let relay = LiveActivityTokenRelay(sleep: { _ in })
        await relay.serverChanged(server)
        await relay.tokenUpdated(activityId: "a", token: "ab12")
        server.deleteFailures = 1
        await relay.modeChanged(local: true)
        await relay.waitForRetries()
        #expect(server.calls == ["POST a ab12", "DELETE a", "DELETE a"])
    }

    @Test func switchingBackToServerCancelsPendingDelete() async {
        let server = FakeTokenServer()
        let relay = LiveActivityTokenRelay(sleep: Self.never)
        await relay.serverChanged(server)
        await relay.tokenUpdated(activityId: "a", token: "ab12")
        server.deleteFailures = 1000
        await relay.modeChanged(local: true)
        await relay.modeChanged(local: false)
        await relay.waitForRetries()
        #expect(server.calls == ["POST a ab12", "DELETE a", "POST a ab12"])
        // nothing is left to resend
        let next = FakeTokenServer()
        await relay.serverChanged(next)
        #expect(next.calls == ["POST a ab12"])
    }

    @Test func pendingDeleteSentOnReconnect() async {
        let server = FakeTokenServer()
        let relay = LiveActivityTokenRelay(sleep: Self.never)
        await relay.serverChanged(server)
        await relay.tokenUpdated(activityId: "a", token: "ab12")
        server.deleteFailures = 1
        await relay.activityEnded(activityId: "a")
        await relay.serverChanged(nil)
        let next = FakeTokenServer()
        await relay.serverChanged(next)
        #expect(next.calls == ["DELETE a"])
    }

    @Test func modeToggleRetriesTheRemovalOfAnEndedActivity() async {
        for startLocal in [false, true] {
            let server = FakeTokenServer()
            let delays = Delays()
            // the first retry never elapses, so only the mode toggle can resend
            let relay = LiveActivityTokenRelay(sleep: { delay in
                delays.record(delay)
                if delays.all.count == 1 { try await Task.sleep(for: .seconds(3600)) }
            })
            await relay.serverChanged(server)
            await relay.modeChanged(local: startLocal)
            await relay.tokenUpdated(activityId: "a", token: "ab12")
            server.deleteFailures = 2
            await relay.activityEnded(activityId: "a")
            let before = server.calls.count
            await relay.modeChanged(local: !startLocal)
            await relay.waitForRetries()
            // the resend fails too and is retried until it goes through
            #expect(Array(server.calls.dropFirst(before)) == ["DELETE a", "DELETE a"])
        }
    }

    @Test func sameServerAgainSendsNothing() async {
        let server = FakeTokenServer()
        let relay = LiveActivityTokenRelay()
        await relay.serverChanged(server)
        await relay.tokenUpdated(activityId: "a", token: "ab12")
        await relay.serverChanged(server)
        #expect(server.calls == ["POST a ab12"])
    }

    @Test func chainedOperationsRunInOrder() async {
        let chain = SerialTaskChain()
        var order: [Int] = []
        chain.add {
            try? await Task.sleep(for: .milliseconds(50))
            order.append(1)
        }
        await chain.add { order.append(2) }.value
        #expect(order == [1, 2])
    }

    @Test func deleteOvertakenByServerModeRegistersAgain() async {
        let server = FakeTokenServer()
        let relay = LiveActivityTokenRelay()
        await relay.serverChanged(server)
        await relay.tokenUpdated(activityId: "a", token: "ab12")
        server.duringDelete = { await relay.modeChanged(local: false) }
        await relay.modeChanged(local: true)
        #expect(server.calls == ["POST a ab12", "DELETE a", "POST a ab12", "POST a ab12"])
    }
}
