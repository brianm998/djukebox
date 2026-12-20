import Foundation
import Testing
@testable import DJukeboxClient

@MainActor
struct CarPlayPlaybackPolicyTests {
    private func makeBoth(_ queue: PlayingQueueType) -> (TrackFetcher, FakeAudioPlayer, FakeAudioPlayer) {
        let fetcher = makeFetcher()
        let local = FakeAudioPlayer()
        let remote = FakeAudioPlayer()
        let history = HistoryFetcher(withServer: OfflineServer(), trackFetcher: fetcher)
        fetcher.add(queueType: .local,
                    withPlayer: AsyncAudioPlayer(player: local, fetcher: fetcher, history: history))
        fetcher.add(queueType: .remote,
                    withPlayer: AsyncAudioPlayer(player: remote, fetcher: fetcher, history: history))
        try? fetcher.watch(queue: queue)
        return (fetcher, local, remote)
    }

    @Test func remoteSwitchesToLocal() {
        let (fetcher, _, _) = makeBoth(.remote)
        #expect(fetcher.queueType == .remote)
        carPlayDidConnect(fetcher)
        #expect(fetcher.queueType == .local)
    }

    @Test func alreadyLocalIsUnchanged() {
        let (fetcher, _, _) = makeBoth(.local)
        carPlayDidConnect(fetcher)
        #expect(fetcher.queueType == .local)
    }

    @Test func serverQueueIsUntouched() {
        let (fetcher, _, remote) = makeBoth(.remote)
        remote.trackQueue = ["a", "b"]
        carPlayDidConnect(fetcher)
        #expect(remote.trackQueue == ["a", "b"])
        #expect(!remote.isPaused)
    }

    @Test func clientArrivingAfterConnectIsSwitched() {
        // CarPlay was already connected; the client (and its fetcher) shows up
        // later and the policy is applied then.
        let (fetcher, _, _) = makeBoth(.remote)
        carPlayDidConnect(fetcher)
        #expect(fetcher.queueType == .local)
    }
}
