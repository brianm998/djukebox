import Vapor
import DJukeboxCommon

// Pushes state to one connected /stream WebSocket client, replacing the old
// polling of /levels, /queue and /history. On a 50 ms tick it sends:
//   • levels   — every tick while playing (~20 Hz); one silent frame on stop.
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
        let playing = !audioPlayer.isPaused && audioPlayer.playingTrack != nil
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
                send(.levels(audioPlayer.outputLevels))
            } else if !sentSilentLevels {
                sentSilentLevels = true
                send(.levels(.silent))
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
                                            duration: audioPlayer.playingTrackDuration)))
        }

        // history: check ~5×/s, push just the events recorded since the last push,
        // whenever they happened — the client merges them
        if tickCount % 5 == 0, history.version != lastHistoryVersion {
            let changes = history.changes(after: lastHistoryVersion)
            lastHistoryVersion = changes.version
            send(.history(changes.history))
        }
    }

    private func send(_ frame: StreamFrame) {
        guard let data = try? encoder.encode(frame),
              let json = String(data: data, encoding: .utf8) else { return }
        ws.send(json)
    }
}
