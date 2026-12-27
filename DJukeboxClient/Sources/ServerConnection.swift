import Foundation
import SwiftUI
import DJukeboxCommon

public protocol ServerType: Sendable {
    func listTracks() async throws -> [AudioTrack]

    func listHistory() async throws -> PlayingHistory
    func listHistory(since: Int) async throws -> PlayingHistory
    func post(history: ServerHistoryEntry) async throws

    // persist / read the per-track/album/artist playback gains the server applies
    func setVolumeAdjustment(_ adjustment: VolumeAdjustment) async throws
    // the saved gain (dB) for a track, for pre-filling the volume control; nil
    // means there is no adjustment on record (not an error)
    func savedGain(forHash hash: String) async throws -> Double?

    // the global master gain (dB, <= 0), applied on top of every per-track gain;
    // nil means no master gain has been set on the server yet (not an error)
    func masterGain() async throws -> Double?
    func setMasterGain(_ decibels: Double) async throws

    // the server's name and version (GET /version, which needs no auth)
    func serverVersion() async throws -> ServerVersionInfo

    var authHeaderValue: String { get }
    var url: String { get }

    // True when there is a real server to talk to. The offline / local-only
    // client is built with an empty server URL (see ServerBrowser.makeLocalClient),
    // for which this is false; callers must then skip server round-trips rather
    // than firing requests that can only fail.
    var hasServer: Bool { get }

    // The server answered 401 to a request carrying authHeaderValue.
    func reportUnauthorized()
}

extension ServerType {
    public func reportUnauthorized() {}
}

// What the live activity needs of the server: somewhere to leave its push token.
public protocol LiveActivityTokenServing: AnyObject, Sendable {
    func registerLiveActivityToken(activityId: String, token: String) async throws
    func deleteLiveActivityToken(activityId: String) async throws
}

extension ServerConnection: LiveActivityTokenServing {}

// Mirrors the server's PairingService.DeviceInfo wire type.
public struct PairedDevice: Decodable, Sendable, Equatable, Identifiable {
    public let id: Int
    public let name: String
    public let createdAt: Double
    public let lastSeen: Double
    public let isCurrent: Bool
}

// Reviewing and removing paired devices.
public protocol PairedDeviceServing: Sendable {
    func pairedDevices() async throws -> [PairedDevice]
    func removePairedDevice(id: Int) async throws
}

extension ServerConnection: PairedDeviceServing {}

public enum ServerConnectionError: Error {
    // Thrown instead of hitting the network when the client has no server
    // (offline / local-only mode, i.e. an empty server URL). Callers that guard
    // on `hasServer` never see this; it's the safety net for any path that
    // reaches a networking call offline, replacing the opaque
    // URLError(.unsupportedURL) that a scheme-less empty URL used to produce.
    case notConnected
    // The server answered with a non-2xx HTTP status; `reason` is what it said
    // went wrong, if it said. 401 means this device's token is no longer accepted.
    case badStatus(Int, reason: String? = nil)
}

// Why a queue transfer request was refused; the server's queue is unchanged.
public enum QueueTransferError: Error, Equatable {
    case serverTooOld        // 404: it has no such request
    case queueChanged        // 409
    case unreadableTrack     // 422: no track it knows, or can open
    case unsupported         // 501
    case outputUnavailable   // 503

    init?(status: Int) {
        switch status {
        case 404: self = .serverTooOld
        case 409: self = .queueChanged
        case 422: self = .unreadableTrack
        case 501: self = .unsupported
        case 503: self = .outputUnavailable
        default: return nil
        }
    }
}

// These mirror the server's QueueTakeResponse and QueueReplaceResponse.
public struct TakenQueue: Decodable, Sendable {
    public let isPaused: Bool
    public let position: TimeInterval   // in the first track
    public let tracks: [AudioTrack]     // the current one first
}

public struct ReplacedQueue: Decodable, Sendable {
    public let queue: PlayingQueue
    public let dropped: [String]        // hashes the server does not know
}

// Moving the playing queue between the server and this device. Taking and
// replacing are safe to repeat with the same transferId for 10 minutes.
protocol QueueTransferServing: Sendable {
    func transferQueueState() async throws -> PlayingQueue
    // expectedHead nil takes whatever is there
    func takeQueue(transferId: String, expectedHead: String?) async throws -> TakenQueue
    func replaceQueue(transferId: String, with handoff: QueueHandoff,
                      expecting: [String]) async throws -> ReplacedQueue
}

extension ServerConnection: QueueTransferServing {
    // nobody should wait long with the music about to move
    static let transferTimeout: TimeInterval = 8.0

    func transferQueueState() async throws -> PlayingQueue {
        let data = try await send(makeRequest(path: "queue", timeout: Self.transferTimeout))
        return try JSONDecoder().decode(PlayingQueue.self, from: data)
    }

    func takeQueue(transferId: String, expectedHead: String?) async throws -> TakenQueue {
        struct Body: Encodable { let transferId: String; let expectedHead: String? }
        return try await transfer("queue/take",
                                  Body(transferId: transferId, expectedHead: expectedHead))
    }

    func replaceQueue(transferId: String, with handoff: QueueHandoff,
                      expecting: [String]) async throws -> ReplacedQueue
    {
        struct Body: Encodable {
            let transferId: String
            let tracks: [String]
            let position: TimeInterval
            let isPaused: Bool
            let expectedQueue: [String]
        }
        return try await transfer("queue/replace",
                                  Body(transferId: transferId, tracks: handoff.tracks,
                                       position: handoff.position, isPaused: handoff.isPaused,
                                       expectedQueue: expecting))
    }

    private func transfer<Answer: Decodable>(_ path: String,
                                             _ body: some Encodable) async throws -> Answer
    {
        var request = try makeRequest(path: path, method: "POST", timeout: Self.transferTimeout)
        request.setValue("application/json", forHTTPHeaderField: "content-type")
        request.httpBody = try JSONEncoder().encode(body)
        do {
            return try JSONDecoder().decode(Answer.self, from: try await send(request))
        } catch ServerConnectionError.badStatus(let status, let reason) {
            throw QueueTransferError(status: status)
                ?? ServerConnectionError.badStatus(status, reason: reason) as any Error
        }
    }
}

public struct ServerHistoryEntry: Codable, Equatable, Sendable {
    public let hash: String
    public let time: Int
    public let fullyPlayed: Bool
}

// Mirrors the server's VolumeAdjustment wire type. Only the fields relevant to
// `scope` are set: track -> sha1, album -> artist + album, artist -> artist.
public struct VolumeAdjustment: Codable, Sendable {
    public let scope: String
    public let sha1: String?
    public let artist: String?
    public let album: String?
    public let decibels: Double

    public init(scope: String, sha1: String? = nil, artist: String? = nil,
                album: String? = nil, decibels: Double) {
        self.scope = scope
        self.sha1 = sha1
        self.artist = artist
        self.album = album
        self.decibels = decibels
    }
}

// Mirrors the server's MasterVolume wire type: the single global gain (dB, <= 0).
public struct MasterVolume: Codable {
    public let decibels: Double
    public init(decibels: Double) { self.decibels = decibels }
}

// Mirrors the server's VersionInfo wire type.
public struct ServerVersionInfo: Decodable, Sendable, Equatable {
    public let name: String
    public let version: String
    // which build of the server; nil from one that doesn't say
    public let build: String?
    public let commit: String?
    public let date: String?
}

// @unchecked Sendable: stored state is immutable (all `let`); networking is
// stateless URLSession work. Subclasses (ServerAudioPlayer) add their own synchronization. See the client concurrency note in AsyncAudioPlayer.
public class ServerConnection: ObservableObject, ServerType, @unchecked Sendable {
    
    let serverUrl: String
    public let authHeaderValue: String

    public var url: String { return serverUrl }

    public var hasServer: Bool { return !serverUrl.isEmpty }

    private let session: URLSession
    // called for every request the server answers with 401
    private let onUnauthorized: (@Sendable () -> Void)?

    // The bearer token IS the credential now (no client-side hashing). For a
    // loopback connection on the same machine as the daemon, the server trusts the
    // peer regardless of the token, so a placeholder like "local" is fine.
    public init(toUrl url: String, withToken token: String,
                session: URLSession = .shared,
                onUnauthorized: (@Sendable () -> Void)? = nil)
    {
        self.serverUrl = url
        self.authHeaderValue = token
        self.session = session
        self.onUnauthorized = onUnauthorized
    }

    // For requests made outside send() (the pairing monitor's).
    public func reportUnauthorized() { onUnauthorized?() }

    fileprivate func makeRequest(path: String, method: String = "GET",
                             timeout: TimeInterval = 60.0) throws -> URLRequest
    {
        guard hasServer else { throw ServerConnectionError.notConnected }
        guard let url = URL(string: "\(serverUrl)/\(path)") else {
            throw URLError(.badURL)
        }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.setValue(authHeaderValue, forHTTPHeaderField: "Authorization")
        request.timeoutInterval = timeout
        return request
    }

    // Every request goes through here: an HTTP error is not a thrown URLSession
    // error, so anything but a 2xx answer is made into one.
    fileprivate func send(_ request: URLRequest) async throws -> Data {
        let (data, response) = try await session.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            if status == 401 { reportUnauthorized() }
            // the server's errors are {"error": true, "reason": "..."}
            struct ErrorBody: Decodable { let reason: String }
            let reason = (try? JSONDecoder().decode(ErrorBody.self, from: data))?.reason
            throw ServerConnectionError.badStatus(status, reason: reason)
        }
        return data
    }

    // Escapes a value for use as one path component: "/", "?" and "#" in an
    // artist's name must not end it.
    static func pathComponent(_ value: String) throws -> String {
        var allowed = CharacterSet.urlPathAllowed
        allowed.remove(charactersIn: "/")
        guard let escaped = value.addingPercentEncoding(withAllowedCharacters: allowed) else {
            throw URLError(.badURL)
        }
        return escaped
    }

    internal func request(path: String) async throws {
        _ = try await send(makeRequest(path: path))
    }

    internal func post(body: Data, toPath path: String) async throws {
        var request = try makeRequest(path: path, method: "POST")
        request.setValue("application/json", forHTTPHeaderField: "content-type")
        request.httpBody = body
        _ = try await send(request)
    }

    internal func requestJson<T>(atPath path: String) async throws -> T where T: Decodable {
        let urlPath = path.replacingOccurrences(of: " ", with: "%20")
        let data = try await send(makeRequest(path: urlPath))
        return try JSONDecoder().decode(T.self, from: data)
    }

    // A server too old to have /version answers 404.
    public func serverVersion() async throws -> ServerVersionInfo {
        let data = try await send(makeRequest(path: "version", timeout: 8.0))
        return try JSONDecoder().decode(ServerVersionInfo.self, from: data)
    }

    public func post(history: ServerHistoryEntry) async throws {
        let body = try JSONEncoder().encode(history)
        try await self.post(body: body, toPath: "history")
    }

    // MARK: - live activity push tokens

    // POST /liveactivity/token: lets the server update the lock-screen Live
    // Activity over APNs while this app is suspended.
    public func registerLiveActivityToken(activityId: String, token: String) async throws {
        struct Body: Encodable { let activityId: String; let token: String }
        let body = try JSONEncoder().encode(Body(activityId: activityId, token: token))
        try await self.post(body: body, toPath: "liveactivity/token")
    }

    // DELETE /liveactivity/token/:activityId
    public func deleteLiveActivityToken(activityId: String) async throws {
        let escaped = try Self.pathComponent(activityId)
        _ = try await send(makeRequest(path: "liveactivity/token/\(escaped)",
                                       method: "DELETE", timeout: 30.0))
    }

    // MARK: - paired devices

    public func pairedDevices() async throws -> [PairedDevice] {
        try await self.requestJson(atPath: "pair/devices")
    }

    // DELETE /pair/devices/:id
    public func removePairedDevice(id: Int) async throws {
        _ = try await send(makeRequest(path: "pair/devices/\(id)",
                                       method: "DELETE", timeout: 30.0))
    }

    public func listTracks() async throws -> [AudioTrack] {
        try await self.requestJson(atPath: "tracks")
    }

    public func listHistory() async throws -> PlayingHistory {
        try await self.requestJson(atPath: "history")
    }

    public func listHistory(since: Int) async throws -> PlayingHistory {
        try await self.requestJson(atPath: "history/\(since)")
    }

    public func setVolumeAdjustment(_ adjustment: VolumeAdjustment) async throws {
        let body = try JSONEncoder().encode(adjustment)
        try await self.post(body: body, toPath: "volume")
    }

    // The server always resolves an effective (default 0 dB) gain server-side, so
    // this never actually returns nil today; the Optional return is kept because
    // "no adjustment on record" is a meaningful, non-error outcome for callers
    // (they treat nil the same as 0 dB) -- only a failed HTTP request/decode throws.
    public func savedGain(forHash hash: String) async throws -> Double? {
        let adjustment: VolumeAdjustment = try await self.requestJson(atPath: "volume/for/\(hash)")
        return adjustment.decibels
    }

    // See savedGain(forHash:) above: the server always resolves a value (default
    // 0 dB), so this never actually returns nil today, but nil remains a valid,
    // non-error outcome for callers. Only a failed HTTP request/decode throws.
    public func masterGain() async throws -> Double? {
        let masterVolume: MasterVolume = try await self.requestJson(atPath: "volume/master")
        return masterVolume.decibels
    }

    public func setMasterGain(_ decibels: Double) async throws {
        let body = try JSONEncoder().encode(MasterVolume(decibels: decibels))
        try await self.post(body: body, toPath: "volume/master")
    }
}

