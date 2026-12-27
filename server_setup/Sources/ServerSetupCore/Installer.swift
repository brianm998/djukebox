import Foundation

/// One run of the server's installer script.
public struct Installer: Sendable {
    /// Seconds the server gets to start: someone may be answering a macOS
    /// permission prompt.
    static let startTimeout = 300

    public let script: URL
    public let environment: [String: String]?

    public init(script: URL, environment: [String: String]? = nil) {
        self.script = script
        self.environment = environment
    }

    /// The uninstaller that came with the installer.
    var uninstaller: Installer {
        Installer(script: script.deletingLastPathComponent()
                    .appendingPathComponent("uninstall_launch_agent.sh"),
                  environment: environment)
    }

    /// The build of the server this installer would install.
    var buildInfo: BuildInfo? {
        BuildInfo.load(script.deletingLastPathComponent().deletingLastPathComponent()
                         .appendingPathComponent("bin/\(BuildInfo.fileName)"))
    }

    /// The installer in the app's Contents/Resources/server.
    public static func bundled(in bundle: Bundle = .main) -> Installer {
        let resources = bundle.resourceURL ?? bundle.bundleURL
        return Installer(script: resources
                           .appendingPathComponent("server/scripts/install_launch_agent.sh"))
    }

    /// No database, history or port: the script keeps what is installed. For an
    /// installed server, nil leaves the music folder or network as it is too.
    static func arguments(musicDirectory: String?, network: NetworkChoice?,
                          isInstalled: Bool) -> [String]
    {
        var arguments: [String] = []
        if let musicDirectory { arguments += ["--music-dir", musicDirectory] }
        if let network { arguments += ["--network", network.rawValue] }
        arguments += ["--start-timeout", String(startTimeout)]
        if !isInstalled { arguments.append("--new-db") }
        return arguments
    }

    enum Event: Sendable {
        case output(Data)
        case exited(Int32)
        case couldNotRun(String)
    }

    /// Starts the script. It is never killed: ending the stream early only
    /// stops the listening.
    func run(_ arguments: [String]) -> AsyncStream<Event> {
        AsyncStream { continuation in
            let script = script
            let environment = environment
            Thread.detachNewThread {
                defer { continuation.finish() }
                guard FileManager.default.fileExists(atPath: script.path) else {
                    continuation.yield(.couldNotRun("The installer is missing: \(script.path)"))
                    return
                }
                let process = Process()
                process.executableURL = URL(fileURLWithPath: "/bin/bash")
                process.arguments = [script.path] + arguments
                if let environment { process.environment = environment }
                let pipe = Pipe()
                process.standardInput = FileHandle.nullDevice
                process.standardOutput = pipe
                process.standardError = pipe
                do {
                    try process.run()
                } catch {
                    continuation.yield(.couldNotRun(error.localizedDescription))
                    return
                }
                while true {
                    let data = pipe.fileHandleForReading.availableData
                    if data.isEmpty { break }
                    continuation.yield(.output(data))
                }
                process.waitUntilExit()
                continuation.yield(.exited(process.terminationStatus))
            }
        }
    }
}
