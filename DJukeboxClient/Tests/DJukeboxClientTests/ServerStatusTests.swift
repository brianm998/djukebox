import Foundation
import Testing
@testable import DJukeboxClient

// Answers with the status named by the URL's host ("s500.test" -> 500) and the
// server's error body. A host starting "later401" rejects only /pause, like a
// token revoked during a session.
private final class StatusStub: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        guard let url = request.url, let host = url.host else { return }
        let status: Int
        if host.hasPrefix("later401") {
            status = url.path == "/pause" ? 401 : 200
        } else {
            status = Int(host.dropFirst().prefix(3)) ?? 500
        }
        let body = url.path == "/pair/request" ? #"{"requestId":"abc"}"#
            : status == 200 ? "{}" : #"{"error":true,"reason":"nope"}"#
        let response = HTTPURLResponse(url: url, statusCode: status,
                                       httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    static func session() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StatusStub.self]
        return URLSession(configuration: configuration)
    }
}

@MainActor
struct ServerStatusTests {
    private func player(_ host: String) -> ServerAudioPlayer {
        ServerAudioPlayer(toUrl: "http://\(host)", withToken: "t", session: StatusStub.session())
    }

    private func expectStatus(_ status: Int, _ call: @MainActor () async throws -> Void) async {
        do {
            try await call()
            Issue.record("expected HTTP \(status) to throw")
        } catch ServerConnectionError.badStatus(let got, let reason) {
            #expect(got == status)
            #expect(reason == "nope")
        } catch {
            Issue.record("unexpected error: \(error)")
        }
    }

    @Test func serverErrorOnPauseThrowsAndStaysPlaying() async {
        let player = player("s500.test")
        await expectStatus(500) { _ = try await player.pausePlaying() }
        #expect(!player.isPaused)
    }

    @Test func serverErrorOnResumeThrowsAndStaysPaused() async {
        let player = player("s500.test")
        player.isPaused = true
        await expectStatus(500) { _ = try await player.resumePlaying() }
        #expect(player.isPaused)
    }

    @Test func everyKindOfRequestThrowsTheServersReason() async {
        let player = player("s503.test")
        await expectStatus(503) { _ = try await player.clearPlayingQueue() }
        await expectStatus(503) { _ = try await player.listPlayingQueue() }
        await expectStatus(503) { try await player.setMasterGain(-3) }
        await expectStatus(503) { try await player.deleteLiveActivityToken(activityId: "a") }
    }

    @Test(arguments: [400, 404])
    func stoppingATrackThatIsAlreadyGoneIsNotAnError(status: Int) async throws {
        #expect(try await !player("s\(status).test").stopPlayingTrack(withHash: "a", atIndex: -1))
    }

    @Test func aServerFailureToStopStillThrows() async {
        let player = player("s500.test")
        await expectStatus(500) { _ = try await player.stopPlayingTrack(withHash: "a", atIndex: -1) }
    }

    @Test func refusedMasterLevelStaysPending() async {
        let server = ServerConnection(toUrl: "http://s500.test", withToken: "t",
                                      session: StatusStub.session())
        let fetcher = TrackFetcher(withServer: server)
        fetcher.previewMasterGain(decibels: -12)
        fetcher.commitMasterGain()
        await fetcher.masterGainSender.waitUntilIdle()
        #expect(fetcher.isMasterGainPending)
        #expect(fetcher.masterGainDB == -12)
    }

    @Test func rejectedTokenDuringASessionLeadsToPairing() async throws {
        let browser = ServerBrowser(initialQueueType: .remote, autoFallbackToLocal: true, environment: makeEnvironment())
        browser.serverSession = StatusStub.session()
        browser.pairingSession = StatusStub.session()
        browser.connect(toURL: "http://later401.test", token: "t", gen: 0)
        let server = try #require(browser.currentClient?.trackFetcher.queues[.remote])

        await #expect(throws: ServerConnectionError.self) { _ = try await server.pausePlaying() }
        for _ in 0..<250 where browser.currentClient != nil {
            try? await Task.sleep(for: .milliseconds(20))
        }

        guard case .needsPairing(let pairing) = browser.state else {
            Issue.record("should be pairing, is \(browser.state)")
            return
        }
        #expect(pairing.serverURL == "http://later401.test")
        #expect(browser.currentClient == nil)
        #expect(browser.lastServerToken == nil)
        browser.goOffline()
    }

    @Test func rejectedTokenAfterGoingLocalStaysLocal() async throws {
        let browser = ServerBrowser(initialQueueType: .remote, autoFallbackToLocal: true, environment: makeEnvironment())
        browser.serverSession = StatusStub.session()
        browser.connect(toURL: "http://later401.test", token: "t", gen: 0)
        let server = try #require(browser.currentClient?.trackFetcher.queues[.remote])
        browser.switchToLocal()

        await #expect(throws: ServerConnectionError.self) { _ = try await server.pausePlaying() }
        try await Task.sleep(for: .milliseconds(200))

        #expect(browser.currentClient != nil)
        #expect(browser.playbackMode == .local)
    }
}
