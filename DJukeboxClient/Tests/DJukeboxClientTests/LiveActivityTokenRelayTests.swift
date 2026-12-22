import Foundation
import Testing
@testable import DJukeboxClient

private final class FakeTokenServer: LiveActivityTokenServing, @unchecked Sendable {
    private let lock = NSLock()
    private var _calls: [String] = []
    private var _failures = 0
    var calls: [String] { lock.withLock { _calls } }
    /// How many of the next registrations fail.
    var failures: Int {
        get { lock.withLock { _failures } }
        set { lock.withLock { _failures = newValue } }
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
        lock.withLock { _calls.append("DELETE \(activityId)") }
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
}
