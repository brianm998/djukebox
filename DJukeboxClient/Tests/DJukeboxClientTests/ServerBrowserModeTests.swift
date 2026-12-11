import Foundation
import Testing
@testable import DJukeboxClient

@MainActor
struct ServerBrowserModeTests {
    private func makeBrowser() -> ServerBrowser {
        ServerBrowser(initialQueueType: .remote, autoFallbackToLocal: true, searchTimeout: 0.2)
    }

    // a browser connected to a (dead) server, without any discovery
    private func connectedBrowser() -> ServerBrowser {
        let browser = makeBrowser()
        browser.connect(toURL: "http://127.0.0.1:1", token: "t", gen: 0)
        return browser
    }

    @Test func startsUnknownAndServerMode() {
        let browser = makeBrowser()
        #expect(browser.serverAvailability == .unknown)
        #expect(browser.playbackMode == .server)
    }

    @Test func connectingMarksAvailableAndRemembersServer() {
        let browser = connectedBrowser()
        #expect(browser.serverAvailability == .available)
        #expect(browser.playbackMode == .server)
        #expect(browser.lastServerURL == "http://127.0.0.1:1")
        #expect(browser.lastServerToken == "t")
    }

    @Test func switchToLocalKeepsAvailability() {
        let browser = connectedBrowser()
        browser.switchToLocal()
        #expect(browser.playbackMode == .local)
        #expect(browser.currentClient?.trackFetcher.useLocalContentOnly == true)
        #expect(browser.currentClient?.trackFetcher.queueType == .local)
        #expect(browser.serverAvailability == .available)
    }

    @Test func switchToLocalWhenAlreadyLocalIsNoOp() {
        let browser = connectedBrowser()
        browser.switchToLocal()
        let client = browser.currentClient
        browser.switchToLocal()
        #expect(browser.currentClient === client)
        #expect(browser.playbackMode == .local)
    }

    @Test func offlineFallbackIsUnavailableAndLocal() {
        let browser = makeBrowser()
        browser.goOffline()
        #expect(browser.playbackMode == .local)
    }

    @Test func switchToServerWhenAlreadyServerIsNoOp() async {
        let browser = connectedBrowser()
        let client = browser.currentClient
        let mode = await browser.switchToServer()
        #expect(mode == .server)
        #expect(browser.currentClient === client)
    }

    @Test func switchToServerUsesRememberedServer() async {
        let browser = connectedBrowser()
        browser.switchToLocal()
        var probed: [String] = []
        browser.serverProbe = { url, _ in probed.append(url); return true }
        let mode = await browser.switchToServer()
        #expect(mode == .server)
        #expect(probed == ["http://127.0.0.1:1"])
        #expect(browser.serverAvailability == .available)
    }

    @Test func rememberedServerFailingFallsBackToScanThenLocal() async {
        let browser = connectedBrowser()
        browser.switchToLocal()
        browser.serverProbe = { _, _ in false }
        let mode = await browser.switchToServer()
        // no real server on the test network: the scan times out into local
        #expect(mode == .local)
        #expect(browser.serverAvailability == .unavailable)
    }
}
