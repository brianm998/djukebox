import Foundation
import Vapor
import DJukeboxCommon
import DJukeboxLiveActivityShared

// MARK: - configuration

/// APNs settings, read from the environment. No key material lives in the repo:
/// the .p8 path comes only from DJUKEBOX_APNS_KEY_FILE.
struct APNSSettings: Equatable, Sendable {
    enum Environment: String, Sendable { case sandbox, production }

    let keyFile: String
    let keyId: String
    let teamId: String
    let environment: Environment
    let bundleId: String

    static let defaultBundleId = "com.brianm998.djukebox.mac"

    /// nil unless the key file, key id and team id are all present.
    init?(environment env: [String: String]) {
        func value(_ key: String) -> String? {
            guard let v = env[key]?.trimmingCharacters(in: .whitespaces), !v.isEmpty else { return nil }
            return v
        }
        guard let keyFile = value("DJUKEBOX_APNS_KEY_FILE"),
              let keyId = value("DJUKEBOX_APNS_KEY_ID"),
              let teamId = value("DJUKEBOX_APNS_TEAM_ID") else { return nil }
        self.keyFile = keyFile
        self.keyId = keyId
        self.teamId = teamId
        let name = value("DJUKEBOX_APNS_ENV")
        let parsed = name.flatMap { Environment(rawValue: $0.lowercased()) }
        if let name, parsed == nil {
            Log.w("live activity: unknown DJUKEBOX_APNS_ENV '\(name)' (want sandbox or production), using sandbox")
        }
        self.environment = parsed ?? .sandbox
        self.bundleId = value("DJUKEBOX_APNS_BUNDLE_ID") ?? Self.defaultBundleId
    }

    /// The APNs topic for Live Activity pushes.
    var topic: String { "\(bundleId).push-type.liveactivity" }
}

// MARK: - sending

/// One Live Activity update.
struct LiveActivityPush: Sendable, Equatable {
    let state: DJukeboxActivityContentState
    let staleDate: Date?
    /// 10 (immediate) or 5 (power-considerate).
    let priority: Int
}

enum LiveActivityPushOutcome: Sendable, Equatable {
    case sent
    /// APNs answered 410 or BadDeviceToken: the token is dead.
    case tokenInvalid
    case failed(String)
}

/// The APNs send, behind a protocol so tests can use a fake.
protocol LiveActivityPushSending: Sendable {
    func send(_ push: LiveActivityPush, to token: String) async -> LiveActivityPushOutcome
}

/// ActivityKit decodes `content-state` with a plain JSONDecoder, so the encoder
/// must use no custom date strategy (Dates go out as seconds since 2001).
func makeLiveActivityEncoder() -> JSONEncoder { JSONEncoder() }

// MARK: - pusher

/// Watches the playback signature and sends one update push to every registered
/// token whenever it changes. The first check only records a baseline. A failed
/// send is retried on later checks, with the newest state, a limited number of
/// times; the next change starts the count again.
actor LiveActivityPusher {
    private let sender: any LiveActivityPushSending
    private let database: JukeboxDatabase
    private let signature: @Sendable () -> PlaybackSignature
    private let content: @Sendable () -> DJukeboxActivityContentState
    private let clock: @Sendable () -> ContinuousClock.Instant
    private var last: PlaybackSignature?

    /// A send that failed, waiting to be tried again.
    private struct Retry {
        let attempt: Int
        let priority: Int
        let due: ContinuousClock.Instant
    }
    // by activity id, so a rotated token gets the retry
    private var retries: [String: Retry] = [:]
    /// The wait before each retry; about a minute in all.
    static let retryDelays: [Duration] = [1, 2, 4, 8, 16, 32].map { .seconds($0) }
    private var task: Task<Void, Never>?

    init(sender: any LiveActivityPushSending,
         database: JukeboxDatabase,
         signature: @escaping @Sendable () -> PlaybackSignature = { PlaybackSignature(player: audioPlayer) },
         content: @escaping @Sendable () -> DJukeboxActivityContentState = { liveActivityContentState() },
         clock: @escaping @Sendable () -> ContinuousClock.Instant = { ContinuousClock.now })
    {
        self.sender = sender
        self.database = database
        self.signature = signature
        self.content = content
        self.clock = clock
    }

    /// Checks ~5 times a second until stopped.
    func start() {
        guard task == nil else { return }
        task = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(200))
                guard !Task.isCancelled else { return }
                await self?.tick()
            }
        }
    }

    func stop() {
        task?.cancel()
        task = nil
    }

    /// One check; pushes if the signature changed since the previous one, or a
    /// failed send is due for another try.
    func tick() async {
        let now = signature()
        guard let previous = last else { last = now; return }
        let changed = now != previous
        let time = clock()
        guard changed || retries.values.contains(where: { $0.due <= time }) else { return }

        // `last` only moves once the tokens are in hand, so a failed load is
        // tried again on the next check.
        let rows: [JukeboxDatabase.LiveActivityTokenRow]
        do { rows = try database.liveActivityTokens() } catch {
            Log.w("live activity: could not load tokens: \(error)")
            return
        }
        last = now
        let registered = Set(rows.map(\.activityId))
        retries = retries.filter { registered.contains($0.key) }
        let targets = changed ? rows : rows.filter { row in
            retries[row.activityId].map { $0.due <= time } ?? false
        }
        guard !targets.isEmpty else { return }

        let state = content()
        let priority = changed ? (now.playbackChanged(from: previous) ? 10 : 5) : 5
        for row in targets {
            let pending = retries[row.activityId]
            // a token still owed an immediate update keeps that priority
            let push = LiveActivityPush(state: state, staleDate: state.staleDate,
                                        priority: max(priority, pending?.priority ?? priority))
            switch await sender.send(push, to: row.token) {
            case .sent:
                retries[row.activityId] = nil
            case .tokenInvalid:
                retries[row.activityId] = nil
                Log.i("live activity: dropping dead token for activity \(row.activityId)")
                try? database.deleteLiveActivityTokens(token: row.token)
            case .failed(let why):
                Log.w("live activity: push failed: \(why)")
                let attempt = changed ? 0 : pending?.attempt ?? 0
                if attempt < Self.retryDelays.count {
                    retries[row.activityId] = Retry(attempt: attempt + 1, priority: push.priority,
                                                    due: clock().advanced(by: Self.retryDelays[attempt]))
                } else {
                    retries[row.activityId] = nil
                    Log.w("live activity: giving up on activity \(row.activityId) until the next change")
                }
            }
        }
    }
}

// the running pusher (nil when APNs isn't configured); retained here only.
nonisolated(unsafe) var liveActivityPusher: LiveActivityPusher?
