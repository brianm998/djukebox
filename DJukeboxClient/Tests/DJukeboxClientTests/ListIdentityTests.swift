import Foundation
import Testing
@testable import DJukeboxClient

@MainActor
struct ListIdentityTests {
    // A refresh decodes new objects for the same songs.
    @Test func aTrackKeepsItsIdentityAcrossARefresh() {
        #expect(makeTrack("a").id == makeTrack("a").id)
        #expect(makeTrack("a").id != makeTrack("b").id)
    }

    @Test func queueIdentitySurvivesRemovalAndReordering() {
        let a = makeTrack("a"), b = makeTrack("b"), c = makeTrack("c")
        let original = QueueRow.rows(for: [a, b, c])
        let remaining = QueueRow.rows(for: [b, c])
        #expect(remaining.map(\.id) == original.dropFirst().map(\.id))
        #expect(remaining.map(\.position) == [0, 1])
        #expect(QueueRow.rows(for: [b, c, a]).map(\.id) == [original[1].id, original[2].id, original[0].id])
    }

    @Test func aSongQueuedTwiceHasTwoRows() {
        let rows = QueueRow.rows(for: [makeTrack("a"), makeTrack("a")])

        #expect(Set(rows.map(\.id)).count == 2)
        #expect(rows.map(\.id) == QueueRow.rows(for: [makeTrack("a"), makeTrack("a")]).map(\.id))
    }

    @Test func theHistoryAgeStopsAtZero() {
        let fetcher = HistoryFetcher(withServer: OfflineServer(), trackFetcher: makeFetcher())
        fetcher.recentHistoryDurationSeconds = 90 * 60

        fetcher.decrementHistoryAge()
        fetcher.decrementHistoryAge()
        fetcher.decrementHistoryAge()

        #expect(fetcher.recentHistoryDurationSeconds == 0)
    }
}
