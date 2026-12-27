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
            case .music: music
            case .network: network
            case .install: install
            case .result: result
            }
        }
        .padding(28)
        .frame(width: Self.size.width, height: Self.size.height, alignment: .topLeading)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    // MARK: - screens

    @ViewBuilder private var music: some View {
        heading("Where is your music?")
        if model.isUpdate {
            note("A DJukebox server is already installed on this Mac. These are its settings; continue to update it.")
        }
        HStack {
            Button("Choose Folder…", action: chooseFolder)
            if let path = model.musicDirectory {
                Text(path).lineLimit(2).truncationMode(.middle).textSelection(.enabled)
            }
        }
        folderStatus
        Spacer()
        buttons(next: "Continue", back: false)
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
            Text("Music: \(model.musicDirectory ?? "")").lineLimit(3).truncationMode(.middle)
            folderStatus
            Text("Who can connect: \(model.network?.title ?? "")")
        }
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
        buttons(next: model.isUpdate ? "Update" : "Install")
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
            if !outcome.isSuccess {
                if !model.output.isEmpty {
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
