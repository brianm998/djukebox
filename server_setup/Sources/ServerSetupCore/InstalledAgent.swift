import Foundation

/// Who can reach the server; the installer's --network.
public enum NetworkChoice: String, CaseIterable, Equatable, Sendable {
    case local, lan

    public var title: String {
        switch self {
        case .local: "Only this Mac"
        case .lan: "Other devices on my network"
        }
    }

    public var explanation: String {
        switch self {
        case .local: "Nothing else on your network can reach the server."
        case .lan: "Phones, tablets and other computers can use the server. Each one must be paired first."
        }
    }
}

/// Where the installer puts things for one user.
public struct InstallLocations: Sendable {
    public static let label = "com.brianm998.djukebox"
    public static let defaultPort = 8080

    public let home: URL

    public init(home: URL = FileManager.default.homeDirectoryForCurrentUser) {
        self.home = home
    }

    var plist: URL {
        home.appendingPathComponent("Library/LaunchAgents/\(Self.label).plist")
    }

    var installDirectory: URL {
        home.appendingPathComponent("Library/Application Support/DJukebox", isDirectory: true)
    }

    var installedBuildInfo: URL {
        installDirectory.appendingPathComponent("bin/\(BuildInfo.fileName)")
    }
}

/// The settings of the launch agent that is already there.
public struct InstalledAgent: Equatable, Sendable {
    public var musicDirectory: String?
    public var network: NetworkChoice?
    public var port: Int

    public init(musicDirectory: String? = nil, network: NetworkChoice? = nil,
                port: Int = InstallLocations.defaultPort)
    {
        self.musicDirectory = musicDirectory
        self.network = network
        self.port = port
    }

    /// nil when there is no agent. One whose plist cannot be read is still
    /// installed, with nothing known about it.
    public static func read(_ locations: InstallLocations) -> InstalledAgent? {
        guard FileManager.default.fileExists(atPath: locations.plist.path) else { return nil }
        var agent = InstalledAgent()
        guard let data = try? Data(contentsOf: locations.plist),
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil)
                as? [String: Any]
        else { return agent }

        let environment = plist["EnvironmentVariables"] as? [String: Any]
        if let folder = environment?["DJUKEBOX_MUSIC_DIR"] as? String, !folder.isEmpty {
            // a relative path is relative to the agent's working directory
            agent.musicDirectory = folder.hasPrefix("/")
              ? folder : locations.installDirectory.appendingPathComponent(folder).path
        }

        let arguments = plist["ProgramArguments"] as? [String] ?? []
        func value(after flags: String...) -> String? {
            guard let index = arguments.firstIndex(where: flags.contains),
                  index + 1 < arguments.count else { return nil }
            return arguments[index + 1]
        }
        switch value(after: "-H", "--hostname") {
        case "127.0.0.1", "::1", "localhost": agent.network = .local
        case "0.0.0.0", "::": agent.network = .lan
        default: agent.network = nil   // some other address: ask again
        }
        if let port = value(after: "-p", "--port").flatMap({ Int($0) }) {
            agent.port = port
        }
        return agent
    }
}
