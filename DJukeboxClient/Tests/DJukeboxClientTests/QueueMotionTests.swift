import Testing
import DJukeboxCommon
@testable import DJukeboxClient

@MainActor
struct QueueMotionTests {
    private func show(_ pending: [String], on fetcher: TrackFetcher) -> QueueMotion {
        let tracks = (["playing"] + pending).map { makeTrack($0) }
        fetcher.update(playingQueue: PlayingQueue(isPaused: true, tracks: tracks,
                                                 playingTrackDuration: 60, playingTrackPosition: 0))
        return QueueMotion(source: fetcher.queueSource,
                           ids: QueueRow.rows(for: fetcher.pendingTracks).map(\.id))
    }

    @Test func firstQueueAndUnchangedOrderAreImmediate() {
        let fetcher = makeFetcher()
        let unloaded = QueueMotion(source: fetcher.queueSource, ids: [])
        let first = show(["a", "b"], on: fetcher)
        #expect(first.movedCount(since: nil) == nil)
        #expect(first.movedCount(since: unloaded) == nil)
        #expect(show(["a", "b"], on: fetcher).movedCount(since: first) == nil)
    }

    @Test func shuffleSkipAndAddCountOnlySurvivingRowsThatMoved() {
        let fetcher = makeFetcher()
        let first = show(["a", "b", "c"], on: fetcher)
        let shuffled = show(["c", "b", "a"], on: fetcher)
        #expect(shuffled.movedCount(since: first) == 2)
        let skipped = show(["b", "a"], on: fetcher)
        #expect(skipped.movedCount(since: shuffled) == 2)
        let added = show(["b", "a", "d"], on: fetcher)
        #expect(added.movedCount(since: skipped) == 0)
        #expect(skipped.movedCount(since: added) == 0)
    }

    @Test func switchingQueuesResetsTheBaseline() {
        let fetcher = makeFetcher()
        let local = show(["a"], on: fetcher)
        fetcher.queueType = .remote
        let remote = show(["b"], on: fetcher)
        #expect(remote.movedCount(since: local) == nil)
        #expect(show(["b", "c"], on: fetcher).movedCount(since: remote) == 0)
    }

    @Test(arguments: [false, true])
    func reconnectResetsOnlyTheRemoteQueue(unchanged: Bool) {
        let fetcher = makeFetcher()
        let connected = StreamFrame(type: StreamFrame.connectedType, levels: nil,
                                    queue: nil, position: nil, history: nil)
        let local = show(["a"], on: fetcher)
        Client.route(connected, monitor: nil, fetcher: fetcher, history: nil, historyWriter: nil)
        #expect(show(["b"], on: fetcher).movedCount(since: local) == 0)

        fetcher.queueType = .remote
        let before = show(["a"], on: fetcher)
        Client.route(connected, monitor: nil, fetcher: fetcher, history: nil, historyWriter: nil)
        let after = show([unchanged ? "a" : "b"], on: fetcher)
        #expect(after.source != before.source)
        #expect(after.movedCount(since: before) == nil)
        #expect(show(["c"], on: fetcher).movedCount(since: after) == 0)
    }
}
