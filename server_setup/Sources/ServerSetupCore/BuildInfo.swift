import Foundation

/// The build-info.json beside a server binary; mirrors DJukeboxBuildInfo in
/// DJukeboxCommon.
public struct BuildInfo: Decodable, Equatable, Sendable {
    static let fileName = "build-info.json"

    public var build: String?
    public var commit: String?
    /// The commit's date, UTC, "2026-12-21T10:00:00Z".
    public var date: String?

    public init(build: String? = nil, commit: String? = nil, date: String? = nil) {
        self.build = build
        self.commit = commit
        self.date = date
    }

    static func load(_ url: URL) -> BuildInfo? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(BuildInfo.self, from: data)
    }

    /// Whether both say when they were built, and this one was built first.
    func isOlder(than other: BuildInfo) -> Bool {
        let format = ISO8601DateFormatter()
        guard let mine = date.flatMap({ format.date(from: $0) }),
              let theirs = other.date.flatMap({ format.date(from: $0) }) else { return false }
        return mine < theirs
    }

    /// "build 7, abc1234, 2026-12-21", from whatever is known.
    public var summary: String {
        [build.map { "build \($0)" }, commit, date.map { String($0.prefix(10)) }]
            .compactMap { $0 }.joined(separator: ", ")
    }
}

/// What GET /version answers.
public struct ServerVersion: Decodable, Equatable, Sendable {
    public var name: String
    public var version: String?
    public var build: String?
    public var commit: String?
    public var date: String?

    public init(name: String = "DJukebox", version: String? = nil, build: String? = nil,
                commit: String? = nil, date: String? = nil)
    {
        self.name = name
        self.version = version
        self.build = build
        self.commit = commit
        self.date = date
    }

    public var summary: String {
        let details = BuildInfo(build: build, commit: commit, date: date).summary
        let number = version ?? "unknown version"
        return details.isEmpty ? number : "\(number) (\(details))"
    }
}
