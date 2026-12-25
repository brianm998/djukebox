import Foundation
import Testing
@testable import DJukeboxClient

@MainActor
struct OfflineAutoResumeTests {
    @Test func truthTable() {
        #expect(RuntimeState(isOffline: true, playingQueue: .local, playingTrack: "a").resumesOfflineOnLaunch)
        #expect(RuntimeState(isOffline: true, playingQueue: .local, pendingTracks: ["a"]).resumesOfflineOnLaunch)
        #expect(!RuntimeState(isOffline: true, playingQueue: .local).resumesOfflineOnLaunch)
        #expect(!RuntimeState(isOffline: true, playingQueue: .remote, playingTrack: "a").resumesOfflineOnLaunch)
        #expect(!RuntimeState(isOffline: false, playingQueue: .local, playingTrack: "a").resumesOfflineOnLaunch)
        #expect(!RuntimeState(playingQueue: .local).resumesOfflineOnLaunch)
    }

    @Test func resumingPlayingKeepsPosition() {
        let paused = RuntimeState(isPaused: true, isOffline: true, playingQueue: .local,
                                  playingTrack: "a", playingTrackPosition: 12, pendingTracks: ["b"])
        let resumed = paused.resumingPlaying()
        #expect(resumed.isPaused == false)
        #expect(resumed.playingTrack == "a")
        #expect(resumed.playingTrackPosition == 12)
        #expect(resumed.pendingTracks == ["b"])
        #expect(resumed.isOffline)
    }

    @Test func saveReloadRoundTrip() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("RuntimeState.json")
        RuntimeState(isPaused: true, isOffline: true, playingQueue: .local,
                     playingTrack: "a", playingTrackPosition: 12.5, pendingTracks: ["b", "c"]).save(to: url)
        let loaded = RuntimeState.saved(defaultPlayingQueue: .local, from: url)
        #expect(loaded.resumesOfflineOnLaunch)
        #expect(loaded.playingTrack == "a")
        #expect(loaded.playingTrackPosition == 12.5)
        #expect(loaded.pendingTracks == ["b", "c"])
    }

    @Test func launchWithoutSavedPlaylistStillSearches() {
        for saved in [RuntimeState(playingQueue: .local),
                      RuntimeState(isOffline: true, playingQueue: .local)] {
            let browser = ServerBrowser(autoFallbackToLocal: true, autoResumeOffline: true,
                                        searchTimeout: 0.2, environment: makeEnvironment())
            browser.startAtLaunch(savedState: saved)
            guard case .searching = browser.state else {
                Issue.record("expected .searching, got \(browser.state)")
                continue
            }
            browser.goOffline()
        }
    }

    @Test func macStyleBrowserIgnoresSavedPlaylist() {
        let browser = ServerBrowser(autoFallbackToLocal: true, searchTimeout: 0.2, environment: makeEnvironment())
        browser.startAtLaunch(savedState: RuntimeState(isOffline: true, playingQueue: .local, playingTrack: "a"))
        guard case .searching = browser.state else {
            Issue.record("expected .searching")
            return
        }
        browser.goOffline()
    }
}
