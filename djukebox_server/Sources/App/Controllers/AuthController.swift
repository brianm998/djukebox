import Foundation
import Vapor
import DJukeboxCommon

/*
 Gates the track/history/player routes.

 There is no longer a shared password. A request is trusted if EITHER:

  - it arrives over loopback (127.0.0.1 / ::1) — i.e. a client running on the same
    machine as the daemon, which never has to pair; or
  - it presents a bearer token belonging to a device that has completed pairing
    (the `Authorization` header for most routes, the `:auth` path segment for the
    streaming route).

 Loopback is judged from the real TCP peer (`req.remoteAddress`), which Vapor does
 not derive from forwarding headers, so it can't be spoofed by a remote client.

 The actual gate lives in `AuthMiddleware` below, applied to a protected route
 group (`let protected = app.grouped(AuthMiddleware(...))`) in routes.swift's
 top-level `routes(_:)`. `AuthController` now only holds the track-resolution
 helpers (`track`/`trackFromPath`), which do more than auth —
 they also resolve `:sha1` into an `AudioTrack` — so they stay available to
 handlers that need that resolution, but no longer perform the auth check
 themselves; the group's middleware has already gated the request by the time a
 handler runs.
 */

// Loopback-or-token check, shared by AuthMiddleware and (for the WebSocket
// upgrade, which can't throw into a normal HTTP error the same way) the
// `/stream` route's own non-throwing check.
func isLoopback(_ req: Request) -> Bool {
    guard let ip = req.remoteAddress?.ipAddress else { return false }
    return ip == "127.0.0.1" || ip == "::1" || ip == "::ffff:127.0.0.1"
}

func isAuthorized(_ req: Request, credential: String?, pairing: PairingService) -> Bool {
    isTrusted(loopback: isLoopback(req), credential: credential, pairing: pairing)
}

func isTrusted(loopback: Bool, credential: String?, pairing: PairingService) -> Bool {
    if loopback { return true }
    if let credential, pairing.accepts(token: credential) { return true }
    return false
}

// The request path with any token in it blanked: the old streaming form is
// /stream/<token>/<sha1>. (/stream alone is the WebSocket and has no token.)
func redactedPath(_ path: String) -> String {
    var parts = path.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
    let filled = parts.indices.filter { !parts[$0].isEmpty }
    guard filled.count >= 2, parts[filled[0]].lowercased() == "stream" else { return path }
    parts[filled[1]] = "redacted"
    return parts.joined(separator: "/")
}

// Must be the outermost middleware, ahead of anything that logs the URL (Vapor's
// route logging and error reporting both do). Routing has already happened, so
// the `:auth` parameter AuthMiddleware reads is unaffected.
struct TokenRedactionMiddleware: AsyncMiddleware {
    func respond(to req: Request, chainingTo next: AsyncResponder) async throws -> Response {
        req.url.path = redactedPath(req.url.path)
        return try await next.respond(to: req)
    }
}

// Loopback is trusted without a token, so a web page open on the server Mac
// (or one that has rebound its own domain name to this server) must not be able
// to drive it. The native clients send no Origin and no Sec-Fetch-Site.
//
// Refused: a Host that isn't a name for this machine, an Origin other than the
// server itself, and a browser request made on behalf of another site. That
// last one covers GET links and images, which carry no Origin.
struct ForeignRequestMiddleware: AsyncMiddleware {
    let allowedHosts: Set<String>

    init(environment: [String: String] = ProcessInfo.processInfo.environment,
         machineName: String = Self.machineName())
    {
        let extra = environment["DJUKEBOX_ALLOWED_HOSTS"]?.split(separator: ",").map(String.init) ?? []
        allowedHosts = Set((extra + [machineName]).map(Self.normalized).filter { !$0.isEmpty })
    }

    func respond(to req: Request, chainingTo next: AsyncResponder) async throws -> Response {
        if let reason = refusal(of: req.headers) {
            Log.w("refused a request from \(req.remoteAddress?.ipAddress ?? "unknown"): \(reason)")
            throw Abort(.forbidden, reason: reason)
        }
        return try await next.respond(to: req)
    }

    /// Why a request with these headers is refused; nil when it is allowed.
    func refusal(of headers: HTTPHeaders) -> String? {
        let hosts = headers["Host"]
        // every browser sends Host, so a request without one is from something else
        if hosts.count > 1 || !hosts.allSatisfy(isOwnHost) { return "foreign Host" }
        let own = hosts.first.map { "http://\($0)".lowercased() }
        if !headers["Origin"].allSatisfy({ $0.lowercased() == own }) { return "foreign Origin" }
        let site = headers.first(name: "Sec-Fetch-Site")?.lowercased()
        if site == "cross-site" || site == "same-site" { return "request from another site" }
        return nil
    }

    // `authority` is a Host header: "name", "name:port" or "[v6]:port". An IP
    // address can't be rebound, and nor can a name outside public DNS.
    private func isOwnHost(_ authority: String) -> Bool {
        if authority.hasPrefix("[") {
            guard let end = authority.firstIndex(of: "]") else { return false }
            let address = String(authority[authority.index(after: authority.startIndex)..<end])
            let rest = authority[authority.index(after: end)...]
            var parsed = in6_addr()
            return (rest.isEmpty || rest.hasPrefix(":"))
              && address != "::" && inet_pton(AF_INET6, address, &parsed) == 1
        }
        let parts = authority.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count <= 2 else { return false }
        let name = Self.normalized(String(parts[0]))
        var parsed = in_addr()
        // 0.0.0.0 reaches this machine from a browser without naming it
        if inet_pton(AF_INET, name, &parsed) == 1 { return name != "0.0.0.0" }
        if name.isEmpty { return false }
        return !name.contains(".")   // includes "localhost"
          || [".local", ".lan", ".home.arpa", ".internal"].contains(where: name.hasSuffix)
          || allowedHosts.contains(name)
    }

    private static func normalized(_ name: String) -> String {
        var name = name.trimmingCharacters(in: .whitespaces).lowercased()
        if name.hasSuffix(".") { name.removeLast() }
        return name
    }

    static func machineName() -> String {
        var buffer = [CChar](repeating: 0, count: 256)
        guard gethostname(&buffer, buffer.count - 1) == 0 else { return "" }
        return String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }
}

// Applied to a protected route group (`app.grouped(AuthMiddleware(pairing:))`)
// covering every route that used to open with `AuthController(...).headerAuth`.
// Accepts EITHER the `Authorization` header (used by almost every protected
// route) OR an `auth` path parameter (used only by `/stream/:auth/:sha1`, whose
// auth token travels in the URL rather than a header) — checking both means the
// same middleware/group can protect that route too, rather than needing a
// special-cased carve-out.
struct AuthMiddleware: AsyncMiddleware {
    let pairing: PairingService

    func respond(to req: Request, chainingTo next: AsyncResponder) async throws -> Response {
        let credential = req.headers.first(name: "Authorization") ?? req.parameters.get("auth")
        guard isAuthorized(req, credential: credential, pairing: pairing) else {
            throw Abort(.unauthorized)
        }
        return try await next.respond(to: req)
    }
}

class AuthController {
    let pairing: PairingService
    let trackFinder: TrackFinderType

    init(pairing: PairingService, trackFinder: TrackFinderType) {
        self.pairing = pairing
        self.trackFinder = trackFinder
    }

    // Non-throwing header auth for the WebSocket upgrade, which can't use the
    // AsyncMiddleware form directly for its own belt-and-suspenders check (the
    // route itself is now also gated by AuthMiddleware on the protected group;
    // this stays as a defensive second check right at the upgrade closure,
    // matching the pre-existing behavior of closing rather than throwing there).
    func authorizes(_ req: Request) -> Bool {
        isAuthorized(req, credential: req.headers.first(name: "Authorization"), pairing: pairing)
    }

    // Resolves `:sha1` (for the streaming routes) into an AudioTrack + file path.
    // NOT an auth check — the caller must already be on the protected group.
    // curl -H Authorization:<token> http://localhost:8080/audio/<sha1>
    func trackFromPath<T>(from req: Request,
                          closure: (AudioTrack, String) async throws -> T) async throws -> T
    {
        if let hash = req.parameters.get("sha1"),
           let (track, path) = trackFinder.track(forHash: hash),
           let audioTrack = track as? AudioTrack
        {
            return try await closure(audioTrack, path.path)
        } else {
            throw Abort(.notFound)
        }
    }

    // Resolves `:sha1` into an AudioTrack + file path. NOT an auth check — the
    // caller must already be on the protected group (AuthMiddleware has already
    // gated the request via the Authorization header by the time this runs).
    func track<T>(from req: Request,
                  closure: (AudioTrack, String) throws -> T) throws -> T
    {
        if let hash = req.parameters.get("sha1"),
           let (track, path) = trackFinder.track(forHash: hash),
           let audioTrack = track as? AudioTrack
        {
            return try closure(audioTrack, path.path)
        } else {
            throw Abort(.notFound)
        }
    }
}
