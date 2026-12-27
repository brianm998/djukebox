import Foundation

// The single source of truth for the DJukebox version. The server and (through
// scripts/version.sh) the app builds both read it, so bump it here and nowhere
// else, except the Xcode MARKETING_VERSION settings that CI checks against it.
public enum DJukeboxVersion {
    // scripts/version.sh parses this line: keep it a plain "X.Y.Z" literal.
    public static let current = "0.1.0"

    // the name the server announces, both over Bonjour and from GET /version
    public static let serverName = "DJukebox"
}

// Which build of the server is running: the build-info.json that packaging or
// installing writes beside the binary (scripts/server_payload.sh). Absent for a
// server run straight from a checkout.
public struct DJukeboxBuildInfo: Codable, Sendable, Equatable {
    public static let fileName = "build-info.json"

    public let build: String?  // CI build number; source installs have none
    public let commit: String? // short hash
    public let date: String?   // the commit's date, UTC, "2026-12-21T10:00:00Z"

    public init(build: String? = nil, commit: String? = nil, date: String? = nil) {
        self.build = build
        self.commit = commit
        self.date = date
    }

    // nil when the file is missing or is not this JSON
    public static func load(from url: URL) -> DJukeboxBuildInfo? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(DJukeboxBuildInfo.self, from: data)
    }
}
