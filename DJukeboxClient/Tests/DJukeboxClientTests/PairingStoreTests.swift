import Foundation
import Network
import Testing
@testable import DJukeboxClient

// Jukeboxes that accept every token and every pairing. Records the
// Authorization header of each /queue request, by host.
private final class JukeboxStub: URLProtocol {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var seen: [String: [String?]] = [:]

    static func authorizations(for host: String) -> [String?] { lock.withLock { seen[host] ?? [] } }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        guard let url = request.url, let host = url.host else { return }
        if url.path == "/queue" {
            let header = request.value(forHTTPHeaderField: "Authorization")
            Self.lock.withLock { Self.seen[host, default: []].append(header) }
        }
        let body: String
        switch url.path {
        case "/pair/request": body = #"{"requestId":"abc"}"#
        case "/pair/claim": body = #"{"outcome":"paired","token":"token-from-\#(host)"}"#
        default: body = #"{"state":"approved"}"#
        }
        let response = HTTPURLResponse(url: url, statusCode: 200,
                                       httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    static func session() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [JukeboxStub.self]
        return URLSession(configuration: configuration)
    }
}

@MainActor
struct PairingStoreTests {
    private func makeBrowser(_ environment: ClientEnvironment) -> ServerBrowser {
        var environment = environment
        environment.session = JukeboxStub.session()
        return ServerBrowser(environment: environment)
    }

    private func waitFor(_ condition: () -> Bool) async {
        for _ in 0..<250 where !condition() {
            try? await Task.sleep(for: .milliseconds(20))
        }
    }

    private func isPairing(_ browser: ServerBrowser) -> Bool {
        if case .needsPairing = browser.state { return true }
        return false
    }

    @Test func anotherServersTokenIsNotSent() async {
        let environment = makeEnvironment()
        defer { environment.remove() }
        environment.pairingStore.save("token-a", for: .bonjour("Alpha"))
        let browser = makeBrowser(environment)

        browser.verify(urlString: "http://other-b.test", serverID: .bonjour("Beta"), gen: 0)
        await waitFor { isPairing(browser) }

        #expect(isPairing(browser))
        #expect(JukeboxStub.authorizations(for: "other-b.test") == [nil])
        browser.goOffline()
        browser.currentClient?.shutdown()
    }

    @Test func pairingWithASecondServerKeepsTheFirstToken() async throws {
        let environment = makeEnvironment()
        defer { environment.remove() }
        environment.pairingStore.save("token-a", for: .bonjour("Alpha"))
        let browser = makeBrowser(environment)
        browser.pairingSession = JukeboxStub.session()
        browser.serverSession = JukeboxStub.session()

        browser.verify(urlString: "http://pair-b.test", serverID: .bonjour("Beta"), gen: 0)
        await waitFor { isPairing(browser) }
        guard case .needsPairing(let pairing) = browser.state else {
            Issue.record("should be pairing, is \(browser.state)")
            return
        }
        await waitFor { pairing.phase == .waiting || pairing.phase == .readyForCode }
        pairing.submit(code: "123456")
        await waitFor { browser.currentClient != nil }

        #expect(environment.pairingStore.token(for: .bonjour("Beta")) == "token-from-pair-b.test")
        browser.currentClient?.shutdown()

        // A, wherever it is now, still gets its own token
        let again = makeBrowser(environment)
        again.serverSession = JukeboxStub.session()
        again.verify(urlString: "http://pair-a.test", serverID: .bonjour("Alpha"), gen: 0)
        await waitFor { again.currentClient != nil }
        #expect(again.lastServerToken == "token-a")
        #expect(JukeboxStub.authorizations(for: "pair-a.test").first == "token-a")
        again.currentClient?.shutdown()
    }

    @Test func serverIdentityComesFromTheServiceNameOrTheAddress() {
        let service = NWEndpoint.service(name: "Alpha", type: "_djukebox._tcp", domain: "local.", interface: nil)
        #expect(ServerID(endpoint: service) == .bonjour("Alpha"))
        #expect(ServerID(endpoint: .hostPort(host: "10.0.0.1", port: 8080)) == nil)
        #expect(ServerID.address("http://Juke.local:8080") == .address("http://juke.local:8080/"))
        #expect(ServerID.address("http://juke.local:8080") != .address("http://juke.local:8081"))
        #expect(ServerID.address("http://juke.local") != .bonjour("juke.local"))
    }

    private func writeLegacyFile(_ environment: ClientEnvironment) throws -> URL {
        let state = try #require(environment.stateDirectory)
        try FileManager.default.createDirectory(at: state, withIntermediateDirectories: true)
        let file = state.appendingPathComponent("Pairing.json")
        try Data(#"{"token":"old"}"#.utf8).write(to: file)
        return file
    }

    @Test func oldTokenFileIsMovedToTheFirstServerAskedFor() throws {
        let environment = makeEnvironment()
        defer { environment.remove() }
        let file = try writeLegacyFile(environment)
        let storage = MemoryTokenStorage()

        let store = PairingStore(storage: storage, legacyFile: file)

        #expect(!FileManager.default.fileExists(atPath: file.path))
        #expect(store.token(for: .bonjour("Alpha")) == "old")
        #expect(store.token(for: .bonjour("Beta")) == nil)
        #expect(store.token(for: .bonjour("Alpha")) == "old")
        store.save("new", for: .bonjour("Beta"))
        #expect(!FileManager.default.fileExists(atPath: file.path))
    }

    @Test func oldTokenFileStaysIfItsTokenCannotBeStored() throws {
        let environment = makeEnvironment()
        defer { environment.remove() }
        let file = try writeLegacyFile(environment)
        let storage = MemoryTokenStorage()
        storage.refusesWrites = true

        _ = PairingStore(storage: storage, legacyFile: file)

        #expect(FileManager.default.fileExists(atPath: file.path))
    }
}
