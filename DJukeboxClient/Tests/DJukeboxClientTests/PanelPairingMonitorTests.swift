#if os(macOS)
import SwiftUI
import Testing
@testable import DJukeboxClient

@MainActor
struct PanelPairingMonitorTests {
    private func makeBrowser() -> ServerBrowser {
        ServerBrowser(initialQueueType: .remote, autoFallbackToLocal: true, searchTimeout: 0.2, environment: makeEnvironment())
    }

    private func makeController(_ browser: ServerBrowser) -> PanelWindowController {
        PanelWindowController(browser: browser) { _, _ in AnyView(EmptyView()) }
    }

    @Test func noMonitorWithoutClient() {
        let controller = makeController(makeBrowser())
        controller.syncPairingMonitor()
        #expect(controller.pairingMonitor == nil)
    }

    @Test func oneMonitorPerClientAcrossSyncs() {
        let browser = makeBrowser()
        browser.connect(toURL: "http://127.0.0.1:1", token: "t", gen: 0)
        let controller = makeController(browser)
        let first = controller.pairingMonitor
        #expect(first != nil)
        controller.syncPairingMonitor()
        controller.syncPairingMonitor()
        #expect(controller.pairingMonitor === first)
    }

    @Test func restartsWhenClientChanges() {
        let browser = makeBrowser()
        browser.connect(toURL: "http://127.0.0.1:1", token: "t", gen: 0)
        let controller = makeController(browser)
        let first = controller.pairingMonitor
        browser.connect(toURL: "http://127.0.0.1:1", token: "t", gen: 0)
        controller.syncPairingMonitor()
        #expect(controller.pairingMonitor != nil)
        #expect(controller.pairingMonitor !== first)
    }

    @Test func stoppedWhenOffline() {
        let browser = makeBrowser()
        browser.connect(toURL: "http://127.0.0.1:1", token: "t", gen: 0)
        let controller = makeController(browser)
        #expect(controller.pairingMonitor != nil)
        browser.goOffline()
        controller.syncPairingMonitor()
        #expect(controller.pairingMonitor == nil)
    }
}
#endif
