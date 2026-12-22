import Foundation
import Testing
@testable import DJukeboxClient

private final class FakeTokenServer: LiveActivityTokenServing, @unchecked Sendable {
    private let lock = NSLock()
    private var _calls: [String] = []
    var calls: [String] { lock.lock(); defer { lock.unlock() }; return _calls }
    func registerLiveActivityToken(activityId: String, token: String) async throws {
        lock.lock(); defer { lock.unlock() }
        _calls.append("POST \(activityId) \(token)")
    }
    func deleteLiveActivityToken(activityId: String) async throws {
        lock.lock(); defer { lock.unlock() }
        _calls.append("DELETE \(activityId)")
    }
}

@MainActor
struct LiveActivityTokenRelayTests {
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
