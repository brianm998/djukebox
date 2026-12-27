#if os(macOS)
import XCTest

/// Runs scripts/install_launch_agent.sh with a temporary HOME and stand-ins for
/// launchctl, lsof, codesign and sleep, so no real agent is touched.
final class InstallScriptTests: XCTestCase {
    private let fm = FileManager.default
    private var root = URL(fileURLWithPath: "/")

    private var home: URL { root.appendingPathComponent("home") }
    private var plist: URL {
        home.appendingPathComponent("Library/LaunchAgents/com.brianm998.djukebox.plist")
    }
    private var installDir: URL {
        home.appendingPathComponent("Library/Application Support/DJukebox")
    }
    private var loaded: URL { root.appendingPathComponent("loaded") }
    private var calls: URL { root.appendingPathComponent("calls") }
    private var sleeps: URL { root.appendingPathComponent("sleeps") }
    private var portTaken: URL { root.appendingPathComponent("port-taken") }
    private var music: URL { root.appendingPathComponent("music") }
    /// While this exists, the server stops before it opens its database.
    private var noDatabase: URL { root.appendingPathComponent("no-database") }

    override func setUpWithError() throws {
        root = URL(fileURLWithPath: NSTemporaryDirectory())
          .appendingPathComponent("djukebox-install-\(UUID().uuidString)")
        try fm.createDirectory(at: home, withIntermediateDirectories: true)

        // the state of the fake launchd is the file `loaded`
        try stub("launchctl", """
            case "$1" in
              print) [ -f "\(loaded.path)" ];;
              bootstrap) echo bootstrap >> "\(calls.path)"; touch "\(loaded.path)"
                # as the server does, create the database it was given
                db="$(plutil -extract EnvironmentVariables.DJUKEBOX_DB_PATH raw -o - "$3")"
                [ -f "$db" ] || [ -f "\(noDatabase.path)" ] || touch "$db";;
              bootout) echo bootout >> "\(calls.path)"; rm -f "\(loaded.path)";;
            esac
            """)
        // the port is open while a loaded agent runs a binary that isn't "broken"
        try stub("lsof", """
            [ -f "\(portTaken.path)" ] && { echo p123; exit 0; }
            [ -f "\(loaded.path)" ] || exit 1
            grep -q broken "\(installDir.path)/bin/Run" && exit 1
            echo p123
            """)
        try stub("codesign", "[ -z \"$FAIL_CODESIGN\" ]")
        try stub("sleep", "echo sleep >> \"\(sleeps.path)\"")
    }

    override func tearDownWithError() throws {
        try? fm.removeItem(at: root)
    }

    private func write(_ text: String, to url: URL) throws {
        try fm.createDirectory(at: url.deletingLastPathComponent(),
                               withIntermediateDirectories: true)
        try text.write(to: url, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
    }

    private func stub(_ name: String, _ body: String) throws {
        try write("#!/bin/sh\n\(body)\n", to: root.appendingPathComponent("stubs/\(name)"))
    }

    @discardableResult
    private func run(_ tool: String, _ arguments: [String],
                     environment: [String: String] = [:]) throws -> (status: Int32, output: String)
    {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = arguments
        var env = environment
        env["HOME"] = home.path
        env["PATH"] = root.appendingPathComponent("stubs").path + ":/usr/bin:/bin:/usr/sbin:/sbin"
        process.environment = env
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, String(decoding: data, as: UTF8.self))
    }

    /// Installs a payload whose `Run` contains `version`. A first install is
    /// given a music folder, which it requires.
    private func install(_ version: String, _ options: [String] = [], buildInfo: String? = nil,
                         newDB: Bool = true, addMusicDir: Bool = true,
                         environment: [String: String] = [:]) throws -> (status: Int32, output: String)
    {
        var options = options
        if addMusicDir, !fm.fileExists(atPath: plist.path), !options.contains("--music-dir") {
            options += ["--music-dir", music.path]
        }
        let payload = root.appendingPathComponent("payload-\(version)")
        try write("#!/bin/sh\n# \(version)\n", to: payload.appendingPathComponent("bin/Run"))
        if let buildInfo {
            try write(buildInfo, to: payload.appendingPathComponent("bin/build-info.json"))
        }
        let script = serverDirectory.appendingPathComponent("scripts/install_launch_agent.sh")
        return try run("/bin/bash",
                       [script.path, "--prebuilt", payload.path] + (newDB ? ["--new-db"] : []) + options,
                       environment: environment)
    }

    private var serverDirectory: URL {
        URL(fileURLWithPath: #filePath)
          .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    }

    private var installedBuildInfo: URL { installDir.appendingPathComponent("bin/build-info.json") }

    func testInstallKeepsTheTarballsBuildInfo() throws {
        let info = #"{"build":"7","commit":"abc1234","date":"2026-12-21T10:00:00Z"}"#
        let first = try install("one", buildInfo: info)
        XCTAssertEqual(first.status, 0, first.output)
        XCTAssertEqual(try String(contentsOf: installedBuildInfo, encoding: .utf8), info)

        // a payload without one must not inherit the previous version's
        let second = try install("two")
        XCTAssertEqual(second.status, 0, second.output)
        XCTAssertFalse(fm.fileExists(atPath: installedBuildInfo.path))
    }

    func testSourceInstallRecordsTheCheckoutsCommit() throws {
        // a checkout of its own, so the commit and its date are known
        let checkout = root.appendingPathComponent("checkout")
        try fm.createDirectory(at: checkout, withIntermediateDirectories: true)
        for name in ["scripts", "launchd"] {
            try fm.copyItem(at: serverDirectory.appendingPathComponent(name),
                            to: checkout.appendingPathComponent(name))
        }
        try write("// stand-in\n", to: checkout.appendingPathComponent("Package.swift"))
        let git = ["-C", checkout.path, "-c", "user.name=t", "-c", "user.email=t@example.invalid",
                   "-c", "commit.gpgsign=false"]
        let dates = ["GIT_AUTHOR_DATE": "2026-12-21T12:00:00+02:00",
                     "GIT_COMMITTER_DATE": "2026-12-21T12:00:00+02:00"]
        for arguments in [["init", "-q"], ["add", "Package.swift"], ["commit", "-q", "-m", "one"]] {
            let result = try run("/usr/bin/git", git + arguments, environment: dates)
            XCTAssertEqual(result.status, 0, result.output)
        }
        let commit = try run("/usr/bin/git", git + ["rev-parse", "--short", "HEAD"]).output
          .trimmingCharacters(in: .whitespacesAndNewlines)
        let products = root.appendingPathComponent("products")
        try write("#!/bin/sh\n# built\n", to: products.appendingPathComponent("Run"))
        try stub("swift", "case \"$*\" in *--show-bin-path*) echo \"\(products.path)\";; esac")
        try stub("xcrun", "exit 0")

        let result = try run("/bin/bash",
                             [checkout.appendingPathComponent("scripts/install_launch_agent.sh").path,
                              "--db", root.appendingPathComponent("db.sqlite").path, "--new-db"])

        XCTAssertEqual(result.status, 0, result.output)
        let object = try JSONSerialization.jsonObject(with: Data(contentsOf: installedBuildInfo))
        XCTAssertEqual(object as? [String: String],
                       ["commit": commit, "date": "2026-12-21T10:00:00Z"])
    }

    private func installedBinary() throws -> String {
        try String(contentsOf: installDir.appendingPathComponent("bin/Run"), encoding: .utf8)
    }

    private func environmentVariables() throws -> [String: String] {
        let object = try PropertyListSerialization.propertyList(from: Data(contentsOf: plist),
                                                                format: nil)
        let dictionary = try XCTUnwrap(object as? [String: Any])
        return try XCTUnwrap(dictionary["EnvironmentVariables"] as? [String: String])
    }

    private func assertNoLeftovers() throws {
        let names = try fm.contentsOfDirectory(atPath: installDir.path)
        XCTAssertEqual(names.filter { $0.hasSuffix(".new") || $0.hasSuffix(".old") }, [])
    }

    func testReinstallKeepsAPNsSettings() throws {
        let first = try install("one")
        XCTAssertEqual(first.status, 0, first.output)
        XCTAssertNil(try environmentVariables()["DJUKEBOX_APNS_KEY_ID"])

        let settings = ["DJUKEBOX_APNS_KEY_FILE": "/Users/me/my \"keys\" & more/Auth Key.p8",
                        "DJUKEBOX_APNS_KEY_ID": "KEYID12345",
                        "DJUKEBOX_APNS_TEAM_ID": "TEAMID1234",
                        "DJUKEBOX_APNS_ENV": "production",
                        "DJUKEBOX_APNS_BUNDLE_ID": "com.example.app"]
        for (key, value) in settings {
            try run("/usr/bin/plutil",
                    ["-insert", "EnvironmentVariables.\(key)", "-string", value, plist.path])
        }

        let second = try install("two", ["--port", "9000"])
        XCTAssertEqual(second.status, 0, second.output)
        XCTAssertTrue(try installedBinary().contains("two"))
        let kept = try environmentVariables()
        for (key, value) in settings {
            XCTAssertEqual(kept[key], value, key)
        }
        try assertNoLeftovers()
    }

    func testSigningFailureLeavesTheOldAgentRunning() throws {
        XCTAssertEqual(try install("one").status, 0)
        let before = try Data(contentsOf: plist)
        try fm.removeItem(at: calls)

        let result = try install("two", ["--sign-identity", "X"],
                                 environment: ["FAIL_CODESIGN": "1"])

        XCTAssertNotEqual(result.status, 0, result.output)
        XCTAssertTrue(fm.fileExists(atPath: loaded.path), result.output)
        XCTAssertFalse(fm.fileExists(atPath: calls.path), "the old agent was stopped")
        XCTAssertTrue(try installedBinary().contains("one"))
        XCTAssertEqual(try Data(contentsOf: plist), before)
        try assertNoLeftovers()
    }

    func testNewVersionNotListeningRestoresTheOldAgent() throws {
        XCTAssertEqual(try install("one").status, 0)
        let before = try Data(contentsOf: plist)

        let result = try install("broken", ["--port", "9000"])

        XCTAssertEqual(result.status, 5, result.output)
        XCTAssertTrue(fm.fileExists(atPath: loaded.path), result.output)
        XCTAssertTrue(try installedBinary().contains("one"), result.output)
        XCTAssertEqual(try Data(contentsOf: plist), before)
        try assertNoLeftovers()
    }

    private func programArguments() throws -> [String] {
        let object = try PropertyListSerialization.propertyList(from: Data(contentsOf: plist),
                                                                format: nil)
        let dictionary = try XCTUnwrap(object as? [String: Any])
        return try XCTUnwrap(dictionary["ProgramArguments"] as? [String])
    }

    /// The settings an install chooses, by name.
    private func settings() throws -> [String: String] {
        let environment = try environmentVariables()
        let arguments = try programArguments()
        XCTAssertEqual(arguments.count, 6)
        return ["music": environment["DJUKEBOX_MUSIC_DIR"] ?? "missing",
                "history": environment["DJUKEBOX_HISTORY_DIR"] ?? "missing",
                "db": environment["DJUKEBOX_DB_PATH"] ?? "missing",
                "host": arguments[3],
                "port": arguments[5]]
    }

    /// A first install with every setting away from its default.
    private func installWithOwnSettings() throws -> [String: String] {
        let chosen = ["music": root.appendingPathComponent("My \"Best\" Music & more").path,
                      "history": root.appendingPathComponent("old history").path,
                      "db": root.appendingPathComponent("a checkout/djukebox server/db.sqlite").path,
                      "host": "127.0.0.1",
                      "port": "9000"]
        try write("", to: URL(fileURLWithPath: try XCTUnwrap(chosen["db"])))
        let result = try install("one", ["--music-dir", chosen["music"]!,
                                         "--history-dir", chosen["history"]!,
                                         "--db", chosen["db"]!,
                                         "--network", "local", "--port", "9000"], newDB: false)
        XCTAssertEqual(result.status, 0, result.output)
        XCTAssertEqual(try settings(), chosen)
        return chosen
    }

    func testReinstallWithoutOptionsKeepsEverySetting() throws {
        let chosen = try installWithOwnSettings()

        let result = try install("two", newDB: false)

        XCTAssertEqual(result.status, 0, result.output)
        XCTAssertTrue(try installedBinary().contains("two"))
        XCTAssertEqual(try settings(), chosen)
    }

    func testAnOptionChangesOnlyItsOwnSetting() throws {
        var expected = try installWithOwnSettings()
        let otherDB = root.appendingPathComponent("other.sqlite").path
        let music = root.appendingPathComponent("new music").path
        let history = root.appendingPathComponent("new history").path
        let changes = [("--music-dir", music, "music", music),
                       ("--history-dir", history, "history", history),
                       ("--history-dir", "", "history", ""),
                       ("--db", otherDB, "db", otherDB),
                       ("--port", "9100", "port", "9100"),
                       ("--network", "lan", "host", "0.0.0.0"),
                       ("--network", "local", "host", "127.0.0.1")]
        for (index, (option, value, setting, written)) in changes.enumerated() {
            let result = try install("v\(index)", [option, value])
            XCTAssertEqual(result.status, 0, result.output)
            expected[setting] = written
            XCTAssertEqual(try settings(), expected, "\(option) \(value)")
        }
    }

    func testFirstPrebuiltInstallDefaultsToLANAndNoHistory() throws {
        let result = try install("one")

        XCTAssertEqual(result.status, 0, result.output)
        XCTAssertEqual(try settings(),
                       ["music": music.path, "history": "",
                        "db": installDir.appendingPathComponent("db.sqlite").path,
                        "host": "0.0.0.0", "port": "8080"])
    }

    func testFirstPrebuiltInstallNeedsAMusicDirectory() throws {
        let result = try install("one", addMusicDir: false)

        XCTAssertEqual(result.status, 1, result.output)
        XCTAssertTrue(result.output.contains("needs --music-dir"), result.output)
        XCTAssertFalse(fm.fileExists(atPath: plist.path))
        XCTAssertFalse(fm.fileExists(atPath: calls.path))
    }

    func testMissingRememberedDatabaseLeavesTheOldAgentRunning() throws {
        let chosen = try installWithOwnSettings()
        let before = try Data(contentsOf: plist)
        try fm.removeItem(atPath: chosen["db"]!)
        try fm.removeItem(at: calls)

        for newDB in [false, true] {
            let result = try install("two", newDB: newDB)

            XCTAssertEqual(result.status, 4, result.output)
            XCTAssertTrue(fm.fileExists(atPath: loaded.path), result.output)
            XCTAssertFalse(fm.fileExists(atPath: calls.path), "the old agent was stopped")
            XCTAssertTrue(try installedBinary().contains("one"))
            XCTAssertEqual(try Data(contentsOf: plist), before)
            XCTAssertFalse(fm.fileExists(atPath: chosen["db"]!))
        }
    }

    func testMissingDatabaseWithoutNewDBHasItsOwnStatus() throws {
        let result = try install("one", newDB: false)

        XCTAssertEqual(result.status, 4, result.output)
        XCTAssertFalse(fm.fileExists(atPath: plist.path))
    }

    func testPortInUseHasItsOwnStatusAndReloadsTheOldAgent() throws {
        XCTAssertEqual(try install("one").status, 0)
        try write("", to: portTaken)

        let result = try install("two")

        XCTAssertEqual(result.status, 3, result.output)
        XCTAssertTrue(fm.fileExists(atPath: loaded.path), result.output)
        XCTAssertTrue(try installedBinary().contains("one"), result.output)
        try assertNoLeftovers()
    }

    func testStartTimeoutSetsHowLongTheInstallerWaits() throws {
        let result = try install("broken", ["--start-timeout", "7"])

        XCTAssertEqual(result.status, 5, result.output)
        XCTAssertEqual(try String(contentsOf: sleeps, encoding: .utf8)
                         .split(separator: "\n").count, 7, result.output)
    }

    func testFailedFirstInstallCanBeRetriedWithNewDB() throws {
        let marker = installDir.appendingPathComponent("first-install-without-database")
        try write("", to: noDatabase)

        let first = try install("broken", ["--port", "9000"])

        XCTAssertEqual(first.status, 5, first.output)
        // it stays installed, so launchd keeps trying
        XCTAssertTrue(fm.fileExists(atPath: plist.path), first.output)
        XCTAssertTrue(fm.fileExists(atPath: loaded.path), first.output)

        // a retry that fails too does not make the database remembered
        let second = try install("broken-again", newDB: false)
        XCTAssertEqual(second.status, 5, second.output)

        try fm.removeItem(at: noDatabase)
        // as Server Setup retries: without --new-db, since a plist is installed
        let third = try install("two", newDB: false)

        XCTAssertEqual(third.status, 0, third.output)
        XCTAssertTrue(try installedBinary().contains("two"))
        XCTAssertFalse(fm.fileExists(atPath: marker.path))
        try assertNoLeftovers()
    }

    func testFailedFirstInstallStillRemembersADatabaseThatExists() throws {
        let database = installDir.appendingPathComponent("db.sqlite")
        XCTAssertEqual(try install("broken").status, 5)
        try fm.removeItem(at: database)

        let result = try install("two")

        XCTAssertEqual(result.status, 4, result.output)
    }

    private func uninstall() throws -> (status: Int32, output: String) {
        try run("/bin/bash", [serverDirectory
                                .appendingPathComponent("scripts/uninstall_launch_agent.sh").path])
    }

    private var installedDB: URL { installDir.appendingPathComponent("db.sqlite") }
    private var log: URL { home.appendingPathComponent("Library/Logs/djukebox/server.log") }

    private func assertUninstalled(_ result: (status: Int32, output: String)) {
        XCTAssertEqual(result.status, 0, result.output)
        XCTAssertFalse(fm.fileExists(atPath: plist.path))
        XCTAssertFalse(fm.fileExists(atPath: installDir.appendingPathComponent("bin").path))
        XCTAssertFalse(fm.fileExists(atPath: loaded.path))
    }

    func testUninstallPrintsTheCheckoutsDatabaseAndKeepsIt() throws {
        let chosen = try installWithOwnSettings()
        let song = URL(fileURLWithPath: chosen["music"]!).appendingPathComponent("a.mp3")
        try write("song", to: song)
        try write("logged", to: log)

        let result = try uninstall()

        assertUninstalled(result)
        XCTAssertTrue(result.output.contains("kept: the database \(chosen["db"]!)\n"), result.output)
        XCTAssertTrue(fm.fileExists(atPath: chosen["db"]!))
        XCTAssertTrue(fm.fileExists(atPath: song.path))
        XCTAssertTrue(fm.fileExists(atPath: log.path))
    }

    func testUninstallOfAStoppedAgentResolvesARelativeDatabase() throws {
        XCTAssertEqual(try install("one").status, 0)
        try run("/usr/bin/plutil", ["-replace", "EnvironmentVariables.DJUKEBOX_DB_PATH",
                                    "-string", "db.sqlite", plist.path])
        try fm.removeItem(at: loaded)

        let result = try uninstall()

        assertUninstalled(result)
        XCTAssertTrue(result.output.contains("kept: the database \(installedDB.path)\n"),
                      result.output)
    }

    func testUninstallWithoutAnAgentNamesNoDatabase() throws {
        let result = try uninstall()

        XCTAssertEqual(result.status, 0, result.output)
        XCTAssertTrue(result.output.contains("no installed settings"), result.output)
    }

    func testInstallingAgainUsesTheKeptDatabase() throws {
        XCTAssertEqual(try install("one").status, 0)
        try write("library", to: installedDB)
        let marker = installDir.appendingPathComponent("first-install-without-database")
        try write("", to: marker)
        assertUninstalled(try uninstall())
        XCTAssertFalse(fm.fileExists(atPath: marker.path))

        // as Server Setup installs when there is no agent
        let again = try install("two")

        XCTAssertEqual(again.status, 0, again.output)
        XCTAssertEqual(try environmentVariables()["DJUKEBOX_DB_PATH"], installedDB.path)
        XCTAssertEqual(try String(contentsOf: installedDB, encoding: .utf8), "library")
    }

    func testDryRunShowsTheNetworkChoice() throws {
        for (options, shown) in [([], "network: lan"), (["--network", "local"], "network: local")] {
            let result = try install("one", options + ["--dry-run", root.path])
            XCTAssertEqual(result.status, 0, result.output)
            XCTAssertTrue(result.output.contains(shown), result.output)
        }
    }
}
#endif
