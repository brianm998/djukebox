import Foundation
import Testing
@testable import ServerSetupCore

/// What is offered for a server that is already installed. Stand-ins take the
/// place of both scripts.
@MainActor
struct ManageTests {
    private let older = #"{"build":"7","commit":"aaa1111","date":"2026-11-01T10:00:00Z"}"#
    private let newer = #"{"build":"9","commit":"bbb2222","date":"2026-12-01T10:00:00Z"}"#

    private func installedBox() throws -> Sandbox {
        let box = try Sandbox()
        try box.file("a.mp3")
        try box.writeAgent(music: box.music.path, host: "127.0.0.1", port: "9000")
        return box
    }

    @Test func startsOnTheHomePageWithWhatIsRunning() async throws {
        let box = try installedBox()
        defer { box.remove() }
        let version = ServerVersion(version: "0.1.0", commit: "abc1234")
        let running = box.model(installer: try box.installer(), running: version)
        #expect(running.step == .home)
        await running.checkServer()
        #expect(running.server == .running(version))
        #expect(version.summary == "0.1.0 (abc1234)")

        let stopped = box.model(installer: try box.installer())
        await stopped.checkServer()
        #expect(stopped.server == .notRunning)

        let fresh = try Sandbox()
        defer { fresh.remove() }
        #expect(fresh.model(installer: try fresh.installer()).step == .music)
    }

    @Test func updateChangesNoSetting() async throws {
        let box = try installedBox()
        defer { box.remove() }
        let model = box.model(installer: try box.installer())
        model.changeSettings()
        model.network = .lan   // abandoned
        model.back()
        #expect(model.step == .home)
        model.update()
        #expect(model.step == .install)
        #expect(model.network == .local)
        model.back()
        #expect(model.step == .home)
        model.update()
        await model.install()
        #expect(try box.recordedArguments() == ["--start-timeout", "300"])
    }

    @Test func changingTheFolderPassesOnlyTheFolder() async throws {
        let box = try installedBox()
        defer { box.remove() }
        let other = box.root.appendingPathComponent("other music", isDirectory: true)
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        try Data().write(to: other.appendingPathComponent("b.mp3"))
        let model = box.model(installer: try box.installer())
        model.changeSettings()
        await model.waitForScan()
        #expect(model.musicDirectory == box.music.path)
        #expect(model.network == .local)
        model.choose(folder: other.path)
        await model.waitForScan()
        model.next()
        model.next()
        await model.install()
        #expect(try box.recordedArguments() == [
            "--music-dir", other.path, "--start-timeout", "300",
        ])
    }

    @Test func aCustomAddressAndAMissingFolderAreLeftAlone() async throws {
        let box = try Sandbox()
        defer { box.remove() }
        try box.writeAgent(music: box.root.appendingPathComponent("gone").path,
                           host: "192.168.1.4")
        let model = box.model(installer: try box.installer())
        await model.waitForScan()
        model.update()
        #expect(model.canContinue)
        await model.install()
        #expect(try box.recordedArguments() == ["--start-timeout", "300"])
    }

    @Test func aCustomAddressNeedNotBeReplaced() async throws {
        let box = try Sandbox()
        defer { box.remove() }
        try box.file("a.mp3")
        try box.writeAgent(music: box.music.path, host: "192.168.1.4")
        let model = box.model(installer: try box.installer())
        model.changeSettings()
        await model.waitForScan()
        model.next()
        #expect(model.step == .network)
        #expect(model.canContinue)
    }

    @Test func anOlderServerAsksFirst() async throws {
        let box = try installedBox()
        defer { box.remove() }
        try box.writeBuildInfo(newer, installed: true)
        try box.writeBuildInfo(older, installed: false)
        let model = box.model(installer: try box.installer())
        guard case .older = model.versionChange else {
            Issue.record("\(String(describing: model.versionChange))")
            return
        }
        model.update()
        model.next()
        #expect(model.isAskingAboutOlder)
        #expect(!model.isInstalling)
        model.keepNewer()
        #expect(!model.isAskingAboutOlder)
        #expect(model.step == .install)

        model.next()
        await withCheckedContinuation { continuation in
            model.whenFinished = { continuation.resume() }
            model.installOlder()
        }
        #expect(try box.recordedArguments() == ["--start-timeout", "300"])
    }

    @Test func aDifferentNewerServerIsOnlyMentioned() async throws {
        let box = try installedBox()
        defer { box.remove() }
        try box.writeBuildInfo(older, installed: true)
        try box.writeBuildInfo(newer, installed: false)
        let model = box.model(installer: try box.installer())
        #expect(model.versionChange
                  == .different(BuildInfo(build: "9", commit: "bbb2222",
                                          date: "2026-12-01T10:00:00Z")))
        model.update()
        model.next()
        #expect(!model.isAskingAboutOlder)
        #expect(model.isInstalling)

        try box.writeBuildInfo(newer, installed: true)
        #expect(model.versionChange == nil)
    }

    @Test func uninstallAsksThenReportsTheDatabase() async throws {
        let box = try installedBox()
        defer { box.remove() }
        try box.uninstaller(says: "djukebox launch agent removed.\nkept: the database /a b/db.sqlite\nkept: logs in /l")
        let model = box.model(installer: try box.installer())
        await model.runUninstall()   // not asked yet
        #expect(!box.uninstallerRan)

        model.askToUninstall()
        #expect(model.step == .confirmUninstall)
        model.back()
        #expect(model.step == .home)
        #expect(!box.uninstallerRan)

        model.askToUninstall()
        await model.runUninstall()
        #expect(box.uninstallerRan)
        #expect(model.step == .uninstalled)
        #expect(model.keptDatabase == "/a b/db.sqlite")
        #expect(!model.isUpdate)
        #expect(!model.isBusy)
    }

    @Test func aFailedUninstallStaysAndSaysWhy() async throws {
        let box = try installedBox()
        defer { box.remove() }
        try box.uninstaller(says: "error: agent did not unload", status: 1)
        let model = box.model(installer: try box.installer())
        model.askToUninstall()
        await model.runUninstall()
        #expect(model.step == .confirmUninstall)
        #expect(model.uninstallProblem?.contains("status 1") == true)
        #expect(model.output.contains("did not unload"))
        #expect(model.isUpdate)
    }
}
