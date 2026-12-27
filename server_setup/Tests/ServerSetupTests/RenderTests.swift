import AppKit
import SwiftUI
import Testing
@testable import DJukeboxServerSetup
@testable import ServerSetupCore

/// Draws each screen into a bitmap, without ever showing a window. Set
/// SERVER_SETUP_RENDER_DIR to keep the pictures.
@MainActor
struct RenderTests {
    private func render(_ model: SetupModel, dark: Bool) throws -> NSBitmapImageRep {
        _ = NSApplication.shared
        let view = NSHostingView(rootView: SetupView(model: model, chooseFolder: {}))
        view.frame = CGRect(origin: .zero, size: SetupView.size)
        let window = NSWindow(contentRect: view.frame, styleMask: [.titled],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        window.contentView = view
        view.layoutSubtreeIfNeeded()
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.1))
        let bitmap = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: bitmap)
        #expect(!window.isVisible)
        return bitmap
    }

    /// The background's brightness, and how many sampled pixels stand out from it.
    private func contrast(of bitmap: NSBitmapImageRep) throws -> (Double, Int) {
        func luminance(_ x: Int, _ y: Int) throws -> Double {
            let color = try #require(bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB))
            return 0.2126 * color.redComponent + 0.7152 * color.greenComponent
              + 0.0722 * color.blueComponent
        }
        let background = try luminance(3, 3)
        var standing = 0
        for x in stride(from: 0, to: bitmap.pixelsWide, by: 2) {
            for y in stride(from: 0, to: bitmap.pixelsHigh, by: 2)
              where try abs(luminance(x, y) - background) > 0.35 {
                standing += 1
            }
        }
        return (background, standing)
    }

    private func model(_ step: SetupStep, failed: Bool = false) throws -> SetupModel {
        let model = SetupModel(
            locations: InstallLocations(home: URL(fileURLWithPath: "/nonexistent")),
            installer: Installer(script: URL(fileURLWithPath: "/nonexistent")),
            runningVersion: { _ in nil })
        model.step = step
        model.musicDirectory = "/Users/someone/Music/My Records"
        model.folder = .counted(step == .music ? 0 : 1234)
        if step != .network { model.network = .lan }
        if step == .home {
            model.installed = InstalledAgent(musicDirectory: model.musicDirectory, network: .lan)
        }
        if step == .uninstalled {
            model.keptDatabase = "/Users/someone/Library/Application Support/DJukebox/db.sqlite"
        }
        if step == .confirmUninstall && failed {
            model.uninstallProblem = "The uninstaller stopped with an error (status 1)."
            model.output = "error: agent did not unload"
        }
        if step == .result {
            model.outcome = failed ? .portInUse(port: 8080, program: "Run") : .running
            if failed {
                model.output = "error: port 8080 is already in use by pid 77: Run serve\nStop that server first."
            }
        }
        return model
    }

    @Test(arguments: [false, true])
    func everyScreenIsReadable(dark: Bool) throws {
        let screens: [(String, SetupStep, Bool)] = [
            ("1-music", .music, false), ("2-network", .network, false),
            ("3-install", .install, false), ("4-running", .result, false),
            ("4-failed", .result, true), ("0-home", .home, false),
            ("5-uninstall", .confirmUninstall, false), ("5-not-removed", .confirmUninstall, true),
            ("6-uninstalled", .uninstalled, false),
        ]
        for (name, step, failed) in screens {
            let bitmap = try render(model(step, failed: failed), dark: dark)
            if let directory = ProcessInfo.processInfo.environment["SERVER_SETUP_RENDER_DIR"] {
                let png = try #require(bitmap.representation(using: .png, properties: [:]))
                try png.write(to: URL(fileURLWithPath: directory)
                                .appendingPathComponent("\(name)-\(dark ? "dark" : "light").png"))
            }
            let (background, standing) = try contrast(of: bitmap)
            #expect(dark ? background < 0.35 : background > 0.65, "\(name)")
            #expect(standing > 500, "\(name): \(standing)")
        }
    }
}
