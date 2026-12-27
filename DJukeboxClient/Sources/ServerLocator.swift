import Foundation
import Network

// A server this device can use: where it is, the token it accepts, and who it is.
public struct ServerEndpoint: Equatable, Sendable {
    public let url: String
    public let token: String
    public let serverID: ServerID

    public init(url: String, token: String, serverID: ServerID) {
        self.url = url
        self.token = token
        self.serverID = serverID
    }
}

// What ServerBrowser.locateServer() came back with.
public enum LocateResult: Sendable {
    case found(ServerEndpoint)
    case needsPairing(PairingClient) // then ServerBrowser.pairedEndpoint(for:)
    case notFound(String)            // the string is a human readable reason
    case cancelled
}

/*
 The steps of finding a server on the local network: browse for it, resolve it to
 an address, and verify that it lets this device in. ServerBrowser's search and
 its locateServer() both go through here, and neither step touches any state.

 browse and resolve end with a Failure, or with CancellationError when the task
 running them is cancelled. The three sources are replaceable so tests can run
 without sockets.
 */
struct ServerLocator {
    // why a step gave up; the reason is for the user
    struct Failure: Error {
        let reason: String
    }

    // what a server that was asked to let us in said
    enum Verdict: Equatable {
        case allowed(token: String)
        case needsPairing
        case failed(String)
    }

    // the first server advertising the service
    var browse: @MainActor () async throws -> NWEndpoint
    // the base URL of an advertised server
    var resolve: @MainActor (NWEndpoint) async throws -> String
    // the HTTP status a request is answered with
    var probe: @MainActor (URLRequest) async throws -> Int

    // `timeout` bounds browsing and, separately, resolving
    init(serviceType: String, timeout: TimeInterval, session: URLSession) {
        browse = { try await Self.bonjourBrowse(serviceType: serviceType, timeout: timeout) }
        resolve = { try await Self.ipv4Resolve($0, timeout: timeout) }
        probe = { request in
            let (_, response) = try await session.data(for: request)
            return (response as? HTTPURLResponse)?.statusCode ?? 0
        }
    }

    // Confirm a WiFi server answers and that we're allowed in. Uses the token this
    // server issued, if this device has one, and never another server's. A 401 (or
    // no token) means we need to pair.
    // /queue is gated by the same header auth as everything else but its response
    // is tiny — /tracks (used here previously) returned the entire multi-megabyte
    // catalog just to learn the status code, adding seconds to every startup.
    @MainActor
    func verify(urlString: String, serverID: ServerID, store: PairingStore) async -> Verdict {
        guard let url = URL(string: "\(urlString)/queue") else {
            return .failed("\(urlString) is not a valid server address.")
        }
        let token = store.token(for: serverID)
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        if let token {
            request.setValue(token, forHTTPHeaderField: "Authorization")
        }
        request.timeoutInterval = 8.0
        let status: Int
        do {
            status = try await probe(request)
        } catch {
            return .failed("Couldn't reach the DJukebox server: \(error.localizedDescription)")
        }
        if (200..<300).contains(status), let token {
            return .allowed(token: token) // our stored token still works
        }
        if status == 401 || token == nil {
            return .needsPairing // not paired, or the token is no longer accepted
        }
        return .failed("The DJukebox server refused the connection (HTTP \(status)).")
    }

    // MARK: - the network

    @MainActor
    private static func bonjourBrowse(serviceType: String,
                                      timeout: TimeInterval) async throws -> NWEndpoint {
        let (stream, continuation) = AsyncThrowingStream.makeStream(of: NWEndpoint.self)
        let browser = NWBrowser(for: .bonjour(type: serviceType, domain: nil), using: .tcp)
        browser.stateUpdateHandler = { browserState in
            if case .failed(let error) = browserState {
                continuation.finish(throwing: Failure(
                    reason: "Couldn't search the local network: \(error.localizedDescription)"))
            }
        }
        browser.browseResultsChangedHandler = { results, _ in
            guard let result = results.first else { return }
            continuation.yield(result.endpoint)
            continuation.finish()
        }
        // if nothing shows up in time, stop spinning and tell the user
        let deadline = Task {
            try await Task.sleep(for: .seconds(timeout))
            continuation.finish(throwing: Failure(
                reason: "Couldn't find a DJukebox server on your WiFi network. "
                    + "Make sure the server is running on the same network."))
        }
        defer {
            deadline.cancel()
            browser.cancel()
        }
        browser.start(queue: .main)
        for try await endpoint in stream { return endpoint }
        throw CancellationError()
    }

    @MainActor
    private static func ipv4Resolve(_ endpoint: NWEndpoint,
                                    timeout: TimeInterval) async throws -> String {
        let (stream, continuation) = AsyncThrowingStream.makeStream(of: String.self)

        // Connecting to the Bonjour endpoint resolves it to a concrete host/port.
        // Restrict the probe to IPv4: the server only listens on IPv4, but mDNS
        // also advertises the host's IPv6 link-local address, and letting the
        // probe try that first cost seconds of connect/reset fallback at startup
        // (and the address we extract here is what all later HTTP goes to).
        let params = NWParameters.tcp
        if let ip = params.defaultProtocolStack.internetProtocol as? NWProtocolIP.Options {
            ip.version = .v4
        }
        let connection = NWConnection(to: endpoint, using: params)
        connection.stateUpdateHandler = { [weak connection] connectionState in
            switch connectionState {
            case .ready:
                if let remote = connection?.currentPath?.remoteEndpoint,
                   case let .hostPort(host, port) = remote {
                    continuation.yield(urlString(host: host, port: port))
                    continuation.finish()
                } else {
                    continuation.finish(throwing: Failure(
                        reason: "Found a DJukebox server but couldn't resolve its address."))
                }
            case .failed(let error):
                continuation.finish(throwing: Failure(
                    reason: "Found a DJukebox server but couldn't connect: \(error.localizedDescription)"))
            default:
                break
            }
        }
        // A probe with no viable candidate (e.g. the service resolves to no IPv4
        // address) sits in .preparing/.waiting forever without ever reaching
        // .failed, so it gets its own deadline. It reuses the browse-phase budget:
        // a working-but-slow connect (mDNS retransmit backoff on lossy WiFi, a
        // sleeping server waking on demand) can legitimately need well over 5s.
        let deadline = Task {
            try await Task.sleep(for: .seconds(timeout))
            continuation.finish(throwing: Failure(
                reason: "Found a DJukebox server but couldn't connect to it."))
        }
        defer {
            deadline.cancel()
            connection.cancel()
        }
        connection.start(queue: .main)
        for try await urlString in stream { return urlString }
        throw CancellationError()
    }

    private static func urlString(host: NWEndpoint.Host, port: NWEndpoint.Port) -> String {
        switch host {
        case .ipv4(let address):
            // a resolved address can carry an interface scope (e.g. "127.0.0.1%lo0"),
            // which is meaningless for IPv4 in a URL — drop it.
            return "http://\(stripZone("\(address)")):\(port.rawValue)"
        case .ipv6(let address):
            // IPv6 literals must be bracketed. A link-local zone id (%en0) is required
            // for routing and must be %25-encoded; for other addresses it's noise.
            var raw = "\(address)"
            if raw.lowercased().hasPrefix("fe80") {
                if let pct = raw.firstIndex(of: "%") {
                    raw.replaceSubrange(pct...pct, with: "%25")
                }
            } else {
                raw = stripZone(raw)
            }
            return "http://[\(raw)]:\(port.rawValue)"
        case .name(let name, _):
            return "http://\(stripZone(name)):\(port.rawValue)"
        @unknown default:
            return "http://\(host):\(port.rawValue)"
        }
    }

    // Remove an interface scope identifier ("192.168.1.5%en0" -> "192.168.1.5").
    private static func stripZone(_ host: String) -> String {
        guard let pct = host.firstIndex(of: "%") else { return host }
        return String(host[..<pct])
    }
}
