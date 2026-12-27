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

    override func setUpWithError() throws {
        root = URL(fileURLWithPath: NSTemporaryDirectory())
          .appendingPathComponent("djukebox-install-\(UUID().uuidString)")
        try fm.createDirectory(at: home, withIntermediateDirectories: true)

        // the state of the fake launchd is the file `loaded`
        try stub("launchctl", """
            case "$1" in
              print) [ -f "\(loaded.path)" ];;
              bootstrap) echo bootstrap >> "\(calls.path)"; touch "\(loaded.path)";;
              bootout) echo bootout >> "\(calls.path)"; rm -f "\(loaded.path)";;
            esac
            """)
        // the port is open while a loaded agent runs a binary that isn't "broken"
        try stub("lsof", """
            [ -f "\(loaded.path)" ] || exit 1
            grep -q broken "\(installDir.path)/bin/Run" && exit 1
            echo p123
            """)
        try stub("codesign", "[ -z \"$FAIL_CODESIGN\" ]")
        try stub("sleep", "exit 0")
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

    /// Installs a payload whose `Run` contains `version`.
    private func install(_ version: String, _ options: [String] = [], buildInfo: String? = nil,
                         environment: [String: String] = [:]) throws -> (status: Int32, output: String)
    {
        let payload = root.appendingPathComponent("payload-\(version)")
        try write("#!/bin/sh\n# \(version)\n", to: payload.appendingPathComponent("bin/Run"))
        if let buildInfo {
            try write(buildInfo, to: payload.appendingPathComponent("bin/build-info.json"))
        }
        let script = serverDirectory.appendingPathComponent("scripts/install_launch_agent.sh")
        return try run("/bin/bash",
                       [script.path, "--prebuilt", payload.path, "--new-db"] + options,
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

        XCTAssertNotEqual(result.status, 0, result.output)
        XCTAssertTrue(fm.fileExists(atPath: loaded.path), result.output)
        XCTAssertTrue(try installedBinary().contains("one"), result.output)
        XCTAssertEqual(try Data(contentsOf: plist), before)
        try assertNoLeftovers()
    }
}
#endif
