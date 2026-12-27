import Foundation
import Network
import Testing
@testable import DJukeboxClient

// Stands in for the network: what browsing, resolving and probing answer.
@MainActor
private final class FakeNetwork {
    static let url = "http://10.0.0.2:8080"
    static let serverID = ServerID.bonjour("jukebox")

    var found = true        // false: browsing gives up
    var hold = false        // true: browsing waits until cleared or cancelled
    var status = 200
    private(set) var browses = 0
    private(set) var offeredTokens: [String?] = []

    func install(in browser: ServerBrowser) {
        browser.locator.browse = {
            self.browses += 1
            while self.hold { try await Task.sleep(for: .milliseconds(5)) }
            guard self.found else { throw ServerLocator.Failure(reason: "nothing there") }
            return .service(name: "jukebox", type: "_djukebox._tcp", domain: "local.", interface: nil)
        }
        browser.locator.resolve = { _ in Self.url }
        browser.locator.probe = { request in
            self.offeredTokens.append(request.value(forHTTPHeaderField: "Authorization"))
            return self.status
        }
    }
}

// Approves and claims any pairing, handing out the token "fresh".
private final class ApprovingStub: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        guard let url = request.url else { return }
        let body = switch url.path {
        case "/pair/request": #"{"requestId":"abc"}"#
        case "/pair/claim": #"{"outcome":"paired","token":"fresh"}"#
        default: #"{"state":"approved"}"#
        }
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    static func session() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ApprovingStub.self]
        return URLSession(configuration: configuration)
    }
}

@MainActor
struct ServerLocatorTests {
    private let network = FakeNetwork()
    private let environment = makeEnvironment()

    private func makeBrowser() -> ServerBrowser {
        let browser = ServerBrowser(initialQueueType: .remote, autoFallbackToLocal: true,
                                    searchTimeout: 0.2, environment: environment)
        network.install(in: browser)
        browser.pairingSession = ApprovingStub.session()
        browser.serverProbe = { _, _ in false }
        return browser
    }

    private func pair(token: String) {
        environment.pairingStore.save(token, for: FakeNetwork.serverID)
    }

    private func waitFor(_ condition: () -> Bool) async {
        for _ in 0..<250 where !condition() {
            try? await Task.sleep(for: .milliseconds(20))
        }
    }

    private func found(_ result: LocateResult) -> ServerEndpoint? {
        if case .found(let endpoint) = result { return endpoint }
        Issue.record("expected .found, got \(result)")
        return nil
    }

    private func isCancelled(_ result: LocateResult) -> Bool {
        if case .cancelled = result { return true }
        return false
    }

    // MARK: - results

    @Test func findsAPairedServer() async {
        let browser = makeBrowser()
        pair(token: "mine")
        let endpoint = found(await browser.locateServer())
        #expect(endpoint == ServerEndpoint(url: FakeNetwork.url, token: "mine",
                                           serverID: FakeNetwork.serverID))
        #expect(network.offeredTokens == ["mine"])
        #expect(browser.currentClient == nil)
    }

    @Test func reportsNotFound() async {
        let browser = makeBrowser()
        network.found = false
        guard case .notFound(let reason) = await browser.locateServer() else {
            Issue.record("expected .notFound")
            return
        }
        #expect(reason == "nothing there")
        #expect(browser.searchFailure == nil)
    }

    @Test func anotherServersTokenIsNotOfferedAndPairingYieldsAnEndpoint() async {
        let browser = makeBrowser()
        environment.pairingStore.save("theirs", for: .bonjour("other"))
        guard case .needsPairing(let pairing) = await browser.locateServer() else {
            Issue.record("expected .needsPairing")
            return
        }
        #expect(network.offeredTokens == [nil])
        #expect(pairing.serverURL == FakeNetwork.url)
        await waitFor { pairing.phase == .waiting }
        pairing.submit(code: "123456")
        let endpoint = found(await browser.pairedEndpoint(for: pairing))
        #expect(endpoint == ServerEndpoint(url: FakeNetwork.url, token: "fresh",
                                           serverID: FakeNetwork.serverID))
    }

    @Test func aRejectedTokenNeedsPairing() async {
        let browser = makeBrowser()
        pair(token: "stale")
        network.status = 401
        guard case .needsPairing = await browser.locateServer() else {
            Issue.record("expected .needsPairing")
            return
        }
        #expect(network.offeredTokens == ["stale"])
        browser.cancelLocate()
    }

    @Test func cancellingAbandonsTheSearchAndThePairing() async {
        let browser = makeBrowser()
        network.hold = true
        let first = Task { await browser.locateServer() }
        await waitFor { network.browses == 1 }
        browser.cancelLocate()
        #expect(isCancelled(await first.value))

        network.hold = false
        guard case .needsPairing(let pairing) = await browser.locateServer() else {
            Issue.record("expected .needsPairing")
            return
        }
        let waiting = Task { await browser.pairedEndpoint(for: pairing) }
        browser.goOffline()
        #expect(isCancelled(await waiting.value))
        #expect(!pairing.isPolling)
    }

    @Test func anotherLocateOrASearchCancelsTheRunningOne() async {
        let browser = makeBrowser()
        network.hold = true
        let first = Task { await browser.locateServer() }
        await waitFor { network.browses == 1 }
        let second = Task { await browser.locateServer() }
        #expect(isCancelled(await first.value))
        await waitFor { network.browses == 2 }
        browser.start()
        #expect(isCancelled(await second.value))
        browser.goOffline()
    }

    // MARK: - the present client is left alone

    // a client on a server, playing from the phone's own queue
    private func playingLocally(_ browser: ServerBrowser) -> (Client, FakeAudioPlayer) {
        browser.connect(toURL: "http://127.0.0.1:1", token: "t", gen: 0)
        let client = browser.currentClient!
        let player = FakeAudioPlayer()
        player.trackQueue = ["a", "b"]
        player.playingTrack = makeTrack("a")
        client.trackFetcher.add(queueType: .local,
                                withPlayer: AsyncAudioPlayer(player: player,
                                                             fetcher: client.trackFetcher,
                                                             history: client.historyFetcher))
        client.trackFetcher.selectQueue(.local)
        return (client, player)
    }

    private func expectUntouched(_ browser: ServerBrowser, _ client: Client, _ player: FakeAudioPlayer,
                                 offline: Bool) {
        #expect(browser.currentClient === client)
        #expect(!player.isPaused)
        #expect(player.trackQueue == ["a", "b"])
        #expect(client.trackFetcher.queueType == .local)
        #expect(browser.playbackMode == (offline ? .local : .server))
        #expect(browser.searchFailure == nil)
        guard case .connected(let shown) = browser.state else {
            Issue.record("state changed")
            return
        }
        #expect(shown === client)
    }

    @Test(arguments: [false, true])
    func everyResultLeavesThePresentClientAlone(offline: Bool) async {
        let browser = makeBrowser()
        let (client, player) = playingLocally(browser)
        if offline { browser.switchToLocal() }

        for (found, status) in [(true, 200), (true, 401), (true, 500), (false, 200)] {
            pair(token: "mine")
            network.found = found
            network.status = status
            network.hold = true
            let browses = network.browses
            let task = Task { await browser.locateServer() }
            await waitFor { network.browses > browses }
            expectUntouched(browser, client, player, offline: offline)
            network.hold = false
            _ = await task.value
            expectUntouched(browser, client, player, offline: offline)
        }

        network.hold = true
        let task = Task { await browser.locateServer() }
        task.cancel()
        #expect(isCancelled(await task.value))
        expectUntouched(browser, client, player, offline: offline)
        #expect(browser.serverAvailability == .available)
        browser.cancelLocate()
    }

    @Test func thePresentServerAnsweringNeedsNoBrowsing() async {
        let browser = makeBrowser()
        let (client, player) = playingLocally(browser)
        var probed: [String] = []
        browser.serverProbe = { url, token in probed.append("\(url) \(token)"); return true }
        let endpoint = found(await browser.locateServer())
        #expect(endpoint?.url == "http://127.0.0.1:1")
        #expect(endpoint?.token == "t")
        #expect(probed == ["http://127.0.0.1:1 t"])
        #expect(network.browses == 0)
        expectUntouched(browser, client, player, offline: false)
    }

    // MARK: - connect(to:showing:)

    @Test func connectingToThePresentServerKeepsTheClientAndGoesOnline() async {
        let browser = makeBrowser()
        let (client, _) = playingLocally(browser)
        browser.serverProbe = { _, _ in true }
        guard let endpoint = found(await browser.locateServer()) else { return }
        browser.switchToLocal()
        browser.connect(to: endpoint, showing: .remote)
        #expect(browser.currentClient === client)
        #expect(browser.playbackMode == .server)
        #expect(client.trackFetcher.queueType == .remote)
    }

    @Test(arguments: [PlayingQueueType.local, .remote])
    func connectingElsewhereShowsTheAskedQueue(queue: PlayingQueueType) {
        let browser = makeBrowser()
        browser.goOffline()
        let offlineClient = browser.currentClient
        browser.connect(to: ServerEndpoint(url: "http://127.0.0.1:1", token: "t",
                                           serverID: FakeNetwork.serverID), showing: queue)
        #expect(browser.currentClient !== offlineClient)
        #expect(browser.playbackMode == .server)
        #expect(browser.currentClient?.trackFetcher.queueType == queue)
        #expect(browser.lastServerURL == "http://127.0.0.1:1")
    }
}
