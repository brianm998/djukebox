import AppKit
import ServerSetupCore
import SwiftUI

@main
@MainActor
final class ServerSetupApp: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private let model = SetupModel()
    private var window: NSWindow?
    private var closingWhenFinished = false

    static func main() {
        let application = NSApplication.shared
        let delegate = ServerSetupApp()
        application.delegate = delegate
        application.setActivationPolicy(.regular)
        application.mainMenu = mainMenu()
        withExtendedLifetime(delegate) { application.run() }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let view = SetupView(model: model) { [weak self] in self?.chooseFolder() }
        let window = NSWindow(contentViewController: NSHostingController(rootView: view))
        window.title = "DJukebox Server Setup"
        window.styleMask = [.titled, .closable, .miniaturizable]
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.center()
        window.makeKeyAndOrderFront(nil)
        self.window = window
        NSApplication.shared.activate(ignoringOtherApps: true)
    }

    private func chooseFolder() {
        guard let window else { return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = "Choose"
        panel.message = "Choose the folder that holds your music"
        panel.beginSheetModal(for: window) { [weak self] response in
            if response == .OK, let url = panel.url {
                self?.model.choose(folder: url.path)
            }
        }
    }

    // MARK: - closing while a script runs

    // A script is never interrupted: quitting waits for it to finish or to
    // put the previous version back.

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard model.isBusy else { return true }
        askToCloseWhenFinished()
        return false
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        !model.isBusy
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard model.isBusy else { return .terminateNow }
        if !closingWhenFinished { askToCloseWhenFinished() }
        return .terminateCancel
    }

    private func askToCloseWhenFinished() {
        guard let window, window.attachedSheet == nil else { return }
        let alert = NSAlert()
        if model.isUninstalling {
            alert.messageText = "The server is still being uninstalled"
            alert.informativeText = "Setup can close by itself once it has finished."
        } else {
            alert.messageText = "The server is still being installed"
            alert.informativeText = "Stopping halfway could leave it broken. Setup can close by itself once the installation has finished, or has put the previous version back."
        }
        alert.addButton(withTitle: "Keep Open")
        alert.addButton(withTitle: "Close When Finished")
        alert.beginSheetModal(for: window) { [weak self] response in
            guard let self, response == .alertSecondButtonReturn else { return }
            // it may have ended while the question was up
            guard model.isBusy else {
                installEndedWhileClosing()
                return
            }
            closingWhenFinished = true
            model.whenFinished = { [weak self] in self?.installEndedWhileClosing() }
            window.orderOut(nil)
        }
    }

    private func installEndedWhileClosing() {
        closingWhenFinished = false
        // after an uninstall, stay open: where the database is must be seen
        if model.step != .uninstalled && model.step != .confirmUninstall
             && model.outcome?.isSuccess == true
        {
            NSApplication.shared.terminate(nil)
        } else {
            // a failure must not vanish unseen
            window?.makeKeyAndOrderFront(nil)
            NSApplication.shared.activate(ignoringOtherApps: true)
        }
    }

    private static func mainMenu() -> NSMenu {
        let main = NSMenu()
        func submenu(_ title: String, _ items: [(String, Selector, String)]) {
            let menu = NSMenu(title: title)
            for (name, action, key) in items {
                menu.addItem(withTitle: name, action: action, keyEquivalent: key)
            }
            let item = NSMenuItem()
            item.submenu = menu
            main.addItem(item)
        }
        submenu("DJukebox Server Setup", [
            ("Quit DJukebox Server Setup", #selector(NSApplication.terminate(_:)), "q"),
        ])
        submenu("Edit", [
            ("Copy", #selector(NSText.copy(_:)), "c"),
            ("Select All", #selector(NSText.selectAll(_:)), "a"),
        ])
        submenu("Window", [
            ("Minimize", #selector(NSWindow.performMiniaturize(_:)), "m"),
            ("Close", #selector(NSWindow.performClose(_:)), "w"),
        ])
        return main
    }
}
