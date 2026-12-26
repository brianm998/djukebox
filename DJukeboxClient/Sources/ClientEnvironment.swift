import Foundation
import DJukeboxCommon

// Everything a Client and a ServerBrowser keep on this machine. The app uses
// `.live`; tests pass one rooted in a temporary directory, so they never touch
// the real library, state files or preferences.
public struct ClientEnvironment: @unchecked Sendable {   // UserDefaults is thread-safe
    // downloaded tracks and their database live under this; nil keeps them off the disk
    let libraryDirectory: URL?
    // RuntimeState and panel layout
    let stateDirectory: URL?
    let defaults: UserDefaults
    var session: URLSession
    let pairingStore: PairingStore
    let downloads: TrackDownloads

    init(libraryDirectory: URL?,
         stateDirectory: URL?,
         defaults: UserDefaults,
         session: URLSession,
         downloads: TrackDownloads,
         tokenStorage: any TokenStorage)
    {
        self.libraryDirectory = libraryDirectory
        self.stateDirectory = stateDirectory
        self.defaults = defaults
        self.session = session
        self.pairingStore = PairingStore(storage: tokenStorage,
                                         legacyFile: Self.file("Pairing", in: stateDirectory))
        self.downloads = downloads
    }

    // the user's own library and settings; trips under a test runner
    public static var live: ClientEnvironment {
        precondition(!isRunningTests,
                     "ClientEnvironment.live used under the test runner; pass a temporary environment")
        let library = LocalCache.libDir
        return ClientEnvironment(libraryDirectory: library,
                                 stateDirectory: library?.appendingPathComponent("State", isDirectory: true),
                                 defaults: .standard,
                                 session: .shared,
                                 downloads: .shared,
                                 tokenStorage: KeychainTokenStorage())
    }

    static var isRunningTests: Bool {
        let process = ProcessInfo.processInfo
        return process.environment["XCTestConfigurationFilePath"] != nil
            || ["xctest", "swiftpm-testing-helper"].contains(process.processName)
            || process.arguments.contains { $0.contains(".xctest") }
    }

    var runtimeStateURL: URL? { Self.file("RuntimeState", in: stateDirectory) }
    var panelLayoutURL: URL? { Self.file("PanelLayout", in: stateDirectory) }

    // <directory>/<name>.json, creating the directory if needed
    private static func file(_ name: String, in directory: URL?) -> URL? {
        guard let directory else { return nil }
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        } catch {
            Log.e("could not create directory \(directory.path): \(error)")
        }
        return directory.appendingPathComponent(name).appendingPathExtension("json")
    }
}
