import Combine
import Foundation

public enum SetupStep: Equatable, Sendable {
    case music, network, install, result
}

/// What the four screens show and do.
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

    /// Called once when the current install has ended.
    public var whenFinished: (@MainActor () -> Void)?

    private let locations: InstallLocations
    private let installer: Installer
    private let serverAnswers: @Sendable (Int) async -> Bool
    private let programName: @Sendable (Int32) -> String?
    private var scan: Task<Void, Never>?

    public init(locations: InstallLocations = InstallLocations(),
                installer: Installer = .bundled(),
                serverAnswers: @escaping @Sendable (Int) async -> Bool
                  = { await ServerCheck.answers(port: $0) },
                programName: @escaping @Sendable (Int32) -> String?
                  = { ServerCheck.programName(of: $0) })
    {
        self.locations = locations
        self.installer = installer
        self.serverAnswers = serverAnswers
        self.programName = programName
        installed = InstalledAgent.read(locations)
        network = installed?.network
        if let folder = installed?.musicDirectory {
            choose(folder: folder)
        }
    }

    public var isUpdate: Bool { installed != nil }

    public var canContinue: Bool {
        switch step {
        case .music: folder.isUsable
        case .network: network != nil
        case .install: folder.isUsable && network != nil && !isInstalling
        case .result: false
        }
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
        case .install: startInstall()
        case .result: break
        }
    }

    public func back() {
        guard !isInstalling else { return }
        switch step {
        case .music: break
        case .network: step = .music
        case .install: step = .network
        case .result: step = .install
        }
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
        guard !isInstalling, folder.isUsable,
              let musicDirectory, let network else { return nil }
        isInstalling = true
        output = ""
        outcome = nil
        // read again: an earlier attempt may have left an agent behind
        installed = InstalledAgent.read(locations)
        return Run(arguments: Installer.arguments(musicDirectory: musicDirectory,
                                                  network: network,
                                                  isInstalled: installed != nil),
                   previous: installed)
    }

    private func finishInstall(_ run: Run) async {
        var bytes = Data()
        var status: Int32?
        var problem = "It ended without a result."
        for await event in installer.run(run.arguments) {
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
        let finished = whenFinished
        whenFinished = nil
        finished?()
    }
}
