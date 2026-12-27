import Foundation
import Network
import Observation
import DJukeboxCommon

// Moves the server's playing queue to this device, keeping the song and the
// position. The server plays on while the song is made ready here; only then is
// its queue taken. Neither a play nor a skip: no history is written.
//
// The moved queue is then kept playing away from home: all of it is downloaded,
// and the app goes offline once that is done or the local network is gone.
@MainActor
@Observable
public final class QueueTransfer {
    public enum State: Equatable, Sendable {
        case idle
        case preparing
        // this device has a queue of its own, which the move would replace:
        // each side's top song, nil if nothing is known about it
        case needsConfirmation(server: AudioTrack?, phone: AudioTrack?)
        case moving   // the server has been asked for its queue
        case failed(String)
    }

    // how many of the moved queue's songs are downloaded
    public struct SongCount: Equatable, Sendable {
        public let here: Int
        public let total: Int
    }

    public private(set) var state: State = .idle

    // the hashes last moved here; empty once there is nothing left to look after
    private var movedHashes: Set<String> = []
    @ObservationIgnored private var hasLocalNetwork = true
    @ObservationIgnored private var networkTask: Task<Void, Never>?
    // whether there is WiFi or Ethernet: now, then as it changes (tests replace it)
    @ObservationIgnored var localNetwork: @MainActor () -> AsyncStream<Bool> = {
        QueueTransfer.systemLocalNetwork()
    }

    // shortened by tests
    @ObservationIgnored var downloadLimit: Duration = .seconds(5)
    @ObservationIgnored var prepareLimit: Duration = .seconds(5)
    @ObservationIgnored var retryDelay: Duration = .seconds(1)
    @ObservationIgnored var now: () -> ContinuousClock.Instant = { .now }

    static let takeAttempts = 3
    // then whatever is playing is taken
    static let maxSongChanges = 3
    // how long the server remembers a take (see its LastTransfer)
    static let recoveryWindow: Duration = .seconds(10 * 60)

    // A take that may have happened: asking again with the same id gets the
    // queue the server gave up.
    private struct Take {
        let id: String
        let expectedHead: String?
        let head: AudioTrack
        let sent: ContinuousClock.Instant
    }
    @ObservationIgnored private var unanswered: Take?

    private struct Failed: Error {
        let message: String
    }

    @ObservationIgnored private weak var fetcher: TrackFetcher?
    // nil is the fetcher's own (tests replace it)
    @ObservationIgnored var server: (any QueueTransferServing)?
    @ObservationIgnored private(set) var task: Task<Void, Never>?
    @ObservationIgnored private var isRetired = false

    init(fetcher: TrackFetcher, server: (any QueueTransferServing)? = nil) {
        self.fetcher = fetcher
        self.server = server
    }

    // Does nothing while a move is under way or waiting to be confirmed.
    public func moveToPhone() {
        switch state {
        case .idle, .failed: begin(confirmed: false)
        case .preparing, .needsConfirmation, .moving: return
        }
    }

    // Go ahead and replace this device's queue.
    public func confirm() {
        guard case .needsConfirmation = state else { return }
        begin(confirmed: true)
    }

    // Leaves both queues as they are. Too late once the server has been asked.
    public func cancel() {
        switch state {
        case .preparing, .needsConfirmation:
            task?.cancel()
            localPlayer?.cancelHandoff()
            state = .idle
        case .failed:
            state = .idle
        case .idle, .moving:
            return
        }
    }

    // The client that owns the fetcher is being replaced.
    func retire() {
        isRetired = true
        cancel()
        forgetMovedQueue()
    }

    // nil when there is no moved queue shown, or all of it is downloaded
    public var songsOnPhone: SongCount? {
        guard let fetcher, fetcher.queueType == .local else { return nil }
        let queue = (fetcher.currentTrack.map { [$0] } ?? []) + fetcher.pendingTracks
        return Self.songCount(queue: queue.map { $0.SHA1 }, moved: movedHashes,
                              cached: fetcher.cachedTrackSHA1s)
    }

    // A song queued twice counts twice, as it is listed twice.
    static func songCount(queue: [String], moved: Set<String>,
                          cached: Set<String>) -> SongCount?
    {
        let songs = queue.filter(moved.contains)
        let here = songs.filter(cached.contains).count
        return here < songs.count ? SongCount(here: here, total: songs.count) : nil
    }

    private func keepPlayingAway(_ tracks: [AudioTrack]) {
        guard let fetcher else { return }
        forgetMovedQueue()
        movedHashes = Set(tracks.map { $0.SHA1 })
        // asked for while online, since that is what the requests are built from
        fetcher.cache(tracks: tracks)
        let updates = localNetwork()
        networkTask = Task { [weak self] in
            for await available in updates {
                guard !Task.isCancelled, let self else { return }
                self.hasLocalNetwork = available
                self.checkMovedQueue()
            }
        }
        checkMovedQueue()
    }

    func forgetMovedQueue() {
        networkTask?.cancel()
        networkTask = nil
        hasLocalNetwork = true
        if !movedHashes.isEmpty { movedHashes = [] }
    }

    // Go offline if it is time to. The client and player stay, so playback isn't
    // interrupted. Only ever after a move.
    func checkMovedQueue() {
        guard !movedHashes.isEmpty, let fetcher, let local = localPlayer,
              fetcher.queueType == .local
        else { return }
        let queued = local.queuedHashes.filter(movedHashes.contains)
        guard !queued.isEmpty else {
            forgetMovedQueue()
            return
        }
        let lost = !hasLocalNetwork
        if !fetcher.useLocalContentOnly,
           lost || queued.allSatisfy(fetcher.cachedTrackSHA1s.contains)
        {
            Log.i(lost ? "left the local network: going offline"
                       : "the moved queue is downloaded: going offline")
            fetcher.useLocalContentOnly = true
            fetcher.persistRuntimeState()
            fetcher.refreshQueue()
        }
        // at once: a stream would otherwise wait for its request to time out
        if lost { (local.player as? AVDoghouseAudioPlayer)?.serverWasLost() }
    }

    nonisolated static func systemLocalNetwork() -> AsyncStream<Bool> {
        AsyncStream { continuation in
            let monitor = NWPathMonitor()
            monitor.pathUpdateHandler = { path in
                continuation.yield(path.status == .satisfied
                                   && (path.usesInterfaceType(.wifi)
                                       || path.usesInterfaceType(.wiredEthernet)))
            }
            continuation.onTermination = { _ in monitor.cancel() }
            monitor.start(queue: DispatchQueue(label: "djukebox.local-network"))
        }
    }

    private var localPlayer: AsyncAudioPlayer? {
        fetcher?.queues[.local] as? AsyncAudioPlayer
    }

    private func begin(confirmed: Bool) {
        guard !isRetired else { return }
        state = .preparing
        task = Task { await self.run(confirmed: confirmed) }
    }

    private func run(confirmed: Bool) async {
        // cancelled before it began
        guard !Task.isCancelled else { return }
        do {
            try await move(confirmed: confirmed)
        } catch {
            // cancel() has already put everything back
            guard !Task.isCancelled else { return }
            localPlayer?.cancelHandoff()
            let message = (error as? Failed)?.message ?? Self.message(for: error)
            Log.w("could not move the queue: \(message)")
            state = .failed(message)
        }
    }

    // Every await before the take is followed by a cancellation check, so a
    // cancelled move changes nothing.
    private func move(confirmed: Bool) async throws {
        guard let fetcher, let local = localPlayer,
              let server = self.server ?? fetcher.queues[.remote] as? any QueueTransferServing,
              !fetcher.useLocalContentOnly
        else { throw Failed(message: "Not connected to a server.") }
        // the move couldn't be saved, and the saved queue would be added to it
        guard !fetcher.isAwaitingSavedState else {
            throw Failed(message: "The saved queue is still loading. Try again in a moment.")
        }

        if let take = unanswered, take.sent.duration(to: now()) >= Self.recoveryWindow {
            unanswered = nil
        }
        // after a lost reply the server's queue is empty: don't go by it
        var head: AudioTrack
        if let unanswered {
            head = unanswered.head
        } else {
            head = try await serverHead(server)
        }

        // true if the user has to be asked first
        func mustAsk() -> Bool {
            guard !confirmed, let top = local.queuedHashes.first else { return false }
            local.cancelHandoff()
            state = .needsConfirmation(server: head,
                                       phone: fetcher.catalog.audioTrack(forHash: top) as? AudioTrack)
            return true
        }
        if mustAsk() { return }

        var songChanges = 0
        while true {
            try await prepare(head, fetcher: fetcher, local: local)
            // songs may have been queued here while it was prepared
            if mustAsk() { return }

            let take = unanswered ?? Take(id: UUID().uuidString,
                                          expectedHead: songChanges < Self.maxSongChanges ? head.SHA1 : nil,
                                          head: head,
                                          sent: now())
            state = .moving
            do {
                let taken = try await send(take, to: server)
                try await adopt(taken, fetcher: fetcher, local: local, server: server)
                return
            } catch QueueTransferError.queueChanged where songChanges < Self.maxSongChanges {
                songChanges += 1
                state = .preparing
                head = try await serverHead(server)
            }
        }
    }

    private func serverHead(_ server: any QueueTransferServing) async throws -> AudioTrack {
        let queue = try await server.transferQueueState()
        try Task.checkCancellation()
        guard let head = queue.tracks.first else {
            throw Failed(message: "The server's queue is empty.")
        }
        return head
    }

    // Download the song and load it, waiting only so long for each: it can be
    // streamed instead.
    private func prepare(_ track: AudioTrack, fetcher: TrackFetcher,
                         local: AsyncAudioPlayer) async throws
    {
        fetcher.learn([track])
        await Self.wait(for: fetcher.downloadForHandoff(track), atMost: downloadLimit)
        try Task.checkCancellation()
        let loading = Task { await local.prepareHandoff(sha1Hash: track.SHA1) }
        await Self.wait(for: loading, atMost: prepareLimit)
        try Task.checkCancellation()
    }

    // Returns when `work` is done, after `limit`, or on cancellation; the work
    // itself carries on.
    private static func wait(for work: Task<Void, Never>, atMost limit: Duration) async {
        let (done, signal) = AsyncStream<Never>.makeStream()
        let waiter = Task {
            await work.value
            signal.finish()
        }
        let timer = Task {
            try? await Task.sleep(for: limit)
            signal.finish()
        }
        for await _ in done {}
        waiter.cancel()
        timer.cancel()
    }

    private func send(_ take: Take, to server: any QueueTransferServing) async throws -> TakenQueue {
        var attempt = 1
        while true {
            do {
                let taken = try await server.takeQueue(transferId: take.id,
                                                       expectedHead: take.expectedHead)
                unanswered = nil
                return taken
            } catch let error as QueueTransferError {
                unanswered = nil   // refused: nothing was taken
                throw error
            } catch let error as ServerConnectionError {
                throw error        // answered, so asking again won't help
            } catch {
                Log.w("no reply to taking the queue: \(error)")
                unanswered = take
                guard attempt < Self.takeAttempts else {
                    throw Failed(message: "The server's reply was lost, and it may have handed "
                                 + "over its queue. Try again within 10 minutes to get it back.")
                }
                attempt += 1
                try? await Task.sleep(for: retryDelay)
            }
        }
    }

    private func adopt(_ taken: TakenQueue, fetcher: TrackFetcher, local: AsyncAudioPlayer,
                       server: any QueueTransferServing) async throws
    {
        guard !taken.tracks.isEmpty else {
            throw Failed(message: "The server's queue had no songs that can be played here.")
        }
        let handoff = QueueHandoff(tracks: taken.tracks.map { $0.SHA1 },
                                   position: taken.position,
                                   isPaused: taken.isPaused)
        // this player is gone: give the queue back rather than lose it
        guard !isRetired else {
            _ = try await server.replaceQueue(transferId: UUID().uuidString,
                                              with: handoff, expecting: [])
            state = .idle
            return
        }
        fetcher.learn(taken.tracks)
        forgetMovedQueue()   // an earlier move's songs say nothing about this one
        local.startHandoff(handoff)
        try fetcher.watch(queue: .local)
        fetcher.persistRuntimeState()
        state = .idle
        keepPlayingAway(taken.tracks)
    }

    private static func message(for error: Error) -> String {
        switch error {
        case QueueTransferError.serverTooOld:
            return "The server is too old to move its queue. Update it."
        case QueueTransferError.queueChanged:
            return "The server's queue kept changing."
        case QueueTransferError.unreadableTrack:
            return "The server couldn't read a track."
        case QueueTransferError.unsupported:
            return "The server's player can't hand over its queue."
        case QueueTransferError.outputUnavailable:
            return "The server's audio output wouldn't start."
        default:
            return userDescription(of: error)
        }
    }
}
