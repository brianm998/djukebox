import Foundation
#if os(iOS)
import UIKit
#endif

// A background task that keeps the app alive between two tracks: once audio
// stops, iOS may suspend a background app.

public struct BackgroundTaskToken: Hashable, Sendable {
    let rawValue: Int
}

public protocol BackgroundTaskProviding: Sendable {
    // nil if no task could be started. onExpire is called if the system runs out
    // of patience, and must end the task.
    @MainActor func begin(name: String,
                          onExpire: @escaping @MainActor @Sendable () -> Void) -> BackgroundTaskToken?
    @MainActor func end(_ token: BackgroundTaskToken)
}

// UIApplication's background tasks; does nothing where there is no such thing.
public struct SystemBackgroundTasks: BackgroundTaskProviding {
    public init() {}

    public func begin(name: String,
                      onExpire: @escaping @MainActor @Sendable () -> Void) -> BackgroundTaskToken? {
        #if os(iOS)
        let id = UIApplication.shared.beginBackgroundTask(withName: name, expirationHandler: onExpire)
        return id == .invalid ? nil : BackgroundTaskToken(rawValue: id.rawValue)
        #else
        return nil
        #endif
    }

    public func end(_ token: BackgroundTaskToken) {
        #if os(iOS)
        UIApplication.shared.endBackgroundTask(UIBackgroundTaskIdentifier(rawValue: token.rawValue))
        #endif
    }
}

// The one task open for a track change. The expiry handler keeps this object
// alive, so the task is ended even if its player is gone by then.
@MainActor
final class AdvanceHold {
    private let tasks: BackgroundTaskProviding
    private var token: BackgroundTaskToken?

    nonisolated init(tasks: BackgroundTaskProviding) {
        self.tasks = tasks
    }

    func open() {
        close()
        token = tasks.begin(name: "DJukeboxAdvanceTrack") { self.close() }
    }

    // leaves a task that is already open alone
    func openIfClosed() {
        if token == nil { open() }
    }

    // does nothing if no task is open, so a task is never ended twice
    func close() {
        guard let open = token else { return }
        token = nil
        tasks.end(open)
    }
}
