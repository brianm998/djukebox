import Foundation
import Network
import Testing
import DJukeboxCommon
@testable import DJukeboxClient

private final class Phone: HandoffPlayer {
    var isPaused = false
    var trackQueue = ["next"]
    var playingTrack: AudioTrackType? = makeTrack("song")
    var playingTrackDuration: TimeInterval?
    var playingTrackPosition: TimeInterval? = 12
    var skips = 0

    @MainActor func takeHandoff() -> QueueHandoff? {
        let tracks = (playingTrack.map { [$0.SHA1] } ?? []) + trackQueue
        guard !tracks.isEmpty else { return nil }
        return QueueHandoff(tracks: tracks, position: playingTrackPosition ?? 0, isPaused: isPaused)
    }
    @MainActor func prepareHandoff(sha1Hash: String) async {}
    @MainActor func cancelHandoff() {}
    @MainActor func startHandoff(_ handoff: QueueHandoff) {}
    func play(sha1Hash: String) { trackQueue.append(sha1Hash) }
    func stopPlaying(sha1Hash: String, atIndex index: Int) -> Bool { false }
    func skip() { skips += 1 }
    func skip(sha1Hash: String) -> Bool { skips += 1; return true }
    func pause() { isPaused = true }
    func resume() { isPaused = false }
    func clearQueue() { playingTrack = nil; trackQueue = []; playingTrackPosition = nil }
    func move(track: AudioTrackType, fromIndex: Int, toIndex: Int) -> Bool { false }
    func shuffleQueue() {}
    func setLivePlaybackGain(decibels: Double) {}
    func setMasterGain(decibels: Double, reapply: Bool) {}
}

@MainActor
private final class DestinationServer: QueueTransferServing {
    var tracks: [String] = []
    var dropped: [String] = []
    var refusal: QueueTransferError?
    var lost = 0
    var ids: [String] = []
    var expected: [[String]] = []
    var sent: [QueueHandoff] = []
    var onReplace: (() -> Void)?
    var clock = ContinuousClock.now
    var reads = 0
    private var last: (String, ReplacedQueue)?

    func transferQueueState() async throws -> PlayingQueue {
        reads += 1
        clock += .milliseconds(400)
        return PlayingQueue(isPaused: true, tracks: tracks.map { makeTrack($0) },
                            playingTrackDuration: nil, playingTrackPosition: nil)
    }

    func takeQueue(transferId: String, expectedHead: String?) async throws -> TakenQueue {
        throw QueueTransferError.unsupported
    }

    func replaceQueue(transferId: String, with handoff: QueueHandoff,
                      expecting: [String]) async throws -> ReplacedQueue {
        ids.append(transferId)
        expected.append(expecting)
        sent.append(handoff)
        if let refusal { throw refusal }
        if last?.0 != transferId {
            guard expecting == tracks else { throw QueueTransferError.queueChanged }
            onReplace?()
            tracks = handoff.tracks.filter { !dropped.contains($0) }
            let queue = PlayingQueue(isPaused: handoff.isPaused, tracks: tracks.map { makeTrack($0) },
                                     playingTrackDuration: 60, playingTrackPosition: handoff.position)
            last = (transferId, ReplacedQueue(queue: queue, dropped: dropped))
        }
        if lost > 0 { lost -= 1; throw URLError(.networkConnectionLost) }
        return last!.1
    }
}

// Pairing and history use the real client's HTTP paths, isolated from the network.
private final class TransferStub: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        guard let url = request.url else { return }
        let body = switch url.path {
        case "/pair/request": #"{"requestId":"abc"}"#
        case "/pair/claim": #"{"outcome":"paired","token":"fresh"}"#
        case "/pair/status/abc": #"{"state":"approved"}"#
        case "/history": "{}"
        default: "[]"
        }
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}

@MainActor
struct QueueTransferToServerTests {
    private let phone = Phone()
    private let server = DestinationServer()
    private let browser: ServerBrowser
    private let fetcher: TrackFetcher
    private let transfer: QueueTransfer
    private let environment: ClientEnvironment

    init() {
        var env = makeEnvironment()
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [TransferStub.self]
        env.session = URLSession(configuration: config)
        environment = env
        env.pairingStore.save("known", for: .bonjour("home"))
        browser = ServerBrowser(initialQueueType: .local, autoFallbackToLocal: true,
                                searchTimeout: 0.2, environment: env)
        browser.locator.browse = {
            .service(name: "home", type: "_djukebox._tcp", domain: "local.", interface: nil)
        }
        browser.locator.resolve = { _ in "http://127.0.0.1:1" }
        browser.locator.probe = { _ in 200 }
        browser.goOffline()
        let client = browser.currentClient!
        fetcher = client.trackFetcher
        fetcher.learn([makeTrack("song"), makeTrack("next")])
        fetcher.add(queueType: .local, withPlayer: AsyncAudioPlayer(player: phone, fetcher: fetcher,
                                                                   history: client.historyFetcher))
        fetcher.selectQueue(.local)
        fetcher.persistRuntimeState()
        transfer = fetcher.queueTransfer
        transfer.server = server
        transfer.retryDelay = .zero
        transfer.now = { [server] in server.clock }
    }

    private func move() async {
        transfer.moveToServer(using: browser)
        await transfer.task?.value
    }

    private func untouched(_ snapshot: QueueHandoff?) {
        #expect(phone.takeHandoff() == snapshot)
        #expect(phone.skips == 0)
        #expect(browser.currentClient?.trackFetcher === fetcher)
        #expect(browser.playbackMode == .local)
    }

    @Test(arguments: [false, true])
    func emptyServerAndReconnect(paused: Bool) async throws {
        phone.isPaused = paused
        let pending = try #require((fetcher.localTracks as? LocalTracks)?.pendingHistoryStore)
        #expect(pending.appendPendingHistory(ServerHistoryEntry(hash: "away", time: 10, fullyPlayed: true)))
        server.onReplace = { [phone] in
            #expect(phone.playingTrack?.SHA1 == "song")
            #expect(phone.isPaused == paused)
        }
        await move()
        #expect(transfer.state == .idle)
        #expect(server.expected == [[]])
        #expect(server.sent == [QueueHandoff(tracks: ["song", "next"], position: paused ? 12 : 12.2,
                                             isPaused: paused)])
        #expect(phone.takeHandoff() == nil)
        #expect(phone.skips == 0)
        let saved = try RuntimeState.decoded(from: Data(contentsOf: #require(environment.runtimeStateURL)))
        #expect(saved.playingTrack == nil)
        #expect(saved.pendingTracks.isEmpty)
        let online = try #require(browser.currentClient?.trackFetcher)
        #expect(online !== fetcher)
        #expect(!online.useLocalContentOnly)
        #expect(online.queueType == .remote)
        #expect(online.currentTrack?.SHA1 == "song")
        #expect(online.pendingTracks.map { $0.SHA1 } == ["next"])
        #expect((online.queues[.local] as? AsyncAudioPlayer)?.queuedHashes == [])
        for _ in 0..<200 where pending.oldestPendingHistory() != nil {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(pending.oldestPendingHistory() == nil)
    }

    @Test func confirmAgainAfterTailChanges() async {
        server.tracks = ["old", "tail"]
        await move()
        #expect(transfer.state == .needsConfirmation(server: makeTrack("old"), phone: makeTrack("song")))
        server.tracks = ["old", "new"]
        transfer.confirm()
        await transfer.task?.value
        #expect(server.reads == 2)
        #expect(transfer.state == .needsConfirmation(server: makeTrack("old"), phone: makeTrack("song")))
        phone.playingTrackPosition = 20
        transfer.confirm()
        await transfer.task?.value
        #expect(server.expected == [["old", "tail"], ["old", "new"]])
        #expect(server.sent.last?.position == 20.2)
        #expect(server.tracks == ["song", "next"])
        #expect(phone.takeHandoff() == nil)
    }

    @Test func confirmAgainEvenIfTheServerEmptied() async {
        let before = phone.takeHandoff()
        server.tracks = ["old"]
        await move()
        server.tracks = []
        transfer.confirm()
        await transfer.task?.value
        #expect(transfer.state == .needsConfirmation(server: nil, phone: makeTrack("song")))
        #expect(server.expected == [["old"]])
        untouched(before)
        transfer.confirm()
        await transfer.task?.value
        #expect(server.expected == [["old"], []])
        #expect(phone.takeHandoff() == nil)
    }

    @Test func cancelLeavesBothQueues() async {
        let before = phone.takeHandoff()
        server.tracks = ["old"]
        await move()
        transfer.cancel()
        transfer.confirm()
        #expect(transfer.state == .idle)
        #expect(server.tracks == ["old"])
        #expect(server.sent.isEmpty)
        untouched(before)
    }

    @Test func emptyPhoneDoesNotSearch() async {
        phone.clearQueue()
        browser.locator.browse = { Issue.record("unexpected search"); throw CancellationError() }
        await move()
        #expect(transfer.state == .failed("The phone's queue is empty."))
        #expect(server.reads == 0)
    }

    @Test func notFound() async {
        let before = phone.takeHandoff()
        browser.locator.browse = { throw ServerLocator.Failure(reason: "No server here") }
        await move()
        #expect(transfer.state == .failed("No server here"))
        untouched(before)
    }

    @Test(.timeLimit(.minutes(1))) func pairThenMove() async throws {
        browser.locator.probe = { _ in 401 }
        transfer.moveToServer(using: browser)
        for _ in 0..<200 where transfer.state == .preparing {
            try await Task.sleep(for: .milliseconds(10))
        }
        guard case .needsPairing(let pairing) = transfer.state else {
            Issue.record("expected pairing")
            return
        }
        for _ in 0..<200 where pairing.phase == .requesting {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(server.sent.isEmpty)
        pairing.submit(code: "123456")
        await transfer.task?.value
        #expect(browser.lastServerToken == "fresh")
        #expect(server.tracks == ["song", "next"])
    }

    @Test(arguments: [QueueTransferError.serverTooOld, .unreadableTrack, .outputUnavailable, .unsupported],
          [false, true])
    func refused(error: QueueTransferError, paused: Bool) async {
        phone.isPaused = paused
        let before = phone.takeHandoff()
        server.refusal = error
        await move()
        guard case .failed(let message) = transfer.state else { Issue.record("expected failure"); return }
        #expect(message.contains("server"))
        #expect(server.sent.count == 1)
        untouched(before)
    }

    @Test func lostReplyAndSongEnding() async {
        server.lost = 1
        server.onReplace = { [phone] in
            phone.playingTrack = makeTrack("next")
            phone.trackQueue = []
        }
        await move()
        #expect(server.ids.count == 2)
        #expect(Set(server.ids).count == 1)
        #expect(server.sent.first == server.sent.last)
        #expect(server.tracks == ["song", "next"])
        #expect(phone.takeHandoff() == nil)
    }

    @Test func noReply() async {
        let before = phone.takeHandoff()
        server.lost = 10
        await move()
        #expect(Set(server.ids).count == 1)
        #expect(transfer.state == .failed("The server didn't reply. It may be playing too."))
        untouched(before)
    }

    @Test func droppedSongsSurviveClientReplacement() async {
        phone.trackQueue = ["one", "two", "three", "four"]
        server.dropped = phone.trackQueue
        fetcher.learn(phone.trackQueue.map { makeTrack($0) })
        await move()
        #expect(browser.currentClient?.trackFetcher.queueTransfer.droppedSongs ==
                "The server left out one, two, three and 1 more.")
    }
}
