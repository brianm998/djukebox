import Foundation
import DJukeboxCommon

// Keeps the server's copy of the Live Activity push tokens right. While the app
// is suspended in server mode the server updates the lock screen over APNs; in
// Local mode (or once the activity has ended) it must not, so the token is taken
// off the server. A registration or removal that fails is retried with backoff.
// Platform neutral (no ActivityKit) so it is unit-testable.
@MainActor
final class LiveActivityTokenRelay {
    private var server: (any LiveActivityTokenServing)?
    // activity id -> latest hex push token
    private var tokens: [String: String] = [:]
    private var isLocal = false
    // activity id -> the task retrying its failed registration
    private var retries: [String: Task<Void, Never>] = [:]
    // activity ids whose token the server has yet to confirm removing
    private var pendingRemovals: Set<String> = []
    // activity id -> the task retrying its failed removal
    private var removalRetries: [String: Task<Void, Never>] = [:]
    private let sleep: @Sendable (Duration) async throws -> Void

    static let firstRetryDelay = Duration.seconds(1)
    static let maxRetryDelay = Duration.seconds(60)

    init(sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }) {
        self.sleep = sleep
    }

    var knownActivityIDs: [String] { Array(tokens.keys) }

    // A (new) push token for an activity.
    func tokenUpdated(activityId: String, token: String) async {
        tokens[activityId] = token
        await register(activityId)
    }

    // The browser connected to a server (or lost it): send every token again.
    // Repeats for the same server object are ignored; its retries are still running.
    func serverChanged(_ server: (any LiveActivityTokenServing)?) async {
        guard server !== self.server else { return }
        self.server = server
        cancelRetries()
        for id in pendingRemovals.sorted() where pendingRemovals.contains(id) { await unregister(id) }
        guard !isLocal else { return }
        for id in tokens.keys.sorted() { await register(id) }
    }

    // Switching to Local takes the tokens off the server so it stops overwriting
    // local-mode state; switching back puts them there again.
    func modeChanged(local: Bool) async {
        guard local != isLocal else { return }
        isLocal = local
        cancelRetries()
        // An ended activity has no token, only a removal still to be confirmed.
        for id in Set(tokens.keys).union(pendingRemovals).sorted() {
            if !isLocal && tokens[id] != nil {
                await register(id)
            } else if tokens[id] != nil || pendingRemovals.contains(id) {
                await unregister(id)
            }
        }
    }

    func activityEnded(activityId: String) async {
        tokens[activityId] = nil
        retries.removeValue(forKey: activityId)?.cancel()
        await unregister(activityId)
    }

    // Returns once no retry is pending, for tests.
    func waitForRetries() async {
        for task in Array(removalRetries.values) { await task.value }
        for task in Array(retries.values) { await task.value }
    }

    private func register(_ id: String) async {
        retries.removeValue(forKey: id)?.cancel()
        // A new POST supersedes a removal still waiting to be sent.
        if !isLocal {
            removalRetries.removeValue(forKey: id)?.cancel()
            pendingRemovals.remove(id)
        }
        if await !attemptRegistration(id) { scheduleRetry(id) }
    }

    // false if it failed and is still wanted.
    private func attemptRegistration(_ id: String) async -> Bool {
        guard !isLocal, let server, let token = tokens[id] else { return true }
        do {
            try await server.registerLiveActivityToken(activityId: id, token: token)
        } catch {
            Log.w("live activity: could not register push token: \(error)")
            return isLocal || tokens[id] == nil
        }
        // Local mode or the activity's end may have overtaken the request.
        if isLocal || tokens[id] == nil { await unregister(id) }
        return true
    }

    private func scheduleRetry(_ id: String) {
        retries[id]?.cancel()
        retries[id] = retrying { await $0.attemptRegistration(id) }
    }

    // Calls attempt, after a doubling delay each time, until it returns true.
    private func retrying(_ attempt: @escaping @MainActor (LiveActivityTokenRelay) async -> Bool) -> Task<Void, Never> {
        Task { [weak self, sleep] in
            var delay = Self.firstRetryDelay
            while true {
                try? await sleep(delay)
                guard !Task.isCancelled, let self else { return }
                if await attempt(self) { return }
                delay = min(delay * 2, Self.maxRetryDelay)
            }
        }
    }

    private func cancelRetries() {
        for task in retries.values { task.cancel() }
        retries = [:]
        for task in removalRetries.values { task.cancel() }
        removalRetries = [:]
    }

    private func unregister(_ id: String) async {
        pendingRemovals.insert(id)
        // with no server it stays pending until one connects
        guard server != nil else { return }
        if await !attemptRemoval(id) { scheduleRemoval(id) }
    }

    // false if it failed and is still wanted.
    private func attemptRemoval(_ id: String) async -> Bool {
        guard pendingRemovals.contains(id), let server else { return true }
        do {
            try await server.deleteLiveActivityToken(activityId: id)
        } catch {
            Log.w("live activity: could not remove push token: \(error)")
            return !pendingRemovals.contains(id)
        }
        pendingRemovals.remove(id)
        // Server mode may have overtaken the request, which then undid its POST.
        if !isLocal && tokens[id] != nil {
            // we may be that task: don't let register() cancel the POST with it
            removalRetries[id] = nil
            await register(id)
        }
        return true
    }

    private func scheduleRemoval(_ id: String) {
        removalRetries[id]?.cancel()
        removalRetries[id] = retrying { await $0.attemptRemoval(id) }
    }
}
