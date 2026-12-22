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
        self.environment = value("DJUKEBOX_APNS_ENV").flatMap { Environment(rawValue: $0.lowercased()) } ?? .sandbox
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
/// token whenever it changes. The first check only records a baseline.
actor LiveActivityPusher {
    private let sender: any LiveActivityPushSending
    private let database: JukeboxDatabase
    private let signature: @Sendable () -> PlaybackSignature
    private let content: @Sendable () -> DJukeboxActivityContentState
    private var last: PlaybackSignature?
    private var task: Task<Void, Never>?

    init(sender: any LiveActivityPushSending,
         database: JukeboxDatabase,
         signature: @escaping @Sendable () -> PlaybackSignature = { PlaybackSignature(player: audioPlayer) },
         content: @escaping @Sendable () -> DJukeboxActivityContentState = { liveActivityContentState() })
    {
        self.sender = sender
        self.database = database
        self.signature = signature
        self.content = content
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

    /// One check; pushes if the signature changed since the previous one.
    func tick() async {
        let now = signature()
        guard let previous = last else { last = now; return }
        guard now != previous else { return }
        last = now

        let rows: [JukeboxDatabase.LiveActivityTokenRow]
        do { rows = try database.liveActivityTokens() } catch {
            Log.w("live activity: could not load tokens: \(error)")
            return
        }
        guard !rows.isEmpty else { return }

        let state = content()
        let push = LiveActivityPush(state: state, staleDate: state.staleDate,
                                    priority: now.playbackChanged(from: previous) ? 10 : 5)
        for row in rows {
            switch await sender.send(push, to: row.token) {
            case .sent: break
            case .tokenInvalid:
                Log.i("live activity: dropping dead token for activity \(row.activityId)")
                try? database.deleteLiveActivityTokens(token: row.token)
            case .failed(let why):
                Log.w("live activity: push failed: \(why)")
            }
        }
    }
}

// the running pusher (nil when APNs isn't configured); retained here only.
nonisolated(unsafe) var liveActivityPusher: LiveActivityPusher?
