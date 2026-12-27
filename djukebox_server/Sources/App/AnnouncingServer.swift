import DJukeboxCommon
import NIOCore
import Vapor

/// Vapor's HTTP server, plus a call to `announce` with the bound port after each
/// successful start that other machines can reach. A lifecycle handler can't do this: they all run before
/// `serve` reads its options and binds. Shutting down closes the /stream sockets
/// first, or the server would wait out its 10 s timeout for them.
struct AnnouncingServer: Server {
    let base: HTTPServer
    let announce: @Sendable (Int) -> Void
    let streamSockets: StreamSockets

    var onShutdown: EventLoopFuture<Void> { base.onShutdown }

    @available(*, noasync, message: "Use the async start() method instead.")
    func start(address: BindAddress?) throws {
        try base.start(address: address)
        announceBoundPort()
    }

    func start(address: BindAddress?) async throws {
        try await base.start(address: address)
        announceBoundPort()
    }

    @available(*, noasync, message: "Use the async shutdown() method instead.")
    func shutdown() {
        streamSockets.closeAll()
        base.shutdown()
    }

    func shutdown() async {
        streamSockets.closeAll()
        await base.shutdown()
    }

    // nil for a unix domain socket, which there is nothing to announce for
    private func announceBoundPort() {
        guard let address = base.localAddress, let port = address.port else { return }
        if isLoopbackOnly(address) {
            Log.i("accepting connections from this Mac only; not advertising on the network")
        } else {
            announce(port)
        }
    }
}

/// Whether a server bound to `address` is out of reach of other machines:
/// 127.0.0.0/8 or ::1.
func isLoopbackOnly(_ address: SocketAddress) -> Bool {
    guard let ip = address.ipAddress else { return false }
    switch address.protocol {
    case .inet: return ip.hasPrefix("127.")
    case .inet6: return ip == "::1"
    default: return false
    }
}
