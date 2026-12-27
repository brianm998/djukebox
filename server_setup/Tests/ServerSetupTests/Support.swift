import Foundation
@testable import ServerSetupCore

/// A throwaway home and music folder, with a stand-in for the installer that
/// records its arguments. Nothing is ever installed.
struct Sandbox {
    let root: URL
    let home: URL
    let music: URL

    init(music name: String = #"Brian's "best" music"#) throws {
        root = FileManager.default.temporaryDirectory
          .appendingPathComponent("server-setup-\(UUID().uuidString)", isDirectory: true)
        home = root.appendingPathComponent("home", isDirectory: true)
        music = root.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: music, withIntermediateDirectories: true)
    }

    var locations: InstallLocations { InstallLocations(home: home) }

    func remove() { try? FileManager.default.removeItem(at: root) }

    @discardableResult
    func file(_ name: String, contents: String = "x") throws -> URL {
        let url = music.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        try Data(contents.utf8).write(to: url)
        return url
    }

    /// The app's Contents/Resources/server, for the stand-ins.
    var payload: URL { root.appendingPathComponent("server", isDirectory: true) }

    private func write(_ text: String, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
    }

    /// The build of the app's server, or of the installed one.
    func writeBuildInfo(_ info: String, installed: Bool) throws {
        let directory = installed ? locations.installDirectory : payload
        try write(info, to: directory.appendingPathComponent("bin/build-info.json"))
    }

    /// Stands in for the uninstaller beside the installer.
    func uninstaller(says: String = "", status: Int32 = 0) throws {
        try write("""
            printf 'ran\\n' >> "$(dirname "$0")/../../uninstalls"
            cat <<'SAYS'
            \(says)
            SAYS
            exit \(status)
            """, to: payload.appendingPathComponent("scripts/uninstall_launch_agent.sh"))
    }

    var uninstallerRan: Bool {
        FileManager.default.fileExists(atPath: root.appendingPathComponent("uninstalls").path)
    }

    /// Prints `says`, then exits with `status`.
    func installer(says: String = "", status: Int32 = 0, then extra: String = "") throws -> Installer {
        let script = payload.appendingPathComponent("scripts/stand in.sh")
        let text = """
        printf '%s\\0' "$@" > "\(root.path.replacingOccurrences(of: "\"", with: "\\\""))/arguments"
        cat <<'SAYS' >&2
        \(says)
        SAYS
        \(extra)
        exit \(status)
        """
        try write(text, to: script)
        return Installer(script: script)
    }

    func recordedArguments() throws -> [String] {
        let data = try Data(contentsOf: root.appendingPathComponent("arguments"))
        return data.split(separator: 0).map { String(decoding: $0, as: UTF8.self) }
    }

    func writeAgent(music: String?, host: String = "0.0.0.0", port: String = "8080") throws {
        var environment = ["DJUKEBOX_DB_PATH": "/elsewhere/db.sqlite"]
        environment["DJUKEBOX_MUSIC_DIR"] = music
        let plist: [String: Any] = [
            "Label": InstallLocations.label,
            "ProgramArguments": ["/x/bin/Run", "serve", "-H", host, "-p", port],
            "EnvironmentVariables": environment,
        ]
        try FileManager.default.createDirectory(at: locations.plist.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
          .write(to: locations.plist)
    }

    @MainActor
    func model(installer: Installer, answers: Bool = true,
               running: ServerVersion? = nil) -> SetupModel
    {
        SetupModel(locations: locations, installer: installer,
                   serverAnswers: { _ in answers }, programName: { _ in nil },
                   runningVersion: { _ in running })
    }
}
