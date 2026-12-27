import Combine
import Foundation

public enum SetupStep: Equatable, Sendable {
    /// Where someone with an installed server starts.
    case home
    case music, network, install, result
    case confirmUninstall, uninstalled
}

/// Whether the installed server is up, and what it says it is.
public enum ServerState: Equatable, Sendable {
    case checking
    case running(ServerVersion)
    case notRunning
}

/// How the server the app carries differs from the installed one.
public enum VersionChange: Equatable, Sendable {
    /// Newer, or not known to be older.
    case different(BuildInfo)
    case older(new: BuildInfo, installed: BuildInfo)
}

/// What the screens show and do.
@MainActor
public final class SetupModel: ObservableObject {
    @Published public internal(set) var step = SetupStep.music
    @Published public internal(set) var musicDirectory: String?
    @Published public internal(set) var folder = FolderStatus.notChosen
    /// nil until someone chooses: neither is a safe default.
    @Published public var network: NetworkChoice?
    @Published public internal(set) var installed: InstalledAgent?
    @Published public internal(set) var isInstalling = false
    @Published public internal(set) var output = ""
    @Published public internal(set) var outcome: InstallOutcome?

    @Published public internal(set) var server = ServerState.checking
    /// Set while the person is asked whether to install an older server.
    @Published public internal(set) var isAskingAboutOlder = false
    @Published public internal(set) var isUninstalling = false
    /// Why the last uninstall failed.
    @Published public internal(set) var uninstallProblem: String?
    /// The database the uninstaller said it kept.
    @Published public internal(set) var keptDatabase: String?

    /// Called once when the current install or uninstall has ended.
    public var whenFinished: (@MainActor () -> Void)?

    private let locations: InstallLocations
    private let installer: Installer
    private let serverAnswers: @Sendable (Int) async -> Bool
    private let runningVersion: @Sendable (Int) async -> ServerVersion?
    private let programName: @Sendable (Int32) -> String?
    private var scan: Task<Void, Never>?
    /// Update was chosen on the start page, so Back returns there.
    private var isUpdateOnly = false

    public init(locations: InstallLocations = InstallLocations(),
                installer: Installer = .bundled(),
                serverAnswers: @escaping @Sendable (Int) async -> Bool
                  = { await ServerCheck.answers(port: $0) },
                programName: @escaping @Sendable (Int32) -> String?
                  = { ServerCheck.programName(of: $0) },
                runningVersion: @escaping @Sendable (Int) async -> ServerVersion?
                  = { await ServerCheck.version(port: $0, attempts: 2) })
    {
        self.locations = locations
        self.installer = installer
        self.serverAnswers = serverAnswers
        self.programName = programName
        self.runningVersion = runningVersion
        installed = InstalledAgent.read(locations)
        if installed != nil { step = .home }
        fillInInstalled()
    }

    public var isUpdate: Bool { installed != nil }

    /// A script is running, which closing must not interrupt.
    public var isBusy: Bool { isInstalling || isUninstalling }

    /// The chosen folder, if it is not the installed one.
    private var changedMusicDirectory: String? {
        guard let musicDirectory else { return nil }
        if let old = installed?.musicDirectory,
           (old as NSString).standardizingPath == (musicDirectory as NSString).standardizingPath
        {
            return nil
        }
        return musicDirectory
    }

    private var changedNetwork: NetworkChoice? {
        network == installed?.network ? nil : network
    }

    /// An installed server may keep a network setting that is neither choice.
    private var hasNetwork: Bool {
        network != nil || (installed != nil && installed?.network == nil)
    }

    /// What is not changed is not checked: the installer keeps it as it is.
    private var canInstall: Bool {
        if installed == nil { return folder.isUsable && network != nil }
        return changedMusicDirectory == nil || folder.isUsable
    }

    public var canContinue: Bool {
        switch step {
        case .music: folder.isUsable
        case .network: hasNetwork
        case .install: canInstall && !isInstalling
        case .home, .result, .confirmUninstall, .uninstalled: false
        }
    }

    public var versionChange: VersionChange? {
        guard installed != nil, let new = installer.buildInfo else { return nil }
        guard let old = installedBuild else { return .different(new) }
        if new.isOlder(than: old) { return .older(new: new, installed: old) }
        return old == new ? nil : .different(new)
    }

    /// The build of the installed files, there even when the server is not.
    public var installedBuild: BuildInfo? {
        BuildInfo.load(locations.installedBuildInfo)
    }

    private func fillInInstalled() {
        network = installed?.network
        if let folder = installed?.musicDirectory {
            choose(folder: folder)
        } else {
            scan?.cancel()
            musicDirectory = nil
            folder = .notChosen
        }
    }

    public func checkServer() async {
        guard let port = installed?.port else { return }
        server = .checking
        let version = await runningVersion(port)
        server = version.map(ServerState.running) ?? .notRunning
    }

    /// Install the app's server, leaving the settings alone.
    public func update() {
        guard step == .home else { return }
        fillInInstalled()
        isUpdateOnly = true
        step = .install
    }

    public func changeSettings() {
        guard step == .home else { return }
        fillInInstalled()
        isUpdateOnly = false
        step = .music
    }

    public func askToUninstall() {
        guard step == .home else { return }
        step = .confirmUninstall
    }

    public func choose(folder path: String) {
        scan?.cancel()
        musicDirectory = path
        folder = .checking
        scan = Task { [weak self] in
            for await status in MusicFolder.scan(path) {
                if Task.isCancelled { return }
                self?.folder = status
            }
        }
    }

    /// Returns once the chosen folder has been counted.
    func waitForScan() async {
        await scan?.value
    }

    public func next() {
        guard canContinue else { return }
        switch step {
        case .music: step = .network
        case .network: step = .install
        case .install:
            if case .older = versionChange {
                isAskingAboutOlder = true
            } else {
                startInstall()
            }
        case .home, .result, .confirmUninstall, .uninstalled: break
        }
    }

    public func installOlder() {
        guard isAskingAboutOlder else { return }
        isAskingAboutOlder = false
        startInstall()
    }

    public func keepNewer() {
        isAskingAboutOlder = false
    }

    public func back() {
        guard !isBusy else { return }
        isAskingAboutOlder = false
        switch step {
        case .music: if installed != nil { step = .home }
        case .network: step = .music
        case .install: step = isUpdateOnly ? .home : .network
        case .result: step = .install
        case .confirmUninstall:
            uninstallProblem = nil
            step = .home
        case .home, .uninstalled: break
        }
    }

    public func uninstall() {
        guard beginUninstall() else { return }
        Task { await finishUninstall() }
    }

    /// The whole uninstall, returning when it has ended.
    func runUninstall() async {
        guard beginUninstall() else { return }
        await finishUninstall()
    }

    /// Marks the uninstall as running before anything can ask to close.
    private func beginUninstall() -> Bool {
        guard step == .confirmUninstall, !isBusy else { return false }
        isUninstalling = true
        output = ""
        uninstallProblem = nil
        return true
    }

    private func finishUninstall() async {
        let (status, problem) = await follow(installer.uninstaller.run([]))
        if status == 0 {
            // without a path, the script says why in brackets
            keptDatabase = output.firstMatch(of: /kept: the database (\/[^\n]*)/)
              .map { String($0.1) }
            installed = nil
            step = .uninstalled
        } else {
            uninstallProblem = status.map { "The uninstaller stopped with an error (status \($0))." }
              ?? "The uninstaller could not be run. \(problem)"
        }
        isUninstalling = false
        finished()
    }

    /// Collects the output as it comes; the status is nil if the script never ran.
    private func follow(_ events: AsyncStream<Installer.Event>) async -> (Int32?, String) {
        var bytes = Data()
        var status: Int32?
        var problem = "It ended without a result."
        for await event in events {
            switch event {
            case .output(let data):
                bytes.append(data)
                output = String(decoding: bytes, as: UTF8.self)
            case .exited(let code):
                status = code
            case .couldNotRun(let reason):
                problem = reason
            }
        }
        return (status, problem)
    }

    private func startInstall() {
        guard let run = beginInstall() else { return }
        Task { await finishInstall(run) }
    }

    /// The whole install, returning when the outcome is known.
    func install() async {
        guard let run = beginInstall() else { return }
        await finishInstall(run)
    }

    private struct Run {
        let arguments: [String]
        let previous: InstalledAgent?
    }

    /// Marks the install as running before anything can ask to close.
    private func beginInstall() -> Run? {
        guard !isBusy else { return nil }
        // read again: an earlier attempt may have left an agent behind
        installed = InstalledAgent.read(locations)
        guard canInstall else { return nil }
        isInstalling = true
        output = ""
        outcome = nil
        let isInstalled = installed != nil
        return Run(arguments: Installer.arguments(
                     musicDirectory: isInstalled ? changedMusicDirectory : musicDirectory,
                     network: isInstalled ? changedNetwork : network,
                     isInstalled: isInstalled),
                   previous: installed)
    }

    private func finishInstall(_ run: Run) async {
        let (status, problem) = await follow(installer.run(run.arguments))
        installed = InstalledAgent.read(locations)
        let port = installed?.port ?? run.previous?.port ?? InstallLocations.defaultPort
        var result: InstallOutcome
        if let status {
            result = .from(status: status, output: output, port: port,
                           wasInstalled: run.previous != nil, programName: programName)
        } else {
            result = .couldNotRun(problem)
        }
        if result == .running, !(await serverAnswers(port)) {
            result = .notAnswering(port: port)
        }
        outcome = result
        isInstalling = false
        step = .result
        finished()
    }

    private func finished() {
        let finished = whenFinished
        whenFinished = nil
        finished?()
    }
}
