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

    @Test func attachingOnTheServersQueueLogsTheSwitch() async {
        let log = makeLog()
        defer { try? FileManager.default.removeItem(at: log.fileURL) }
        let (fetcher, local, _) = makeBoth(.remote)
        local.isPaused = true
        await carPlayDidConnect(fetcher, playbackLog: log).value
        await carPlayDidConnect(fetcher, playbackLog: log).value
        #expect(loggedEvents(log) == [
            "carplay client attached: was on the server queue, switched to the phone's paused=yes queued=0",
            "carplay client attached: was on the phone queue, not switched paused=yes queued=0",
        ])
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

    // a fresh browser has generation 0, and connect() doesn't bump it
    private func connect(_ browser: ServerBrowser) {
        browser.connect(toURL: "http://127.0.0.1:1", token: "t", gen: 0)
    }

    // A new client restores the queue saved by the last one. Coming back from
    // offline forces the server queue instead, whatever was saved.
    private func reconnectOnServerQueue(_ browser: ServerBrowser) {
        browser.currentClient?.trackFetcher.useLocalContentOnly = true
        connect(browser)
    }

    @Test func lateClientIsAttachedInLocalMode() {
        let browser = ServerBrowser(initialQueueType: .remote, environment: makeEnvironment())
        var attached: [Client] = []
        let following = followClientsForCarPlay(of: browser) { attached.append($0) }
        #expect(attached.isEmpty)
        // nothing times out: whenever the client arrives, it is attached
        connect(browser)
        #expect(attached.count == 1)
        #expect(attached.first === browser.currentClient)
        #expect(attached.first?.trackFetcher.queueType == .local)
        following.cancel()
    }

    @Test func replacementClientIsAttachedInLocalMode() {
        let browser = ServerBrowser(initialQueueType: .remote, environment: makeEnvironment())
        connect(browser)
        var attached: [Client] = []
        let following = followClientsForCarPlay(of: browser) { attached.append($0) }
        #expect(attached.count == 1)
        reconnectOnServerQueue(browser)
        #expect(attached.count == 2)
        #expect(attached.last !== attached.first)
        #expect(attached.last === browser.currentClient)
        #expect(attached.last?.trackFetcher.queueType == .local)

        // CarPlay gone: later clients are left as they come
        following.cancel()
        reconnectOnServerQueue(browser)
        #expect(attached.count == 2)
        #expect(browser.currentClient?.trackFetcher.queueType == .remote)
    }
}
