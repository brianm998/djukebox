import Foundation
import os
import Testing
import DJukeboxCommon
@testable import DJukeboxClient

// What happened, in order, across the phone's player, its downloads and the server.
@MainActor
private final class Events {
    var all: [String] = []
}

// The phone's player: holds a queue and plays nothing.
private final class FakePhonePlayer: HandoffPlayer {
    var events: Events?
    var isPaused = false
    var trackQueue: [String] = []
    var playingTrack: AudioTrackType?
    var playingTrackDuration: TimeInterval?
    var playingTrackPosition: TimeInterval?
    var started: [QueueHandoff] = []
    var cancels = 0
    // the fetcher is what resolves hashes, as for the real player
    var catalog: TrackCatalog?

    @MainActor func prepareHandoff(sha1Hash: String) async {
        events?.all.append("prepare \(sha1Hash)")
    }
    @MainActor func cancelHandoff() { cancels += 1 }
    @MainActor func startHandoff(_ handoff: QueueHandoff) {
        started.append(handoff)
        isPaused = handoff.isPaused
        playingTrack = handoff.tracks.first.flatMap { catalog?.audioTrack(forHash: $0) }
        playingTrackPosition = handoff.position
        trackQueue = Array(handoff.tracks.dropFirst())
    }
    @MainActor func takeHandoff() -> QueueHandoff? { nil }

    func play(sha1Hash: String) { trackQueue.append(sha1Hash) }
    func stopPlaying(sha1Hash: String, atIndex index: Int) -> Bool { false }
    func skip() {}
    func skip(sha1Hash: String) -> Bool { false }
    func pause() { isPaused = true }
    func resume() { isPaused = false }
    func clearQueue() { trackQueue = []; playingTrack = nil }
    func move(track: AudioTrackType, fromIndex: Int, toIndex: Int) -> Bool { false }
    func shuffleQueue() {}
    func setLivePlaybackGain(decibels: Double) {}
    func setMasterGain(decibels: Double, reapply: Bool) {}
}

// The server's queue, with the real one's rules for taking it.
@MainActor
private final class FakeServer: QueueTransferServing {
    let events: Events
    var tracks: [AudioTrack]
    var isPaused = false
    var position: TimeInterval = 42
    var isOld = false
    // replies to lose after acting, and requests to lose before acting
    var repliesToLose = 0
    var requestsToLose = 0
    var beforeTake: (() -> Void)?
    var takeIds: [String] = []
    var expectedHeads: [String?] = []
    var replaced: [QueueHandoff] = []
    private var remembered: (id: String, answer: TakenQueue)?

    init(_ events: Events, _ tracks: [AudioTrack]) {
        self.events = events
        self.tracks = tracks
    }

    func transferQueueState() async throws -> PlayingQueue {
        PlayingQueue(isPaused: isPaused, tracks: tracks,
                     playingTrackDuration: nil, playingTrackPosition: nil)
    }

    func takeQueue(transferId: String, expectedHead: String?) async throws -> TakenQueue {
        events.all.append("take \(expectedHead ?? "any")")
        takeIds.append(transferId)
        expectedHeads.append(expectedHead)
        if isOld { throw QueueTransferError.serverTooOld }
        if requestsToLose > 0 {
            requestsToLose -= 1
            throw URLError(.timedOut)
        }
        beforeTake?()
        let answer: TakenQueue
        if let remembered, remembered.id == transferId {
            answer = remembered.answer
        } else {
            guard !tracks.isEmpty, expectedHead == nil || expectedHead == tracks.first?.SHA1
            else { throw QueueTransferError.queueChanged }
            answer = TakenQueue(isPaused: isPaused, position: position, tracks: tracks)
            tracks = []
            remembered = (transferId, answer)
        }
        if repliesToLose > 0 {
            repliesToLose -= 1
            throw URLError(.networkConnectionLost)
        }
        return answer
    }

    func replaceQueue(transferId: String, with handoff: QueueHandoff,
                      expecting: [String]) async throws -> ReplacedQueue
    {
        replaced.append(handoff)
        return ReplacedQueue(queue: try await transferQueueState(), dropped: [])
    }
}

// Downloads finish at once, or when the test says.
private final class FakeDownloads: LocalTrackType, @unchecked Sendable {
    private struct State {
        var asked: [String] = []
        var files: Set<String> = []
        var held: [CheckedContinuation<Void, Never>] = []
        var hold = false
    }
    private let state = OSAllocatedUnfairLock(initialState: State())
    var asked: [String] { state.withLock { $0.asked } }
    var hold: Bool {
        get { state.withLock { $0.hold } }
        set { state.withLock { $0.hold = newValue } }
    }
    func finish() {
        let held = state.withLock { state in
            defer { state.held = [] }
            return state.held
        }
        held.forEach { $0.resume() }
    }

    func keepLocal(sha1Hashes: [String]) -> Task<Void, Never> {
        state.withLock { $0.asked += sha1Hashes }
        return Task {
            await withCheckedContinuation { done in
                let holding = state.withLock { state in
                    if state.hold { state.held.append(done) }
                    return state.hold
                }
                if !holding { done.resume() }
            }
        }
    }
    func keepLocal(sha1Hash: String, closure: @escaping @Sendable (Bool) -> Void) { closure(false) }
    func clearLocalStore() {}
    var downloadedTracks: [AudioTrack] { [] }
    var downloadedTrackMap: [String: AudioTrack] { [:] }
    func track(forHash sha1Hash: String) -> (AudioTrackType, URL)? { nil }
    func audioTrack(forHash sha1Hash: String) -> AudioTrackType? { nil }
}

@MainActor
private struct Rig {
    let events = Events()
    let phone = FakePhonePlayer()
    let downloads = FakeDownloads()
    let server: FakeServer
    let fetcher: TrackFetcher
    let transfer: QueueTransfer
    let stateURL = FileManager.default.temporaryDirectory
        .appendingPathComponent("\(UUID().uuidString).json")

    init(server tracks: [String] = ["a", "b", "c"], phoneQueue: [String] = []) throws {
        fetcher = makeFetcher(tracks: ["a", "b", "c", "x", "y"].map { makeTrack($0) })
        fetcher.localTracks = downloads
        fetcher.stateFileURL = stateURL
        let history = HistoryFetcher(withServer: OfflineServer(), trackFetcher: fetcher)
        fetcher.add(queueType: .local,
                    withPlayer: AsyncAudioPlayer(player: phone, fetcher: fetcher, history: history))
        fetcher.add(queueType: .remote,
                    withPlayer: ServerAudioPlayer(toUrl: "", withToken: "local"))
        try fetcher.watch(queue: .remote)
        phone.events = events
        phone.catalog = fetcher.catalog
        phone.trackQueue = phoneQueue
        server = FakeServer(events, tracks.map { makeTrack($0) })
        transfer = QueueTransfer(fetcher: fetcher, server: server)
        transfer.retryDelay = .milliseconds(1)
        // not this machine's network
        transfer.localNetwork = { AsyncStream { $0.yield(true) } }
    }

    var saved: RuntimeState {
        RuntimeState.saved(defaultPlayingQueue: .remote, from: stateURL)
    }

    func move() async {
        transfer.moveToPhone()
        await transfer.task?.value
    }

    func wait(until done: () -> Bool) async throws {
        for _ in 0..<500 where !done() {
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(done())
    }

    var isUntouched: Bool {
        phone.started.isEmpty && server.takeIds.isEmpty && fetcher.queueType == .remote
    }
}

@MainActor
struct QueueTransferToPhoneTests {
    @Test(arguments: [false, true])
    func theQueueMovesWithItsOrderPositionAndPauseState(paused: Bool) async throws {
        let rig = try Rig()
        rig.server.isPaused = paused

        await rig.move()

        #expect(rig.transfer.state == .idle)
        #expect(rig.phone.started == [QueueHandoff(tracks: ["a", "b", "c"], position: 42,
                                                   isPaused: paused)])
        // the current song is downloaded before the take, then the whole queue
        #expect(rig.downloads.asked == ["a", "a", "b", "c"])
        #expect(rig.events.all == ["prepare a", "take a"])
        #expect(rig.fetcher.queueType == .local)
        #expect(!rig.fetcher.useLocalContentOnly)
        let saved = rig.saved
        #expect(saved.playingQueue == .local)
        #expect(saved.playingTrack == "a")
        #expect(saved.pendingTracks == ["b", "c"])
        #expect(saved.playingTrackPosition == 42)
        #expect(saved.isPaused == paused)
    }

    @Test func aSongThatChangesDuringPreparationIsPreparedAgain() async throws {
        let rig = try Rig()
        rig.server.beforeTake = {
            rig.server.beforeTake = nil
            rig.server.tracks.removeFirst()
        }

        await rig.move()

        #expect(rig.events.all == ["prepare a", "take a", "prepare b", "take b"])
        #expect(rig.phone.started.map { $0.tracks } == [["b", "c"]])
        #expect(Set(rig.server.takeIds).count == 2)
    }

    @Test func afterThreeChangesWhateverIsPlayingIsTaken() async throws {
        let rig = try Rig(server: ["a", "b", "c", "x", "y"])
        rig.server.beforeTake = { rig.server.tracks.removeFirst() }

        await rig.move()

        #expect(rig.server.expectedHeads == ["a", "b", "c", nil])
        #expect(rig.phone.started.map { $0.tracks } == [["y"]])
        #expect(rig.transfer.state == .idle)
    }

    @Test func aSlowDownloadIsNotWaitedFor() async throws {
        let rig = try Rig()
        rig.downloads.hold = true
        rig.transfer.downloadLimit = .milliseconds(50)

        await rig.move()

        #expect(rig.events.all == ["prepare a", "take a"])
        #expect(rig.phone.started.count == 1)
        rig.downloads.finish()
    }

    @Test func aLostReplyIsRepeatedWithTheSameId() async throws {
        let rig = try Rig()
        rig.server.repliesToLose = 1

        await rig.move()

        #expect(rig.server.takeIds.count == 2)
        #expect(Set(rig.server.takeIds).count == 1)
        #expect(rig.phone.started.map { $0.tracks } == [["a", "b", "c"]])
    }

    @Test func theNextTapRecoversAQueueWhoseRepliesWereAllLost() async throws {
        let rig = try Rig()
        rig.server.repliesToLose = QueueTransfer.takeAttempts

        await rig.move()

        guard case .failed(let message) = rig.transfer.state else {
            Issue.record("\(rig.transfer.state)")
            return
        }
        #expect(message.contains("10 minutes"))
        #expect(rig.phone.started.isEmpty)

        await rig.move()

        #expect(rig.transfer.state == .idle)
        #expect(Set(rig.server.takeIds).count == 1)
        #expect(rig.phone.started.map { $0.tracks } == [["a", "b", "c"]])
    }

    @Test func aLostIdIsForgottenAfterTenMinutes() async throws {
        let rig = try Rig()
        rig.server.repliesToLose = QueueTransfer.takeAttempts
        await rig.move()

        let later = ContinuousClock.now + .seconds(601)
        rig.transfer.now = { later }
        await rig.move()

        #expect(rig.transfer.state == .failed("The server's queue is empty."))
        #expect(rig.server.takeIds.count == QueueTransfer.takeAttempts)
    }

    @Test func anOldServerLeavesBothSidesAlone() async throws {
        let rig = try Rig()
        rig.server.isOld = true

        await rig.move()

        #expect(rig.transfer.state == .failed("The server is too old to move its queue. Update the server on its Mac."))
        #expect(rig.server.takeIds.count == 1)
        #expect(rig.server.tracks.count == 3)
        #expect(rig.phone.started.isEmpty)
        #expect(rig.phone.cancels == 1)
        #expect(rig.fetcher.queueType == .remote)
    }

    @Test func anEmptyServerQueueSaysSo() async throws {
        let rig = try Rig(server: [], phoneQueue: ["x"])

        await rig.move()

        #expect(rig.transfer.state == .failed("The server's queue is empty."))
        #expect(rig.isUntouched)
        #expect(rig.phone.trackQueue == ["x"])
    }

    @Test func aQueueOnThePhoneIsReplacedOnlyOnceConfirmed() async throws {
        let rig = try Rig(phoneQueue: ["x", "y"])

        await rig.move()

        #expect(rig.transfer.state == .needsConfirmation(server: makeTrack("a"),
                                                         phone: makeTrack("x")))
        #expect(rig.isUntouched)
        #expect(rig.downloads.asked.isEmpty)
        #expect(rig.phone.trackQueue == ["x", "y"])

        rig.transfer.confirm()
        await rig.transfer.task?.value

        #expect(rig.phone.started.map { $0.tracks } == [["a", "b", "c"]])
        #expect(rig.saved.playingTrack == "a")
    }

    @Test func decliningKeepsBothQueues() async throws {
        let rig = try Rig(phoneQueue: ["x"])
        await rig.move()

        rig.transfer.cancel()

        #expect(rig.transfer.state == .idle)
        #expect(rig.isUntouched)
        #expect(rig.phone.trackQueue == ["x"])
        #expect(rig.server.tracks.count == 3)
    }

    @Test func cancellingWhilePreparingChangesNothing() async throws {
        let rig = try Rig()
        rig.downloads.hold = true
        rig.transfer.moveToPhone()
        try await rig.wait { !rig.downloads.asked.isEmpty }

        rig.transfer.cancel()
        await rig.transfer.task?.value

        #expect(rig.transfer.state == .idle)
        #expect(rig.isUntouched)
        #expect(rig.server.tracks.count == 3)
        rig.downloads.finish()
    }

    @Test func aSecondStartWhileOneRunsDoesNothing() async throws {
        let rig = try Rig()
        rig.downloads.hold = true
        rig.transfer.moveToPhone()
        try await rig.wait { !rig.downloads.asked.isEmpty }

        rig.transfer.moveToPhone()
        rig.downloads.finish()
        await rig.transfer.task?.value

        #expect(rig.downloads.asked == ["a", "a", "b", "c"])
        #expect(rig.server.takeIds.count == 1)
        #expect(rig.phone.started.count == 1)
    }

    @Test func aClientReplacedDuringTheTakeGivesTheQueueBack() async throws {
        let rig = try Rig()
        rig.server.beforeTake = { rig.transfer.retire() }

        await rig.move()

        #expect(rig.phone.started.isEmpty)
        #expect(rig.server.replaced == [QueueHandoff(tracks: ["a", "b", "c"], position: 42,
                                                     isPaused: false)])
    }
}

// Answers with the status named by the URL's host ("s404.test") and records
// each request.
private final class TransferStub: URLProtocol {
    static let seen = OSAllocatedUnfairLock(initialState: [String: URLRequest]())

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        guard let url = request.url, let host = url.host else { return }
        let request = self.request
        Self.seen.withLock { $0[host] = request }
        let status = Int(host.dropFirst().prefix(3)) ?? 500
        let body = #"{"isPaused":true,"position":7.5,"tracks":[{"Artist":"C","Band":"A","Title":"T","Filename":"f","SHA1":"s"}]}"#
        let response = HTTPURLResponse(url: url, statusCode: status,
                                       httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    static func server(_ host: String) -> ServerConnection {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [TransferStub.self]
        return ServerConnection(toUrl: "http://\(host)", withToken: "t",
                                session: URLSession(configuration: configuration))
    }
}

struct QueueTransferRequestTests {
    @Test func takingDecodesTheQueueAndDoesNotWaitLong() async throws {
        let taken = try await TransferStub.server("s200.test")
            .takeQueue(transferId: "id", expectedHead: "s")

        #expect(taken.isPaused)
        #expect(taken.position == 7.5)
        #expect(taken.tracks.map { $0.SHA1 } == ["s"])
        let request = try #require(TransferStub.seen.withLock { $0["s200.test"] })
        #expect(request.httpMethod == "POST")
        #expect(request.url?.path == "/queue/take")
        #expect(request.timeoutInterval == 8)
    }

    @Test(arguments: [(404, QueueTransferError.serverTooOld), (409, .queueChanged),
                      (422, .unreadableTrack), (501, .unsupported), (503, .outputUnavailable)])
    func refusalsAreTyped(status: Int, expected: QueueTransferError) async {
        let server = TransferStub.server("s\(status).test")
        await #expect(throws: expected) {
            _ = try await server.takeQueue(transferId: "id", expectedHead: nil)
        }
        await #expect(throws: expected) {
            _ = try await server.replaceQueue(
                transferId: "id",
                with: QueueHandoff(tracks: ["s"], position: 0, isPaused: false),
                expecting: [])
        }
    }
}
