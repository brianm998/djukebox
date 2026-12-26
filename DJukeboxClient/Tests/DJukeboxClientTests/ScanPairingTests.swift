import Foundation
import Testing
@testable import DJukeboxClient

// A pairing server that accepts the request, then answers every status poll
// with the HTTP status named by the URL's host ("s404.test" -> 404).
private final class PairingStub: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        guard let url = request.url else { return }
        let isRequest = url.path == "/pair/request"
        let status = isRequest ? 200 : Int(url.host?.dropFirst().prefix(3) ?? "") ?? 500
        let body = isRequest ? #"{"requestId":"abc"}"# : #"{"state":"requested"}"#
        let response = HTTPURLResponse(url: url, statusCode: status,
                                       httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    static func session() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [PairingStub.self]
        return URLSession(configuration: configuration)
    }
}

@MainActor
struct ScanPairingTests {
    private func makeBrowser() -> ServerBrowser {
        let browser = ServerBrowser(autoFallbackToLocal: true, searchTimeout: 0.2, environment: makeEnvironment())
        browser.pairingSession = PairingStub.session()
        return browser
    }

    private func waitFor(_ condition: () -> Bool) async {
        for _ in 0..<250 where !condition() {
            try? await Task.sleep(for: .milliseconds(20))
        }
    }

    // a scan from offline mode that reaches a server this device isn't paired with
    private func scanningUnpaired() throws -> (ServerBrowser, PairingClient) {
        let browser = makeBrowser()
        browser.goOffline()
        browser.beginPairing(urlString: "http://s200.test", gen: 1)
        guard case .needsPairing(let pairing) = browser.scanScreen else {
            throw CancellationError()
        }
        return (browser, pairing)
    }

    @Test func scanShowsCodeEntryForUnpairedServer() throws {
        let (browser, pairing) = try scanningUnpaired()
        #expect(pairing.serverURL == "http://s200.test")
        #expect(browser.playbackMode == .local)
    }

    @Test func goingOfflineStopsPairingPolls() async throws {
        let (browser, pairing) = try scanningUnpaired()
        await waitFor { pairing.phase == .waiting }
        #expect(pairing.isPolling)
        browser.goOffline()
        #expect(!pairing.isPolling)
    }

    @Test func startingAgainStopsPairingPolls() async throws {
        let (browser, pairing) = try scanningUnpaired()
        await waitFor { pairing.phase == .waiting }
        browser.start()
        #expect(!pairing.isPolling)
        browser.goOffline()
    }

    @Test func goingOfflineBeforeTheRequestAnswersNeverPolls() async throws {
        let (browser, pairing) = try scanningUnpaired()
        browser.goOffline()
        try await Task.sleep(for: .milliseconds(200))
        #expect(!pairing.isPolling)
        #expect(pairing.phase == .requesting)
    }

    @Test func expiredRequestSaysSoAndCanRetry() async {
        let pairing = PairingClient(serverURL: "http://s404.test", store: makeEnvironment().pairingStore,
                                    deviceName: "test",
                                    session: PairingStub.session()) { _ in }
        pairing.pollInterval = .milliseconds(20)
        pairing.start()
        await waitFor { pairing.phase != .requesting && pairing.phase != .waiting }
        #expect(pairing.phase == .failed("This pairing request expired. Try again."))
        #expect(!pairing.isPolling)
        pairing.retry()
        #expect(pairing.phase == .requesting)
        pairing.cancel()
    }

    @Test func failedSearchKeepsItsReasonWhenFallingBackToLocal() async {
        let browser = makeBrowser()
        browser.connectManually(toHost: "127.0.0.1", port: 1)
        await waitFor { browser.searchFailure != nil }
        #expect(browser.playbackMode == .local)
        #expect(browser.serverAvailability == .unavailable)
        guard case .failed(let reason) = browser.scanScreen else {
            Issue.record("scan screen should show the failure")
            return
        }
        #expect(reason == browser.searchFailure)

        // another attempt clears the old reason
        browser.connectManually(toHost: "127.0.0.1", port: 1)
        #expect(browser.searchFailure == nil)
        browser.goOffline()
    }
}
