import Foundation
import os
import Testing
@testable import DJukeboxClient

// Answers every request with the HTTP status named by the URL's host
// ("s404.test" -> 404) and an approval body.
private final class StatusStub: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        guard let url = request.url else { return }
        let status = Int(url.host?.dropFirst().prefix(3) ?? "") ?? 500
        let response = HTTPURLResponse(url: url, statusCode: status,
                                       httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(#"{"code":"123456"}"#.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}

@MainActor
struct ActionFailureTests {
    // a remote queue whose every command fails
    private func makeUnreachable() -> TrackFetcher {
        let fetcher = makeFetcher(tracks: [makeTrack("a")])
        let player = ServerAudioPlayer(toUrl: "", withToken: "local")
        fetcher.add(queueType: .remote, withPlayer: player)
        fetcher.audioPlayer.player = player
        return fetcher
    }

    private func waitFor(_ condition: () -> Bool) async {
        for _ in 0..<250 where !condition() {
            try? await Task.sleep(for: .milliseconds(20))
        }
    }

    @Test func failedPlayAllShowsAnErrorAndReportsNoSuccess() async {
        let fetcher = makeUnreachable()
        let played = await fetcher.playAll([makeTrack("a")])
        #expect(!played)
        #expect(fetcher.userError?.message == "Couldn't play all tracks. Not connected to a server.")
        fetcher.dismissError()
        #expect(fetcher.userError == nil)
    }

    @Test func successfulPlayAllShowsNoError() async {
        let fetcher = makeFetcher(tracks: [makeTrack("a")])
        let history = HistoryFetcher(withServer: OfflineServer(), trackFetcher: fetcher)
        let player = AsyncAudioPlayer(player: FakeAudioPlayer(), fetcher: fetcher, history: history)
        fetcher.audioPlayer.player = player
        let played = await fetcher.playAll([makeTrack("a")])
        #expect(played)
        #expect(fetcher.userError == nil)
    }

    @Test func failedButtonCommandsAreShown() async {
        let fetcher = makeUnreachable()
        fetcher.shuffleQueue()
        await waitFor { fetcher.userError != nil }
        #expect(fetcher.userError?.message.hasPrefix("Couldn't shuffle the queue") == true)

        fetcher.dismissError()
        fetcher.clearPlayingQueue()
        await waitFor { fetcher.userError != nil }
        #expect(fetcher.userError?.message.hasPrefix("Couldn't clear the queue") == true)
    }

    @Test func failedVolumeSaveIsNotSuccess() async {
        let fetcher = makeFetcher()
        let saved = await fetcher.setVolume(decibels: 3, scope: .track, for: makeTrack("a"))
        #expect(!saved)
        #expect(fetcher.userError?.message.hasPrefix("Couldn't save the volume") == true)
    }

    @Test func aBrowseWindowsFailureReachesTheSharedBanner() {
        let shared = makeFetcher()
        let browsing = TrackFetcher(browsing: shared)
        browsing.report("Couldn't do it")
        #expect(shared.userError?.message == "Couldn't do it.")
    }

    @Test func cachingWithoutALocalStoreIsShown() {
        let fetcher = makeFetcher()
        fetcher.cache(tracks: [makeTrack("a")])
        #expect(fetcher.userError != nil)
    }

    private func makeMonitor(status: Int,
                             onUnauthorized: (@Sendable () -> Void)? = nil) -> PairingMonitor {
        let server = ServerConnection(toUrl: "http://s\(status).test", withToken: "t",
                                      onUnauthorized: onUnauthorized)
        let monitor = PairingMonitor(server: server)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StatusStub.self]
        monitor.session = URLSession(configuration: configuration)
        return monitor
    }

    private let request = PendingPairRequest(requestId: "abc", name: "Phone", createdAt: 0)

    @Test func failedPairingApprovalIsShown() async {
        let monitor = makeMonitor(status: 404)
        monitor.approve(request)
        await waitFor { monitor.errorMessage != nil }
        #expect(monitor.errorMessage?.contains("Couldn't allow “Phone”") == true)
        #expect(monitor.activeCode == nil)
    }

    @Test func failedPairingDenialIsShown() async {
        let monitor = makeMonitor(status: 500)
        monitor.deny(request)
        await waitFor { monitor.errorMessage != nil }
        #expect(monitor.errorMessage?.contains("Couldn't deny “Phone”") == true)
    }

    @Test func successfulPairingApprovalShowsTheCode() async {
        let monitor = makeMonitor(status: 200)
        monitor.approve(request)
        await waitFor { monitor.activeCode != nil }
        #expect(monitor.activeCode?.code == "123456")
        #expect(monitor.errorMessage == nil)
    }

    @Test func aPollRefusedForItsTokenIsReportedOnce() async throws {
        let reports = OSAllocatedUnfairLock(initialState: 0)
        let monitor = makeMonitor(status: 401,
                                  onUnauthorized: { reports.withLock { $0 += 1 } })
        monitor.start()
        // the suite can keep the main actor busy for seconds: wait for the first
        await waitFor { reports.withLock { $0 } > 0 }
        // longer than the 2s poll interval, so a monitor still polling reports twice
        try await Task.sleep(for: .milliseconds(2500))
        monitor.stop()
        #expect(reports.withLock { $0 } == 1)
    }
}
