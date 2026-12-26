import Foundation
import Network
import DJukeboxCommon
#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

// One frame off the server's /stream WebSocket. Exactly one payload is set,
// selected by `type`. Mirrors the server's StreamFrame. Public: the owner
// (Client) now consumes these directly off ServerStreamSocket.frames instead
// of via internal-only callback closures.
public struct StreamPositionFrame: Decodable, Sendable {
    public let position: TimeInterval?
    public let duration: TimeInterval?
}

public struct StreamFrame: Decodable, Sendable {
    public let type: String
    public let levels: AudioLevels?
    public let queue: PlayingQueue?
    public let position: StreamPositionFrame?
    public let history: PlayingHistory?

    // made by ServerStreamSocket itself, never sent by the server
    static let connectedType = "connected"
}

// Client end of the server's /stream WebSocket: instead of polling /levels,
// /queue and /history, we hold one connection open and receive pushed frames.
// The server only sends while something changes (or, for levels/position, while
// it's actually playing), so an idle connection costs nothing. Owned by Client,
// which routes each frame type to the right consumer (VU monitor, TrackFetcher,
// HistoryFetcher).
//
// Modeled as an actor: connection lifecycle (task/shouldConnect) is confined by
// actor isolation instead of a manual serial DispatchQueue, and frames are
// delivered to the owner via an AsyncStream instead of four @Sendable callbacks.
public actor ServerStreamSocket {
    private let request: URLRequest
    // called when the server answers the upgrade with 401
    private let onUnauthorized: (@Sendable () -> Void)?
    // replaceable so tests can read what was logged
    private let logWarning: @Sendable (String) -> Void
    private var task: URLSessionWebSocketTask?
    private var shouldConnect = false

    // Seconds to wait before the next reconnect: doubles after each failure up
    // to the cap, and drops back once a message arrives.
    private var retryDelay = initialRetryDelay
    private static let initialRetryDelay: Double = 1
    private static let maxRetryDelay: Double = 60

    // The read loop (spawned by connect(), cancelled by disconnect()/deinit).
    // Held so disconnect() can stop it deterministically before tearing down
    // the underlying WebSocket task.
    private var readLoopTask: Task<Void, Never>?

    // Watch for reasons not to sit out the backoff delay; live while connected.
    private var foregroundTask: Task<Void, Never>?
    private var pathTask: Task<Void, Never>?
    private var networkAvailable = true

    // Frames are delivered here; the owner (Client) consumes them with
    // `for await`. A "drop the meter to rest" frame (levels: .unavailable) is
    // pushed on disconnect/failure, replacing the old direct onLevels? call.
    public nonisolated let frames: AsyncStream<StreamFrame>
    private let continuation: AsyncStream<StreamFrame>.Continuation

    // Builds the ws(s):// URL from the http(s):// server URL. Fails (→ nil) when
    // there's no real host — e.g. the offline/local-only client.
    public init?(baseURL: String, token: String,
                 onUnauthorized: (@Sendable () -> Void)? = nil) {
        self.init(baseURL: baseURL, token: token, onUnauthorized: onUnauthorized,
                  logWarning: { Log.w($0) })
    }

    init?(baseURL: String, token: String,
          onUnauthorized: (@Sendable () -> Void)?,
          logWarning: @escaping @Sendable (String) -> Void) {
        guard var comps = URLComponents(string: baseURL),
              let host = comps.host, !host.isEmpty else { return nil }
        comps.scheme = (comps.scheme == "https") ? "wss" : "ws"
        let base = comps.path.hasSuffix("/") ? String(comps.path.dropLast()) : comps.path
        comps.path = base + "/stream"
        guard let url = comps.url else { return nil }
        var req = URLRequest(url: url)
        req.setValue(token, forHTTPHeaderField: "Authorization")
        self.request = req
        self.onUnauthorized = onUnauthorized
        self.logWarning = logWarning
        (self.frames, self.continuation) = AsyncStream.makeStream(of: StreamFrame.self)
    }

    // Open the connection (idempotent) and keep it open, reconnecting if dropped.
    public func connect() {
        guard !shouldConnect else { return }
        shouldConnect = true
        retryDelay = Self.initialRetryDelay
        openIfNeeded()
        watchForeground()
        watchNetwork()
    }

    // Close the connection and stop reconnecting.
    public func disconnect() {
        shouldConnect = false
        foregroundTask?.cancel()
        foregroundTask = nil
        pathTask?.cancel()
        pathTask = nil
        readLoopTask?.cancel()
        readLoopTask = nil
        task?.cancel(with: .goingAway, reason: nil)
        task = nil
        continuation.yield(unavailableFrame)
    }

    // Connect now with a fresh backoff instead of waiting out the delay. A socket
    // that looks open is kept unless `replacingOpenSocket`: after a suspension or
    // a network change it may be dead without having noticed yet.
    private func reconnectNow(replacingOpenSocket: Bool) {
        guard shouldConnect else { return }
        retryDelay = Self.initialRetryDelay
        guard replacingOpenSocket || task == nil else { return }
        readLoopTask?.cancel()
        task?.cancel(with: .goingAway, reason: nil)
        task = nil
        openIfNeeded()
    }

    // iOS suspends a backgrounded app, so its socket is replaced on the way back.
    // A mac app keeps running: activating it only cuts a pending delay short.
    private func watchForeground() {
#if os(iOS)
        let name = UIApplication.willEnterForegroundNotification
        let replace = true
#elseif os(macOS)
        let name = NSApplication.didBecomeActiveNotification
        let replace = false
#endif
        // subscribed here, not inside the task, so no post can slip past
        let posts = NotificationCenter.default.notifications(named: name).map { _ in }
        foregroundTask = Task { [weak self] in
            for await _ in posts {
                await self?.reconnectNow(replacingOpenSocket: replace)
            }
        }
    }

    private func watchNetwork() {
        networkAvailable = true
        let monitor = NWPathMonitor()
        let updates = AsyncStream<Bool> { updates in
            monitor.pathUpdateHandler = { updates.yield($0.status == .satisfied) }
            updates.onTermination = { _ in monitor.cancel() }
            monitor.start(queue: .global(qos: .utility))
        }
        pathTask = Task { [weak self] in
            for await available in updates {
                await self?.networkChanged(available: available)
            }
        }
    }

    // Internal for tests.
    func networkChanged(available: Bool) {
        let returned = available && !networkAvailable
        networkAvailable = available
        if returned { reconnectNow(replacingOpenSocket: true) }
    }

    deinit {
        foregroundTask?.cancel()
        pathTask?.cancel()
        continuation.finish()
    }

    private func openIfNeeded() {
        guard shouldConnect, task == nil else { return }
        let t = URLSession.shared.webSocketTask(with: request)
        // The default incoming-message cap is 1 MB; a full playing queue can exceed
        // that, and rejecting a frame tears down the whole connection. Give it ample
        // headroom (history is now pushed incrementally, so frames stay small).
        t.maximumMessageSize = 16 * 1024 * 1024
        task = t
        // the token travels in a header, so the URL is safe to log
        Log.i("ServerStreamSocket: connecting to \(request.url?.absoluteString ?? "?")")
        t.resume()
        readLoopTask = Task { [weak self] in
            await self?.readLoop(on: t)
        }
    }

    // Runs on the actor. Replaces the old recursive `t.receive { }` callback
    // chain with a plain loop over the async receive() API.
    private func readLoop(on t: URLSessionWebSocketTask) async {
        var announced = false
        var loggedDecodeFailure = false
        while shouldConnect && task === t {
            do {
                let message = try await t.receive()
                retryDelay = Self.initialRetryDelay
                // the server speaks first, so this is when we know we're
                // (re)connected; the owner fetches what it missed
                if !announced, task === t {
                    announced = true
                    continuation.yield(StreamFrame(type: StreamFrame.connectedType, levels: nil,
                                                   queue: nil, position: nil, history: nil))
                }
                if case .string(let text) = message {
                    do {
                        continuation.yield(try JSONDecoder().decode(StreamFrame.self,
                                                                    from: Data(text.utf8)))
                    } catch {
                        // once per connection: a wire mismatch repeats on every push
                        if !loggedDecodeFailure {
                            loggedDecodeFailure = true
                            logWarning("ServerStreamSocket: can't decode a frame: \(error)")
                        }
                    }
                }
            } catch {
                guard task === t else { return }   // superseded by a newer connection
                // the token was rejected: retrying with it can't succeed
                if (t.response as? HTTPURLResponse)?.statusCode == 401 {
                    Log.w("ServerStreamSocket: the server rejected this device's token")
                    disconnect()
                    onUnauthorized?()
                    return
                }
                task = nil
                continuation.yield(unavailableFrame)   // drop the meter to rest
                if shouldConnect {
                    let delay = retryDelay
                    retryDelay = min(delay * 2, Self.maxRetryDelay)
                    Log.i("ServerStreamSocket: connection failed (\(error.localizedDescription)), retrying in \(delay)s")
                    try? await Task.sleep(for: .seconds(delay))
                    // disconnect() cancels us; any later connect() opens its own
                    guard shouldConnect, !Task.isCancelled else { return }
                    openIfNeeded()
                }
                return
            }
        }
    }

    private var unavailableFrame: StreamFrame {
        StreamFrame(type: "levels", levels: .unavailable, queue: nil, position: nil, history: nil)
    }
}
