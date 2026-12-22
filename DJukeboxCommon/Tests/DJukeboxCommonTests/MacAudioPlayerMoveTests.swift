import Foundation
import Testing
@testable import DJukeboxCommon

private struct FakeTrack: AudioTrackType {
    let SHA1: String
    var Credit: String { "credit" }
    var Title: String { SHA1 }
    var timeInterval: Double? { nil }
}

private struct FakeTrackFinder: TrackFinderType {
    func track(forHash sha1Hash: String) -> (AudioTrackType, URL)? { nil }
    func audioTrack(forHash sha1Hash: String) -> AudioTrackType? { nil }
}

private struct FakeHistoryWriter: HistoryWriterType {
    func writePlay(of sha1: String, at date: Date) throws {}
    func writeSkip(of sha1: String, at date: Date) throws {}
}

@Suite struct MacAudioPlayerMoveTests {
    // A player whose pending queue is `queue`. Marking it as already playing
    // keeps serviceQueue() from draining what play() appends.
    private func makePlayer(queue: [String]) -> MacAudioPlayer {
        let player = MacAudioPlayer(trackFinder: FakeTrackFinder(),
                                    historyWriter: FakeHistoryWriter(),
                                    volumeSource: nil)
        player.isPlaying = true
        for hash in queue {
            player.play(sha1Hash: hash)
        }
        player.dispatchQueue.sync {}
        return player
    }

    @Test func movesFirstEntryToLast() {
        let player = makePlayer(queue: ["a", "b", "c"])

        let result = player.move(track: FakeTrack(SHA1: "a"), fromIndex: 0, toIndex: 2)

        #expect(result)
        #expect(player.trackQueue == ["b", "c", "a"])
    }

    @Test func movesLastEntryToFront() {
        let player = makePlayer(queue: ["a", "b", "c"])

        let result = player.move(track: FakeTrack(SHA1: "c"), fromIndex: 2, toIndex: 0)

        #expect(result)
        #expect(player.trackQueue == ["c", "a", "b"])
    }

    @Test func movingToTheSameIndexChangesNothing() {
        let player = makePlayer(queue: ["a", "b", "c"])

        let result = player.move(track: FakeTrack(SHA1: "b"), fromIndex: 1, toIndex: 1)

        #expect(result)
        #expect(player.trackQueue == ["a", "b", "c"])
    }

    @Test func rejectsTrackThatIsNotAtFromIndex() {
        let player = makePlayer(queue: ["a", "b", "c"])

        let result = player.move(track: FakeTrack(SHA1: "b"), fromIndex: 0, toIndex: 2)

        #expect(!result)
        #expect(player.trackQueue == ["a", "b", "c"])
    }

    @Test func rejectsNegativeFromIndex() {
        let player = makePlayer(queue: ["a", "b", "c"])

        let result = player.move(track: FakeTrack(SHA1: "a"), fromIndex: -1, toIndex: 0)

        #expect(!result)
        #expect(player.trackQueue == ["a", "b", "c"])
    }

    @Test func rejectsFromIndexPastTheEnd() {
        let player = makePlayer(queue: ["a", "b", "c"])

        let result = player.move(track: FakeTrack(SHA1: "a"), fromIndex: 3, toIndex: 0)

        #expect(!result)
        #expect(player.trackQueue == ["a", "b", "c"])
    }

    @Test func rejectsNegativeToIndex() {
        let player = makePlayer(queue: ["a", "b", "c"])

        let result = player.move(track: FakeTrack(SHA1: "a"), fromIndex: 0, toIndex: -1)

        #expect(!result)
        #expect(player.trackQueue == ["a", "b", "c"])
    }

    @Test func rejectsToIndexPastTheEnd() {
        let player = makePlayer(queue: ["a", "b", "c"])

        let result = player.move(track: FakeTrack(SHA1: "a"), fromIndex: 0, toIndex: 3)

        #expect(!result)
        #expect(player.trackQueue == ["a", "b", "c"])
    }

    @Test func rejectsMoveInAnEmptyQueue() {
        let player = makePlayer(queue: [])

        #expect(!player.move(track: FakeTrack(SHA1: "a"), fromIndex: 0, toIndex: 0))
        #expect(player.trackQueue == [])
    }
}

@Suite struct MacAudioPlayerIdleTests {
    private func makePlayer() -> MacAudioPlayer {
        MacAudioPlayer(trackFinder: FakeTrackFinder(), historyWriter: FakeHistoryWriter())
    }

    // An Objective-C exception from the engine would abort the test process.
    @Test func resumeBeforeAnythingHasPlayedDoesNothing() {
        let player = makePlayer()
        player.pause()

        player.resume()
        player.dispatchQueue.sync {}

        #expect(!player.isPaused)
        #expect(!player.isPlaying)
        #expect(player.playingTrack == nil)
    }

    @Test func unresolvableTracksAreDroppedWithoutStickingAsPlaying() {
        let player = makePlayer()

        player.play(sha1Hash: "gone")
        player.play(sha1Hash: "also gone")
        // each drop queues the next pass behind the blocks already waiting
        for _ in 0..<3 { player.dispatchQueue.sync {} }

        #expect(!player.isPlaying)
        #expect(player.trackQueue == [])
        #expect(player.playingTrack == nil)
    }
}
