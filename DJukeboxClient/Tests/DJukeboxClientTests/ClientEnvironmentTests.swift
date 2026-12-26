import Foundation
import Testing
@testable import DJukeboxClient

@MainActor
struct ClientEnvironmentTests {
    // `.live` traps when this is true, failing whichever test reached for it
    @Test func theGuardSeesTheTestRunner() {
        #expect(ClientEnvironment.isRunningTests)
    }

    @Test func offlineClientKeepsEverythingInItsEnvironment() async throws {
        let environment = makeEnvironment()
        defer { environment.remove() }
        let browser = ServerBrowser(autoFallbackToLocal: true, environment: environment)
        browser.goOffline()
        let client = try #require(browser.currentClient)
        defer { client.shutdown() }

        let library = try #require(environment.libraryDirectory)
        let database = library.appendingPathComponent("Application Support/DJukebox/AudioTracks")
            .appendingPathComponent(LocalCache.databaseName)
        #expect(FileManager.default.fileExists(atPath: database.path))

        let state = try #require(environment.runtimeStateURL)
        for _ in 0..<250 where !FileManager.default.fileExists(atPath: state.path) {
            browser.saveRuntimeState()
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(FileManager.default.fileExists(atPath: state.path))
        #expect(client.trackFetcher.stateFileURL == state)
        #expect(client.trackFetcher.masterGainStore?.defaults === environment.defaults)
        #expect(client.trackFetcher.downloads === environment.downloads)
    }

    @Test func pairingTokenIsKeptInTheStateDirectory() throws {
        let environment = makeEnvironment()
        defer { environment.remove() }
        #expect(environment.pairingStore.load() == nil)
        environment.pairingStore.save("token")
        #expect(environment.pairingStore.load() == "token")
        let state = try #require(environment.stateDirectory)
        #expect(FileManager.default.fileExists(atPath: state.appendingPathComponent("Pairing.json").path))
    }
}
