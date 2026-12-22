import Foundation
import Vapor
import VaporAPNS
import APNS
import APNSCore
import DJukeboxLiveActivityShared

/// Sends Live Activity updates through vapor/apns.
struct APNSLiveActivitySender: LiveActivityPushSending {
    let app: Application
    let settings: APNSSettings
    /// The library's client registry is an actor, so registration finishes
    /// after `install` returns; `send` waits for it.
    let registration: Task<Void, Never>

    /// Registers the APNs client on `app` (token auth from the .p8 file).
    static func install(on app: Application, settings: APNSSettings) throws -> APNSLiveActivitySender {
        let key = try String(contentsOfFile: settings.keyFile, encoding: .utf8)
        let configuration = APNSClientConfiguration(
            authenticationMethod: .jwt(
                privateKey: try P256.Signing.PrivateKey(pemRepresentation: key),
                keyIdentifier: settings.keyId,
                teamIdentifier: settings.teamId),
            environment: settings.environment == .production ? .production : .development)
        let registration = Task {
            await app.apns.containers.use(
                configuration,
                eventLoopGroupProvider: .shared(app.eventLoopGroup),
                responseDecoder: JSONDecoder(),
                requestEncoder: makeLiveActivityEncoder(),
                as: .default)
        }
        return APNSLiveActivitySender(app: app, settings: settings, registration: registration)
    }

    func send(_ push: LiveActivityPush, to token: String) async -> LiveActivityPushOutcome {
        let message = LiveActivityMessage(
            aps: .init(timestamp: Int(Date().timeIntervalSince1970),
                       event: "update",
                       contentState: push.state,
                       staleDate: push.staleDate.map { Int($0.timeIntervalSince1970) }))
        let request = APNSRequest(
            message: message,
            deviceToken: token,
            pushType: .liveactivity,
            expiration: nil,
            priority: apnsPriority(push.priority),
            apnsID: nil,
            topic: settings.topic,
            collapseID: nil)
        await registration.value
        do {
            _ = try await app.apns.client.send(request)
            return .sent
        } catch let error as APNSError {
            if error.responseStatus == 410 || "\(error)".contains("BadDeviceToken") {
                return .tokenInvalid
            }
            return .failed("\(error)")
        } catch {
            return .failed("\(error)")
        }
    }
}

/// APNs priority 10 is immediate delivery; anything lower is sent as 5, which
/// lets the device schedule it around its power state.
func apnsPriority(_ value: Int) -> APNSPriority {
    value < 10 ? .consideringDevicePower : .immediately
}

/// The Live Activity update payload. Written out by hand (instead of the
/// library's notification type) because that one cannot carry `stale-date`.
struct LiveActivityMessage: APNSMessage {
    struct APS: Encodable, Sendable {
        let timestamp: Int
        let event: String
        let contentState: DJukeboxActivityContentState
        let staleDate: Int?

        private enum CodingKeys: String, CodingKey {
            case timestamp, event
            case contentState = "content-state"
            case staleDate = "stale-date"
        }
    }
    let aps: APS
}
