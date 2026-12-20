#if os(iOS)
import Foundation
import DJukeboxCommon
import DJukeboxLiveActivityShared

// Process-wide owner of the server connection. An App Intent can launch the
// app in the background without any scene, so the browser can't live in a view.
@MainActor
public final class AppPlayback: ObservableObject {
    public static let shared = AppPlayback()

    public let browser = ServerBrowser(autoFallbackToLocal: true, autoResumeOffline: true)
#if canImport(ActivityKit)
    public private(set) var liveActivity: LiveActivityCoordinator?
#endif
    private var started = false
    // True while a CarPlay scene is connected.
    public private(set) var isCarPlayConnected = false
    private var carPlayTask: Task<Void, Never>?

    private init() {
#if canImport(ActivityKit)
        liveActivity = LiveActivityCoordinator(browser: browser)
#endif
        // So a lock-screen button tap that cold-launches the app in the
        // background finds a handler (the extension process never sets this).
        LiveActivityActionRegistry.handler = LiveActivityActions(
            browser: browser,
            fetcherProvider: { [unowned self] in
                await self.connectedClient(timeout: 20)?.trackFetcher
            },
            didAct: { [unowned self] in
#if canImport(ActivityKit)
                self.liveActivity?.refreshNow()
#endif
            })
    }

    public func ensureStarted() {
        guard !started else { return }
        started = true
        browser.startAtLaunch(savedState: RuntimeState.saved(defaultPlayingQueue: .local))
    }

    public func appBecameActive() {
#if canImport(ActivityKit)
        liveActivity?.appBecameActive()
#endif
    }

    // CarPlay connected: play on the phone. If no client is up yet (startup or
    // the Bonjour fallback is still running), apply it once one arrives, as
    // long as CarPlay is still connected.
    public func carPlayConnected() {
        isCarPlayConnected = true
        ensureStarted()
        carPlayTask?.cancel()
        carPlayTask = Task { [weak self] in
            while let self, self.isCarPlayConnected, !Task.isCancelled {
                if let client = await self.connectedClient(timeout: 30) {
                    guard self.isCarPlayConnected, !Task.isCancelled else { return }
                    DJukeboxClient.carPlayDidConnect(client.trackFetcher)
                    return
                }
            }
        }
    }

    public func carPlayDisconnected() {
        isCarPlayConnected = false
        carPlayTask?.cancel()
        carPlayTask = nil
    }

    // Waits until a client is connected, or nil after `timeout` seconds.
    public func connectedClient(timeout: TimeInterval) async -> Client? {
        ensureStarted()
        let start = Date()
        let deadline = start.addingTimeInterval(timeout)
        func noteWait() {
            let waited = Date().timeIntervalSince(start)
            if waited > 5 { Log.w("waited \(Int(waited))s for a connected client") }
        }
        while Date() < deadline {
            if case .connected(let client) = browser.state { noteWait(); return client }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        noteWait()
        if case .connected(let client) = browser.state { return client }
        return nil
    }
}
#endif
