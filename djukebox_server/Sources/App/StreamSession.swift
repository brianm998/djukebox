import Vapor
import DJukeboxCommon

// Lets one write be outstanding at a time: meter frames are only worth their
// latest value, so they are dropped, not queued, while a peer isn't keeping up.
final class UnsentFrameGate: @unchecked Sendable {
    private let lock = NSLock()
    private var unsent = false   // guarded by lock

    /// Calls `write` with a promise, which it must complete once the data is
    /// written (or failed). Returns false, without calling it, while an earlier
    /// write is unfinished.
    func send(on eventLoop: any EventLoop, _ write: (EventLoopPromise<Void>) -> Void) -> Bool {
        let free = lock.withLock {
            if unsent { return false }
            unsent = true
            return true
        }
        guard free else { return false }
        let promise = eventLoop.makePromise(of: Void.self)
        promise.futureResult.whenComplete { _ in
            self.lock.withLock { self.unsent = false }
        }
        write(promise)
        return true
    }
}

// The open /stream sockets of one Application. The HTTP server waits for them
// (up to 10 s) before it stops, so they are closed first.
// @unchecked Sendable: both properties are guarded by lock.
final class StreamSockets: @unchecked Sendable {
    private let lock = NSLock()
    private var open: [ObjectIdentifier: WebSocket] = [:]
    private var closed = false

    func add(_ ws: WebSocket) {
        let late = lock.withLock {
            if !closed { open[ObjectIdentifier(ws)] = ws }
            return closed
        }
        if late {
            close(ws)
        } else {
            ws.onClose.whenComplete { _ in
                self.lock.withLock { self.open[ObjectIdentifier(ws)] = nil }
            }
        }
    }

    /// Closes every socket, and any added from now on.
    func closeAll() {
        let sockets = lock.withLock {
            closed = true
            return Array(open.values)
        }
        sockets.forEach(close)
    }

    private func close(_ ws: WebSocket) {
        ws.eventLoop.execute { _ = ws.close(code: .goingAway) }
    }
}

extension Application {
    private struct StreamSocketsKey: StorageKey {
        typealias Value = StreamSockets
    }

    // first set by announceAfterBinding(), before the server can accept anything
    var streamSockets: StreamSockets {
        if let sockets = storage[StreamSocketsKey.self] { return sockets }
        let sockets = StreamSockets()
        storage[StreamSocketsKey.self] = sockets
        return sockets
    }
}

// Pushes state to one connected /stream WebSocket client, replacing the old
// polling of /levels, /queue and /history. On a 50 ms tick it sends:
//   • levels   — every tick while playing (~20 Hz); one silent frame on stop.
//                Skipped while the previous one is still unsent (slow reader).
//   • queue    — whenever the playing queue changes (membership / pause).
//   • position — a couple of times a second while playing, so the client's
//                progress bar advances between (rarer) queue frames.
//   • history  — whenever a play/skip is recorded (History.version changes).
// While idle (paused / nothing playing / no changes) it sends nothing, so an
// idle connection generates no traffic. A player that can't meter its output
// just never sends levels.
//
// @unchecked Sendable: all state is only touched from the tick Task and from
// start/stop, which the upgrade handler / onClose call on the same event loop
// that spawned the Task; nothing here is actor-isolated, just single-threaded
// by construction (tick() also reads shared globals like audioPlayer/history).
final class StreamSession: @unchecked Sendable {
    private let ws: WebSocket
    private var task: Task<Void, Never>?
    private let encoder = JSONEncoder()

    private var tickCount = 0
    private var sentSilentLevels = false
    private let levelsGate = UnsentFrameGate()
    private var lastQueueSignature = ""
    private var lastHistoryVersion = 0

    // Only ever push RECENT history over the socket, never the whole thing: the full
    // history can be many MB and would blow past the client's WebSocket message-size
    // limit (tearing the connection down). Clients load the full history once via
    // GET /history and merge these deltas on top.
    private let recentHistoryWindow: TimeInterval = 3600   // seed with the last hour

    private let stillAuthorized: @Sendable () -> Bool

    init(ws: WebSocket, stillAuthorized: @escaping @Sendable () -> Bool) {
        self.ws = ws
        self.stillAuthorized = stillAuthorized
    }

    func start() {
        // Push the current queue + recent history right away so a freshly-connected
        // client is in sync immediately (not only once something next changes).
        send(.queue(listQueue()))
        lastQueueSignature = queueSignature()
        // version first: an event landing in between is sent twice, never missed
        lastHistoryVersion = history.version
        send(.history(history.since(time: Date().addingTimeInterval(-recentHistoryWindow))))

        task = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(50))
                guard !Task.isCancelled else { return }
                self?.tick()
            }
        }
    }

    func stop() {
        task?.cancel()
        task = nil
    }

    private func tick() {
        let state = audioPlayer.playbackState
        let playing = !state.isPaused && state.playingTrack != nil
        tickCount &+= 1

        if tickCount % 5 == 0, !stillAuthorized() {
            stop()
            _ = ws.close(code: .policyViolation)
            return
        }

        // levels: high-rate while playing; one final silent frame on stop
        if audioPlayer.outputLevels.available {
            if playing {
                sentSilentLevels = false
                sendLevels(audioPlayer.outputLevels)
            } else if !sentSilentLevels {
                // retried next tick if skipped, so the client's meter does drop
                sentSilentLevels = sendLevels(.silent)
            }
        }

        // queue: check ~5×/s, push only when it actually changed
        if tickCount % 5 == 0 {
            let signature = queueSignature()
            if signature != lastQueueSignature {
                lastQueueSignature = signature
                send(.queue(listQueue()))
            }
        }

        // position: ~2×/s while playing, to keep the progress bar moving
        if playing, tickCount % 10 == 0 {
            send(.position(PlaybackPosition(position: audioPlayer.playingTrackPosition,
                                            duration: state.playingTrackDuration)))
        }

        // history: check ~5×/s, push just the events recorded since the last push,
        // whenever they happened — the client merges them
        if tickCount % 5 == 0, history.version != lastHistoryVersion {
            let changes = history.changes(after: lastHistoryVersion)
            lastHistoryVersion = changes.version
            send(.history(changes.history))
        }
    }

    @discardableResult
    private func sendLevels(_ levels: AudioLevels) -> Bool {
        levelsGate.send(on: ws.eventLoop) { send(.levels(levels), promise: $0) }
    }

    private func send(_ frame: StreamFrame, promise: EventLoopPromise<Void>? = nil) {
        guard let data = try? encoder.encode(frame),
              let json = String(data: data, encoding: .utf8) else {
            promise?.succeed(())
            return
        }
        ws.send(json, promise: promise)
    }
}
