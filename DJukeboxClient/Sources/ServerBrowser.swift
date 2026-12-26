import Foundation
import Network
import DJukeboxCommon

// The states a ServerBrowser moves through while finding and connecting to a server.
public enum ServerConnectionState {
    case searching                  // looking for a server on the local network
    case connecting                 // found one, resolving / verifying it
    case needsPairing(PairingClient)// reached a server over WiFi but this device isn't paired
    case connected(Client)          // ready to use
    case failed(String)             // gave up; the string is a human readable reason
}

// Whether a server is reachable, separate from which mode the client is in.
public enum ServerAvailability: Equatable, Sendable {
    case unknown        // haven't looked yet
    case searching      // a scan / verify is running
    case available      // a server was found and connected to (it may still be there if we went local)
    case unavailable    // discovery failed
}

// What a scan screen shown over an existing client should display.
public enum ScanScreen {
    case searching
    case connecting
    case needsPairing(PairingClient)
    case failed(String)
    case connected          // reached a server; the scan screen can close
}

// Which queue the client is driving: a server's, or offline on-device playback.
public enum PlaybackMode: Sendable {
    case server
    case local
}

/*
 Discovers a DJukebox server and connects to it.

 Two ways in:
  - Loopback first (the mac client): a daemon running on this same machine is
    reachable at 127.0.0.1 and trusts loopback without pairing. We probe it first
    and, if it answers, connect immediately.
  - Bonjour discovery (always on iOS, and the fallback on mac): browse for the
    `_djukebox._tcp` service the server advertises, resolve it, and connect. A
    server reached this way is on the WiFi, so it requires a pairing token. If this
    device has a token that server issued we use it; otherwise (or if the server
    rejects it) we drop into the pairing flow instead of failing. A token is never
    offered to any other server (see ServerID).

 Every step that can go wrong moves to `.failed` with a message so the UI can show
 something other than an empty view.
 */
// @MainActor: a UI state machine driving @Published `state`. The NWBrowser/NWConnection
// handlers are started with queue: .main, so they run on the main thread at runtime, but
// the compiler still sees them as plain nonisolated @Sendable closures — Swift 6 doesn't
// treat "queue: .main" as proof of main-actor isolation, so each handler hops back in via
// `Task { @MainActor in ... }` (a same-thread, immediate resumption in practice, not a
// dispatch queue round trip) rather than assuming isolation lines up. The loopback/verify
// probes use async URLSession.data(for:), which resumes its awaiting Task on the main
// actor here since the whole class (and therefore every Task { ... } it spawns) is
// @MainActor.
@MainActor
public class ServerBrowser: ObservableObject {

    @Published public private(set) var state: ServerConnectionState = .searching

    // whether a server is reachable, independent of `playbackMode`
    @Published public private(set) var serverAvailability: ServerAvailability = .unknown

    // why the last search or connection attempt failed; nil once another one
    // starts. Set even when the failure fell back to offline mode, where `state`
    // never becomes .failed.
    @Published public private(set) var searchFailure: String?

    // .local when the current client is in offline mode (cached tracks, queue .local)
    public var playbackMode: PlaybackMode {
        (currentClient?.trackFetcher.useLocalContentOnly ?? false) ? .local : .server
    }

    public var scanScreen: ScanScreen {
        switch state {
        case .searching: return .searching
        case .connecting: return .connecting
        case .needsPairing(let pairing): return .needsPairing(pairing)
        case .failed(let reason): return .failed(reason)
        case .connected(let client):
            // an offline client is either the fallback after a failure, or
            // the one the scan started from, before the scan has begun
            guard client.trackFetcher.useLocalContentOnly else { return .connected }
            if let searchFailure { return .failed(searchFailure) }
            return .searching
        }
    }

    // the last server that connected (kept in memory only), so switching back
    // from local can skip Bonjour
    public private(set) var lastServerURL: String?
    public private(set) var lastServerToken: String?
    private var lastServerID: ServerID?

    // Checks that a remembered server still answers with this token. Replaceable
    // so tests can exercise switchToServer without sockets.
    var serverProbe: @MainActor (_ urlString: String, _ token: String) async -> Bool

    // the live client once connected, handy for non-SwiftUI callers (e.g. key handlers)
    public private(set) var currentClient: Client?

    // whether the UI should offer an "offline mode" escape hatch (iOS opts in via
    // autoFallbackToLocal; the mac client, which has no offline mode, does not)
    public var allowsOfflineMode: Bool { autoFallbackToLocal }

    private let serviceType: String
    private let initialQueueType: PlayingQueueType
    private let searchTimeout: TimeInterval
    // when true, giving up on discovery drops into offline mode (local cache only)
    // instead of showing the failure screen. The iOS client opts in; the mac client doesn't.
    private let autoFallbackToLocal: Bool
    private let autoResumeOffline: Bool
    // when true, probe a same-machine daemon at 127.0.0.1 before browsing the WiFi
    // (the mac client). Loopback is trusted by the server without pairing.
    private let tryLoopbackFirst: Bool
    private let loopbackPort: Int

    // the token the server trusts for loopback connections (content is ignored by
    // the server for loopback peers, but the streaming path needs a non-empty value)
    private static let loopbackToken = "local"

    private var browser: NWBrowser?
    private var probe: NWConnection?
    private var hasResolved = false
    // bumped on every start()/retry() so stale async callbacks can be ignored
    private var generation = 0
    // the play-local choice from before we went offline, so a later scan can
    // restore it; nil means "no previous setting" (scan then defaults to remote)
    private var rememberedQueueType: PlayingQueueType?
    // strong ref to the in-flight pairing client (state also holds it, but keep it
    // here so it survives any transient state changes)
    private var pairingClient: PairingClient?
    // replaceable so tests can drive the pairing flow without sockets
    var pairingSession: URLSession
    // what a connected client talks to the server with; replaceable for tests
    var serverSession: URLSession
    // where everything this browser and its clients keep on this machine goes
    let environment: ClientEnvironment
    // counts the clients built, so a late 401 from a replaced one is ignored
    private var clientSerial = 0

    public init(serviceType: String = "_djukebox._tcp",
                initialQueueType: PlayingQueueType = .local,
                autoFallbackToLocal: Bool = false,
                autoResumeOffline: Bool = false,
                tryLoopbackFirst: Bool = false,
                loopbackPort: Int = 8080,
                searchTimeout: TimeInterval = 12.0,
                environment: ClientEnvironment = .live)
    {
        self.environment = environment
        self.pairingSession = environment.session
        self.serverSession = environment.session
        self.serverProbe = { [session = environment.session] urlString, token in
            guard let url = URL(string: "\(urlString)/queue") else { return false }
            var request = URLRequest(url: url)
            request.setValue(token, forHTTPHeaderField: "Authorization")
            request.timeoutInterval = 4.0
            guard let (_, response) = try? await session.data(for: request),
                  let http = response as? HTTPURLResponse else { return false }
            return (200..<300).contains(http.statusCode)
        }
        self.serviceType = serviceType
        self.initialQueueType = initialQueueType
        self.autoFallbackToLocal = autoFallbackToLocal
        self.autoResumeOffline = autoResumeOffline
        self.tryLoopbackFirst = tryLoopbackFirst
        self.loopbackPort = loopbackPort
        self.searchTimeout = searchTimeout
    }

    // Begin finding a server: probe loopback first (if enabled), then browse WiFi.
    public func start() {
        cancelAll()
        generation += 1
        let gen = generation
        hasResolved = false
        state = .searching
        serverAvailability = .searching
        searchFailure = nil

        if tryLoopbackFirst {
            probeLoopback(gen: gen)
        } else {
            startBonjour(gen: gen)
        }
    }

    // Launch entry point: with a saved offline playlist, skip the server search
    // and resume it offline (playing); otherwise search as start() does.
    public func startAtLaunch(savedState: RuntimeState) {
        if autoResumeOffline, savedState.resumesOfflineOnLaunch {
            cancelAll()
            generation += 1
            makeLocalClient(gen: generation, restoring: savedState.resumingPlaying())
        } else {
            start()
        }
    }

    // Search again from scratch.
    public func retry() { start() }

    // "Search Again" after a failure: from offline mode this is the same as
    // switching back to the server (which pauses local playback first).
    public func searchAgain() {
        if currentClient != nil, playbackMode == .local {
            Task { await switchToServer() }
        } else {
            start()
        }
    }

    // Hide the last failure without searching again.
    public func dismissSearchFailure() { searchFailure = nil }

    // Capture the current play-local choice before the client goes offline, so a
    // later scan/reconnect can put it back. No-op if we're already offline.
    public func rememberCurrentPlayLocal() {
        if let client = currentClient,
           !client.trackFetcher.useLocalContentOnly
        {
            rememberedQueueType = client.trackFetcher.queueType
        }
    }

    // Save the on-device playback state now (app going to the background or
    // quitting). A no-op while a remote queue is shown or a restore is pending.
    public func saveRuntimeState() {
        currentClient?.trackFetcher.persistRuntimeState()
    }

    // Go offline by choice (the iOS "Local" button): remember the play-local
    // choice, pause the server queue if it is playing (not cleared), and play
    // from the on-device cache. The server is still there, so availability is
    // left alone. No-op if already local.
    public func switchToLocal() {
        guard let client = currentClient, playbackMode == .server else { return }
        let fetcher = client.trackFetcher
        if fetcher.queueType == .remote,
           let queue = fetcher.playingQueue, !queue.tracks.isEmpty, !queue.isPaused,
           let server = fetcher.queues[.remote]
        {
            Task {
                do {
                    _ = try await server.pausePlaying()
                } catch {
                    fetcher.report("Couldn't pause the server", error)
                }
            }
        }
        rememberCurrentPlayLocal()
        fetcher.useLocalContentOnly = true
        // offline mode always plays local, so force the queue too
        try? fetcher.watch(queue: .local)
    }

    // Go back to a server and wait for the outcome. No-op if already in server
    // mode. Pauses local playback, tries the remembered server directly, and on
    // failure falls back to a full scan; if nothing answers the client ends up
    // local with serverAvailability == .unavailable (when autoFallbackToLocal).
    @discardableResult
    public func switchToServer() async -> PlaybackMode {
        guard playbackMode == .local else { return playbackMode }
        searchFailure = nil
        if let local = currentClient?.trackFetcher.queues[.local] as? AsyncAudioPlayer,
           local.player.playingTrack != nil, !local.isPaused
        {
            _ = try? await local.pausePlaying()
        }
        cancelAll()
        generation += 1
        let gen = generation
        serverAvailability = .searching
        if let url = lastServerURL, let token = lastServerToken {
            state = .connecting
            let ok = await serverProbe(url, token)
            guard gen == generation else { return playbackMode }
            if ok {
                connect(toURL: url, token: token, serverID: lastServerID, gen: gen)
                return playbackMode
            }
            Log.i("remembered server \(url) didn't answer; scanning")
        }
        start()
        return await awaitSettled(timeout: 25)
    }

    // Wait until the state leaves .searching/.connecting (or the timeout passes),
    // then report the mode. Pairing counts as settled: the user has to act.
    @discardableResult
    public func awaitSettled(timeout: TimeInterval) async -> PlaybackMode {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            switch state {
            case .searching, .connecting: break
            default: return playbackMode
            }
            try? await Task.sleep(for: .milliseconds(100))
        }
        return playbackMode
    }

    // Stop searching and run from locally-cached tracks only (offline mode).
    public func goOffline() {
        cancelAll()
        generation += 1
        makeLocalClient(gen: generation)
    }

    // Build a client with no server, backed only by the local track cache.
    private func makeLocalClient(gen: Int, restoring: RuntimeState? = nil) {
        guard gen == self.generation else { return }
        currentClient?.shutdown()   // before the new client restores the saved state
        clientSerial += 1
        // An empty server URL means the (unused) server calls just fail quietly;
        // everything the client shows comes from the on-device cache instead.
        let client = Client(serverURL: "", token: Self.loopbackToken, initialQueueType: .local,
                            restoring: restoring, environment: environment)
        try? client.trackFetcher.watch(queue: .local)  // offline always plays local
        client.trackFetcher.useLocalContentOnly = true
        self.currentClient = client
        self.state = .connected(client)
        Log.i("offline mode: no server found, playing locally cached tracks only")
    }

    // Bypass discovery and connect to a host the user typed in.
    public func connectManually(toHost host: String, port: Int) {
        cancelAll()
        generation += 1
        let gen = generation
        let trimmed = host.trimmingCharacters(in: .whitespaces)
        let urlString: String
        if trimmed.hasPrefix("http://") || trimmed.hasPrefix("https://") {
            urlString = trimmed
        } else {
            urlString = "http://\(trimmed):\(port)"
        }
        state = .connecting
        serverAvailability = .searching
        searchFailure = nil
        verify(urlString: urlString, serverID: .address(urlString), gen: gen)
    }

    // MARK: - loopback

    // Probe a daemon on this machine. On success connect immediately (loopback is
    // trusted, no pairing); on any failure fall back to Bonjour discovery.
    private func probeLoopback(gen: Int) {
        let urlString = "http://127.0.0.1:\(loopbackPort)"
        // /queue: same auth gate as everything else, tiny body (/tracks would
        // download the entire catalog just to learn the status code)
        guard let url = URL(string: "\(urlString)/queue") else {
            startBonjour(gen: gen)
            return
        }
        var request = URLRequest(url: url)
        request.timeoutInterval = 2.0   // keep the fall-through to WiFi snappy
        Task { [weak self] in
            guard let self else { return }
            var response: URLResponse?
            do {
                (_, response) = try await self.environment.session.data(for: request)
            } catch {
                response = nil
            }
            guard gen == self.generation else { return }
            if let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) {
                Log.i("found a local daemon at 127.0.0.1:\(self.loopbackPort)")
                self.connect(toURL: urlString, token: Self.loopbackToken, gen: gen)
            } else {
                Log.i("no local daemon; browsing the WiFi for a server")
                self.startBonjour(gen: gen)
            }
        }
    }

    // MARK: - Bonjour discovery

    private func startBonjour(gen: Int) {
        guard gen == self.generation else { return }
        state = .searching

        let browser = NWBrowser(for: .bonjour(type: serviceType, domain: nil), using: .tcp)
        self.browser = browser

        // NWBrowser delivers these on .main, so at runtime this is an immediate
        // same-thread resumption, not a real dispatch hop — but the compiler still
        // requires an explicit hop back to the main actor (see the class doc comment).
        browser.stateUpdateHandler = { [weak self] browserState in
            Task { @MainActor in
                guard let self, gen == self.generation else { return }
                if case .failed(let error) = browserState {
                    self.fail("Couldn't search the local network: \(error.localizedDescription)", gen: gen)
                }
            }
        }

        browser.browseResultsChangedHandler = { [weak self] results, _ in
            Task { @MainActor in
                guard let self, gen == self.generation, !self.hasResolved else { return }
                guard let result = results.first else { return }
                self.hasResolved = true
                self.resolve(result.endpoint, gen: gen)
            }
        }

        browser.start(queue: .main)

        // if nothing shows up in time, stop spinning and tell the user
        let timeout = searchTimeout
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(timeout))
            guard let self, gen == self.generation else { return }
            if case .searching = self.state {
                self.fail("Couldn't find a DJukebox server on your WiFi network. "
                          + "Make sure the server is running on the same network.", gen: gen)
            }
        }
    }

    private func resolve(_ endpoint: NWEndpoint, gen: Int) {
        state = .connecting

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
        self.probe = connection
        // delivered on .main, so at runtime this is an immediate same-thread
        // resumption, not a real dispatch hop — but the compiler still requires
        // an explicit hop back to the main actor (see the class doc comment).
        connection.stateUpdateHandler = { [weak self] connectionState in
            Task { @MainActor in
                guard let self, gen == self.generation else { return }
                switch connectionState {
                case .ready:
                    if let remote = connection.currentPath?.remoteEndpoint,
                       case let .hostPort(host, port) = remote {
                        let urlString = self.urlString(host: host, port: port)
                        connection.cancel()
                        self.probe = nil
                        let serverID = ServerID(endpoint: endpoint) ?? .address(urlString)
                        self.verify(urlString: urlString, serverID: serverID, gen: gen)
                    } else {
                        connection.cancel()
                        self.fail("Found a DJukebox server but couldn't resolve its address.", gen: gen)
                    }
                case .failed(let error):
                    connection.cancel()
                    self.fail("Found a DJukebox server but couldn't connect: \(error.localizedDescription)", gen: gen)
                default:
                    break
                }
            }
        }
        connection.start(queue: .main)

        // The searchTimeout watchdog only fires while state is .searching, and we
        // just moved to .connecting — a probe with no viable candidate (e.g. the
        // service resolves to no IPv4 address) sits in .preparing/.waiting forever
        // without ever reaching .failed. Give the probe its own deadline so
        // fail()'s offline fallback still happens. Reuse the browse-phase budget:
        // a working-but-slow connect (mDNS retransmit backoff on lossy WiFi, a
        // sleeping server waking on demand) can legitimately need well over 5s.
        let timeout = searchTimeout
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(timeout))
            guard let self, gen == self.generation, self.probe === connection else { return }
            connection.cancel()
            self.probe = nil
            self.fail("Found a DJukebox server but couldn't connect to it.", gen: gen)
        }
    }

    private func urlString(host: NWEndpoint.Host, port: NWEndpoint.Port) -> String {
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
    private func stripZone(_ host: String) -> String {
        guard let pct = host.firstIndex(of: "%") else { return host }
        return String(host[..<pct])
    }

    // MARK: - verify / pair / connect

    // Confirm a WiFi server answers and that we're allowed in. Uses the token this
    // server issued, if this device has one. A 401 (or no token) means we need to pair.
    // /queue is gated by the same header auth as everything else but its response
    // is tiny — /tracks (used here previously) returned the entire multi-megabyte
    // catalog just to learn the status code, adding seconds to every startup.
    func verify(urlString: String, serverID: ServerID, gen: Int) {
        guard let url = URL(string: "\(urlString)/queue") else {
            self.fail("\(urlString) is not a valid server address.", gen: gen)
            return
        }
        let token = environment.pairingStore.token(for: serverID)
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        if let token {
            request.setValue(token, forHTTPHeaderField: "Authorization")
        }
        request.timeoutInterval = 8.0
        Task { [weak self] in
            guard let self else { return }
            var response: URLResponse?
            do {
                (_, response) = try await self.environment.session.data(for: request)
            } catch {
                guard gen == self.generation else { return }
                self.fail("Couldn't reach the DJukebox server: \(error.localizedDescription)", gen: gen)
                return
            }
            guard gen == self.generation else { return }
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            if (200..<300).contains(status), let token = token {
                // our stored token still works
                self.connect(toURL: urlString, token: token, serverID: serverID, gen: gen)
            } else if status == 401 || token == nil {
                // not paired (or token no longer accepted): start pairing
                self.beginPairing(urlString: urlString, serverID: serverID, gen: gen)
            } else {
                self.fail("The DJukebox server refused the connection (HTTP \(status)).", gen: gen)
            }
        }
    }

    // Hand off to the pairing flow. On success we build a real client with the new token.
    func beginPairing(urlString: String, serverID: ServerID? = nil, gen: Int) {
        guard gen == self.generation else { return }
        Log.i("not paired with \(urlString); starting pairing flow")
        let serverID = serverID ?? .address(urlString)
        let pairing = PairingClient(serverURL: urlString, store: environment.pairingStore,
                                    serverID: serverID, session: pairingSession) { [weak self] token in
            guard let self, gen == self.generation else { return }
            self.connect(toURL: urlString, token: token, serverID: serverID, gen: gen)
        }
        self.pairingClient = pairing
        self.state = .needsPairing(pairing)
        pairing.start()
    }

    func connect(toURL urlString: String, token: String, serverID: ServerID? = nil, gen: Int) {
        guard gen == self.generation else { return }
        lastServerURL = urlString
        lastServerToken = token
        lastServerID = serverID ?? .address(urlString)
        serverAvailability = .available
        searchFailure = nil
        // were we offline (i.e. is this a scan/reconnect) before this connection?
        let reconnectingFromOffline = currentClient?.trackFetcher.useLocalContentOnly ?? false
        cancelAll()
        currentClient?.shutdown()   // before the new client restores the saved state
        clientSerial += 1
        let serial = clientSerial
        let serverID = serverID ?? .address(urlString)
        var environment = self.environment
        environment.session = serverSession
        let client = Client(serverURL: urlString,
                            token: token,
                            initialQueueType: self.initialQueueType,
                            restoring: nil,
                            environment: environment,
                            onUnauthorized: { [weak self] in
                                Task { @MainActor in
                                    self?.tokenRejected(by: urlString, serverID: serverID, clientSerial: serial)
                                }
                            },
                            makeLocalTracks: nil)
        // we reached a server, so use it: don't restore a stale offline preference
        if client.trackFetcher.useLocalContentOnly {
            client.trackFetcher.useLocalContentOnly = false
        }
        // coming back from offline via a scan: restore the play-local choice from
        // before we went offline, or default to not playing local if there was none
        if reconnectingFromOffline {
            try? client.trackFetcher.watch(queue: rememberedQueueType ?? .remote)
        }
        rememberedQueueType = nil
        self.currentClient = client
        self.state = .connected(client)
        Log.i("connected to DJukebox server at \(urlString)")
    }

    // The server stopped accepting the connected client's token (401): retire
    // that client and pair again. Ignored once the client has been replaced or
    // has gone offline, and for the further 401s of requests already in flight.
    private func tokenRejected(by urlString: String, serverID: ServerID, clientSerial serial: Int) {
        guard serial == clientSerial,
              let client = currentClient,
              !client.trackFetcher.useLocalContentOnly
        else { return }
        Log.w("\(urlString) no longer accepts this device's token")
        cancelAll()
        generation += 1
        client.shutdown()
        // no client, so the UI shows the pairing screen instead of the old lists
        currentClient = nil
        lastServerURL = nil
        lastServerToken = nil
        lastServerID = nil
        beginPairing(urlString: urlString, serverID: serverID, gen: generation)
    }

    private func fail(_ reason: String, gen: Int) {
        guard gen == self.generation else { return }
        cancelAll()
        serverAvailability = .unavailable
        searchFailure = reason
        if autoFallbackToLocal {
            Log.i("server discovery failed (\(reason)); falling back to local")
            makeLocalClient(gen: gen)
            return
        }
        state = .failed(reason)
        Log.i("server discovery failed: \(reason)")
    }

    private func cancelAll() {
        browser?.cancel(); browser = nil
        probe?.cancel(); probe = nil
        pairingClient?.cancel(); pairingClient = nil
    }
}
