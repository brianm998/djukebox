import Foundation
import Testing
@testable import ServerSetupCore

@MainActor
struct InstallTests {
    @Test func firstInstallArguments() async throws {
        let box = try Sandbox()
        defer { box.remove() }
        try box.file("a.mp3")
        let model = box.model(installer: try box.installer())
        model.choose(folder: box.music.path)
        await model.waitForScan()
        model.network = .local
        await model.install()
        #expect(try box.recordedArguments() == [
            "--music-dir", box.music.path, "--network", "local",
            "--start-timeout", "300", "--new-db",
        ])
        #expect(model.outcome == .running)
        #expect(model.step == .result)
    }

    @Test func updateArgumentsKeepWhatIsInstalled() async throws {
        let box = try Sandbox()
        defer { box.remove() }
        try box.file("a.mp3")
        try box.writeAgent(music: box.music.path, host: "127.0.0.1", port: "9000")
        let model = box.model(installer: try box.installer())
        await model.waitForScan()
        model.network = .lan
        await model.install()
        #expect(try box.recordedArguments() == [
            "--music-dir", box.music.path, "--network", "lan", "--start-timeout", "300",
        ])
    }

    @Test func existingInstallIsFilledIn() async throws {
        let box = try Sandbox()
        defer { box.remove() }
        try box.file("a.mp3")
        try box.writeAgent(music: box.music.path, host: "127.0.0.1", port: "9000")
        let model = box.model(installer: try box.installer())
        await model.waitForScan()
        #expect(model.isUpdate)
        #expect(model.musicDirectory == box.music.path)
        #expect(model.folder == .counted(1))
        #expect(model.network == .local)
        #expect(model.installed?.port == 9000)
    }

    @Test func installedSettingsAreReadAsTheInstallerReadsThem() throws {
        let box = try Sandbox()
        defer { box.remove() }
        #expect(InstalledAgent.read(box.locations) == nil)

        try box.writeAgent(music: "songs", host: "192.168.1.4")
        let relative = try #require(InstalledAgent.read(box.locations))
        #expect(relative.musicDirectory
                  == box.home.path + "/Library/Application Support/DJukebox/songs")
        #expect(relative.network == nil)

        try Data("not a plist".utf8).write(to: box.locations.plist)
        #expect(InstalledAgent.read(box.locations) == InstalledAgent())
    }

    @Test func nothingIsPreselectedAndContinueWaits() async throws {
        let box = try Sandbox()
        defer { box.remove() }
        try box.file("a.mp3")
        let model = box.model(installer: try box.installer())
        #expect(model.network == nil)
        #expect(!model.canContinue)
        model.choose(folder: box.music.path)
        await model.waitForScan()
        model.next()
        #expect(model.step == .network)
        #expect(!model.canContinue)
        model.next()
        #expect(model.step == .network)
        model.network = .lan
        model.next()
        #expect(model.step == .install)
    }

    /// The script runs on while the window asks about closing.
    @Test func closingWaitsForTheScript() async throws {
        let box = try Sandbox()
        defer { box.remove() }
        try box.file("a.mp3")
        let release = box.root.appendingPathComponent("release")
        let model = box.model(installer: try box.installer(
            status: 1, then: #"while [ ! -f "$(dirname "$0")/release" ]; do sleep 0.05; done"#))
        model.choose(folder: box.music.path)
        await model.waitForScan()
        model.network = .lan
        model.step = .install
        model.next()
        #expect(model.isInstalling)
        model.back()
        #expect(model.step == .install)
        await withCheckedContinuation { continuation in
            model.whenFinished = { continuation.resume() }
            FileManager.default.createFile(atPath: release.path, contents: nil)
        }
        #expect(!model.isInstalling)
        #expect(model.outcome == .failed(status: 1))
    }

    @Test(arguments: [
        (Int32(1), "error: agent did not unload", InstallOutcome.failed(status: 1)),
        (3, "error: port 8080 is already in use by pid 77: /opt/x y/Jukebox serve",
         .portInUse(port: 8080, program: "/opt/x y/Jukebox serve")),
        (4, "error: the installed server's database /Volumes/My Disk/db.sqlite does not exist. Reconnect",
         .databaseMissing(path: "/Volumes/My Disk/db.sqlite")),
        (5, "error: agent did not start listening", .didNotStart(wasInstalled: false)),
    ])
    func eachExitStatus(status: Int32, says: String, expected: InstallOutcome) async throws {
        let box = try Sandbox()
        defer { box.remove() }
        try box.file("a.mp3")
        let model = box.model(installer: try box.installer(says: says, status: status))
        model.choose(folder: box.music.path)
        await model.waitForScan()
        model.network = .lan
        await model.install()
        #expect(model.outcome == expected)
        #expect(model.output.contains(says))
    }

    @Test func messages() {
        func text(_ outcome: InstallOutcome, _ network: NetworkChoice = .local) -> String {
            outcome.title + ". " + outcome.explanation(network: network)
        }
        #expect(text(.running).hasPrefix("Your server is running"))
        #expect(text(.running, .lan).contains("approve the new device in the DJukebox app on this Mac"))
        #expect(!text(.running).contains("approve"))
        #expect(text(.notAnswering(port: 9000)).contains("port 9000"))
        #expect(text(.portInUse(port: 8080, program: "Run")).contains("“Run” is already using port 8080"))
        #expect(text(.portInUse(port: 8080, program: nil)).contains("Another program is already using"))
        #expect(text(.databaseMissing(path: "/d/db.sqlite")).contains("at /d/db.sqlite"))
        #expect(text(.didNotStart(wasInstalled: true)).contains("previous version was put back"))
        #expect(text(.didNotStart(wasInstalled: false)).contains("keeps trying"))
        #expect(text(.failed(status: 1)).contains("status 1"))
        #expect(text(.couldNotRun("No such file.")).contains("No such file."))
    }

    @Test func theRunningProgramIsNamed() {
        let outcome = InstallOutcome.from(
            status: 3, output: "error: port 8080 is already in use by pid 77: /a/b c\n",
            port: 8080, wasInstalled: false, programName: { $0 == 77 ? "Other App" : nil })
        #expect(outcome == .portInUse(port: 8080, program: "Other App"))
        #expect(ServerCheck.programName(of: getpid()) != nil)
    }

    @Test func successNeedsTheServerToAnswer() async throws {
        let box = try Sandbox()
        defer { box.remove() }
        try box.file("a.mp3")
        let model = box.model(installer: try box.installer(), answers: false)
        model.choose(folder: box.music.path)
        await model.waitForScan()
        model.network = .local
        await model.install()
        #expect(model.outcome == .notAnswering(port: 8080))
    }

    @Test func onlyADJukeboxAnswerCounts() {
        #expect(ServerCheck.isDJukebox(Data(#"{"name":"DJukebox","version":"1.0.0"}"#.utf8)))
        #expect(!ServerCheck.isDJukebox(Data(#"{"name":"Other"}"#.utf8)))
        #expect(!ServerCheck.isDJukebox(Data("<html>".utf8)))
    }

    @Test func aMissingInstallerIsReported() async throws {
        let box = try Sandbox()
        defer { box.remove() }
        try box.file("a.mp3")
        let model = box.model(installer: Installer(script: box.root.appendingPathComponent("no")))
        model.choose(folder: box.music.path)
        await model.waitForScan()
        model.network = .local
        await model.install()
        guard case .couldNotRun = model.outcome else {
            Issue.record("\(String(describing: model.outcome))")
            return
        }
    }

    /// The real installer accepts what the app passes, for a first install and
    /// an update, and what it writes reads back. Dry runs: nothing is installed.
    @Test func theRealInstallerTakesTheseArguments() async throws {
        let box = try Sandbox()
        defer { box.remove() }
        let repository = URL(fileURLWithPath: #filePath)
          .appendingPathComponent("../../../..").standardizedFileURL
        let server = repository.appendingPathComponent("djukebox_server")
        let payload = box.root.appendingPathComponent("pay load", isDirectory: true)
        let files = FileManager.default
        for directory in ["bin", "scripts", "launchd"] {
            try files.createDirectory(at: payload.appendingPathComponent(directory),
                                      withIntermediateDirectories: true)
        }
        for file in ["scripts/install_launch_agent.sh", "scripts/server_payload.sh",
                     "launchd/com.brianm998.djukebox.plist.template"] {
            try files.copyItem(at: server.appendingPathComponent(file),
                               to: payload.appendingPathComponent(file))
        }
        let binary = payload.appendingPathComponent("bin/Run")
        try Data("#!/bin/sh\n".utf8).write(to: binary)
        try files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: binary.path)

        let installer = Installer(
            script: payload.appendingPathComponent("scripts/install_launch_agent.sh"),
            environment: ["HOME": box.home.path, "PATH": "/usr/bin:/bin:/usr/sbin:/sbin"])
        let out = box.root.appendingPathComponent("out", isDirectory: true)
        try files.createDirectory(at: out, withIntermediateDirectories: true)

        func dryRun(isInstalled: Bool, network: NetworkChoice) async -> (Int32?, String) {
            var status: Int32?
            var output = Data()
            let arguments = Installer.arguments(musicDirectory: box.music.path,
                                                network: network, isInstalled: isInstalled)
            for await event in installer.run(arguments + ["--dry-run", out.path]) {
                if case .output(let data) = event { output.append(data) }
                if case .exited(let code) = event { status = code }
            }
            return (status, String(decoding: output, as: UTF8.self))
        }

        let first = await dryRun(isInstalled: false, network: .local)
        #expect(first.0 == 0, "\(first.1)")

        // make the rendered agent the installed one, with a database, and update
        try files.createDirectory(at: box.locations.plist.deletingLastPathComponent(),
                                  withIntermediateDirectories: true)
        try files.copyItem(at: out.appendingPathComponent("\(InstallLocations.label).plist"),
                           to: box.locations.plist)
        #expect(InstalledAgent.read(box.locations)
                  == InstalledAgent(musicDirectory: box.music.path, network: .local, port: 8080))
        try files.createDirectory(at: box.locations.installDirectory,
                                  withIntermediateDirectories: true)
        try Data().write(to: box.locations.installDirectory.appendingPathComponent("db.sqlite"))
        let update = await dryRun(isInstalled: true, network: .lan)
        #expect(update.0 == 0, "\(update.1)")
        #expect(update.1.contains("network: lan"))
    }
}
