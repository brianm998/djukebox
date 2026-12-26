import Foundation
import Testing
import DJukeboxCommon
@testable import DJukeboxClient

// A server whose track list and history can be made to fail or to hang.
private final class FlakyServer: ServerType, @unchecked Sendable {
    private let lock = NSLock()
    private var trackFailures: Int
    private var historyFailures: Int
    private var held: CheckedContinuation<Void, Never>?
    private var holdTracks: Bool
    private var _sinces: [Int?] = []
    let tracks = [makeTrack("a"), makeTrack("b")]
    let history: PlayingHistory

    init(trackFailures: Int = 0, historyFailures: Int = 0, holdTracks: Bool = false,
         history: PlayingHistory = PlayingHistory()) {
        self.trackFailures = trackFailures
        self.historyFailures = historyFailures
        self.holdTracks = holdTracks
        self.history = history
    }

    // the `since` of each history request; nil is a request for everything
    var sinces: [Int?] { lock.withLock { _sinces } }
    var isHolding: Bool { lock.withLock { held != nil } }
    func release() {
        let continuation = lock.withLock { let c = held; held = nil; return c }
        continuation?.resume()
    }

    var authHeaderValue: String { "token" }
    var url: String { "http://example.invalid" }
    var hasServer: Bool { true }

    func listTracks() async throws -> [AudioTrack] {
        let fail = lock.withLock { () -> Bool in
            defer { trackFailures -= 1 }
            return trackFailures > 0
        }
        if fail { throw ServerConnectionError.badStatus(500) }
        if lock.withLock({ holdTracks }) {
            await withCheckedContinuation { c in lock.withLock { held = c } }
        }
        return tracks
    }
    private func answerHistory(since: Int?) throws -> PlayingHistory {
        try lock.withLock {
            _sinces.append(since)
            if historyFailures > 0 {
                historyFailures -= 1
                throw ServerConnectionError.badStatus(500)
            }
            return history
        }
    }
    func listHistory() async throws -> PlayingHistory { try answerHistory(since: nil) }
    func listHistory(since: Int) async throws -> PlayingHistory { try answerHistory(since: since) }
    func post(history: ServerHistoryEntry) async throws {}
    func setVolumeAdjustment(_ adjustment: VolumeAdjustment) async throws {}
    func savedGain(forHash hash: String) async throws -> Double? { nil }
    func masterGain() async throws -> Double? { nil }
    func setMasterGain(_ decibels: Double) async throws {}
    func serverVersion() async throws -> ServerVersionInfo { throw ServerConnectionError.notConnected }
}

@MainActor
private func wait(until condition: () -> Bool) async throws {
    let deadline = Date(timeIntervalSinceNow: 10)
    while !condition() && Date() < deadline {
        try await Task.sleep(for: .milliseconds(5))
    }
    #expect(condition())
}

@MainActor
struct CatalogLoadTests {
    @Test func failedFirstLoadSaysSoAndRetries() async throws {
        let fetcher = TrackFetcher(withServer: FlakyServer(trackFailures: 2))
        fetcher.initialRetryDelay = .milliseconds(200)

        fetcher.refreshTracks()
        #expect(fetcher.loadState == .loading)

        try await wait { fetcher.loadState == .failed }
        #expect(fetcher.allTracks.isEmpty)

        try await wait { fetcher.loadState == .loaded }
        #expect(fetcher.allTracks.count == 2)
    }

    @Test func switchingToLocalDuringALoadKeepsTheOfflineList() async throws {
        let server = FlakyServer(holdTracks: true)
        let fetcher = TrackFetcher(withServer: server)
        fetcher.refreshTracks()
        try await wait { server.isHolding }

        fetcher.useLocalContentOnly = true   // no local store: an empty list
        server.release()
        try await Task.sleep(for: .milliseconds(100))

        #expect(fetcher.allTracks.isEmpty)
        // not .loaded: there is nowhere to read local tracks from
        #expect(fetcher.loadState == .failed)
    }

    @Test func historyFillsInWhenItArrivesBeforeTheTracks() async throws {
        let played = PlayingHistory(plays: ["a": [Date().timeIntervalSince1970 - 60]], skips: [:])
        let server = FlakyServer(history: played)
        let fetcher = TrackFetcher(withServer: server)
        let history = HistoryFetcher(withServer: server, trackFetcher: fetcher)
        await history.refreshTask?.value
        #expect(history.recent.isEmpty)

        fetcher.refreshTracks()
        try await wait { fetcher.loadState == .loaded }

        #expect(history.recent.map { $0.track.SHA1 } == ["a"])
    }

    @Test func historyFetchTimeOnlyMovesOnSuccess() async throws {
        let server = FlakyServer(historyFailures: 1)
        let history = HistoryFetcher(withServer: server,
                                     trackFetcher: TrackFetcher(withServer: server))
        await history.refreshTask?.value
        #expect(history.lastUpdateTime == nil)

        // a push says nothing about what was missed before it
        history.ingest(PlayingHistory(plays: ["a": [1]], skips: [:]))
        #expect(history.lastUpdateTime == nil)

        history.refresh()
        history.refresh()   // as on a reconnect while a fetch is in flight
        await history.refreshTask?.value

        let sinces = server.sinces
        #expect(sinces.count == 3)
        #expect(sinces.prefix(2).allSatisfy { $0 == nil })
        #expect(sinces.last.flatMap { $0 } != nil)
    }
}
