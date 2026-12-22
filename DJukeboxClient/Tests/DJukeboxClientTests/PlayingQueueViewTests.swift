import Foundation
import Testing
@testable import DJukeboxClient

@MainActor
struct PlayingQueueViewTests {
    // A drag can finish after the queue has shrunk under it.
    @Test(arguments: [(IndexSet(integer: 1), 0),   // dragged row is gone
                      (IndexSet(integer: 0), 3),   // drop point is gone
                      (IndexSet(), 0)])
    func aStaleMoveIsIgnored(source: IndexSet, destination: Int) {
        let fetcher = makeFetcher()
        fetcher.pendingTracks = [makeTrack("a")]

        PlayingQueueView(trackFetcher: fetcher).move(source: source, destination: destination)

        #expect(fetcher.pendingTracks.map { $0.SHA1 } == ["a"])
    }
}
