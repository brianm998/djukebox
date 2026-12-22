import Foundation
import DJukeboxCommon

// Keeps the server's copy of the Live Activity push tokens right. While the app
// is suspended in server mode the server updates the lock screen over APNs; in
// Local mode (or once the activity has ended) it must not, so the token is taken
// off the server. Platform neutral (no ActivityKit) so it is unit-testable.
@MainActor
final class LiveActivityTokenRelay {
    private var server: (any LiveActivityTokenServing)?
    // activity id -> latest hex push token
    private var tokens: [String: String] = [:]
    private var isLocal = false

    var knownActivityIDs: [String] { Array(tokens.keys) }

    // A (new) push token for an activity.
    func tokenUpdated(activityId: String, token: String) async {
        tokens[activityId] = token
        await register(activityId)
    }

    // The browser connected to a server (or lost it): send every token again.
    func serverChanged(_ server: (any LiveActivityTokenServing)?) async {
        self.server = server
        guard !isLocal else { return }
        for id in tokens.keys.sorted() { await register(id) }
    }

    // Switching to Local takes the tokens off the server so it stops overwriting
    // local-mode state; switching back puts them there again.
    func modeChanged(local: Bool) async {
        guard local != isLocal else { return }
        isLocal = local
        if local {
            for id in tokens.keys.sorted() { await unregister(id) }
        } else {
            for id in tokens.keys.sorted() { await register(id) }
        }
    }

    func activityEnded(activityId: String) async {
        tokens[activityId] = nil
        await unregister(activityId)
    }

    private func register(_ id: String) async {
        guard !isLocal, let server, let token = tokens[id] else { return }
        do {
            try await server.registerLiveActivityToken(activityId: id, token: token)
        } catch {
            Log.w("live activity: could not register push token: \(error)")
        }
    }

    private func unregister(_ id: String) async {
        guard let server else { return }
        do {
            try await server.deleteLiveActivityToken(activityId: id)
        } catch {
            Log.w("live activity: could not remove push token: \(error)")
        }
    }
}
