import Vapor

/// Vapor's HTTP server, plus a call to `announce` with the bound port after each
/// successful start. A lifecycle handler can't do this: they all run before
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
        if let port = base.localAddress?.port { announce(port) }
    }
}
