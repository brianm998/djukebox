import Combine
import Foundation
import SwiftUI
import Testing
@testable import DJukeboxClient

@MainActor
struct HistoryMotionTests {
    private let motion = Motion(enabled: true, reduced: false)
    private let now = Date().timeIntervalSince1970

    private func plays(_ times: [Double]) -> PlayingHistory {
        PlayingHistory(plays: ["a": times], skips: [:])
    }

    @Test func firstLoadThenOneNewPlay() {
        let tracks = makeFetcher(tracks: [makeTrack("a")])
        let history = HistoryFetcher(withServer: OfflineServer(), trackFetcher: tracks)
        history.ingest(plays([now - 60]))
        #expect(history.change.animation(motion) == nil)
        let id = history.recent.first?.id

        tracks.trackMap["a"] = makeTrack("a")
        history.ingest(plays([now]))
        #expect(history.recent.last?.id == id)
        #expect(history.recent.first?.id != id)
        #expect(history.change == .plays(1))
        #expect(history.change.animation(motion) == motion.move)
        #expect(history.change.animation(.off) == nil)
    }

    @Test func unchangedMergeDoesNotPublishEvenWithTiedTimes() {
        let tracks = makeFetcher(tracks: [makeTrack("a"), makeTrack("b")])
        let history = HistoryFetcher(withServer: OfflineServer(), trackFetcher: tracks)
        let events = PlayingHistory(plays: ["a": [now], "b": [now]], skips: ["a": [now]])
        history.ingest(events)
        #expect(Set(history.recent.map(\.id)).count == 3)
        var publications = 0
        var redraws = 0
        let observation = history.objectWillChange.sink { redraws += 1 }
        let subscription = history.$recent.dropFirst().sink { _ in publications += 1 }
        history.ingest(events)
        withExtendedLifetime((subscription, observation)) {
            #expect(redraws == 0)
            #expect(publications == 0)
        }
    }

    @Test func rangeFadesInBothDirections() {
        let tracks = makeFetcher(tracks: [makeTrack("a")])
        let history = HistoryFetcher(withServer: OfflineServer(), trackFetcher: tracks)
        history.ingest(plays([now, now - 5.5 * 3600]))
        history.decrementHistoryAge()
        #expect(history.recent.count == 1)
        #expect(history.change.animation(motion) == motion.normal)
        history.incrementHistoryAge()
        #expect(history.recent.count == 2)
        #expect(history.change.animation(motion) == motion.normal)
        #expect(history.change.animation(Motion(enabled: true, reduced: true)) == nil)
    }

    @Test func largeMergeAndRangeAreImmediate() {
        let tracks = makeFetcher(tracks: [makeTrack("a")])
        let history = HistoryFetcher(withServer: OfflineServer(), trackFetcher: tracks)
        history.ingest(plays([now]))
        let start = now - 5.5 * 3600
        history.ingest(plays((0...Motion.moveLimit).map { start + Double($0) }))
        #expect(history.change == .plays(Motion.moveLimit + 1))
        #expect(history.change.animation(motion) == nil)
        history.decrementHistoryAge()
        #expect(history.change == .range(Motion.moveLimit + 1))
        #expect(history.change.animation(motion) == nil)
    }

    @Test func reconnectAndQueueSwitchResetMotion() {
        let tracks = makeFetcher(tracks: [makeTrack("a")])
        let history = HistoryFetcher(withServer: OfflineServer(), trackFetcher: tracks)
        history.ingest(plays([now - 90]))
        history.refresh()
        history.ingest(plays([now - 60]))
        #expect(history.change == .immediate)
        tracks.queueType = .remote
        history.ingest(plays([now - 30]))
        #expect(history.change == .immediate)
        history.ingest(plays([now]))
        #expect(history.change == .plays(1))
    }
}
