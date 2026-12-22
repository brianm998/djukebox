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

    func start() async throws -> UInt16 {
        listener.start(queue: .global())
        while (listener.port?.rawValue ?? 0) == 0 {
            try await Task.sleep(for: .milliseconds(10))
        }
        return listener.port!.rawValue
    }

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
}
#endif
