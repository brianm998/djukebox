import DJukeboxCommon
import Testing
@testable import DJukeboxClient

@MainActor
struct AudioLevelMonitorTests {
    private func queue(paused: Bool, tracks: [AudioTrack]) -> PlayingQueue {
        PlayingQueue(isPaused: paused, tracks: tracks,
                     playingTrackDuration: nil, playingTrackPosition: nil)
    }

    private func waitUntilStopped(_ monitor: AudioLevelMonitor) async throws {
        for _ in 0..<500 where monitor.isRunning {
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    @Test func loopRunsOnlyWhileSomethingPlays() async throws {
        let fetcher = makeFetcher()
        let monitor = AudioLevelMonitor(localMeter: AudioLevelMeter(), trackFetcher: fetcher)
        #expect(!monitor.isRunning)

        for stopped in [queue(paused: true, tracks: [makeTrack("a")]), queue(paused: false, tracks: [])] {
            fetcher.update(playingQueue: queue(paused: false, tracks: [makeTrack("a")]))
            #expect(monitor.isRunning)
            fetcher.update(playingQueue: stopped)
            try await waitUntilStopped(monitor)
            #expect(!monitor.isRunning)
            #expect(monitor.left == 0 && monitor.right == 0)
        }
    }
}
