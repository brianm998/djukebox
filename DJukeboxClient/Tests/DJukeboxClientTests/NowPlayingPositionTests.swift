import Testing
@testable import DJukeboxClient

struct NowPlayingPositionTests {
    private func queue(_ hashes: [String]) -> PlayingQueue {
        PlayingQueue(isPaused: false, tracks: hashes.map { makeTrack($0) },
                     playingTrackDuration: nil, playingTrackPosition: nil)
    }

    @Test func emptyQueueHasNoPosition() {
        #expect(queue([]).nowPlayingPosition == nil)
    }

    @Test func positionIncludesCurrentAndPendingTracks() throws {
        let position = try #require(queue(["a", "b", "a"]).nowPlayingPosition)
        #expect(position.index == 0)
        #expect(position.count == 3)
    }

    @Test func lastTrackIsFirstInRemainingQueue() throws {
        let position = try #require(queue(["b"]).nowPlayingPosition)
        #expect(position.index == 0)
        #expect(position.count == 1)
    }
}
