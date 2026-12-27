import Vapor
import DJukeboxCommon

// Moving the playing queue between the server and a client (see QueueHandoff).
// Both requests are safe to repeat: a client that lost the answer asks again
// with the same transferId. Neither writes history.

struct QueueTakeRequest: Content {
    let transferId: String
    // the track the client believes is current; nil takes whatever is there
    let expectedHead: String?
}

struct QueueTakeResponse: Content {
    let isPaused: Bool
    let position: TimeInterval      // in the first track
    let tracks: [AudioTrack]        // the current one first
}

struct QueueReplaceRequest: Content {
    let transferId: String
    let tracks: [String]            // hashes, the one to start first
    let position: TimeInterval
    let isPaused: Bool
    let expectedQueue: [String]     // what the client agreed to discard
}

struct QueueReplaceResponse: Content {
    let queue: PlayingQueue
    let dropped: [String]           // hashes this server does not know
}

// The answer to the last request that succeeded, kept so that a repeat of it
// gets the same one and does nothing.
// @unchecked Sendable: `last` is guarded by lock.
final class LastTransfer<Answer: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var last: (id: String, answer: Answer, at: ContinuousClock.Instant)?
    private let lifetime: Duration
    private let now: @Sendable () -> ContinuousClock.Instant

    init(lifetime: Duration = .seconds(10 * 60),
         now: @escaping @Sendable () -> ContinuousClock.Instant = { .now })
    {
        self.lifetime = lifetime
        self.now = now
    }

    /// The stored answer for `id`, or else the result of `act`, which is stored
    /// only if it doesn't throw. The lock is held while `act` runs, so two
    /// requests with one id act once. Blocks: don't call on an event loop.
    func answer(for id: String, _ act: () throws -> Answer) throws -> Answer {
        try lock.withLock {
            if let last, last.id == id, last.at.duration(to: now()) < lifetime {
                return last.answer
            }
            let answer = try act()
            last = (id, answer, now())
            return answer
        }
    }
}

func queueTransferRoutes(_ protected: any RoutesBuilder) throws {
    let takes = LastTransfer<QueueTakeResponse>()
    let replaces = LastTransfer<QueueReplaceResponse>()

    // curl -H Authorization:<token> -H 'content-type: application/json' -d '{"transferId":"<uuid>"}' localhost:8080/queue/take
    protected.on(.POST, "queue", "take", body: .collect(maxSize: "4mb")) {
        req async throws -> QueueTakeResponse in
        let body = try req.content.decode(QueueTakeRequest.self)
        // the player calls wait for the player's queue
        return try await offload {
            try takes.answer(for: body.transferId) { try takeQueue(body) }
        }
    }

    // curl -H Authorization:<token> -H 'content-type: application/json' -d '{"transferId":"<uuid>","tracks":["<sha1>"],"position":0,"isPaused":false,"expectedQueue":[]}' localhost:8080/queue/replace
    protected.on(.POST, "queue", "replace", body: .collect(maxSize: "4mb")) {
        req async throws -> QueueReplaceResponse in
        let body = try req.content.decode(QueueReplaceRequest.self)
        guard body.position.isFinite, body.position >= 0 else {
            throw Abort(.badRequest, reason: "bad position")
        }
        return try await offload {
            try replaces.answer(for: body.transferId) { try replaceQueue(body) }
        }
    }
}

private func takeQueue(_ body: QueueTakeRequest) throws -> QueueTakeResponse {
    let taken = try abortingHandoffErrors {
        try audioPlayer.takeQueue(ifHead: body.expectedHead)
    }
    let tracks = taken.tracks.compactMap { trackFinder.audioTrack(forHash: $0) as? AudioTrack }
    // the position belongs to the first track; if that can't be listed, start over
    let hasHead = tracks.first?.SHA1 == taken.tracks.first
    return QueueTakeResponse(isPaused: taken.isPaused,
                             position: hasHead ? taken.position : 0,
                             tracks: tracks)
}

private func replaceQueue(_ body: QueueReplaceRequest) throws -> QueueReplaceResponse {
    var known: [String] = []
    var dropped: [String] = []
    for hash in body.tracks {
        if trackFinder.audioTrack(forHash: hash) != nil {
            known.append(hash)
        } else {
            dropped.append(hash)
        }
    }
    guard !known.isEmpty else {
        // not 404: clients take that to mean a server without this route
        throw Abort(.unprocessableEntity, reason: "no known track")
    }
    let handoff = QueueHandoff(tracks: known,
                               position: known.first == body.tracks.first ? body.position : 0,
                               isPaused: body.isPaused)
    try abortingHandoffErrors {
        try audioPlayer.replaceQueue(with: handoff, expecting: body.expectedQueue)
    }
    return QueueReplaceResponse(queue: listQueue(), dropped: dropped)
}

private func abortingHandoffErrors<T>(_ work: () throws -> T) throws -> T {
    do {
        return try work()
    } catch let error as QueueHandoffError {
        switch error {
        case .queueChanged:
            throw Abort(.conflict, reason: "the queue has changed")
        case .unreadableTrack:
            throw Abort(.unprocessableEntity, reason: "a track could not be opened")
        case .outputUnavailable:
            throw Abort(.serviceUnavailable, reason: "the audio output would not start")
        case .unsupported:
            throw Abort(.notImplemented, reason: "this player cannot hand off its queue")
        }
    }
}
