import Foundation
import Testing
import DJukeboxCommon
@testable import DJukeboxClient

// A player whose commands wait until the test lets them go.
@MainActor
private final class StandInPlayer: AsyncAudioPlayerType {
    var queue: [String]          // the playing track, then the pending ones
    var refuses = false
    var holds = false
    private(set) var commands: [String] = []
    private var waiting: [CheckedContinuation<Void, Never>] = []
    private var arrivals: [CheckedContinuation<Void, Never>] = []

    init(_ queue: [String]) { self.queue = queue }

    var snapshot: PlayingQueue {
        PlayingQueue(isPaused: false, tracks: queue.map { makeTrack($0) },
                     playingTrackDuration: 60, playingTrackPosition: 0)
    }

    // returns once a command is being held
    func commandArrived() async {
        if waiting.isEmpty { await withCheckedContinuation { arrivals.append($0) } }
    }

    func release() {
        holds = false
        waiting.forEach { $0.resume() }
        waiting = []
    }

    private func answer() async throws {
        if holds {
            await withCheckedContinuation {
                waiting.append($0)
                arrivals.forEach { $0.resume() }
                arrivals = []
            }
        }
        if refuses { throw AudioPlayerError.moveFailed }
    }

    func stopPlayingTrack(withHash hash: String, atIndex index: Int) async throws -> Bool {
        commands.append("remove \(hash) \(index)")
        try await answer()
        guard queue.indices.contains(index + 1), queue[index + 1] == hash else { return false }
        queue.remove(at: index + 1)
        return true
    }

    func movePlayingTrack(withHash hash: String, fromIndex: Int, toIndex: Int) async throws -> PlayingQueue {
        commands.append("move \(hash) \(fromIndex) \(toIndex)")
        try await answer()
        guard queue.indices.contains(fromIndex + 1), queue[fromIndex + 1] == hash else {
            throw AudioPlayerError.moveFailed
        }
        queue.insert(queue.remove(at: fromIndex + 1), at: toIndex + 1)
        return snapshot
    }

    func listPlayingQueue() async throws -> PlayingQueue { snapshot }

    var isPaused: Bool { false }
    var playingTrackPosition: TimeInterval { 0 }
    func update(with runtimeState: RuntimeState) {}
    func playTrack(withHash hash: String) async throws -> AudioTrack { makeTrack(hash) }
    func playTracks(_ tracks: [AudioTrack]) async throws -> Bool { true }
    func playRandomTrack() async throws -> AudioTrack { makeTrack("r") }
    func playRandomTrack(forArtist artist: String) async throws -> AudioTrack { makeTrack("r") }
    func playNewRandomTrack() async throws -> AudioTrack { makeTrack("r") }
    func playNewRandomTrack(forArtist artist: String) async throws -> AudioTrack { makeTrack("r") }
    func clearPlayingQueue() async throws -> Bool { true }
    func pausePlaying() async throws -> Bool { true }
    func resumePlaying() async throws -> Bool { true }
    func shuffleQueue() async throws {}
    func playUntil(date: Date) async throws -> PlayingQueue { snapshot }
    func setPlayForever(_ enabled: Bool) async throws {}
}

@MainActor
struct QueueEditTests {
    private func rig(_ queue: [String], as type: PlayingQueueType = .remote) throws
        -> (TrackFetcher, StandInPlayer)
    {
        let fetcher = makeFetcher()
        let player = StandInPlayer(queue)
        fetcher.add(queueType: type, withPlayer: player)
        try fetcher.watch(queue: type)
        fetcher.update(playingQueue: player.snapshot)
        return (fetcher, player)
    }

    private func pending(_ fetcher: TrackFetcher) -> [String] { fetcher.pendingTracks.map { $0.SHA1 } }

    @Test(arguments: [PlayingQueueType.remote, .local])
    func aMoveShowsBeforeTheAnswer(type: PlayingQueueType) async throws {
        let (fetcher, player) = try rig(["p", "a", "b", "c"], as: type)
        player.holds = true
        let task = fetcher.movePendingTrack(from: [0], to: 3)
        #expect(pending(fetcher) == ["b", "c", "a"])
        await player.commandArrived()
        player.release()
        await task?.value
        #expect(player.commands == ["move a 0 2"])
        #expect(pending(fetcher) == ["b", "c", "a"])
    }

    @Test func aRefusalRestoresTheOrderAndReportsIt() async throws {
        let (fetcher, player) = try rig(["p", "a", "b"])
        player.refuses = true
        let move = fetcher.movePendingTrack(from: [1], to: 0)
        #expect(pending(fetcher) == ["b", "a"])
        await move?.value
        #expect(pending(fetcher) == ["a", "b"])
        #expect(fetcher.userError?.message.hasPrefix("Couldn't move the track") == true)

        let removal = fetcher.removePendingTracks(at: [0])
        #expect(pending(fetcher) == ["b"])
        await removal?.value
        #expect(pending(fetcher) == ["a", "b"])
        #expect(fetcher.userError?.message.hasPrefix("Couldn't remove the track") == true)
    }

    @Test func anOldUpdateDoesNotUndoTheEditAndTheLastOneIsKept() async throws {
        let (fetcher, player) = try rig(["p", "a", "b", "c"])
        let old = player.snapshot
        player.holds = true
        let task = fetcher.removePendingTracks(at: [1])
        #expect(pending(fetcher) == ["a", "c"])
        await player.commandArrived()
        fetcher.update(playingQueue: old)
        #expect(pending(fetcher) == ["a", "c"])
        // added from another device while the command runs
        player.queue.append("d")
        fetcher.update(playingQueue: player.snapshot)
        #expect(pending(fetcher) == ["a", "c", "d"])
        player.release()
        await task?.value
        #expect(pending(fetcher) == ["a", "c", "d"])
        // no longer edited: whatever the player says now is shown
        fetcher.update(playingQueue: old)
        #expect(pending(fetcher) == ["a", "b", "c"])
    }

    @Test func twoQuickEditsEndInTheRightOrder() async throws {
        let (fetcher, player) = try rig(["p", "a", "b", "c", "d"])
        player.holds = true
        let first = fetcher.movePendingTrack(from: [3], to: 0)    // d a b c
        let second = fetcher.movePendingTrack(from: [1], to: 4)   // d b c a
        #expect(pending(fetcher) == ["d", "b", "c", "a"])
        await player.commandArrived()
        player.release()
        await first?.value
        await second?.value
        #expect(player.commands == ["move d 3 0", "move a 1 3"])
        #expect(player.queue == ["p", "d", "b", "c", "a"])
        #expect(pending(fetcher) == ["d", "b", "c", "a"])
    }

    @Test func deletingSeveralRowsRemovesTheRightOnes() async throws {
        let (fetcher, player) = try rig(["p", "a", "b", "a", "c"])
        let task = fetcher.removePendingTracks(at: [1, 2])
        #expect(pending(fetcher) == ["a", "c"])
        await task?.value
        #expect(player.queue == ["p", "a", "c"])
        #expect(pending(fetcher) == ["a", "c"])
    }

    // the rows drawn were a b c; "a" started before the drop or the swipe
    @Test func aSongStartingDuringADragTakesNoOtherWithIt() async throws {
        let (fetcher, player) = try rig(["p", "a", "b", "c"])
        let shown = fetcher.pendingTracks
        player.queue.removeFirst()
        fetcher.update(playingQueue: player.snapshot)
        #expect(fetcher.removePendingTracks(at: [0], shown: shown) == nil)
        await fetcher.movePendingTrack(from: [2], to: 1, shown: shown)?.value
        #expect(player.commands == ["move c 1 0"])
        #expect(pending(fetcher) == ["c", "b"])
    }

    @Test func aSongStartingBeforeTheCommandIsSentIsAllowedFor() async throws {
        let (fetcher, player) = try rig(["p", "a", "b", "c"])
        let task = fetcher.removePendingTracks(at: [2])
        player.queue.removeFirst()
        await task?.value
        #expect(player.commands == ["remove c 1"])
        #expect(player.queue == ["a", "b"])
        #expect(pending(fetcher) == ["b"])
    }
}
