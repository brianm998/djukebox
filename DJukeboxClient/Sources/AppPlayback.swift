#if os(iOS)
import Foundation
import Combine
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
    // moves the queue between this device and the server
    public private(set) lazy var queueTransfers = QueueTransferControl(browser: browser)
    private var started = false
    // True while a CarPlay scene is connected.
    @Published public private(set) var isCarPlayConnected = false
    private var carPlayClients: AnyCancellable?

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
        browser.startAtLaunch(savedState: RuntimeState.saved(defaultPlayingQueue: .local,
                                                          from: browser.environment.runtimeStateURL))
    }

    public func appBecameActive() {
#if canImport(ActivityKit)
        liveActivity?.appBecameActive()
#endif
    }

    // CarPlay connected: play on the phone. `attach` gets each client to show,
    // including ones that connect or replace it later in the drive.
    public func carPlayConnected(attach: @escaping @MainActor (Client) -> Void) {
        PlaybackLog.shared.record("carplay connected")
        isCarPlayConnected = true
        queueTransfers.carPlayConnected()
        ensureStarted()
        carPlayClients = followClientsForCarPlay(of: browser, attach: attach)
    }

    public func carPlayDisconnected() {
        PlaybackLog.shared.record("carplay disconnected")
        isCarPlayConnected = false
        carPlayClients = nil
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
