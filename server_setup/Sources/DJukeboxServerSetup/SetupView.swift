import AppKit
import ServerSetupCore
import SwiftUI

/// The one window: a screen for each step.
struct SetupView: View {
    static let size = CGSize(width: 580, height: 460)

    @ObservedObject var model: SetupModel
    let chooseFolder: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            switch model.step {
            case .home: home
            case .music: music
            case .network: network
            case .install: install
            case .result: result
            case .confirmUninstall: confirmUninstall
            case .uninstalled: uninstalled
            }
        }
        .padding(28)
        .frame(width: Self.size.width, height: Self.size.height, alignment: .topLeading)
        .background(Color(nsColor: .windowBackgroundColor))
        .task(id: model.step) {
            if model.step == .home { await model.checkServer() }
        }
    }

    // MARK: - screens

    @ViewBuilder private var home: some View {
        heading("Your DJukebox server")
        note("A server is installed on this Mac.")
        VStack(alignment: .leading, spacing: 8) {
            Text("Music: \(model.installed?.musicDirectory ?? "unknown")")
                .lineLimit(3).truncationMode(.middle).textSelection(.enabled)
            Text("Who can connect: \(model.installed?.network?.title ?? "a custom address")")
            Text("Installed version: \(installedVersion)")
            HStack(spacing: 6) {
                switch model.server {
                case .checking:
                    ProgressView().controlSize(.small)
                    Text("Checking whether the server is running…")
                case .running:
                    Image(systemName: "checkmark.circle.fill").foregroundColor(.green)
                    Text("The server is running.")
                case .notRunning:
                    Image(systemName: "exclamationmark.triangle.fill").foregroundColor(.orange)
                    Text("The server is not running.")
                }
            }
        }
        Spacer()
        HStack {
            Button("Uninstall…") { model.askToUninstall() }
            Spacer()
            Button("Change Settings…") { model.changeSettings() }
            Button("Update") { model.update() }.keyboardShortcut(.defaultAction)
        }
    }

    private var installedVersion: String {
        if case .running(let version) = model.server { return version.summary }
        let build = model.installedBuild?.summary ?? ""
        return build.isEmpty ? "unknown" : build
    }

    @ViewBuilder private var confirmUninstall: some View {
        heading("Uninstall the server?")
        Text("The server is removed and no longer starts when you log in.")
            .fixedSize(horizontal: false, vertical: true)
        Text("Its database and logs are kept, and your music is not touched.")
            .fixedSize(horizontal: false, vertical: true)
        if model.isUninstalling {
            HStack(spacing: 10) {
                ProgressView().controlSize(.small)
                Text("Uninstalling…")
            }
        }
        if let problem = model.uninstallProblem {
            Text(problem).fixedSize(horizontal: false, vertical: true)
            outputBox
        }
        Spacer(minLength: 0)
        HStack {
            Button("Cancel") { model.back() }.disabled(model.isUninstalling)
            Spacer()
            Button("Uninstall") { model.uninstall() }.disabled(model.isUninstalling)
        }
    }

    @ViewBuilder private var uninstalled: some View {
        heading("The server was uninstalled")
        if let database = model.keptDatabase {
            Text("Your database was kept here:")
            Text(database).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
        } else {
            Text("Your database was kept.")
        }
        note("Logs are kept in ~/Library/Logs/djukebox. Your music was not touched.")
        Spacer()
        HStack {
            Spacer()
            Button("Done") { NSApplication.shared.terminate(nil) }
                .keyboardShortcut(.defaultAction)
        }
    }

    @ViewBuilder private var music: some View {
        heading("Where is your music?")
        HStack {
            Button("Choose Folder…", action: chooseFolder)
            if let path = model.musicDirectory {
                Text(path).lineLimit(2).truncationMode(.middle).textSelection(.enabled)
            }
        }
        folderStatus
        Spacer()
        buttons(next: "Continue", back: model.isUpdate)
    }

    @ViewBuilder private var network: some View {
        heading("Who can connect?")
        ForEach(NetworkChoice.allCases, id: \.self) { choice in
            Button {
                model.network = choice
            } label: {
                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: model.network == choice ? "largecircle.fill.circle" : "circle")
                        .font(.title3)
                        .foregroundColor(model.network == choice ? .accentColor : .secondary)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(choice.title).font(.headline)
                        note(choice.explanation)
                    }
                    Spacer()
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(model.network == choice ? .isSelected : [])
        }
        Spacer()
        buttons(next: "Continue")
    }

    @ViewBuilder private var install: some View {
        heading(model.isUpdate ? "Update the server" : "Install the server")
        VStack(alignment: .leading, spacing: 8) {
            Text("Music: \(model.musicDirectory ?? "as installed")")
                .lineLimit(3).truncationMode(.middle)
            folderStatus
            Text("Who can connect: \(model.network?.title ?? "as installed")")
        }
        versionNote
        note("The server starts by itself each time you log in.")
        note("macOS may ask for permission to reach your music folder or your network. Choose Allow.")
        if model.isInstalling {
            HStack(spacing: 10) {
                ProgressView().controlSize(.small)
                Text(model.isUpdate ? "Updating… this can take a few minutes."
                                    : "Installing… this can take a few minutes.")
            }
        }
        Spacer()
        if model.isAskingAboutOlder {
            HStack {
                Spacer()
                Button("Cancel") { model.keepNewer() }.keyboardShortcut(.defaultAction)
                Button("Install Older Server") { model.installOlder() }
            }
        } else {
            buttons(next: model.isUpdate ? "Update" : "Install")
        }
    }

    @ViewBuilder private var versionNote: some View {
        switch model.versionChange {
        case .different(let new):
            note("This also changes the installed server to the one in this app: \(new.summary).")
        case .older(let new, let installed):
            HStack(alignment: .top, spacing: 6) {
                Image(systemName: "exclamationmark.triangle.fill").foregroundColor(.orange)
                Text(model.isAskingAboutOlder
                       ? "Install the older server anyway? It replaces \(installed.summary) with \(new.summary)."
                       : "The server in this app (\(new.summary)) is older than the installed one (\(installed.summary)).")
                    .fixedSize(horizontal: false, vertical: true)
            }
        case nil:
            EmptyView()
        }
    }

    @ViewBuilder private var result: some View {
        if let outcome = model.outcome {
            HStack(spacing: 10) {
                Image(systemName: outcome.isSuccess ? "checkmark.circle.fill"
                                                    : "exclamationmark.triangle.fill")
                    .font(.title)
                    .foregroundColor(outcome.isSuccess ? .green : .orange)
                heading(outcome.title)
            }
            Text(outcome.explanation(network: model.network))
                .fixedSize(horizontal: false, vertical: true)
            if !outcome.isSuccess && !model.output.isEmpty {
                outputBox
            }
            Spacer(minLength: 0)
            HStack {
                if !outcome.isSuccess {
                    Button("Copy Output") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(model.output, forType: .string)
                    }
                    .disabled(model.output.isEmpty)
                }
                Spacer()
                if outcome.isSuccess {
                    Button("Done") { NSApplication.shared.terminate(nil) }
                        .keyboardShortcut(.defaultAction)
                } else {
                    Button("Try Again") { model.back() }.keyboardShortcut(.defaultAction)
                }
            }
        }
    }

    // MARK: - parts

    private var outputBox: some View {
        ScrollView {
            Text(model.output)
                .font(.system(.caption, design: .monospaced))
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(8)
        }
        .background(Color(nsColor: .textBackgroundColor))
        .border(Color(nsColor: .separatorColor))
    }

    private var folderStatus: some View {
        let warns: Bool
        switch model.folder {
        case .unusable, .counted(0): warns = true
        default: warns = false
        }
        return HStack(alignment: .top, spacing: 6) {
            if warns {
                Image(systemName: "exclamationmark.triangle.fill").foregroundColor(.orange)
            }
            Text(model.folder.message).fixedSize(horizontal: false, vertical: true)
        }
    }

    private func heading(_ text: String) -> some View {
        Text(text).font(.title).bold()
    }

    private func note(_ text: String) -> some View {
        Text(text).foregroundColor(.secondary).fixedSize(horizontal: false, vertical: true)
    }

    private func buttons(next: String, back: Bool = true) -> some View {
        HStack {
            if back {
                Button("Back") { model.back() }.disabled(model.isInstalling)
            }
            Spacer()
            Button(next) { model.next() }
                .keyboardShortcut(.defaultAction)
                .disabled(!model.canContinue)
        }
    }
}
