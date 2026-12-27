import AVFoundation
import Foundation
import os
import Testing
import DJukeboxCommon
@testable import DJukeboxClient

// Accepts connections and never answers: a server that is gone, but whose
// requests haven't timed out yet.
private final class SilentServer {
    private let descriptor: Int32
    let url: String

    init() throws {
        let descriptor = socket(AF_INET, SOCK_STREAM, 0)
        self.descriptor = descriptor
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let bound = withUnsafeMutablePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(descriptor, $0, length) == 0 && listen(descriptor, 64) == 0
                    && getsockname(descriptor, $0, &length) == 0
            }
        }
        try #require(bound)
        url = "http://127.0.0.1:\(UInt16(bigEndian: address.sin_port))"
    }

    deinit { close(descriptor) }
}

// The downloads of a phone: a song is there once the test says it has arrived.
private final class Files: LocalTrackType, @unchecked Sendable {
    private struct State {
        var asked: [String] = []
        var present: [String: URL] = [:]
    }
    private let state = OSAllocatedUnfairLock(initialState: State())
    var asked: [String] { state.withLock { $0.asked } }

    func add(_ hash: String, at url: URL) { state.withLock { $0.present[hash] = url } }

    func keepLocal(sha1Hashes: [String]) -> Task<Void, Never> {
        state.withLock { $0.asked += sha1Hashes }
        return Task {}
    }
    func keepLocal(sha1Hash: String, closure: @escaping @Sendable (Bool) -> Void) { closure(false) }
    func clearLocalStore() {}
    var downloadedTracks: [AudioTrack] { downloadedTrackMap.values.sorted() }
    var downloadedTrackMap: [String: AudioTrack] {
        let hashes = state.withLock { Array($0.present.keys) }
        return Dictionary(uniqueKeysWithValues: hashes.map { ($0, makeTrack($0)) })
    }
    func track(forHash sha1Hash: String) -> (AudioTrackType, URL)? {
        state.withLock { $0.present[sha1Hash] }.map { (makeTrack(sha1Hash), $0) }
    }
    func audioTrack(forHash sha1Hash: String) -> AudioTrackType? {
        track(forHash: sha1Hash)?.0
    }
}

@MainActor
private final class MovingServer: QueueTransferServing {
    let queue: TakenQueue

    init(_ queue: TakenQueue) { self.queue = queue }

    func transferQueueState() async throws -> PlayingQueue {
        PlayingQueue(isPaused: queue.isPaused, tracks: queue.tracks,
                     playingTrackDuration: nil, playingTrackPosition: nil)
    }
    func takeQueue(transferId: String, expectedHead: String?) async throws -> TakenQueue { queue }
    func replaceQueue(transferId: String, with handoff: QueueHandoff,
                      expecting: [String]) async throws -> ReplacedQueue
    {
        ReplacedQueue(queue: try await transferQueueState(), dropped: [])
    }
}

// The phone, with the real player (muted, playing only silence).
@MainActor
private final class Phone {
    let server: SilentServer
    let files = Files()
    let fetcher: TrackFetcher
    let player: AVDoghouseAudioPlayer
    let local: AsyncAudioPlayer
    let history: HistoryFetcher
    private let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent(UUID().uuidString, isDirectory: true)
    private var network: AsyncStream<Bool>.Continuation?
    private(set) var networkWatches = 0

    init() throws {
        server = try SilentServer()
        fetcher = TrackFetcher(withServer: OfflineServer(url: server.url))
        let tracks = ["a", "b", "c"].map { makeTrack($0) }
        fetcher.allTracks = tracks
        fetcher.trackMap = Dictionary(uniqueKeysWithValues: tracks.map { ($0.SHA1, $0) })
        fetcher.catalog.update(trackMap: fetcher.trackMap)
        fetcher.localTracks = files
        let muted = AVQueuePlayer()
        muted.isMuted = true
        player = AVDoghouseAudioPlayer(trackFinder: fetcher.catalog,
                                       historyWriter: DiscardingHistoryWriter(),
                                       player: muted)
        history = HistoryFetcher(withServer: OfflineServer(), trackFetcher: fetcher)
        local = AsyncAudioPlayer(player: player, fetcher: fetcher, history: history)
        fetcher.add(queueType: .local, withPlayer: local)
        fetcher.add(queueType: .remote,
                    withPlayer: ServerAudioPlayer(toUrl: "", withToken: "local"))
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    func tearDown() {
        fetcher.queueTransfer.retire()
        player.clearQueue()
        try? FileManager.default.removeItem(at: directory)
    }

    // the file arrives; `announced` as a finished download is
    func download(_ hash: String, announced: Bool = true) throws {
        let url = directory.appendingPathComponent("\(hash).wav")
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 8000, channels: 1))
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 480_000))
        buffer.frameLength = buffer.frameCapacity
        try #require(buffer.floatChannelData)[0].update(repeating: 0, count: Int(buffer.frameLength))
        try AVAudioFile(forWriting: url, settings: format.settings).write(from: buffer)
        files.add(hash, at: url)
        if announced { fetcher.cacheDidChange() }
    }

    func move(paused: Bool = false, tracks: [String] = ["a", "b", "c"],
              position: TimeInterval = 20) async throws
    {
        try fetcher.watch(queue: .remote)
        let taken = TakenQueue(isPaused: paused, position: position,
                               tracks: tracks.map { makeTrack($0) })
        let transfer = fetcher.queueTransfer
        transfer.server = MovingServer(taken)
        transfer.prepareLimit = .milliseconds(20)
        transfer.localNetwork = { [unowned self] in
            networkWatches += 1
            let (updates, continuation) = AsyncStream.makeStream(of: Bool.self)
            continuation.yield(true)
            network = continuation
            return updates
        }
        transfer.moveToPhone()
        await transfer.task?.value
        try #require(transfer.state == .idle)
        try #require(fetcher.queueType == .local)
    }

    func loseWiFi() async throws {
        network?.yield(false)
        try await wait { self.fetcher.useLocalContentOnly }
    }

    func wait(until done: () -> Bool) async throws {
        for _ in 0..<500 where !done() {
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(done())
    }

    var playing: String? { player.playingTrack?.SHA1 }
    var position: TimeInterval { player.playingTrackPosition ?? -1 }
    var playsAFile: Bool {
        (player.player.items().first?.asset as? AVURLAsset)?.url.isFileURL == true
    }
    var isSilent: Bool { player.isPaused && player.player.timeControlStatus == .paused }

    func failTheStream() throws {
        let item = try #require(player.player.items().first)
        player.itemDidFail(item, error: NSError(domain: NSURLErrorDomain,
                                                code: NSURLErrorNetworkConnectionLost))
    }
}

@MainActor
@Suite(.serialized)
struct MovedQueueOfflineTests {
    @Test func theWholeQueueIsAskedForInOrder() async throws {
        let phone = try Phone()
        defer { phone.tearDown() }

        try await phone.move(tracks: ["b", "a", "c"])

        // the current song before the take, then all of it
        #expect(phone.files.asked == ["b", "b", "a", "c"])
        #expect(!phone.fetcher.useLocalContentOnly)
    }

    @Test(arguments: [false, true])
    func finishingTheDownloadsGoesOfflineWithoutAChange(paused: Bool) async throws {
        let phone = try Phone()
        defer { phone.tearDown() }
        try await phone.move(paused: paused)

        try phone.download("b")
        #expect(!phone.fetcher.useLocalContentOnly)
        try phone.download("c")
        try phone.download("a")

        #expect(phone.fetcher.useLocalContentOnly)
        #expect(phone.playing == "a")
        #expect(abs(phone.position - 20) < 1)
        #expect(phone.player.isPaused == paused)
        #expect(phone.player.trackQueue == ["b", "c"])
        if paused { #expect(phone.isSilent) }
    }

    @Test(arguments: [false, true])
    func losingWiFiGoesOfflineAndCarriesOnFromTheFile(paused: Bool) async throws {
        let phone = try Phone()
        defer { phone.tearDown() }
        try await phone.move(paused: paused)
        try phone.download("a", announced: false)
        try #require(!phone.playsAFile)

        try await phone.loseWiFi()

        #expect(phone.playsAFile)
        #expect(phone.playing == "a")
        #expect(abs(phone.position - 20) < 1)
        #expect(phone.player.isPaused == paused)
        #expect(phone.player.trackQueue == ["b", "c"])
        if paused { #expect(phone.isSilent) }
    }

    @Test func losingWiFiWithoutTheFilePlaysTheNextDownload() async throws {
        let phone = try Phone()
        defer { phone.tearDown() }
        try await phone.move()
        try phone.download("c")

        try await phone.loseWiFi()

        #expect(phone.playing == "c")
        #expect(!phone.player.isPaused)
        #expect(phone.player.trackQueue == ["a", "b"])   // skipped ones stay
    }

    @Test func aPausedStreamWithoutAFileWaitsForPlay() async throws {
        let phone = try Phone()
        defer { phone.tearDown() }
        try await phone.move(paused: true)
        try phone.download("b")

        try await phone.loseWiFi()

        #expect(phone.playing == "a")
        #expect(phone.isSilent)

        phone.player.resume()
        try await phone.wait { phone.playing == "b" }
        #expect(phone.player.trackQueue == ["a", "c"])
    }

    @Test(arguments: [false, true])
    func aFailedStreamPlaysItsFileFromTheSamePosition(paused: Bool) async throws {
        let phone = try Phone()
        defer { phone.tearDown() }
        try await phone.move(paused: paused)
        try phone.download("a", announced: false)

        try phone.failTheStream()

        #expect(phone.playsAFile)
        #expect(phone.playing == "a")
        #expect(abs(phone.position - 20) < 1)
        #expect(phone.player.isPaused == paused)
        if paused { #expect(phone.isSilent) }
    }

    @Test(arguments: [false, true])
    func anInterruptionOrLostRouteKeepsTheReplacementSilent(interrupted: Bool) async throws {
        let phone = try Phone()
        defer { phone.tearDown() }
        try await phone.move()
        if interrupted {
            phone.player.interruptionBegan()
        } else {
            phone.player.outputRouteLost()
        }
        try phone.download("a", announced: false)

        try phone.failTheStream()
        try await Task.sleep(for: .milliseconds(100))

        #expect(phone.playsAFile)
        #expect(phone.isSilent)
    }

    @Test func aHeldSongPlaysOnceItsDownloadFinishes() async throws {
        let phone = try Phone()
        defer { phone.tearDown() }
        try await phone.move()
        try phone.failTheStream()
        try #require(phone.player.playbackProblem == .serverUnreachable)

        try phone.download("a")

        #expect(phone.player.playbackProblem == nil)
        #expect(phone.playsAFile)
        #expect(!phone.player.isPaused)
        #expect(abs(phone.position - 20) < 1)
        #expect(phone.player.trackQueue == ["b", "c"])
    }

    @Test func aHeldSongThatWasPausedStaysSilent() async throws {
        let phone = try Phone()
        defer { phone.tearDown() }
        try await phone.move(paused: true)
        try phone.failTheStream()

        try phone.download("a")
        try await Task.sleep(for: .milliseconds(100))

        #expect(phone.playsAFile)
        #expect(phone.isSilent)
    }

    @Test func withNothingDownloadedTheSongIsHeldUntilOneIs() async throws {
        let phone = try Phone()
        defer { phone.tearDown() }
        try await phone.move()

        try await phone.loseWiFi()

        #expect(phone.player.playbackProblem == .serverUnreachable)
        #expect(phone.player.trackQueue == ["a", "b", "c"])

        try phone.download("b")

        #expect(phone.playing == "b")
        #expect(!phone.player.isPaused)
        #expect(phone.player.trackQueue == ["a", "c"])
    }

    @Test func withoutAMoveNothingGoesOffline() async throws {
        let phone = try Phone()
        defer { phone.tearDown() }
        try phone.fetcher.watch(queue: .local)
        phone.player.isPaused = true
        phone.player.play(sha1Hash: "a")

        try phone.download("a")

        #expect(!phone.fetcher.useLocalContentOnly)
        #expect(phone.networkWatches == 0)
    }

    @Test func theCountIncludesDuplicatesAndEarlierDownloads() async throws {
        let phone = try Phone()
        defer { phone.tearDown() }
        try phone.download("b")   // before the move

        try await phone.move(paused: true, tracks: ["a", "b", "a", "c"])
        let transfer = phone.fetcher.queueTransfer
        try await phone.wait { phone.fetcher.pendingTracks.count == 3 }

        #expect(transfer.songsOnPhone == QueueTransfer.SongCount(here: 1, total: 4))
        try phone.download("a")
        #expect(transfer.songsOnPhone == QueueTransfer.SongCount(here: 3, total: 4))
        try phone.download("c")
        #expect(transfer.songsOnPhone == nil)
    }

    @Test func theLockScreenIsLocalWhileThePhonesQueueIsShown() {
        #expect(LiveActivityMapping.mode(browser: .server, shownQueue: .local) == .local)
        #expect(LiveActivityMapping.mode(browser: .server, shownQueue: .remote) == .server)
        #expect(LiveActivityMapping.mode(browser: .local, shownQueue: .local) == .local)
        #expect(LiveActivityMapping.mode(browser: .server, shownQueue: nil) == .server)
    }
}
