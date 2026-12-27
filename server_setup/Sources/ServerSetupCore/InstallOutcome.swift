import Foundation

/// How an install ended, in words for someone who never opens Terminal.
public enum InstallOutcome: Equatable, Sendable {
    case running
    /// The script succeeded but GET /version got no answer.
    case notAnswering(port: Int)
    case portInUse(port: Int, program: String?)
    case databaseMissing(path: String?)
    case didNotStart(wasInstalled: Bool)
    case failed(status: Int32)
    case couldNotRun(String)

    /// The exit statuses of install_launch_agent.sh.
    static func from(status: Int32, output: String, port: Int, wasInstalled: Bool,
                     programName: (Int32) -> String?) -> InstallOutcome
    {
        switch status {
        case 0:
            return .running
        case 3:
            // "error: port N is already in use by pid P: COMMAND"
            var program: String?
            if let match = output.firstMatch(of: /already in use by pid ([0-9]+): ?([^\n]*)/) {
                let command = String(match.2).trimmingCharacters(in: .whitespaces)
                program = Int32(match.1).flatMap(programName)
                  ?? (command.isEmpty ? nil : command)
            }
            return .portInUse(port: port, program: program)
        case 4:
            let match = output.firstMatch(of: /database (\/[^\n]*?) does not exist/)
            return .databaseMissing(path: match.map { String($0.1) })
        case 5:
            return .didNotStart(wasInstalled: wasInstalled)
        default:
            return .failed(status: status)
        }
    }

    public var isSuccess: Bool { self == .running }

    public var title: String {
        switch self {
        case .running: "Your server is running"
        case .notAnswering: "The server is not answering"
        case .portInUse: "Another program is in the way"
        case .databaseMissing: "The server’s database is missing"
        case .didNotStart: "The server did not start"
        case .failed, .couldNotRun: "The server was not installed"
        }
    }

    public func explanation(network: NetworkChoice?) -> String {
        switch self {
        case .running:
            return network == .lan
              ? "To use it from another device, open DJukebox there and approve the new device in the DJukebox app on this Mac."
              : "Open the DJukebox app on this Mac to play your music."
        case .notAnswering(let port):
            return "It was installed, but did not answer on port \(port). If macOS asked for permission, choose Allow, then try again."
        case .portInUse(let port, let program):
            let who = program.map { "“\($0)”" } ?? "Another program"
            return "\(who) is already using port \(port), which DJukebox needs. Quit it, then try again. Nothing was changed."
        case .databaseMissing(let path):
            let place = path.map { " at \($0)" } ?? ""
            return "The installed server keeps its library in a database that cannot be found\(place). If it is on an external disk, connect the disk and try again. Nothing was changed."
        case .didNotStart(let wasInstalled):
            let state = wasInstalled
              ? "The previous version was put back."
              : "It stays installed and keeps trying."
            return "The server did not start in time. \(state) If macOS asked for permission to reach your music folder or the network, choose Allow, then try again."
        case .failed(let status):
            return "The installer stopped with an error (status \(status)). The output below says why."
        case .couldNotRun(let reason):
            return "The installer could not be run. \(reason)"
        }
    }
}
