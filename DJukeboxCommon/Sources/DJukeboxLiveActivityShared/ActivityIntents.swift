import Foundation

/// Implemented by the app (ticket D); the extension process never sets it.
public protocol LiveActivityActionHandling: Sendable {
    func playPause() async
    func stop() async
    func setMode(local: Bool) async
    func refresh() async
}

public enum LiveActivityActionRegistry {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var _handler: (any LiveActivityActionHandling)?

    public static var handler: (any LiveActivityActionHandling)? {
        get { lock.lock(); defer { lock.unlock() }; return _handler }
        set { lock.lock(); defer { lock.unlock() }; _handler = newValue }
    }
}

#if os(iOS)
import AppIntents

public struct PlayPauseIntent: LiveActivityIntent {
    public static var title: LocalizedStringResource { "Play / Pause" }
    public init() {}
    public func perform() async throws -> some IntentResult {
        await LiveActivityActionRegistry.handler?.playPause()
        return .result()
    }
}

public struct StopIntent: LiveActivityIntent {
    public static var title: LocalizedStringResource { "Stop" }
    public init() {}
    public func perform() async throws -> some IntentResult {
        await LiveActivityActionRegistry.handler?.stop()
        return .result()
    }
}

public struct RefreshIntent: LiveActivityIntent {
    public static var title: LocalizedStringResource { "Refresh" }
    public init() {}
    public func perform() async throws -> some IntentResult {
        await LiveActivityActionRegistry.handler?.refresh()
        return .result()
    }
}

/// Switches playback to local (`toLocal == true`) or to the server.
public struct ToggleModeIntent: LiveActivityIntent {
    public static var title: LocalizedStringResource { "Switch Server / Local" }

    @Parameter(title: "Local")
    public var toLocal: Bool

    public init() { self.toLocal = false }
    public init(toLocal: Bool) { self.toLocal = toLocal }

    public func perform() async throws -> some IntentResult {
        await LiveActivityActionRegistry.handler?.setMode(local: toLocal)
        return .result()
    }
}
#endif
