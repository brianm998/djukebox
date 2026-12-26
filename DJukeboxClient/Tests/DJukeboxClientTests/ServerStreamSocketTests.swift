#if os(macOS)
import AppKit
import Network
import Testing
@testable import DJukeboxClient

// A server that hangs up on every connection, so the socket keeps backing off.
private final class RefusingServer: @unchecked Sendable {
    private let listener: NWListener
    private let lock = NSLock()
    private var _count = 0   // guarded by lock

    var count: Int { lock.withLock { _count } }

    init() throws {
        listener = try NWListener(using: .tcp, on: .any)
        listener.newConnectionHandler = { [weak self] connection in
            self?.lock.withLock { self?._count += 1 }
            connection.start(queue: .global())
            connection.cancel()
        }
    }

    func start() async throws -> UInt16 { try await listener.startAndWaitForPort() }

    func stop() { listener.cancel() }

    // Whether `count` connections have arrived within `seconds`.
    func reaches(_ count: Int, within seconds: Double) async throws -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while self.count < count {
            if Date() > deadline { return false }
            try await Task.sleep(for: .milliseconds(10))
        }
        return true
    }
}

// Answers every upgrade request with a 401.
private final class UnauthorizedServer: @unchecked Sendable {
    private let listener: NWListener
    private let connections = Recorder()

    var count: Int { connections.all.count }

    init() throws {
        listener = try NWListener(using: .tcp, on: .any)
        listener.newConnectionHandler = { [connections] connection in
            connections.add("connection")
            connection.start(queue: .global())
            connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { _, _, _, _ in
                let response = "HTTP/1.1 401 Unauthorized\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
                connection.send(content: Data(response.utf8), isComplete: true,
                                completion: .contentProcessed { _ in connection.cancel() })
            }
        }
    }

    func start() async throws -> UInt16 { try await listener.startAndWaitForPort() }

    func stop() { listener.cancel() }
}

// A WebSocket server that sends `messages` to whoever connects.
private final class SendingServer: @unchecked Sendable {
    private let listener: NWListener
    private let lock = NSLock()
    private var connections: [NWConnection] = []   // guarded by lock

    init(messages: [String]) throws {
        let parameters = NWParameters.tcp
        parameters.defaultProtocolStack.applicationProtocols.insert(NWProtocolWebSocket.Options(), at: 0)
        listener = try NWListener(using: parameters, on: .any)
        listener.newConnectionHandler = { [weak self] connection in
            self?.lock.withLock { self?.connections.append(connection) }
            connection.stateUpdateHandler = { state in
                guard case .ready = state else { return }
                for message in messages {
                    let text = NWProtocolWebSocket.Metadata(opcode: .text)
                    let context = NWConnection.ContentContext(identifier: "text", metadata: [text])
                    connection.send(content: Data(message.utf8), contentContext: context,
                                    completion: .idempotent)
                }
            }
            connection.start(queue: .global())
        }
    }

    func start() async throws -> UInt16 { try await listener.startAndWaitForPort() }

    func stop() {
        listener.cancel()
        lock.withLock { connections.forEach { $0.cancel() } }
    }
}

private final class Recorder: @unchecked Sendable {
    private let lock = NSLock()
    private var _all: [String] = []   // guarded by lock

    var all: [String] { lock.withLock { _all } }
    func add(_ entry: String) { lock.withLock { _all.append(entry) } }
}

private extension NWListener {
    func startAndWaitForPort() async throws -> UInt16 {
        start(queue: .global())
        while (port?.rawValue ?? 0) == 0 {
            try await Task.sleep(for: .milliseconds(10))
        }
        return port!.rawValue
    }
}

@Suite(.serialized) struct ServerStreamSocketTests {
    // Connects and waits until the socket is sitting out a 4s delay (after
    // failures at about 0s, 1s and 3s).
    private func backedOff() async throws -> (RefusingServer, ServerStreamSocket) {
        let server = try RefusingServer()
        let port = try await server.start()
        let socket = try #require(ServerStreamSocket(baseURL: "http://127.0.0.1:\(port)", token: "t"))
        await socket.connect()
        #expect(try await server.reaches(3, within: 10))
        try await Task.sleep(for: .milliseconds(300))
        return (server, socket)
    }

    @Test func returningToTheForegroundReconnectsAtOnce() async throws {
        let (server, socket) = try await backedOff()
        NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: nil)
        #expect(try await server.reaches(4, within: 1.5))
        // and the backoff starts over: the next retry is 1s away, not 8s
        #expect(try await server.reaches(5, within: 2.5))
        await socket.disconnect()
        server.stop()
    }

    @Test func theNetworkComingBackReconnectsAtOnce() async throws {
        let (server, socket) = try await backedOff()
        await socket.networkChanged(available: false)
        await socket.networkChanged(available: true)
        #expect(try await server.reaches(4, within: 1.5))
        await socket.disconnect()
        server.stop()
    }

    @Test func aRejectedTokenIsReportedOnceAndNotRetried() async throws {
        let server = try UnauthorizedServer()
        let port = try await server.start()
        let reports = Recorder()
        // built outside #require: the macro's expansion drops the closure's @Sendable
        let made = ServerStreamSocket(baseURL: "http://127.0.0.1:\(port)", token: "t",
                                      onUnauthorized: { reports.add("401") })
        let socket = try #require(made)
        await socket.connect()
        let deadline = Date().addingTimeInterval(10)
        while reports.all.isEmpty && Date() < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        // neither the backoff (1s) nor the network coming back tries again
        await socket.networkChanged(available: false)
        await socket.networkChanged(available: true)
        try await Task.sleep(for: .milliseconds(2500))
        #expect(reports.all == ["401"])
        #expect(server.count == 1)
        await socket.disconnect()
        server.stop()
    }

    @Test(.timeLimit(.minutes(1))) func anUndecodableFrameIsLoggedAndLaterFramesArrive() async throws {
        let server = try SendingServer(messages: ["not json", "{}", #"{"type":"queue"}"#])
        let port = try await server.start()
        let warnings = Recorder()
        let made = ServerStreamSocket(baseURL: "http://127.0.0.1:\(port)", token: "t",
                                      onUnauthorized: nil,
                                      logWarning: { warnings.add($0) })
        let socket = try #require(made)
        await socket.connect()
        var types: [String] = []
        for await frame in socket.frames {
            types.append(frame.type)
            if frame.type == "queue" { break }
        }
        #expect(types == [StreamFrame.connectedType, "queue"])
        // two bad frames, one warning
        #expect(warnings.all.count == 1)
        #expect(warnings.all.first?.contains("decode") == true)
        await socket.disconnect()
        server.stop()
    }
}
#endif
